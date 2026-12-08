defmodule RomacsJabber.XMPP.Ext.Disco do
  @moduledoc """
  XEP-0030 Service Discovery, XEP-0115 Entity Capabilities response & cache,
  XEP-0128 Data Forms in disco, and automatic server component discovery.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{Extension, NS, StanzaBuild, StanzaParse, XML}

  @impl true
  def name, do: :disco

  @impl true
  def disco_features(_state), do: [NS.disco_info(), NS.disco_items(), NS.caps()]

  @impl true
  def rpc_methods, do: ["disco.info", "disco.items"]

  @impl true
  def on_connect(state) do
    id_info = StanzaBuild.generate_id("dinfo")
    id_items = StanzaBuild.generate_id("ditems")
    domain = state.jid.domain

    effs = [
      Effect.send_iq(id_info, StanzaBuild.disco_info_get(id_info, domain), {:cb, &on_server_info/2}),
      Effect.send_iq(id_items, StanzaBuild.disco_items_get(id_items, domain), {:cb, &on_server_items/2})
    ]

    {state, effs}
  end

  @impl true
  def handle_iq(iq, state) do
    type = XML.attr(iq, "type")
    q = XML.child(iq, "query", NS.disco_info())

    if type == "get" and q != nil do
      id = XML.attr(iq, "id")
      from = XML.attr(iq, "from")
      node = XML.attr(q, "node")
      features = Extension.Registry.all_disco_features(state)
      {:handled, state, [Effect.send_stanza(StanzaBuild.disco_info_result(id, from, features, node))]}
    else
      :pass
    end
  end

  @impl true
  def handle_rpc("disco.info", %{"jid" => jid} = p, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      id = StanzaBuild.generate_id("di")
      req = StanzaBuild.disco_info_get(id, jid, p["node"])

      cb = fn s, res ->
        reply =
          case res do
            {:ok, iq} -> {:ok, StanzaParse.disco_info(iq)}
            {:error, reason} -> {:error, reason}
          end

        {s, [Effect.reply(from, reply)]}
      end

      {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
    end
  end

  def handle_rpc("disco.items", %{"jid" => jid} = p, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      id = StanzaBuild.generate_id("dit")
      req = StanzaBuild.disco_items_get(id, jid, p["node"])

      cb = fn s, res ->
        reply =
          case res do
            {:ok, iq} -> {:ok, %{items: StanzaParse.disco_items(iq)}}
            {:error, reason} -> {:error, reason}
          end

        {s, [Effect.reply(from, reply)]}
      end

      {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
    end
  end

  defp on_server_info(state, iq) do
    if XML.attr(iq, "type") == "result" do
      info = StanzaParse.disco_info(iq)
      {%{state | discovery: %{state.discovery | server_features: MapSet.new(info.features)}}, []}
    else
      {state, []}
    end
  end

  defp on_server_items(state, iq) do
    if XML.attr(iq, "type") == "result" do
      items = StanzaParse.disco_items(iq)

      effs =
        Enum.map(items, fn %{jid: item_jid} ->
          did = StanzaBuild.generate_id("dinfo")

          Effect.send_iq(did, StanzaBuild.disco_info_get(did, item_jid), {:cb, fn s, info_iq ->
            on_component_info(s, item_jid, info_iq)
          end})
        end)

      {state, effs}
    else
      {state, []}
    end
  end

  defp on_component_info(state, item_jid, info_iq) do
    if XML.attr(info_iq, "type") == "result" do
      info = StanzaParse.disco_info(info_iq)
      d = state.discovery
      is_conf? = Enum.any?(info.identities, &(&1.category == "conference" and &1.type == "text"))
      d = if NS.http_upload() in info.features, do: %{d | upload_service: item_jid}, else: d

      d =
        cond do
          NS.muc() in info.features and is_conf? -> %{d | muc_service: item_jid}
          NS.muc() in info.features and is_nil(d.muc_service) -> %{d | muc_service: item_jid}
          true -> d
        end

      d = if NS.search() in info.features, do: %{d | search_service: item_jid}, else: d
      {%{state | discovery: d}, []}
    else
      {state, []}
    end
  end
end
