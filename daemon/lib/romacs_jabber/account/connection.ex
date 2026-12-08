defmodule RomacsJabber.Account.Connection do
  @moduledoc """
  Dedicated per-account XMPP transport & stream lifecycle GenServer.
  Owns socket, DNS SRV/SOCKS5/TLS/STARTTLS, streaming XML parser, SASL SCRAM,
  XEP-0198 Stream Management, whitespace + ping keepalive with timeout detection,
  and exponential reconnect backoff.  Forwards stanzas to `Account.Session`.
  """

  use GenServer

  alias RomacsJabber.{EventBus, JID}
  alias RomacsJabber.Account.{Manager, Session}
  alias RomacsJabber.XMPP.{NS, SCRAM, StanzaBuild, StanzaParse, StreamManagement, StreamParser, Transport, XML}

  @ping_interval_ms 45_000
  @ping_timeout_ms 15_000
  @whitespace_interval_ms 30_000
  @sm_request_interval_ms 60_000
  @sm_enable_timeout_ms 3_000
  @max_backoff_ms 30_000

  defstruct [
    :account,
    :jid,
    :config,
    :socket,
    :transport_mode,
    :parser,
    :scram,
    :ping_timer,
    :ping_timeout_timer,
    :pending_ping_id,
    :whitespace_timer,
    :sm_timer,
    :sm_enable_timer,
    :reconnect_timer,
    :bind_id,
    :pending_full_jid,
    :conn_gen,
    :connect_token,
    phase: :disconnected,
    tls_active: false,
    want_connected: false,
    csi_supported: false,
    sm_available: false,
    sm: %StreamManagement{},
    backoff_ms: 1_000
  ]

  def start_link(config) do
    bare = JID.bare(config.jid)
    GenServer.start_link(__MODULE__, config, name: via(bare))
  end

  def via(account), do: {:via, Registry, {RomacsJabber.AccountRegistry, {:connection, JID.bare(account)}}}

  def connect(account), do: GenServer.cast(via(account), :connect)
  def disconnect(account), do: GenServer.call(via(account), :disconnect)
  def update_config(account, cfg), do: GenServer.call(via(account), {:update_config, cfg})
  def send_stanza(account, raw, deadline \\ nil, iq_id \\ nil) do
    GenServer.cast(via(account), {:send_stanza, raw, deadline, iq_id})
  end

  def send_stanza_sync(account, raw, commit_fun \\ nil, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    # Wire write is strictly bounded by `deadline` inside Connection (with
    # send_timeout_close: true). Waiting on :infinity ensures that once a wire
    # write succeeds, the caller always receives the true commit outcome instead
    # of timing out mid-SQLite commit and falsely restoring a sent draft.
    GenServer.call(via(account), {:send_stanza_sync, raw, commit_fun, deadline}, :infinity)
  end

  def send_raw(account, raw), do: GenServer.cast(via(account), {:send_raw, raw})

  @impl true
  def init(config) do
    jid = JID.parse!(config.jid)
    bare = JID.bare(jid)
    effective_cfg = Manager.get_config(bare, config)
    want = Manager.want_connected?(bare, Map.get(effective_cfg, :auto_connect, false))
    Session.attach_connection(bare, self())

    state = %__MODULE__{
      account: bare,
      jid: jid,
      config: effective_cfg,
      parser: StreamParser.new(),
      sm: StreamManagement.new(),
      want_connected: want
    }

    state =
      if want do
        token = make_ref()
        send(self(), {:do_connect, token})
        %{state | connect_token: token}
      else
        state
      end

    {:ok, state}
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
      token = make_ref()
      send(self(), {:do_connect, token})
      {:noreply, %{state | want_connected: true, backoff_ms: 1_000, connect_token: token}}
    else
      {:noreply, %{state | want_connected: true}}
    end
  end

  def handle_cast({:send_stanza, raw}, state) do
    handle_cast({:send_stanza, raw, nil, nil}, state)
  end

  def handle_cast({:send_stanza, raw, deadline, iq_id}, %{phase: :ready, socket: sock} = state)
      when not is_nil(sock) do
    cond do
      is_integer(deadline) ->
        send_bounded_stanza(state, sock, raw, deadline, iq_id)

      true ->
        case StreamManagement.track_out(state.sm, raw) do
          {:ok, sm} ->
            next = send_bytes(%{state | sm: sm}, raw)
            if iq_id && next.phase == :ready, do: Session.on_iq_sent(state.account, iq_id)
            {:noreply, next}

          {:error, :queue_full} ->
            if iq_id, do: Session.on_iq_unsent(state.account, iq_id, :queue_full)
            {:noreply, send_raw_node(state, StanzaBuild.sm_request())}
        end
    end
  end

  def handle_cast({:send_stanza, _raw, _deadline, iq_id}, state) do
    if iq_id, do: Session.on_iq_unsent(state.account, iq_id, :not_connected)
    {:noreply, state}
  end

  def handle_cast({:send_raw, raw}, %{socket: sock} = state) when not is_nil(sock) do
    {:noreply, send_bytes(state, raw)}
  end

  def handle_cast({:send_raw, _raw}, state), do: {:noreply, state}

  @impl true
  def handle_call({:send_stanza_sync, raw, commit_fun, deadline}, _from, %{phase: :ready, socket: sock} = state)
      when not is_nil(sock) do
    rem_ms = deadline - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      {:reply, {:error, :timeout}, state}
    else
      do_send_stanza_sync(state, sock, raw, commit_fun, rem_ms)
    end
  end

  def handle_call({:send_stanza_sync, _raw, _commit_fun, _deadline}, _from, state) do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call(:disconnect, _from, state) do
    state =
      state
      |> cancel_all_timers()
      |> close_socket()
      |> Map.merge(%{
        want_connected: false,
        phase: :disconnected,
        sm: StreamManagement.reset(state.sm),
        pending_ping_id: nil,
        connect_token: nil
      })

    Session.on_disconnected(state.account, nil, false)
    {:reply, :ok, state}
  end

  def handle_call({:update_config, cfg}, _from, state) do
    {:reply, :ok, %{state | config: Map.merge(state.config, cfg)}}
  end

  @impl true
  def handle_info({:do_connect, token}, %{want_connected: true, phase: phase, connect_token: token} = state)
      when phase in [:disconnected, :error] do
    state = %{state | connect_token: nil, reconnect_timer: nil}
    Session.on_connecting(state.account)

    case Transport.connect(state.jid.domain, state.config) do
      {:ok, socket, mode} ->
        :ok = Transport.active_once(socket)
        gen = make_ref()

        state = %{
          state
          | socket: socket,
            transport_mode: mode,
            tls_active: mode == :direct_tls,
            phase: :negotiating,
            parser: StreamParser.new(),
            conn_gen: gen
        }

        {:noreply, send_stream_open(state)}

      {:error, reason} ->
        {:noreply, handle_drop(state, "connect failed: #{inspect(reason)}")}
    end
  end

  def handle_info({:do_connect, _stale}, state), do: {:noreply, state}

  def handle_info({tag, sock, data}, %{socket: {_, sock}} = state) when tag in [:tcp, :ssl] do
    EventBus.log_xml(state.account, :in, data)

    case StreamParser.feed(state.parser, data) do
      {:ok, events, parser} ->
        state = Enum.reduce(events, %{state | parser: parser}, &handle_stream_event/2)
        if state.socket, do: _ = Transport.active_once(state.socket)
        {:noreply, state}

      {:error, reason} ->
        {:noreply, handle_drop(state, "xml parse error: #{inspect(reason)}")}
    end
  end

  def handle_info({tag, _stale_sock, _data}, state) when tag in [:tcp, :ssl], do: {:noreply, state}

  def handle_info({tag, sock}, %{socket: {_, sock}} = state) when tag in [:tcp_closed, :ssl_closed] do
    {:noreply, handle_drop(state, "connection closed")}
  end

  def handle_info({tag, _stale_sock}, state) when tag in [:tcp_closed, :ssl_closed], do: {:noreply, state}

  def handle_info({tag, sock, reason}, %{socket: {_, sock}} = state) when tag in [:tcp_error, :ssl_error] do
    {:noreply, handle_drop(state, "socket error: #{inspect(reason)}")}
  end

  def handle_info({tag, _stale_sock, _reason}, state) when tag in [:tcp_error, :ssl_error], do: {:noreply, state}

  def handle_info({:sm_enable_timeout, gen}, %{phase: :enabling_sm, conn_gen: gen} = state) do
    {:noreply, handle_drop(state, "SM enable timed out")}
  end

  def handle_info({:sm_enable_timeout, _}, state), do: {:noreply, state}

  def handle_info(:ping_tick, %{phase: :ready} = state) do
    id = StanzaBuild.generate_id("ka")
    raw = XML.encode(StanzaBuild.ping_iq(id, state.jid.domain))

    case StreamManagement.track_out(state.sm, raw) do
      {:ok, sm} ->
        timeout_ref = Process.send_after(self(), {:ping_timeout, id}, @ping_timeout_ms)
        next_ping = Process.send_after(self(), :ping_tick, @ping_interval_ms)

        state =
          %{state | sm: sm, pending_ping_id: id, ping_timeout_timer: timeout_ref, ping_timer: next_ping}
          |> send_bytes(raw)

        {:noreply, state}

      {:error, :queue_full} ->
        next_ping = Process.send_after(self(), :ping_tick, @ping_interval_ms)
        {:noreply, %{state | ping_timer: next_ping} |> send_raw_node(StanzaBuild.sm_request())}
    end
  end

  def handle_info(:ping_tick, state), do: {:noreply, state}

  def handle_info({:ping_timeout, id}, %{phase: :ready, pending_ping_id: id} = state) do
    {:noreply, handle_drop(state, "keepalive ping timed out")}
  end

  def handle_info({:ping_timeout, _}, state), do: {:noreply, state}

  def handle_info(:whitespace_tick, %{phase: :ready} = state) do
    timer = Process.send_after(self(), :whitespace_tick, @whitespace_interval_ms)
    {:noreply, send_bytes(%{state | whitespace_timer: timer}, " ")}
  end

  def handle_info(:whitespace_tick, state), do: {:noreply, state}

  def handle_info(:sm_tick, %{phase: :ready, sm: %{enabled: true}} = state) do
    timer = Process.send_after(self(), :sm_tick, @sm_request_interval_ms)
    {:noreply, send_raw_node(%{state | sm_timer: timer}, StanzaBuild.sm_request())}
  end

  def handle_info(:sm_tick, state), do: {:noreply, state}

  # Stream negotiation

  defp handle_stream_event({:stream_start, _, _}, state), do: state
  defp handle_stream_event(:stream_end, state), do: handle_drop(state, "server closed stream")

  defp handle_stream_event({:stanza, stanza}, state) do
    local = stanza |> elem(0) |> XML.strip_prefix()

    case {state.phase, local} do
      {_, "error"} -> handle_drop(state, "stream error: #{XML.encode(stanza)}")
      {:negotiating, "features"} -> handle_features(state, StanzaParse.stream_features(stanza))
      {:starttls, "proceed"} -> do_tls_upgrade(state)
      {:starttls, "failure"} -> handle_drop(state, "STARTTLS failed")
      {:authenticating, "challenge"} -> handle_sasl_challenge(state, XML.text(stanza))
      {:authenticating, "success"} -> handle_sasl_success(state, XML.text(stanza))
      {:authenticating, "failure"} -> handle_auth_failure(state, stanza)
      {:post_auth, "features"} -> handle_post_auth_features(state, StanzaParse.stream_features(stanza))
      {:binding, "iq"} -> handle_bind_iq(state, stanza)
      {:resuming, "resumed"} -> handle_sm_resumed(state, stanza)
      {:resuming, "failed"} -> abandon_resume_and_bind(state)
      {:enabling_sm, "enabled"} -> handle_sm_enabled(state, stanza)
      {:enabling_sm, "failed"} -> finish_ready(state, false)
      {:ready, "r"} -> send_raw_node(state, StanzaBuild.sm_ack(state.sm.in_h))
      {:ready, "a"} -> handle_sm_ack(state, stanza)
      {:ready, tag} when tag in ["iq", "presence", "message"] -> handle_inbound_stanza(state, tag, stanza)
      _ -> state
    end
  end

  defp handle_features(state, features) do
    cond do
      features.starttls and not state.tls_active ->
        send_raw_node(%{state | phase: :starttls}, StanzaBuild.starttls())

      state.transport_mode != :plain and not state.tls_active ->
        handle_drop(state, "STARTTLS required by transport mode but not advertised by server")

      features.mechanisms != [] ->
        start_sasl(state, features.mechanisms)

      true ->
        handle_drop(state, "no usable stream features")
    end
  end

  defp do_tls_upgrade(state) do
    case Transport.upgrade_tls(state.socket, state.jid.domain, state.config) do
      {:ok, ssl_sock} ->
        :ok = Transport.active_once(ssl_sock)
        %{state | socket: ssl_sock, tls_active: true, phase: :negotiating, parser: StreamParser.new()}
        |> send_stream_open()

      {:error, reason} ->
        handle_drop(state, "TLS upgrade failed: #{inspect(reason)}")
    end
  end

  defp start_sasl(state, mechanisms) do
    password = state.config[:password] || ""
    # RFC 4616: never transmit PLAIN credentials over cleartext TCP.
    allowed = if state.tls_active, do: mechanisms, else: Enum.reject(mechanisms, &(&1 == "PLAIN"))

    case SCRAM.choose_mechanism(allowed) do
      {:ok, "PLAIN"} ->
        payload = SCRAM.plain_initial(state.jid.local, password)
        send_raw_node(%{state | phase: :authenticating, scram: nil}, StanzaBuild.sasl_auth("PLAIN", payload))

      {:ok, mech} ->
        {payload, scram} = SCRAM.client_first(SCRAM.alg_for(mech), state.jid.local, password)
        send_raw_node(%{state | phase: :authenticating, scram: scram}, StanzaBuild.sasl_auth(mech, payload))

      {:error, _} ->
        handle_drop(state, "no supported SASL mechanism in #{inspect(allowed)}")
    end
  end

  defp handle_sasl_challenge(%{scram: %SCRAM{} = scram} = state, b64) do
    case SCRAM.process_challenge(scram, b64) do
      {:ok, response_b64, next_scram} ->
        send_raw_node(%{state | scram: next_scram}, StanzaBuild.sasl_response(response_b64))

      {:error, reason} ->
        handle_drop(state, "SCRAM challenge failed: #{inspect(reason)}")
    end
  end

  defp handle_sasl_success(state, final_b64) do
    verify =
      case state.scram do
        %SCRAM{} = scram ->
          # RFC 5802: SCRAM <success> MUST include a valid server signature.
          if is_binary(final_b64) and String.trim(final_b64) != "" do
            SCRAM.verify_server_final(scram, final_b64)
          else
            {:error, :missing_server_signature}
          end

        nil ->
          :ok
      end

    case verify do
      :ok ->
        %{state | phase: :post_auth, scram: nil, parser: StreamParser.new()} |> send_stream_open()

      {:error, reason} ->
        handle_drop(state, "SCRAM server verify failed: #{inspect(reason)}")
    end
  end

  defp handle_auth_failure(state, stanza) do
    err = StanzaParse.stanza_error(stanza)
    Manager.set_want_connected(state.account, false)
    handle_drop(%{state | want_connected: false}, "authentication failed: #{err}")
  end

  defp handle_post_auth_features(state, features) do
    state = %{state | csi_supported: features.csi, sm_available: features.sm}

    if features.sm and StreamManagement.can_resume?(state.sm) do
      send_raw_node(%{state | phase: :resuming}, StanzaBuild.sm_resume(state.sm.sm_id, state.sm.in_h))
    else
      if StreamManagement.can_resume?(state.sm), do: Session.on_resume_abandoned(state.account)
      start_bind(%{state | sm: StreamManagement.reset(state.sm)})
    end
  end

  defp abandon_resume_and_bind(state) do
    Session.on_resume_abandoned(state.account)
    start_bind(%{state | sm: StreamManagement.reset(state.sm)})
  end

  defp start_bind(state) do
    id = StanzaBuild.generate_id("bind")
    resource = state.config[:resource] || state.jid.resource || "romacs"
    send_raw_node(%{state | phase: :binding, bind_id: id}, StanzaBuild.bind(id, resource))
  end

  defp handle_bind_iq(%{bind_id: id} = state, stanza) do
    if XML.attr(stanza, "id") == id do
      case XML.attr(stanza, "type") do
        "result" ->
          raw_jid = stanza |> XML.child("bind", NS.bind()) |> XML.child_text("jid")

          case raw_jid && JID.parse(raw_jid) do
            {:ok, %JID{resource: res}} when is_binary(res) and res != "" ->
              state = %{state | bind_id: nil, pending_full_jid: raw_jid}

              if state.sm_available do
                timer = Process.send_after(self(), {:sm_enable_timeout, state.conn_gen}, @sm_enable_timeout_ms)

                %{state | phase: :enabling_sm, sm_enable_timer: timer}
                |> send_raw_node(StanzaBuild.sm_enable())
              else
                finish_ready(state, false)
              end

            _ ->
              handle_drop(state, "resource bind returned invalid JID")
          end

        "error" ->
          handle_drop(state, "resource bind failed: #{StanzaParse.stanza_error(stanza)}")

        _ ->
          state
      end
    else
      state
    end
  end

  defp finish_ready(state, sm_enabled?) do
    state =
      state
      |> cancel_timer(:sm_enable_timer)
      |> Map.merge(%{phase: :ready, backoff_ms: 1_000})
      |> schedule_keepalives()

    Session.on_connected(state.account, state.pending_full_jid, %{
      csi_supported: state.csi_supported,
      sm_enabled: sm_enabled?
    })

    state
  end

  defp handle_sm_enabled(%{phase: :enabling_sm} = state, stanza) do
    sm_id = if XML.attr(stanza, "resume") in ["true", "1"], do: XML.attr(stanza, "id"), else: nil
    state = %{state | sm: StreamManagement.enable(state.sm, sm_id)}
    finish_ready(state, true)
  end

  defp handle_sm_resumed(state, stanza) do
    h = parse_int(XML.attr(stanza, "h", "0"))

    case StreamManagement.resume(state.sm, h) do
      {:ok, next_sm, replay} ->
        case replay_unacked(%{state | sm: next_sm}, replay) do
          {:ok, s2} ->
            s3 = %{s2 | phase: :ready, backoff_ms: 1_000} |> schedule_keepalives()
            Session.on_resumed(s3.account)
            s3

          {:error, dropped} ->
            dropped
        end

      {:error, :invalid_handled} ->
        handle_drop(%{state | sm: StreamManagement.reset(state.sm)}, "SM resume invalid handled count")
    end
  end

  defp replay_unacked(state, []), do: {:ok, state}

  defp replay_unacked(state, [raw | rest]) do
    EventBus.log_xml(state.account, :out, raw)

    case Transport.send_data(state.socket, raw, 5_000) do
      :ok -> replay_unacked(state, rest)
      {:error, reason} -> {:error, handle_drop(state, "SM replay send failed: #{inspect(reason)}")}
    end
  end

  defp send_bounded_stanza(state, sock, raw, deadline, iq_id) do
    rem_ms = deadline - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      if iq_id, do: Session.on_iq_unsent(state.account, iq_id, :timeout_unsent)
      {:noreply, state}
    else
      case StreamManagement.track_out(state.sm, raw) do
        {:error, :queue_full} ->
          if iq_id, do: Session.on_iq_unsent(state.account, iq_id, :queue_full)
          {:noreply, send_raw_node(state, StanzaBuild.sm_request())}

        {:ok, sm} ->
          EventBus.log_xml(state.account, :out, raw)

          case Transport.send_data(sock, raw, rem_ms) do
            :ok ->
              if iq_id, do: Session.on_iq_sent(state.account, iq_id)
              {:noreply, %{state | sm: sm}}

            {:error, :timeout} ->
              {:noreply, handle_drop(state, "send timed out")}

            {:error, reason} ->
              {:noreply, handle_drop(state, "send failed: #{inspect(reason)}")}
          end
      end
    end
  end

  defp do_send_stanza_sync(state, sock, raw, commit_fun, rem_ms) do
    case StreamManagement.track_out(state.sm, raw) do
      {:error, :queue_full} ->
        {:reply, {:error, :queue_full}, send_raw_node(state, StanzaBuild.sm_request())}

      {:ok, sm} ->
        EventBus.log_xml(state.account, :out, raw)

        case Transport.send_data(sock, raw, rem_ms) do
          :ok ->
            reply = run_post_write_commit(commit_fun)
            {:reply, reply, %{state | sm: sm}}

          {:error, :timeout} ->
            next = handle_drop(state, "send timed out")
            {:reply, {:error, :timeout}, next}

          {:error, reason} ->
            next = handle_drop(state, "send failed: #{inspect(reason)}")
            {:reply, {:error, :not_connected}, next}
        end
    end
  end

  defp run_post_write_commit(nil), do: :ok

  defp run_post_write_commit(commit_fun) when is_function(commit_fun, 0) do
    try do
      commit_fun.()
    catch
      :exit, _reason -> {:error, :sent_persist_failed}
      _kind, _reason -> {:error, :sent_persist_failed}
    end
  end

  defp handle_sm_ack(state, stanza) do
    h = parse_int(XML.attr(stanza, "h", "0"))

    case StreamManagement.ack(state.sm, h) do
      {:ok, next_sm} -> %{state | sm: next_sm}
      {:error, :invalid_handled} -> handle_drop(state, "SM ack invalid handled count")
    end
  end

  defp handle_inbound_stanza(state, "iq", stanza) do
    if state.pending_ping_id != nil and XML.attr(stanza, "id") == state.pending_ping_id do
      state
      |> Map.put(:sm, StreamManagement.inc_in(state.sm))
      |> cancel_timer(:ping_timeout_timer)
      |> Map.put(:pending_ping_id, nil)
    else
      :ok = Session.deliver_stanza_sync(state.account, "iq", stanza)
      %{state | sm: StreamManagement.inc_in(state.sm)}
    end
  end

  defp handle_inbound_stanza(state, tag, stanza) do
    :ok = Session.deliver_stanza_sync(state.account, tag, stanza)
    %{state | sm: StreamManagement.inc_in(state.sm)}
  end

  # Socket & timer helpers

  defp send_stream_open(state), do: send_bytes(state, XML.stream_header(state.jid.domain))
  defp send_raw_node(state, node), do: send_bytes(state, XML.encode(node))

  defp send_bytes(%{socket: nil} = state, _raw), do: state

  defp send_bytes(state, raw) do
    if raw != " ", do: EventBus.log_xml(state.account, :out, raw)

    case Transport.send_data(state.socket, raw) do
      :ok -> state
      {:error, reason} -> handle_drop(state, "send failed: #{inspect(reason)}")
    end
  end

  defp handle_drop(state, reason) do
    state =
      state
      |> cancel_all_timers()
      |> close_socket()
      |> Map.merge(%{phase: :disconnected, pending_ping_id: nil})

    Session.on_disconnected(state.account, reason, StreamManagement.can_resume?(state.sm))

    if state.want_connected do
      delay = state.backoff_ms
      token = make_ref()
      timer = Process.send_after(self(), {:do_connect, token}, delay)
      %{state | reconnect_timer: timer, connect_token: token, backoff_ms: min(delay * 2, @max_backoff_ms)}
    else
      %{state | connect_token: nil}
    end
  end

  defp close_socket(state) do
    Transport.close(state.socket)
    %{state | socket: nil, tls_active: false}
  end

  defp schedule_keepalives(state) do
    state
    |> cancel_timer(:ping_timer)
    |> cancel_timer(:whitespace_timer)
    |> cancel_timer(:sm_timer)
    |> Map.merge(%{
      ping_timer: Process.send_after(self(), :ping_tick, @ping_interval_ms),
      whitespace_timer: Process.send_after(self(), :whitespace_tick, @whitespace_interval_ms),
      sm_timer: Process.send_after(self(), :sm_tick, @sm_request_interval_ms)
    })
  end

  defp cancel_all_timers(state) do
    Enum.reduce([:ping_timer, :ping_timeout_timer, :whitespace_timer, :sm_timer, :sm_enable_timer, :reconnect_timer], state, &cancel_timer(&2, &1))
  end

  defp cancel_timer(state, field) do
    if ref = Map.get(state, field), do: Process.cancel_timer(ref)
    Map.put(state, field, nil)
  end

  defp parse_int(str) do
    case Integer.parse(String.trim(to_string(str))) do
      {n, _} -> n
      :error -> 0
    end
  end
end
