defmodule RomacsJabber.Account.Session do
  @moduledoc """
  Supervised per-account XMPP session GenServer.
  Owns socket transport, stream parser, SASL SCRAM, XEP-0198 Stream Management,
  keepalive pings, reconnect backoff, IQ callbacks, and MAM sync coordination.
  """

  use GenServer
  require Logger

  alias RomacsJabber.{EventBus, JID, Store}
  alias RomacsJabber.Account.State
  alias RomacsJabber.XMPP.{NS, SCRAM, StanzaBuild, StanzaParse, StreamParser, Transport, XML}

  @ping_interval_ms 45_000
  @iq_timeout_ms 20_000
  @max_backoff_ms 30_000

  defstruct [
    :config,
    :jid,
    :socket,
    :transport_mode,
    :parser,
    :scram,
    :sm_id,
    :ping_timer,
    :reconnect_timer,
    :domain_state,
    phase: :disconnected,
    tls_active: false,
    want_connected: false,
    sm_in_h: 0,
    sm_out_h: 0,
    sm_unacked: :queue.new(),
    backoff_ms: 1_000,
    pending_iqs: %{},
    mam_queries: %{}
  ]

  def start_link(config) do
    account = JID.bare(config.jid)
    GenServer.start_link(__MODULE__, config, name: via(account))
  end

  def via(account), do: {:via, Registry, {RomacsJabber.AccountRegistry, JID.bare(account)}}

  def connect(account), do: GenServer.cast(via(account), :connect)
  def disconnect(account), do: GenServer.call(via(account), :disconnect)
  def update_config(account, config), do: GenServer.call(via(account), {:update_config, config})
  def snapshot(account), do: GenServer.call(via(account), :snapshot)
  def set_presence(account, show, status, priority), do: GenServer.call(via(account), {:set_presence, show, status, priority})
  def send_csi(account, csi_state), do: GenServer.call(via(account), {:send_csi, csi_state})
  def send_message(account, opts), do: GenServer.call(via(account), {:send_message, opts})
  def send_correction(account, opts), do: GenServer.call(via(account), {:send_correction, opts})
  def send_reaction(account, to, type, target_id, emojis), do: GenServer.call(via(account), {:send_reaction, to, type, target_id, emojis})
  def send_retract(account, to, type, target_id, reason), do: GenServer.call(via(account), {:send_retract, to, type, target_id, reason})
  def send_chatstate(account, to, type, cs), do: GenServer.call(via(account), {:send_chatstate, to, type, cs})
  def send_displayed(account, to, type, msg_id), do: GenServer.cast(via(account), {:send_displayed, to, type, msg_id})
  def roster_add(account, jid, name, groups), do: GenServer.call(via(account), {:roster_add, jid, name, groups})
  def roster_remove(account, jid), do: GenServer.call(via(account), {:roster_remove, jid})
  def roster_subscription(account, jid, action), do: GenServer.call(via(account), {:roster_subscription, jid, action})
  def muc_join(account, room, nick, password), do: GenServer.call(via(account), {:muc_join, room, nick, password})
  def muc_leave(account, room, reason), do: GenServer.call(via(account), {:muc_leave, room, reason})
  def muc_subject(account, room, subject), do: GenServer.call(via(account), {:muc_subject, room, subject})
  def muc_invite(account, room, jid, reason), do: GenServer.call(via(account), {:muc_invite, room, jid, reason})
  def muc_kick(account, room, nick, reason), do: GenServer.call(via(account), {:muc_kick, room, nick, reason})
  def muc_ban(account, room, jid, reason), do: GenServer.call(via(account), {:muc_ban, room, jid, reason})
  def bookmark_set(account, bm), do: GenServer.call(via(account), {:bookmark_set, bm})
  def bookmark_remove(account, room), do: GenServer.call(via(account), {:bookmark_remove, room})
  def mam_sync(account, peer, max), do: GenServer.call(via(account), {:mam_sync, peer, max})
  def block_jid(account, jid), do: GenServer.call(via(account), {:block_jid, jid})
  def unblock_jid(account, jid), do: GenServer.call(via(account), {:unblock_jid, jid})
  def request_iq(account, stanza, timeout \\ @iq_timeout_ms), do: GenServer.call(via(account), {:request_iq, stanza}, timeout + 1_000)

  @impl true
  def init(config) do
    jid = JID.parse!(config.jid)
    bare = JID.bare(jid)

    state = %__MODULE__{
      config: config,
      jid: jid,
      parser: StreamParser.new(),
      domain_state: State.new(bare)
    }

    if Map.get(config, :auto_connect, false) do
      send(self(), :do_connect)
      {:ok, %{state | want_connected: true}}
    else
      {:ok, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    if state.socket do
      _ = Transport.send_data(state.socket, XML.stream_close())
      Transport.close(state.socket)
    end

    :ok
  end

  @impl true
  def handle_cast(:connect, state) do
    state = cancel_timer(state, :reconnect_timer)

    if state.phase in [:disconnected, :error] do
      send(self(), :do_connect)
      {:noreply, %{state | want_connected: true, backoff_ms: 1_000}}
    else
      {:noreply, %{state | want_connected: true}}
    end
  end

  def handle_cast({:send_displayed, to, type, msg_id}, state) do
    if state.phase == :ready and is_binary(msg_id) and msg_id != "" do
      state = send_stanza(state, StanzaBuild.displayed_marker(to, type, msg_id))
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_call(:disconnect, _from, state) do
    state =
      state
      |> cancel_timer(:ping_timer)
      |> cancel_timer(:reconnect_timer)
      |> close_socket()
      |> Map.merge(%{
        want_connected: false,
        phase: :disconnected,
        sm_id: nil,
        sm_in_h: 0,
        sm_out_h: 0,
        sm_unacked: :queue.new()
      })
      |> update_domain(fn d -> %{d | status_state: :disconnected, sm_enabled: false, sm_resumed: false, error: nil} end)

    publish_account_state(state)
    {:reply, :ok, state}
  end

  def handle_call({:update_config, config}, _from, state) do
    {:reply, :ok, %{state | config: Map.merge(state.config, config)}}
  end

  def handle_call(:snapshot, _from, state) do
    {:reply, state.domain_state, state}
  end

  def handle_call({:set_presence, show, status, priority}, _from, state) do
    state = update_domain(state, fn d -> %{d | show: show || "online", status_text: status, priority: priority || 0} end)

    state =
      if state.phase == :ready do
        send_stanza(state, StanzaBuild.presence(show, status, priority))
      else
        state
      end

    publish_account_state(state)
    {:reply, :ok, state}
  end

  def handle_call({:send_csi, csi_state}, _from, state) do
    state =
      if state.phase == :ready and state.domain_state.csi_supported and csi_state in ["active", "inactive"] do
        send_raw_xml(state, StanzaBuild.csi(csi_state))
      else
        state
      end

    {:reply, :ok, state}
  end

  def handle_call({:send_message, opts}, _from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("msg")
    type = opts[:type] || "chat"
    to = opts[:peer]
    stanza = StanzaBuild.message(Map.merge(opts, %{id: id, to: to, type: type}))
    state = send_stanza(state, stanza)

    own_nick =
      if type == "groupchat" do
        get_in(state.domain_state.rooms, [to, :nick]) || state.jid.local
      else
        state.jid.local
      end

    record = %{
      account: state.domain_state.account,
      peer: to,
      type: type,
      direction: "out",
      sender_nick: own_nick,
      stanza_id: id,
      origin_id: id,
      body: opts[:body],
      timestamp: System.system_time(:second),
      thread_id: opts[:thread_id],
      reply_to_id: opts[:reply_to_id],
      reply_to_jid: opts[:reply_to_jid],
      oob: if(opts[:oob_url], do: [%{url: opts[:oob_url], desc: opts[:oob_desc]}], else: [])
    }

    {_, saved} = Store.insert_message(record, count_unread: false)
    EventBus.publish("message.received", %{message: saved})
    {:reply, {:ok, saved}, state}
  end

  def handle_call({:send_message, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:send_correction, opts}, _from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("edit")
    type = opts[:type] || "chat"
    to = opts[:peer]
    replace_id = opts[:replace_id]

    stanza =
      StanzaBuild.message(%{
        id: id,
        to: to,
        type: type,
        body: opts[:body],
        replace_id: replace_id,
        markable: false
      })

    state = send_stanza(state, stanza)

    case Store.apply_edit(state.domain_state.account, to, replace_id, opts[:body]) do
      {:ok, updated} ->
        EventBus.publish("message.updated", %{change: "edit", message: updated})
        {:reply, {:ok, updated}, state}

      :not_found ->
        {:reply, {:ok, %{replaced: replace_id}}, state}
    end
  end

  def handle_call({:send_correction, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:send_reaction, to, type, target_id, emojis}, _from, %{phase: :ready} = state) do
    state = send_stanza(state, StanzaBuild.reaction_message(to, type, target_id, emojis))
    sender = if type == "groupchat", do: get_in(state.domain_state.rooms, [to, :nick]) || state.domain_state.account, else: state.domain_state.account

    case Store.set_reactions(state.domain_state.account, to, target_id, sender, emojis) do
      {:ok, updated} -> EventBus.publish("message.updated", %{change: "reactions", message: updated})
      _ -> :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:send_reaction, _, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:send_retract, to, type, target_id, reason}, _from, %{phase: :ready} = state) do
    state =
      if type == "groupchat" and is_binary(reason) and reason != "" do
        send_stanza(state, StanzaBuild.moderate_iq(StanzaBuild.generate_id("mod"), to, target_id, reason))
      else
        send_stanza(state, StanzaBuild.retract_message(to, type, target_id, reason))
      end

    case Store.apply_retract(state.domain_state.account, to, target_id, state.domain_state.account, reason) do
      {:ok, updated} -> EventBus.publish("message.updated", %{change: "retract", message: updated})
      _ -> :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:send_retract, _, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:send_chatstate, to, type, cs}, _from, %{phase: :ready} = state) do
    state = send_stanza(state, StanzaBuild.chatstate(to, type, cs))
    {:reply, :ok, state}
  end

  def handle_call({:send_chatstate, _, _, _}, _from, state), do: {:reply, :ok, state}

  def handle_call({:roster_add, jid, name, groups}, from, %{phase: :ready} = state) do
    bare = JID.bare(jid)
    id = StanzaBuild.generate_id("ros")
    state = send_iq_reply(state, id, StanzaBuild.roster_set(id, bare, name, groups || []), from)
    state = send_stanza(state, StanzaBuild.presence_subscription(bare, "subscribe"))
    {:noreply, state}
  end

  def handle_call({:roster_add, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:roster_remove, jid}, from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("ros")
    state = send_iq_reply(state, id, StanzaBuild.roster_remove(id, JID.bare(jid)), from)
    {:noreply, state}
  end

  def handle_call({:roster_remove, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:roster_subscription, jid, action}, _from, %{phase: :ready} = state) do
    bare = JID.bare(jid)
    state = send_stanza(state, StanzaBuild.presence_subscription(bare, action))

    state =
      update_domain(state, fn d ->
        %{d | pending_subscriptions: Map.delete(d.pending_subscriptions, bare)}
      end)

    {:reply, :ok, state}
  end

  def handle_call({:roster_subscription, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:muc_join, room, nick, password}, _from, %{phase: :ready} = state) do
    room_bare = JID.bare(room)
    chosen_nick = if is_binary(nick) and nick != "", do: nick, else: state.jid.local || "user"
    state = update_domain(state, &State.ensure_room(&1, room_bare, chosen_nick))
    state = send_stanza(state, StanzaBuild.muc_join(room_bare, chosen_nick, password))
    {:reply, :ok, state}
  end

  def handle_call({:muc_join, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:muc_leave, room, reason}, _from, %{phase: :ready} = state) do
    room_bare = JID.bare(room)
    nick = get_in(state.domain_state.rooms, [room_bare, :nick]) || state.jid.local || "user"
    state = send_stanza(state, StanzaBuild.muc_leave(room_bare, nick, reason))
    state = update_domain(state, &State.leave_room(&1, room_bare))
    EventBus.publish("muc.state", %{account: state.domain_state.account, room: room_bare, joined: false, participants: []})
    {:reply, :ok, state}
  end

  def handle_call({:muc_leave, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:muc_subject, room, subject}, _from, %{phase: :ready} = state) do
    state = send_stanza(state, StanzaBuild.muc_subject(JID.bare(room), subject))
    {:reply, :ok, state}
  end

  def handle_call({:muc_subject, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:muc_invite, room, jid, reason}, _from, %{phase: :ready} = state) do
    state = send_stanza(state, StanzaBuild.muc_invite(JID.bare(room), JID.bare(jid), reason))
    {:reply, :ok, state}
  end

  def handle_call({:muc_invite, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:muc_kick, room, nick, reason}, from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("kick")
    {:noreply, send_iq_reply(state, id, StanzaBuild.muc_kick(id, JID.bare(room), nick, reason), from)}
  end

  def handle_call({:muc_kick, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:muc_ban, room, jid, reason}, from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("ban")
    {:noreply, send_iq_reply(state, id, StanzaBuild.muc_ban(id, JID.bare(room), JID.bare(jid), reason), from)}
  end

  def handle_call({:muc_ban, _, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:bookmark_set, bm}, from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("bm")
    state = send_iq_reply(state, id, StanzaBuild.bookmarks2_set(id, bm), from)
    {:noreply, state}
  end

  def handle_call({:bookmark_set, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:bookmark_remove, room}, from, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("bm")
    state = send_iq_reply(state, id, StanzaBuild.bookmarks2_retract(id, JID.bare(room)), from)
    {:noreply, state}
  end

  def handle_call({:bookmark_remove, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:mam_sync, peer, max}, _from, %{phase: :ready} = state) do
    state = start_mam_sync(state, peer, max || 50)
    {:reply, :ok, state}
  end

  def handle_call({:mam_sync, _, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:block_jid, jid}, from, %{phase: :ready} = state) do
    bare = JID.bare(jid)
    id = StanzaBuild.generate_id("blk")
    state = update_domain(state, fn d -> %{d | blocked: Enum.uniq([bare | d.blocked])} end)
    {:noreply, send_iq_reply(state, id, StanzaBuild.blocking_block(id, bare), from)}
  end

  def handle_call({:block_jid, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:unblock_jid, jid}, from, %{phase: :ready} = state) do
    bare = JID.bare(jid)
    id = StanzaBuild.generate_id("ublk")
    state = update_domain(state, fn d -> %{d | blocked: List.delete(d.blocked, bare)} end)
    {:noreply, send_iq_reply(state, id, StanzaBuild.blocking_unblock(id, bare), from)}
  end

  def handle_call({:unblock_jid, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  def handle_call({:request_iq, stanza}, from, %{phase: :ready} = state) do
    id = XML.attr(stanza, "id")
    {:noreply, send_iq_reply(state, id, stanza, from)}
  end

  def handle_call({:request_iq, _}, _from, state), do: {:reply, {:error, :not_connected}, state}

  @impl true
  def handle_info(:do_connect, state) do
    state = update_domain(state, fn d -> %{d | status_state: :connecting, error: nil} end)
    publish_account_state(state)

    case Transport.connect(state.jid.domain, state.config) do
      {:ok, socket, mode} ->
        :ok = Transport.active_once(socket)
        state = %{state | socket: socket, transport_mode: mode, tls_active: mode == :direct_tls, phase: :negotiating, parser: StreamParser.new()}
        state = send_stream_open(state)
        {:noreply, state}

      {:error, reason} ->
        {:noreply, handle_drop(state, "connect failed: #{inspect(reason)}")}
    end
  end

  def handle_info({tag, _sock, data}, state) when tag in [:tcp, :ssl] do
    EventBus.log_xml(state.domain_state.account, :in, data)

    case StreamParser.feed(state.parser, data) do
      {:ok, events, parser} ->
        state = %{state | parser: parser}
        state = Enum.reduce(events, state, &handle_stream_event/2)

        if state.socket do
          _ = Transport.active_once(state.socket)
        end

        {:noreply, state}

      {:error, reason} ->
        {:noreply, handle_drop(state, "xml parse error: #{inspect(reason)}")}
    end
  end

  def handle_info({tag, _sock}, state) when tag in [:tcp_closed, :ssl_closed] do
    {:noreply, handle_drop(state, "connection closed")}
  end

  def handle_info({tag, _sock, reason}, state) when tag in [:tcp_error, :ssl_error] do
    {:noreply, handle_drop(state, "socket error: #{inspect(reason)}")}
  end

  def handle_info(:ping_tick, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("ping")
    state = send_iq_cb(state, id, StanzaBuild.ping_iq(id, state.jid.domain), fn s, _iq -> s end)
    state = if state.domain_state.sm_enabled, do: send_raw_xml(state, StanzaBuild.sm_request()), else: state
    timer = Process.send_after(self(), :ping_tick, @ping_interval_ms)
    {:noreply, %{state | ping_timer: timer}}
  end

  def handle_info(:ping_tick, state), do: {:noreply, state}

  def handle_info({:iq_timeout, id}, state) do
    case Map.pop(state.pending_iqs, id) do
      {nil, _} ->
        {:noreply, state}

      {{:reply, from}, rest} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | pending_iqs: rest}}

      {{:cb, _fun}, rest} ->
        {:noreply, %{state | pending_iqs: rest}}
    end
  end

  # Stream negotiation & stanza dispatch

  defp handle_stream_event({:stream_start, _tag, _attrs}, state), do: state

  defp handle_stream_event(:stream_end, state) do
    handle_drop(state, "server closed stream")
  end

  defp handle_stream_event({:stanza, stanza}, state) do
    {tag, _attrs, _kids} = stanza
    local = XML.strip_prefix(tag)

    case {state.phase, local} do
      {_, "error"} ->
        handle_drop(state, "stream error: #{XML.encode(stanza)}")

      {:negotiating, "features"} ->
        handle_features(state, StanzaParse.stream_features(stanza))

      {:starttls, "proceed"} ->
        do_tls_upgrade(state)

      {:starttls, "failure"} ->
        handle_drop(state, "STARTTLS failed")

      {:authenticating, "challenge"} ->
        handle_sasl_challenge(state, XML.text(stanza))

      {:authenticating, "success"} ->
        handle_sasl_success(state, XML.text(stanza))

      {:authenticating, "failure"} ->
        handle_auth_failure(state, stanza)

      {:post_auth, "features"} ->
        handle_post_auth_features(state, StanzaParse.stream_features(stanza))

      {:resuming, "resumed"} ->
        handle_sm_resumed(state, stanza)

      {:resuming, "failed"} ->
        bind_resource(%{state | sm_id: nil, sm_in_h: 0, sm_out_h: 0, sm_unacked: :queue.new()})

      {_, "enabled"} ->
        handle_sm_enabled(state, stanza)

      {_, "r"} ->
        send_raw_xml(state, StanzaBuild.sm_ack(state.sm_in_h))

      {_, "a"} ->
        handle_sm_ack(state, stanza)

      {_, "iq"} ->
        state |> inc_sm_in() |> handle_iq(stanza)

      {_, "presence"} ->
        state |> inc_sm_in() |> handle_presence(stanza)

      {_, "message"} ->
        state |> inc_sm_in() |> handle_message(stanza)

      _ ->
        state
    end
  end

  defp handle_features(state, features) do
    cond do
      features.starttls and not state.tls_active ->
        state = %{state | phase: :starttls}
        send_raw_xml(state, StanzaBuild.starttls())

      features.mechanisms != [] ->
        start_sasl(state, features.mechanisms)

      true ->
        handle_drop(state, "no usable stream features")
    end
  end

  defp do_tls_upgrade(state) do
    case Transport.upgrade_tls(state.socket, state.jid.domain) do
      {:ok, ssl_sock} ->
        :ok = Transport.active_once(ssl_sock)
        state = %{state | socket: ssl_sock, tls_active: true, phase: :negotiating, parser: StreamParser.new()}
        send_stream_open(state)

      {:error, reason} ->
        handle_drop(state, "TLS upgrade failed: #{inspect(reason)}")
    end
  end

  defp start_sasl(state, mechanisms) do
    password = state.config[:password] || ""

    case SCRAM.choose_mechanism(mechanisms) do
      {:ok, "PLAIN"} ->
        payload = SCRAM.plain_initial(state.jid.local, password)
        state = %{state | phase: :authenticating, scram: nil}
        send_raw_xml(state, StanzaBuild.sasl_auth("PLAIN", payload))

      {:ok, mech} ->
        {payload, scram} = SCRAM.client_first(SCRAM.alg_for(mech), state.jid.local, password)
        state = %{state | phase: :authenticating, scram: scram}
        send_raw_xml(state, StanzaBuild.sasl_auth(mech, payload))

      {:error, _} ->
        handle_drop(state, "no supported SASL mechanism in #{inspect(mechanisms)}")
    end
  end

  defp handle_sasl_challenge(%{scram: %SCRAM{} = scram} = state, b64) do
    case SCRAM.process_challenge(scram, b64) do
      {:ok, response_b64, next_scram} ->
        state = %{state | scram: next_scram}
        send_raw_xml(state, StanzaBuild.sasl_response(response_b64))

      {:error, reason} ->
        handle_drop(state, "SCRAM challenge failed: #{inspect(reason)}")
    end
  end

  defp handle_sasl_success(state, final_b64) do
    verify =
      if state.scram && final_b64 != "" do
        SCRAM.verify_server_final(state.scram, final_b64)
      else
        :ok
      end

    case verify do
      :ok ->
        state = %{state | phase: :post_auth, scram: nil, parser: StreamParser.new()}
        send_stream_open(state)

      {:error, reason} ->
        handle_drop(state, "SCRAM server verify failed: #{inspect(reason)}")
    end
  end

  defp handle_auth_failure(state, stanza) do
    err = StanzaParse.stanza_error(stanza)
    state = %{state | want_connected: false}
    handle_drop(state, "authentication failed: #{err}")
  end

  defp handle_post_auth_features(state, features) do
    state = update_domain(state, fn d -> %{d | csi_supported: features.csi} end)

    if features.sm and is_binary(state.sm_id) do
      state = %{state | phase: :resuming}
      send_raw_xml(state, StanzaBuild.sm_resume(state.sm_id, state.sm_in_h))
    else
      bind_resource(%{state | sm_id: nil, sm_in_h: 0, sm_out_h: 0, sm_unacked: :queue.new()}, features.sm)
    end
  end

  defp bind_resource(state, sm_available \\ true) do
    id = StanzaBuild.generate_id("bind")
    resource = state.config[:resource] || state.jid.resource || "romacs"

    send_iq_cb(%{state | phase: :binding}, id, StanzaBuild.bind(id, resource), fn s, iq ->
      full_jid = iq |> XML.child("bind", NS.bind()) |> XML.child_text("jid") || "#{s.domain_state.account}/#{resource}"

      s =
        s
        |> Map.merge(%{phase: :ready, backoff_ms: 1_000})
        |> update_domain(fn d -> %{d | full_jid: full_jid, status_state: :connected, error: nil, sm_resumed: false} end)

      s = if sm_available, do: send_raw_xml(s, StanzaBuild.sm_enable()), else: s
      bootstrap_session(s)
    end)
  end

  defp handle_sm_enabled(state, stanza) do
    sm_id = if XML.attr(stanza, "resume") in ["true", "1"], do: XML.attr(stanza, "id"), else: nil

    state =
      %{state | sm_id: sm_id, sm_in_h: 0, sm_out_h: 0, sm_unacked: :queue.new()}
      |> update_domain(fn d -> %{d | sm_enabled: true} end)

    publish_account_state(state)
    state
  end

  defp handle_sm_resumed(state, stanza) do
    h = stanza |> XML.attr("h", "0") |> String.to_integer()
    state = ack_unacked(state, h)

    state =
      %{state | phase: :ready, backoff_ms: 1_000}
      |> update_domain(fn d -> %{d | status_state: :connected, sm_enabled: true, sm_resumed: true, error: nil} end)

    state = replay_unacked(state)
    state = schedule_ping(state)
    publish_account_state(state)
    state
  end

  defp handle_sm_ack(state, stanza) do
    h = stanza |> XML.attr("h", "0") |> String.to_integer()
    ack_unacked(state, h)
  end

  defp bootstrap_session(state) do
    state = schedule_ping(state)
    publish_account_state(state)

    state
    |> fetch_roster()
    |> enable_carbons()
    |> discover_server_services()
    |> fetch_bookmarks()
    |> fetch_blocking()
    |> send_initial_presence()
    |> start_mam_sync(nil, 50)
  end

  defp fetch_roster(state) do
    id = StanzaBuild.generate_id("ros")

    send_iq_cb(state, id, StanzaBuild.roster_get(id), fn s, iq ->
      case XML.child(iq, "query", NS.roster()) do
        nil ->
          s

        q ->
          items = StanzaParse.roster_items(q)
          s = update_domain(s, &State.put_roster_items(&1, items))
          EventBus.publish("roster.updated", %{account: s.domain_state.account})
          s
      end
    end)
  end

  defp enable_carbons(state) do
    id = StanzaBuild.generate_id("carb")
    send_iq_cb(state, id, StanzaBuild.carbons_enable(id), fn s, _iq -> s end)
  end

  defp discover_server_services(state) do
    id = StanzaBuild.generate_id("ditems")

    send_iq_cb(state, id, StanzaBuild.disco_items_get(id, state.jid.domain), fn s, iq ->
      items = StanzaParse.disco_items(iq)

      Enum.reduce(items, s, fn %{jid: item_jid}, acc ->
        did = StanzaBuild.generate_id("dinfo")

        send_iq_cb(acc, did, StanzaBuild.disco_info_get(did, item_jid), fn s2, info_iq ->
          info = StanzaParse.disco_info(info_iq)

          update_domain(s2, fn d ->
            d = if NS.http_upload() in info.features, do: %{d | upload_service: item_jid}, else: d
            if NS.muc() in info.features, do: %{d | muc_service: item_jid}, else: d
          end)
        end)
      end)
    end)
  end

  defp fetch_bookmarks(state) do
    id = StanzaBuild.generate_id("bm")

    send_iq_cb(state, id, StanzaBuild.bookmarks2_get(id), fn s, iq ->
      if XML.attr(iq, "type") == "result" do
        bms = StanzaParse.bookmarks2(iq)
        s = update_domain(s, fn d -> %{d | bookmarks: bms} end)
        EventBus.publish("bookmarks.updated", %{account: s.domain_state.account, bookmarks: bms})
        autojoin_bookmarks(s, bms)
      else
        s
      end
    end)
  end

  defp autojoin_bookmarks(state, bms) do
    Enum.reduce(bms, state, fn bm, acc ->
      if bm.autojoin do
        nick = bm.nick || acc.jid.local || "user"
        acc = update_domain(acc, &State.ensure_room(&1, bm.jid, nick))
        send_stanza(acc, StanzaBuild.muc_join(bm.jid, nick, bm.password))
      else
        acc
      end
    end)
  end

  defp fetch_blocking(state) do
    id = StanzaBuild.generate_id("blk")

    send_iq_cb(state, id, StanzaBuild.blocking_get(id), fn s, iq ->
      if XML.attr(iq, "type") == "result" do
        blocked = StanzaParse.blocking_list(iq)
        update_domain(s, fn d -> %{d | blocked: blocked} end)
      else
        s
      end
    end)
  end

  defp send_initial_presence(state) do
    d = state.domain_state
    send_stanza(state, StanzaBuild.presence(d.show, d.status_text, d.priority))
  end

  defp start_mam_sync(state, peer, max) do
    archive = peer || state.domain_state.account
    cursor = Store.get_mam_cursor(state.domain_state.account, archive)
    query_id = StanzaBuild.generate_id("mam")
    id = StanzaBuild.generate_id("mamiq")

    is_room = is_binary(peer) and Map.has_key?(state.domain_state.rooms, peer)

    opts =
      if cursor && is_binary(cursor.last_id) do
        %{to: if(is_room, do: peer), with: if(not is_room, do: peer), after: cursor.last_id, max: max}
      else
        %{to: if(is_room, do: peer), with: if(not is_room, do: peer), before: :last, max: max}
      end

    state =
      state
      |> update_domain(fn d -> %{d | mam_syncing: true} end)
      |> put_in([Access.key(:mam_queries), query_id], %{archive: archive, peer: peer, fetched: 0})

    EventBus.publish("mam.progress", %{account: state.domain_state.account, peer: peer, status: "syncing", fetched: 0, done: false})

    send_iq_cb(state, id, StanzaBuild.mam_query(id, query_id, opts), fn s, iq ->
      {meta, rest} = Map.pop(s.mam_queries, query_id, %{archive: archive, peer: peer, fetched: 0})
      s = %{s | mam_queries: rest}

      if XML.attr(iq, "type") == "result" do
        fin = StanzaParse.mam_fin(iq)

        if is_binary(fin.last) do
          Store.put_mam_cursor(s.domain_state.account, meta.archive, fin.last, System.system_time(:second))
        end
      end

      s = update_domain(s, fn d -> %{d | mam_syncing: map_size(s.mam_queries) > 0} end)

      EventBus.publish("mam.progress", %{
        account: s.domain_state.account,
        peer: meta.peer,
        status: "done",
        fetched: meta.fetched,
        done: true
      })

      s
    end)
  end

  # Incoming stanza handlers

  defp handle_iq(state, iq) do
    id = XML.attr(iq, "id")
    type = XML.attr(iq, "type")
    from = XML.attr(iq, "from")

    cond do
      type in ["result", "error"] and Map.has_key?(state.pending_iqs, id) ->
        {handler, rest} = Map.pop(state.pending_iqs, id)
        state = %{state | pending_iqs: rest}

        case handler do
          {:reply, caller} ->
            reply = if type == "result", do: {:ok, iq}, else: {:error, StanzaParse.stanza_error(iq)}
            GenServer.reply(caller, reply)
            state

          {:cb, fun} ->
            fun.(state, iq)
        end

      type == "get" and XML.child(iq, "ping", NS.ping()) != nil ->
        send_stanza(state, StanzaBuild.pong_iq(id, from))

      type == "get" and XML.child(iq, "query", NS.version()) != nil ->
        send_stanza(state, StanzaBuild.version_result(id, from))

      type == "get" and XML.child(iq, "query", NS.disco_info()) != nil ->
        send_stanza(state, StanzaBuild.disco_info_result(id, from))

      type == "set" and XML.child(iq, "query", NS.roster()) != nil ->
        items = iq |> XML.child("query", NS.roster()) |> StanzaParse.roster_items()
        state = update_domain(state, &State.put_roster_items(&1, items))
        EventBus.publish("roster.updated", %{account: state.domain_state.account})
        send_stanza(state, StanzaBuild.iq("result", id, from))

      type in ["get", "set"] ->
        err = XML.elem("error", [{"type", "cancel"}], [XML.elem("feature-not-implemented", [{"xmlns", "urn:ietf:params:xml:ns:xmpp-stanzas"}])])
        send_stanza(state, StanzaBuild.iq("error", id, from, [err]))

      true ->
        state
    end
  end

  defp handle_presence(state, stanza) do
    p = StanzaParse.presence(stanza)
    state = update_domain(state, &State.apply_presence(&1, p))

    cond do
      p.type == "subscribe" ->
        EventBus.publish("subscription.request", %{account: state.domain_state.account, jid: p.bare_jid, status: p.status})
        state

      p.muc != nil or Map.has_key?(state.domain_state.rooms, p.bare_jid) ->
        state =
          if p.muc && p.muc.self && "201" in (p.muc.statuses || []) do
            id = StanzaBuild.generate_id("mucunlock")
            send_iq_cb(state, id, StanzaBuild.muc_unlock_instant(id, p.bare_jid), fn s, _iq -> s end)
          else
            state
          end

        if room = Map.get(state.domain_state.rooms, p.bare_jid) do
          EventBus.publish("muc.state", %{
            account: state.domain_state.account,
            room: room.jid,
            joined: room.joined,
            nick: room.nick,
            subject: room.subject,
            participants: Map.values(room.participants)
          })
        end

        state

      true ->
        EventBus.publish("presence.changed", %{
          account: state.domain_state.account,
          bare_jid: p.bare_jid,
          full_jid: p.from,
          show: p.show,
          status: p.status,
          priority: p.priority,
          type: p.type
        })

        state
    end
  end

  defp handle_message(state, stanza) do
    case StanzaParse.message(stanza, state.domain_state.account) do
      nil -> state
      msg -> dispatch_message(state, msg)
    end
  end

  defp dispatch_message(state, %{kind: :body, replace_id: replace_id} = msg) when is_binary(replace_id) do
    case Store.apply_edit(msg.account, msg.peer, replace_id, msg.body) do
      {:ok, updated} ->
        EventBus.publish("message.updated", %{change: "edit", message: updated})
        state

      :not_found ->
        store_and_emit_message(state, msg)
    end
  end

  defp dispatch_message(state, %{kind: :body} = msg) do
    store_and_emit_message(state, msg)
  end

  defp dispatch_message(state, %{kind: :subject, type: "groupchat", peer: room, subject: subject}) do
    state = update_domain(state, &State.set_room_subject(&1, room, subject))

    if r = Map.get(state.domain_state.rooms, room) do
      EventBus.publish("muc.state", %{
        account: state.domain_state.account,
        room: r.jid,
        joined: r.joined,
        nick: r.nick,
        subject: r.subject,
        participants: Map.values(r.participants)
      })
    end

    state
  end

  defp dispatch_message(state, %{kind: :receipt, receipt_id: rid} = msg) do
    case Store.mark_delivered(msg.account, msg.peer, rid) do
      {:ok, updated} -> EventBus.publish("message.updated", %{change: "delivered", message: updated})
      _ -> :ok
    end

    state
  end

  defp dispatch_message(state, %{kind: :displayed, displayed_id: did} = msg) do
    case Store.mark_displayed(msg.account, msg.peer, did) do
      {:ok, updated} -> EventBus.publish("message.updated", %{change: "displayed", message: updated})
      _ -> :ok
    end

    state
  end

  defp dispatch_message(state, %{kind: :reactions, reactions: %{target_id: tid, emojis: emojis}} = msg) do
    sender = if msg.type == "groupchat", do: msg.sender_nick || msg.peer, else: msg.peer

    case Store.set_reactions(msg.account, msg.peer, tid, sender, emojis) do
      {:ok, updated} -> EventBus.publish("message.updated", %{change: "reactions", message: updated})
      _ -> :ok
    end

    state
  end

  defp dispatch_message(state, %{kind: :retract, retract_id: tid} = msg) when is_binary(tid) do
    case Store.apply_retract(msg.account, msg.peer, tid, msg.sender_nick || msg.peer, nil) do
      {:ok, updated} -> EventBus.publish("message.updated", %{change: "retract", message: updated})
      _ -> :ok
    end

    state
  end

  defp dispatch_message(state, %{kind: :chatstate, chatstate: cs} = msg) do
    state = update_domain(state, &State.set_typing(&1, msg.peer, msg.sender_nick, cs))

    EventBus.publish("chatstate.changed", %{
      account: msg.account,
      peer: msg.peer,
      nick: msg.sender_nick,
      state: cs
    })

    state
  end

  defp dispatch_message(state, %{kind: :invite, invite_room: room} = msg) when is_binary(room) do
    EventBus.publish("muc.invite", %{
      account: msg.account,
      from: msg.peer,
      room: room,
      reason: msg.invite_reason
    })

    state
  end

  defp dispatch_message(state, _msg), do: state

  defp store_and_emit_message(state, msg) do
    own_room_nick = get_in(state.domain_state.rooms, [msg.peer, :nick])

    msg =
      if msg.type == "groupchat" and own_room_nick != nil and msg.sender_nick == own_room_nick do
        %{msg | direction: "out"}
      else
        msg
      end

    is_history = msg.is_mam or (msg.type == "groupchat" and msg[:is_delayed] == true)
    count_unread = msg.direction == "in" and not is_history
    mention? = msg.type == "groupchat" and is_binary(own_room_nick) and String.contains?(msg.body || "", own_room_nick)

    state =
      if msg.is_mam and is_binary(msg[:mam_query_id]) and Map.has_key?(state.mam_queries, msg[:mam_query_id]) do
        update_in(state, [Access.key(:mam_queries), msg[:mam_query_id], :fetched], &(&1 + 1))
      else
        state
      end

    case Store.insert_message(msg, count_unread: count_unread, mention: mention?) do
      {:inserted, saved} ->
        if not is_history do
          EventBus.publish("message.received", %{message: saved})
        end

        if count_unread do
          EventBus.publish("unread.changed", Store.unread_summary())
        end

        maybe_send_receipt(state, msg)

      {:duplicate, _saved} ->
        state
    end
  end

  defp maybe_send_receipt(state, %{receipt_request: true, direction: "in", is_mam: false, is_carbon: false, stanza_id: id, from: from})
       when is_binary(id) and from != "" do
    send_stanza(state, StanzaBuild.receipt_ack(from, id))
  end

  defp maybe_send_receipt(state, _), do: state

  # Low-level send & SM helpers

  defp send_stream_open(state) do
    raw = XML.stream_header(state.jid.domain)
    send_bytes(state, raw)
  end

  defp send_raw_xml(state, node) do
    send_bytes(state, XML.encode(node))
  end

  defp send_stanza(state, node) do
    raw = XML.encode(node)

    state =
      if state.domain_state.sm_enabled do
        next_h = rem(state.sm_out_h + 1, 4_294_967_296)
        %{state | sm_out_h: next_h, sm_unacked: :queue.in({next_h, raw}, state.sm_unacked)}
      else
        state
      end

    send_bytes(state, raw)
  end

  defp send_bytes(%{socket: nil} = state, _raw), do: state

  defp send_bytes(state, raw) do
    EventBus.log_xml(state.domain_state.account, :out, raw)

    case Transport.send_data(state.socket, raw) do
      :ok -> state
      {:error, reason} -> handle_drop(state, "send failed: #{inspect(reason)}")
    end
  end

  defp send_iq_reply(state, id, stanza, from) do
    Process.send_after(self(), {:iq_timeout, id}, @iq_timeout_ms)
    state = %{state | pending_iqs: Map.put(state.pending_iqs, id, {:reply, from})}
    send_stanza(state, stanza)
  end

  defp send_iq_cb(state, id, stanza, fun) do
    Process.send_after(self(), {:iq_timeout, id}, @iq_timeout_ms)
    state = %{state | pending_iqs: Map.put(state.pending_iqs, id, {:cb, fun})}
    send_stanza(state, stanza)
  end

  defp inc_sm_in(state) do
    if state.domain_state.sm_enabled do
      %{state | sm_in_h: rem(state.sm_in_h + 1, 4_294_967_296)}
    else
      state
    end
  end

  defp ack_unacked(state, h) do
    q =
      state.sm_unacked
      |> :queue.to_list()
      |> Enum.drop_while(fn {seq, _raw} -> seq <= h end)
      |> :queue.from_list()

    %{state | sm_unacked: q}
  end

  defp replay_unacked(state) do
    state.sm_unacked
    |> :queue.to_list()
    |> Enum.reduce(state, fn {_seq, raw}, acc -> send_bytes(acc, raw) end)
  end

  defp handle_drop(state, reason) do
    state =
      state
      |> cancel_timer(:ping_timer)
      |> close_socket()
      |> fail_pending_iqs(reason)
      |> Map.put(:phase, :disconnected)
      |> update_domain(fn d -> %{d | status_state: :disconnected, error: reason, mam_syncing: false} end)

    publish_account_state(state)

    if state.want_connected do
      delay = state.backoff_ms
      timer = Process.send_after(self(), :do_connect, delay)
      %{state | reconnect_timer: timer, backoff_ms: min(delay * 2, @max_backoff_ms)}
    else
      state
    end
  end

  defp fail_pending_iqs(state, reason) do
    Enum.each(state.pending_iqs, fn
      {_id, {:reply, from}} -> GenServer.reply(from, {:error, reason})
      _ -> :ok
    end)

    %{state | pending_iqs: %{}}
  end

  defp close_socket(state) do
    Transport.close(state.socket)
    %{state | socket: nil, tls_active: false}
  end

  defp schedule_ping(state) do
    state = cancel_timer(state, :ping_timer)
    %{state | ping_timer: Process.send_after(self(), :ping_tick, @ping_interval_ms)}
  end

  defp cancel_timer(state, field) do
    if ref = Map.get(state, field), do: Process.cancel_timer(ref)
    Map.put(state, field, nil)
  end

  defp update_domain(state, fun) do
    %{state | domain_state: fun.(state.domain_state)}
  end

  defp publish_account_state(state) do
    EventBus.publish("account.state", State.status_summary(state.domain_state))
  end
end
