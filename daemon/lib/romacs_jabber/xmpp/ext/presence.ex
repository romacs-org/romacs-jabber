defmodule RomacsJabber.XMPP.Ext.Presence do
  @moduledoc """
  Own presence broadcasting (with XEP-0115 Entity Capabilities `<c>` and
  XEP-0153 avatar hash), contact presence state tracking, and XEP-0352 CSI.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.{Caps, Extension, NS, StanzaBuild, XML}

  @impl true
  def name, do: :presence

  @impl true
  def rpc_methods, do: ["presence.set", "csi.set"]

  @impl true
  def on_connect(state) do
    {state, [Effect.send_stanza(build_own_presence(state))]}
  end

  @impl true
  def handle_presence(_stanza, %{type: t}, _state) when t in ["subscribe", "subscribed", "unsubscribe", "unsubscribed"] do
    :pass
  end

  def handle_presence(_stanza, %{muc: muc, bare_jid: bare} = p, state) do
    if muc != nil or Map.has_key?(state.muc.rooms, bare) do
      :pass
    else
      s2 = State.apply_contact_presence(state, p)

      eff =
        Effect.publish("presence.changed", %{
          account: s2.account,
          bare_jid: p.bare_jid,
          full_jid: p.from,
          show: p.show,
          status: p.status,
          priority: p.priority,
          type: p.type
        })

      {:handled, s2, [eff]}
    end
  end

  @impl true
  def handle_rpc("presence.set", params, _from, state) do
    show = params["show"] || "online"
    status = params["status"]
    priority = if is_integer(params["priority"]), do: params["priority"], else: state.presence.priority
    s2 = %{state | presence: %{state.presence | show: show, status: status, priority: priority}}

    effs =
      [Effect.publish("account.state", State.status_summary(s2))] ++
        if(s2.connection.status == :connected, do: [Effect.send_stanza(build_own_presence(s2))], else: [])

    {:reply, {:ok, %{ok: true}}, s2, effs}
  end

  def handle_rpc("csi.set", %{"state" => csi_state}, _from, state) do
    effs =
      if state.connection.status == :connected and state.connection.csi_supported and csi_state in ["active", "inactive"] do
        [Effect.send_raw(StanzaBuild.csi(csi_state))]
      else
        []
      end

    {:reply, {:ok, %{ok: true}}, state, effs}
  end

  @spec build_own_presence(State.t()) :: XML.node_t()
  def build_own_presence(state) do
    features = Extension.Registry.all_disco_features(state)
    caps_el = Caps.presence_element(features)

    avatar_el =
      case Map.get(state.avatars, state.account) do
        %{hash: h} when is_binary(h) and h != "" ->
          XML.elem("x", [{"xmlns", NS.vcard_update()}], [XML.elem("photo", [], [h])])

        _ ->
          nil
      end

    p = state.presence
    StanzaBuild.presence(p.show, p.status, p.priority, nil, [caps_el, avatar_el])
  end
end
