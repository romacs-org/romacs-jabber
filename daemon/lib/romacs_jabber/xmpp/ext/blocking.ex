defmodule RomacsJabber.XMPP.Ext.Blocking do
  @moduledoc """
  XEP-0191 Blocking Command: fetch blocklist, block/unblock JIDs, and apply
  server blocklist push IQs.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.JID
  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XML}

  @impl true
  def name, do: :blocking

  @impl true
  def disco_features(_state), do: [NS.blocking()]

  @impl true
  def rpc_methods, do: ["blocking.list", "blocking.block", "blocking.unblock"]

  @impl true
  def on_connect(state) do
    id = StanzaBuild.generate_id("blk")
    req = StanzaBuild.iq("get", id, nil, [XML.elem("blocklist", [{"xmlns", NS.blocking()}])])

    cb = fn s, iq ->
      if XML.attr(iq, "type") == "result" do
        blocked = parse_items(XML.child(iq, "blocklist", NS.blocking()))
        s2 = %{s | blocking: %{blocked: blocked, synced: true}}
        {s2, [Effect.publish("blocking.updated", %{account: s2.account, blocked: blocked})]}
      else
        {s, []}
      end
    end

    {state, [Effect.send_iq(id, req, {:cb, cb})]}
  end

  @impl true
  def handle_iq(iq, state) do
    type = XML.attr(iq, "type")
    id = XML.attr(iq, "id")
    from = XML.attr(iq, "from")
    trusted_from? = is_nil(from) or from == "" or from == state.account or from == state.jid.domain

    cond do
      not trusted_from? ->
        :pass

      type == "set" and XML.child(iq, "block", NS.blocking()) != nil ->
        added = parse_items(XML.child(iq, "block", NS.blocking()))
        blocked = Enum.uniq(added ++ state.blocking.blocked)
        s2 = %{state | blocking: %{state.blocking | blocked: blocked}}

        {:handled, s2,
         [
           Effect.send_stanza(StanzaBuild.iq("result", id, from)),
           Effect.publish("blocking.updated", %{account: s2.account, blocked: blocked})
         ]}

      type == "set" and XML.child(iq, "unblock", NS.blocking()) != nil ->
        el = XML.child(iq, "unblock", NS.blocking())
        removed = parse_items(el)
        blocked = if removed == [], do: [], else: state.blocking.blocked -- removed
        s2 = %{state | blocking: %{state.blocking | blocked: blocked}}

        {:handled, s2,
         [
           Effect.send_stanza(StanzaBuild.iq("result", id, from)),
           Effect.publish("blocking.updated", %{account: s2.account, blocked: blocked})
         ]}

      true ->
        :pass
    end
  end

  @impl true
  def handle_rpc("blocking.list", _params, _from, state) do
    {:reply, {:ok, %{blocked: state.blocking.blocked}}, state, []}
  end

  def handle_rpc("blocking.block", %{"jid" => jid}, from, state) when is_binary(jid) and jid != "" do
    send_block_toggle("block", jid, from, state)
  end

  def handle_rpc("blocking.unblock", params, from, state) when is_map(params) do
    case Map.fetch(params, "jid") do
      {:ok, jid} when is_binary(jid) and jid != "" ->
        send_block_toggle("unblock", jid, from, state)

      other when other in [:error, {:ok, nil}, {:ok, ""}] ->
        send_unblock_all(from, state)

      _ ->
        {:reply, {:error, :invalid_params}, state, []}
    end
  end

  def handle_rpc(_method, _params, _from, state) do
    {:reply, {:error, :invalid_params}, state, []}
  end

  defp send_block_toggle(tag, jid, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      bare = JID.bare(jid)
      id = StanzaBuild.generate_id("blk")
      req = StanzaBuild.iq("set", id, nil, [XML.elem(tag, [{"xmlns", NS.blocking()}], [XML.elem("item", [{"jid", bare}])])])

      cb = fn s, res ->
        case res do
          {:ok, _} ->
            blocked = if tag == "block", do: Enum.uniq([bare | s.blocking.blocked]), else: List.delete(s.blocking.blocked, bare)
            s2 = %{s | blocking: %{s.blocking | blocked: blocked}}
            {s2, [Effect.publish("blocking.updated", %{account: s2.account, blocked: blocked}), Effect.reply(from, {:ok, %{ok: true}})]}

          {:error, reason} ->
            {s, [Effect.reply(from, {:error, reason})]}
        end
      end

      {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
    end
  end

  defp send_unblock_all(from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      id = StanzaBuild.generate_id("blk")
      req = StanzaBuild.iq("set", id, nil, [XML.elem("unblock", [{"xmlns", NS.blocking()}])])

      cb = fn s, res ->
        case res do
          {:ok, _} ->
            s2 = %{s | blocking: %{s.blocking | blocked: []}}
            {s2, [Effect.publish("blocking.updated", %{account: s2.account, blocked: []}), Effect.reply(from, {:ok, %{ok: true}})]}

          {:error, reason} ->
            {s, [Effect.reply(from, {:error, reason})]}
        end
      end

      {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
    end
  end

  defp parse_items(nil), do: []

  defp parse_items(el) do
    el
    |> XML.children("item")
    |> Enum.map(&JID.bare(XML.attr(&1, "jid", "")))
    |> Enum.reject(&(&1 == ""))
  end
end
