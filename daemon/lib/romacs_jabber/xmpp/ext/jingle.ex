defmodule RomacsJabber.XMPP.Ext.Jingle do
  @moduledoc """
  Extension seam for future XEP-0166 Jingle, XEP-0167 RTP Audio/Video,
  XEP-0176 ICE-UDP, and XEP-0353 Jingle Message Initiation.

  Deliberately does not advertise Jingle disco features until a media backend
  is attached, so peers do not initiate unsupported calls.  When enabled later,
  active call sessions run under `Account.Supervisor.calls_via/1` and publish
  `call.*` events over `EventBus`.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XML}

  @impl true
  def name, do: :jingle

  @impl true
  def disco_features(_state), do: []

  @impl true
  def handle_iq(iq, state) do
    if XML.child(iq, "jingle", NS.jingle()) != nil do
      id = XML.attr(iq, "id")
      from = XML.attr(iq, "from")
      err = XML.elem("error", [{"type", "cancel"}], [XML.elem("feature-not-implemented", [{"xmlns", NS.stanzas()}])])

      {:handled, state,
       [
         Effect.publish("call.unsupported", %{account: state.account, from: from}),
         Effect.send_stanza(StanzaBuild.iq("error", id, from, [err]))
       ]}
    else
      :pass
    end
  end

  @impl true
  def handle_message(stanza, _parsed, state) do
    if propose = XML.child(stanza, "propose", NS.jingle_message()) do
      eff =
        Effect.publish("call.propose", %{
          account: state.account,
          from: XML.attr(stanza, "from"),
          call_id: XML.attr(propose, "id"),
          supported: false
        })

      {:handled, state, [eff]}
    else
      :pass
    end
  end
end
