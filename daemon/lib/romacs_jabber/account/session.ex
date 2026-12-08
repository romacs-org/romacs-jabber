defmodule RomacsJabber.Account.Session do
  @moduledoc """
  Thin per-account XMPP session GenServer.
  Owns `Account.State`, pending IQ callbacks, and named extension timers.
  Delegates all XEP logic to pure `XMPP.Extension` modules and executes the
  `Account.Effect` values they return.
  """

  use GenServer

  alias RomacsJabber.{EventBus, JID}
  alias RomacsJabber.Account.{Connection, Manager, State}
  alias RomacsJabber.XMPP.{CryptoPipeline, Extension, NS, StanzaBuild, StanzaParse, XML}
  alias RomacsJabber.XMPP.Ext.{Mam, Messages}

  @iq_timeout_ms 20_000

  defstruct [
    :account,
    :domain_state,
    :conn_mon,
    pending_iqs: %{},
    timers: %{}
  ]

  def start_link(config) do
    bare = JID.bare(config.jid)
    GenServer.start_link(__MODULE__, config, name: via(bare))
  end

  def via(account), do: {:via, Registry, {RomacsJabber.AccountRegistry, {:session, JID.bare(account)}}}

  def snapshot(account), do: GenServer.call(via(account), :snapshot)
  def update_config(account, cfg), do: GenServer.call(via(account), {:update_config, cfg})
  def request_iq(account, stanza, timeout \\ @iq_timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout
    GenServer.call(via(account), {:request_iq, stanza, deadline}, timeout + 1_000)
  end

  def rpc(account, method, params, timeout \\ 25_000) do
    deadline =
      if is_integer(timeout) do
        System.monotonic_time(:millisecond) + max(timeout - min(div(timeout, 5), 100), 10)
      else
        nil
      end

    GenServer.call(via(account), {:rpc, method, params, deadline}, timeout)
  end
  def prepare_send(account, params), do: GenServer.call(via(account), {:prepare_send, params}, 15_000)
  def prepare_edit(account, params), do: GenServer.call(via(account), {:prepare_edit, params}, 15_000)
  def send_displayed(account, to, type, msg_id), do: GenServer.cast(via(account), {:send_displayed, to, type, msg_id})

  # Connection -> Session callbacks
  def attach_connection(account, conn_pid), do: GenServer.cast(via(account), {:attach_connection, conn_pid})
  def on_connecting(account), do: GenServer.cast(via(account), :on_connecting)
  def on_connected(account, full_jid, feats), do: GenServer.cast(via(account), {:on_connected, full_jid, feats})
  def on_sm_state(account, enabled, resumed), do: GenServer.cast(via(account), {:on_sm_state, enabled, resumed})
  def on_resumed(account), do: GenServer.cast(via(account), :on_resumed)
  def on_resume_abandoned(account), do: GenServer.cast(via(account), :on_resume_abandoned)
  def on_disconnected(account, reason, can_resume), do: GenServer.cast(via(account), {:on_disconnected, reason, can_resume})
  def on_iq_sent(account, id), do: GenServer.cast(via(account), {:on_iq_sent, id})
  def on_iq_unsent(account, id, reason), do: GenServer.cast(via(account), {:on_iq_unsent, id, reason})
  def deliver_stanza(account, tag, stanza), do: GenServer.cast(via(account), {:stanza, tag, stanza})
  def deliver_stanza_sync(account, tag, stanza), do: GenServer.call(via(account), {:stanza_sync, tag, stanza}, 15_000)

  @impl true
  def init(config) do
    bare = JID.bare(config.jid)
    effective_cfg = Manager.get_config(bare, config)
    {:ok, %__MODULE__{account: bare, domain_state: State.new(bare, effective_cfg)}}
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    {:reply, state.domain_state, state}
  end

  def handle_call({:update_config, cfg}, _from, state) do
    d = %{state.domain_state | config: Map.merge(state.domain_state.config, cfg)}
    {:reply, :ok, %{state | domain_state: d}}
  end

  def handle_call({:request_iq, stanza}, from, state) do
    handle_call({:request_iq, stanza, nil}, from, state)
  end

  def handle_call({:request_iq, stanza, deadline}, from, state) do
    if state.domain_state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state}
    else
      id = XML.attr(stanza, "id")
      state = apply_effects(state, [{:send_iq, id, stanza, {:reply, from}}], deadline)
      {:noreply, state}
    end
  end

  def handle_call({:rpc, method, params}, from, state) do
    handle_call({:rpc, method, params, nil}, from, state)
  end

  def handle_call({:rpc, method, params, deadline}, from, state) do
    case Extension.Registry.extension_for_rpc(method) do
      nil ->
        {:reply, {:error, {:unknown_method, method}}, state}

      mod ->
        d_in = %{state.domain_state | extensions: Map.put(state.domain_state.extensions, :rpc_deadline, deadline)}

        case mod.handle_rpc(method, params, from, d_in) do
          {:reply, reply, next_domain, effects} ->
            clean = %{next_domain | extensions: Map.delete(next_domain.extensions, :rpc_deadline)}
            state = %{state | domain_state: clean} |> apply_effects(effects, deadline)
            {:reply, reply, state}

          {:noreply, next_domain, effects} ->
            clean = %{next_domain | extensions: Map.delete(next_domain.extensions, :rpc_deadline)}
            state = %{state | domain_state: clean} |> apply_effects(effects, deadline)
            {:noreply, state}
        end
    end
  end

  def handle_call({:prepare_send, params}, _from, state) do
    if state.domain_state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state}
    else
      {:reply, Messages.prepare_send(params, state.domain_state), state}
    end
  end

  def handle_call({:prepare_edit, params}, _from, state) do
    if state.domain_state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state}
    else
      {:reply, Messages.prepare_edit(params, state.domain_state), state}
    end
  end

  def handle_call({:stanza_sync, "iq", stanza}, _from, state), do: {:reply, :ok, handle_iq(state, stanza)}
  def handle_call({:stanza_sync, "presence", stanza}, _from, state), do: {:reply, :ok, handle_presence(state, stanza)}
  def handle_call({:stanza_sync, "message", stanza}, _from, state), do: {:reply, :ok, handle_message(state, stanza)}

  @impl true
  def handle_cast({:attach_connection, conn_pid}, state) when is_pid(conn_pid) do
    if state.conn_mon, do: Process.demonitor(state.conn_mon, [:flush])
    ref = Process.monitor(conn_pid)
    {:noreply, %{state | conn_mon: ref}}
  end

  def handle_cast(:on_connecting, state) do
    d = %{state.domain_state | connection: %{state.domain_state.connection | status: :connecting, error: nil}}
    publish_account_state(d)
    {:noreply, %{state | domain_state: d}}
  end

  def handle_cast({:on_connected, full_jid, feats}, state) do
    conn = %{
      status: :connected,
      sm_enabled: Map.get(feats, :sm_enabled, false),
      sm_resumed: false,
      csi_supported: Map.get(feats, :csi_supported, false),
      error: nil
    }

    d = %{state.domain_state | full_jid: full_jid, connection: conn}
    publish_account_state(d)
    {d2, effects} = Extension.Registry.run_connect(d)
    {:noreply, %{state | domain_state: d2} |> apply_effects(effects)}
  end

  def handle_cast({:on_sm_state, enabled, resumed}, state) do
    d = %{state.domain_state | connection: %{state.domain_state.connection | sm_enabled: enabled, sm_resumed: resumed}}
    publish_account_state(d)
    {:noreply, %{state | domain_state: d}}
  end

  def handle_cast(:on_resumed, state) do
    d = %{state.domain_state | connection: %{state.domain_state.connection | status: :connected, sm_enabled: true, sm_resumed: true, error: nil}}
    publish_account_state(d)
    {d2, effects} = Extension.Registry.run_resume(d)
    {:noreply, %{state | domain_state: d2} |> apply_effects(effects)}
  end

  def handle_cast(:on_resume_abandoned, state) do
    conn = %{state.domain_state.connection | status: :disconnected}
    state = %{state | domain_state: %{state.domain_state | connection: conn}}
    state = fail_pending_iqs(state, "stream resume failed")
    d = %{state.domain_state | mam: %{syncing: false, queries: %{}}}
    {:noreply, %{state | domain_state: d}}
  end

  def handle_cast({:on_disconnected, reason, can_resume}, state) do
    {:noreply, do_disconnected(state, reason, can_resume)}
  end

  def handle_cast({:on_iq_sent, id}, state) do
    case Map.get(state.pending_iqs, id) do
      nil -> {:noreply, state}
      entry -> {:noreply, %{state | pending_iqs: Map.put(state.pending_iqs, id, %{entry | sent: true})}}
    end
  end

  def handle_cast({:on_iq_unsent, id, reason}, state) do
    case Map.pop(state.pending_iqs, id) do
      {nil, _} ->
        {:noreply, state}

      {%{handler: handler, timer: timer}, rest} ->
        if timer, do: Process.cancel_timer(timer)
        {:noreply, resolve_iq_failure(%{state | pending_iqs: rest}, handler, reason)}
    end
  end

  def handle_cast({:send_displayed, to, type, msg_id}, state) do
    if state.domain_state.connection.status == :connected and is_binary(msg_id) and msg_id != "" do
      {:noreply, apply_effects(state, [{:send_stanza, StanzaBuild.displayed_marker(to, type, msg_id)}])}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:stanza, "iq", stanza}, state), do: {:noreply, handle_iq(state, stanza)}
  def handle_cast({:stanza, "presence", stanza}, state), do: {:noreply, handle_presence(state, stanza)}
  def handle_cast({:stanza, "message", stanza}, state), do: {:noreply, handle_message(state, stanza)}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{conn_mon: ref} = state) do
    msg = "connection process exited: #{inspect(reason)}"
    {:noreply, do_disconnected(%{state | conn_mon: nil}, msg, false)}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:iq_timeout, id}, state) do
    case Map.pop(state.pending_iqs, id) do
      {nil, _} ->
        {:noreply, state}

      {%{handler: handler}, rest} ->
        state = %{state | pending_iqs: rest}
        {:noreply, resolve_iq_failure(state, handler, :timeout)}
    end
  end

  def handle_info({:ext_timer, tag}, state) do
    state = %{state | timers: Map.delete(state.timers, tag)}

    case Extension.Registry.dispatch_timer(tag, state.domain_state) do
      :pass -> {:noreply, state}
      {:handled, d2, effs} -> {:noreply, %{state | domain_state: d2} |> apply_effects(effs)}
    end
  end

  # Inbound stanza dispatch

  defp handle_iq(state, iq) do
    id = XML.attr(iq, "id")
    type = XML.attr(iq, "type")
    from = XML.attr(iq, "from")

    cond do
      type in ["result", "error"] and Map.has_key?(state.pending_iqs, id) ->
        entry = Map.get(state.pending_iqs, id)

        if valid_iq_responder?(from, entry.expected_from, state.domain_state) do
          dispatch_iq_reply(state, id, type, iq)
        else
          state
        end

      type in ["get", "set"] ->
        case Extension.Registry.dispatch_iq(iq, state.domain_state) do
          {:handled, d2, effs} ->
            %{state | domain_state: d2} |> apply_effects(effs)

          :pass ->
            err = XML.elem("error", [{"type", "cancel"}], [XML.elem("feature-not-implemented", [{"xmlns", NS.stanzas()}])])
            apply_effects(state, [{:send_stanza, StanzaBuild.iq("error", id, from, [err])}])
        end

      true ->
        state
    end
  end

  # RFC 6120 §8.1.2.1: server may omit 'from' on IQ replies for own bare JID or server domain.
  defp valid_iq_responder?(from, expected, d) when is_nil(from) or from == "" do
    is_nil(expected) or expected == "" or expected == d.account or expected == d.jid.domain
  end

  defp valid_iq_responder?(from, nil, d) do
    from == d.account or from == d.jid.domain or from == d.full_jid
  end

  defp valid_iq_responder?(from, expected, _d) when is_binary(expected) do
    from == expected or JID.bare(from) == expected
  end

  defp dispatch_iq_reply(state, id, type, iq) do
    {%{handler: handler, timer: timer}, rest} = Map.pop(state.pending_iqs, id)
    if timer, do: Process.cancel_timer(timer)
    state = %{state | pending_iqs: rest}

    case handler do
      {:reply, caller} ->
        reply = if type == "result", do: {:ok, iq}, else: {:error, StanzaParse.stanza_error(iq)}
        GenServer.reply(caller, reply)
        state

      {:cb, fun} ->
        {d2, effs} = fun.(state.domain_state, iq)
        %{state | domain_state: d2} |> apply_effects(effs)

      {:cb_with_err, fun} ->
        arg = if type == "result", do: {:ok, iq}, else: {:error, StanzaParse.stanza_error(iq)}
        {d2, effs} = fun.(state.domain_state, arg)
        %{state | domain_state: d2} |> apply_effects(effs)

      {:cb_iq, fun} ->
        arg = if type == "result", do: {:ok, iq}, else: {:error_iq, iq, StanzaParse.stanza_error(iq)}
        {d2, effs} = fun.(state.domain_state, arg)
        %{state | domain_state: d2} |> apply_effects(effs)
    end
  end

  defp handle_presence(state, stanza) do
    parsed = StanzaParse.presence(stanza)
    {d2, effs} = Extension.Registry.dispatch_presence(stanza, parsed, state.domain_state)
    %{state | domain_state: d2} |> apply_effects(effs)
  end

  defp handle_message(state, stanza) do
    rooms = state.domain_state.muc.rooms

    case StanzaParse.message(stanza, state.account, rooms) do
      nil ->
        state

      parsed ->
        if parsed[:is_mam] and not Mam.valid_result?(state.domain_state, parsed) do
          state
        else
          parsed = CryptoPipeline.decrypt(stanza, parsed, state.domain_state)

          case Extension.Registry.dispatch_message(stanza, parsed, state.domain_state) do
            {:handled, d2, effs} -> %{state | domain_state: d2} |> apply_effects(effs)
            :pass -> state
          end
        end
    end
  end

  # Effect runner

  defp apply_effects(state, effects, rpc_deadline \\ nil) do
    Enum.reduce(effects, state, &apply_effect(&1, &2, rpc_deadline))
  end

  defp apply_effect({:send_stanza, node}, state, _dl) do
    Connection.send_stanza(state.account, XML.encode(node))
    state
  end

  defp apply_effect({:send_raw, node}, state, _dl) do
    Connection.send_raw(state.account, XML.encode(node))
    state
  end

  defp apply_effect({:send_iq, id, node, handler}, state, rpc_dl) do
    apply_effect({:send_iq, id, node, handler, @iq_timeout_ms}, state, rpc_dl)
  end

  defp apply_effect({:send_iq, id, node, handler, timeout_ms}, state, rpc_dl) do
    now = System.monotonic_time(:millisecond)
    rem_ms = if is_integer(rpc_dl), do: min(timeout_ms, rpc_dl - now), else: timeout_ms
    margin_ms = min(max(div(rem_ms, 5), 1), 15)

    if rem_ms <= 2 do
      resolve_iq_failure(state, handler, :timeout_unsent)
    else
      write_deadline = now + max(rem_ms - margin_ms, 1)
      timer = Process.send_after(self(), {:iq_timeout, id}, rem_ms)
      expected_from = XML.attr(node, "to")
      Connection.send_stanza(state.account, XML.encode(node), write_deadline, id)
      entry = %{handler: handler, expected_from: expected_from, timer: timer, sent: false}
      %{state | pending_iqs: Map.put(state.pending_iqs, id, entry)}
    end
  end

  defp apply_effect({:publish, event, payload}, state, _dl) do
    EventBus.publish(event, payload)
    state
  end

  defp apply_effect({:schedule, tag, ms}, state, _dl) do
    if old = Map.get(state.timers, tag), do: Process.cancel_timer(old)
    ref = Process.send_after(self(), {:ext_timer, tag}, ms)
    %{state | timers: Map.put(state.timers, tag, ref)}
  end

  defp apply_effect({:cancel_timer, tag}, state, _dl) do
    if old = Map.get(state.timers, tag), do: Process.cancel_timer(old)
    %{state | timers: Map.delete(state.timers, tag)}
  end

  defp apply_effect({:reply, from, val}, state, _dl) do
    GenServer.reply(from, val)
    state
  end

  defp apply_effect({:task, fun}, state, _dl) do
    Task.Supervisor.start_child(RomacsJabber.TaskSupervisor, fun)
    state
  end

  defp do_disconnected(state, reason, can_resume) do
    state = cancel_all_timers(state)
    conn = %{state.domain_state.connection | status: :disconnected, error: reason}
    state = %{state | domain_state: %{state.domain_state | connection: conn}}

    state =
      if can_resume do
        state
      else
        fail_pending_iqs(state, reason || "disconnected")
      end

    mam = if can_resume, do: state.domain_state.mam, else: %{syncing: false, queries: %{}}
    d = %{state.domain_state | mam: mam}
    publish_account_state(d)
    %{state | domain_state: d}
  end

  defp fail_pending_iqs(state, reason) do
    pending = state.pending_iqs
    state = %{state | pending_iqs: %{}}

    Enum.reduce(pending, state, fn {_id, %{handler: handler, timer: timer}}, acc ->
      if timer, do: Process.cancel_timer(timer)
      resolve_iq_failure(acc, handler, reason)
    end)
  end

  defp resolve_iq_failure(state, {:reply, from}, reason) do
    reply_reason = if reason == :timeout_unsent, do: :timeout, else: reason
    GenServer.reply(from, {:error, reply_reason})
    state
  end

  defp resolve_iq_failure(state, {:cb_with_err, fun}, reason) do
    {d2, effs} = fun.(state.domain_state, {:error, reason})
    %{state | domain_state: d2} |> apply_effects(effs)
  end

  defp resolve_iq_failure(state, {:cb_iq, fun}, reason) do
    {d2, effs} = fun.(state.domain_state, {:error, reason})
    %{state | domain_state: d2} |> apply_effects(effs)
  end

  defp resolve_iq_failure(state, {:cb, _fun}, _reason), do: state

  defp cancel_all_timers(state) do
    Enum.each(state.timers, fn {_tag, ref} -> Process.cancel_timer(ref) end)
    %{state | timers: %{}}
  end

  defp publish_account_state(domain_state) do
    EventBus.publish("account.state", State.status_summary(domain_state))
  end
end
