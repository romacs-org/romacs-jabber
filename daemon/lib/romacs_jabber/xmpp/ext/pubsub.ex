defmodule RomacsJabber.XMPP.Ext.PubSub do
  @moduledoc """
  XEP-0060 Publish-Subscribe & XEP-0163 Personal Eventing Protocol (PEP):
  retrieve, publish, retract, subscribe, unsubscribe, delete, and PEP event parsing.
  Foundation for Bookmarks 2, User Avatars, and future OMEMO device lists/bundles.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XML}

  @impl true
  def name, do: :pubsub

  @impl true
  def rpc_methods, do: ["pubsub.items", "pubsub.publish", "pubsub.retract", "pubsub.subscribe", "pubsub.unsubscribe", "pubsub.delete"]

  @impl true
  def handle_rpc(method, params, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      do_rpc(method, params, from, state)
    end
  end

  defp do_rpc("pubsub.items", %{"node" => node} = p, from, state) do
    id = StanzaBuild.generate_id("ps")
    item_kids = if is_binary(p["item_id"]), do: [XML.elem("item", [{"id", p["item_id"]}])], else: []
    attrs = [{"node", node}] ++ if(is_integer(p["max_items"]), do: [{"max_items", Integer.to_string(p["max_items"])}], else: [])
    req = StanzaBuild.iq("get", id, p["service"], [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [XML.elem("items", attrs, item_kids)])])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} ->
            items =
              iq
              |> XML.child("pubsub", NS.pubsub())
              |> XML.child("items")
              |> XML.children("item")
              |> Enum.map(fn it -> %{id: XML.attr(it, "id"), xml: XML.encode(it)} end)

            {:ok, %{node: node, items: items}}

          {:error, reason} ->
            {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  defp do_rpc("pubsub.publish", %{"node" => node, "xml" => payload_xml} = p, from, state) do
    case Saxy.SimpleForm.parse_string(payload_xml) do
      {:ok, payload} ->
        id = StanzaBuild.generate_id("pspub")
        item = XML.elem("item", [{"id", p["item_id"]}], [payload])
        pub = XML.elem("publish", [{"node", node}], [item])
        req = StanzaBuild.iq("set", id, p["service"], [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [pub])])
        {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}

      {:error, reason} ->
        {:reply, {:error, "Invalid payload XML: #{inspect(reason)}"}, state, []}
    end
  end

  defp do_rpc("pubsub.retract", %{"node" => node, "item_id" => item_id} = p, from, state) do
    id = StanzaBuild.generate_id("psret")
    ret = XML.elem("retract", [{"node", node}, {"notify", "true"}], [XML.elem("item", [{"id", item_id}])])
    req = StanzaBuild.iq("set", id, p["service"], [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [ret])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("pubsub.subscribe", %{"node" => node} = p, from, state) do
    id = StanzaBuild.generate_id("pssub")
    sub = XML.elem("subscribe", [{"node", node}, {"jid", state.account}])
    req = StanzaBuild.iq("set", id, p["service"], [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [sub])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("pubsub.unsubscribe", %{"node" => node} = p, from, state) do
    id = StanzaBuild.generate_id("psunsub")
    unsub = XML.elem("unsubscribe", [{"node", node}, {"jid", state.account}])
    req = StanzaBuild.iq("set", id, p["service"], [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [unsub])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("pubsub.delete", %{"node" => node} = p, from, state) do
    id = StanzaBuild.generate_id("psdel")
    del = XML.elem("delete", [{"node", node}])
    req = StanzaBuild.iq("set", id, p["service"], [XML.elem("pubsub", [{"xmlns", NS.pubsub() <> "#owner"}], [del])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp reply_ok(from, s, {:ok, _}), do: {s, [Effect.reply(from, {:ok, %{ok: true}})]}
  defp reply_ok(from, s, {:error, reason}), do: {s, [Effect.reply(from, {:error, reason})]}
end
