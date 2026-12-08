defmodule RomacsJabber.XMPP.Ext.Roster do
  @moduledoc """
  RFC 6121 Roster fetch, push, contact add/rename/remove, and presence subscriptions.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.JID
  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.{NS, StanzaBuild, StanzaParse, XML}

  @impl true
  def name, do: :roster

  @impl true
  def rpc_methods, do: ["roster.add", "roster.rename", "roster.remove", "roster.subscription"]

  @impl true
  def on_connect(state) do
    id = StanzaBuild.generate_id("ros")

    cb = fn s, iq ->
      case XML.child(iq, "query", NS.roster()) do
        nil ->
          {s, []}

        q ->
          items = StanzaParse.roster_items(q)
          s2 = State.put_roster_items(s, items)
          {s2, [Effect.publish("roster.updated", %{account: s2.account})]}
      end
    end

    {state, [Effect.send_iq(id, StanzaBuild.roster_get(id), {:cb, cb})]}
  end

  @impl true
  def handle_iq(iq, state) do
    type = XML.attr(iq, "type")
    q = XML.child(iq, "query", NS.roster())
    from = XML.attr(iq, "from")
    # RFC 6121 §2.1.6: roster pushes MUST have no 'from' or match own bare JID / domain.
    trusted_from? = is_nil(from) or from == "" or from == state.account or from == state.jid.domain

    if type == "set" and q != nil and trusted_from? do
      items = StanzaParse.roster_items(q)
      s2 = State.put_roster_items(state, items)
      id = XML.attr(iq, "id")

      {:handled, s2,
       [
         Effect.publish("roster.updated", %{account: s2.account}),
         Effect.send_stanza(StanzaBuild.iq("result", id, from))
       ]}
    else
      :pass
    end
  end

  @impl true
  def handle_presence(_stanza, %{type: "subscribe", bare_jid: jid} = p, state) do
    s2 = State.put_pending_subscription(state, jid, %{jid: jid, status: p.status})

    {:handled, s2,
     [
       Effect.publish("subscription.request", %{account: s2.account, jid: jid, status: p.status}),
       Effect.publish("roster.updated", %{account: s2.account})
     ]}
  end

  def handle_presence(_stanza, %{type: type}, state)
      when type in ["subscribed", "unsubscribe", "unsubscribed"] do
    {:handled, state, [Effect.publish("roster.updated", %{account: state.account})]}
  end

  def handle_presence(_stanza, _parsed, _state), do: :pass

  @impl true
  def handle_rpc(method, params, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      do_rpc(method, params, from, state)
    end
  end

  defp do_rpc("roster.add", %{"jid" => jid} = p, from, state) do
    bare = JID.bare(jid)
    id = StanzaBuild.generate_id("ros")
    req = StanzaBuild.roster_set(id, bare, p["name"], p["groups"] || [])

    effs = [
      Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)}),
      Effect.send_stanza(StanzaBuild.presence_subscription(bare, "subscribe"))
    ]

    {:noreply, state, effs}
  end

  defp do_rpc("roster.rename", %{"jid" => jid} = p, from, state) do
    bare = JID.bare(jid)
    id = StanzaBuild.generate_id("ros")
    req = StanzaBuild.roster_set(id, bare, p["name"], p["groups"] || [])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("roster.remove", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("ros")
    req = StanzaBuild.roster_remove(id, JID.bare(jid))
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("roster.subscription", %{"jid" => jid, "action" => action}, _from, state) do
    bare = JID.bare(jid)
    s2 = State.delete_pending_subscription(state, bare)

    {:reply, {:ok, %{ok: true}}, s2,
     [
       Effect.send_stanza(StanzaBuild.presence_subscription(bare, action)),
       Effect.publish("roster.updated", %{account: s2.account})
     ]}
  end

  defp reply_ok(from, s, {:ok, _}), do: {s, [Effect.reply(from, {:ok, %{ok: true}})]}
  defp reply_ok(from, s, {:error, reason}), do: {s, [Effect.reply(from, {:error, reason})]}
end
