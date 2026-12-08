defmodule RomacsJabber.XMPP.StanzaBuild do
  @moduledoc """
  Pure builders for core outgoing XMPP XML stanzas.
  """

  alias RomacsJabber.XMPP.{NS, XML}

  @spec starttls() :: XML.node_t()
  def starttls, do: XML.elem("starttls", [{"xmlns", NS.tls()}])

  @spec sasl_auth(String.t(), String.t()) :: XML.node_t()
  def sasl_auth(mechanism, payload_b64) do
    XML.elem("auth", [{"xmlns", NS.sasl()}, {"mechanism", mechanism}], [payload_b64])
  end

  @spec sasl_response(String.t()) :: XML.node_t()
  def sasl_response(payload_b64) do
    XML.elem("response", [{"xmlns", NS.sasl()}], [payload_b64])
  end

  @spec bind(String.t(), String.t() | nil) :: XML.node_t()
  def bind(id, resource) do
    kids = if resource && resource != "", do: [XML.elem("resource", [], [resource])], else: []
    iq("set", id, nil, [XML.elem("bind", [{"xmlns", NS.bind()}], kids)])
  end

  @spec session_iq(String.t()) :: XML.node_t()
  def session_iq(id), do: iq("set", id, nil, [XML.elem("session", [{"xmlns", NS.session()}])])

  @spec sm_enable() :: XML.node_t()
  def sm_enable, do: XML.elem("enable", [{"xmlns", NS.sm()}, {"resume", "true"}])

  @spec sm_resume(String.t(), non_neg_integer()) :: XML.node_t()
  def sm_resume(sm_id, handled) do
    XML.elem("resume", [{"xmlns", NS.sm()}, {"h", Integer.to_string(handled)}, {"previd", sm_id}])
  end

  @spec sm_ack(non_neg_integer()) :: XML.node_t()
  def sm_ack(handled), do: XML.elem("a", [{"xmlns", NS.sm()}, {"h", Integer.to_string(handled)}])

  @spec sm_request() :: XML.node_t()
  def sm_request, do: XML.elem("r", [{"xmlns", NS.sm()}])

  @spec iq(String.t(), String.t(), String.t() | nil, [XML.node_t()]) :: XML.node_t()
  def iq(type, id, to \\ nil, children \\ []) do
    XML.elem("iq", [{"type", type}, {"id", id}, {"to", to}], children)
  end

  @spec roster_get(String.t()) :: XML.node_t()
  def roster_get(id), do: iq("get", id, nil, [XML.elem("query", [{"xmlns", NS.roster()}])])

  @spec roster_set(String.t(), String.t(), String.t() | nil, [String.t()]) :: XML.node_t()
  def roster_set(id, jid, name, groups \\ []) do
    group_elems = Enum.map(groups, &XML.elem("group", [], [&1]))
    item = XML.elem("item", [{"jid", jid}, {"name", name}], group_elems)
    iq("set", id, nil, [XML.elem("query", [{"xmlns", NS.roster()}], [item])])
  end

  @spec roster_remove(String.t(), String.t()) :: XML.node_t()
  def roster_remove(id, jid) do
    item = XML.elem("item", [{"jid", jid}, {"subscription", "remove"}])
    iq("set", id, nil, [XML.elem("query", [{"xmlns", NS.roster()}], [item])])
  end

  @spec presence(String.t() | nil, String.t() | nil, integer() | nil, String.t() | nil, [XML.node_t()]) :: XML.node_t()
  def presence(show \\ nil, status \\ nil, priority \\ nil, to \\ nil, extra_children \\ []) do
    show_elem = if show in ["chat", "away", "xa", "dnd"], do: XML.elem("show", [], [show])
    status_elem = if status && status != "", do: XML.elem("status", [], [status])
    prio_elem = if is_integer(priority), do: XML.elem("priority", [], [Integer.to_string(priority)])
    XML.elem("presence", [{"to", to}], [show_elem, status_elem, prio_elem | extra_children])
  end

  @spec presence_subscription(String.t(), String.t()) :: XML.node_t()
  def presence_subscription(to, type) when type in ["subscribe", "subscribed", "unsubscribe", "unsubscribed"] do
    XML.elem("presence", [{"to", to}, {"type", type}])
  end

  @spec carbons_enable(String.t()) :: XML.node_t()
  def carbons_enable(id), do: iq("set", id, nil, [XML.elem("enable", [{"xmlns", NS.carbons()}])])

  @spec ping_iq(String.t(), String.t() | nil) :: XML.node_t()
  def ping_iq(id, to \\ nil), do: iq("get", id, to, [XML.elem("ping", [{"xmlns", NS.ping()}])])

  @spec pong_iq(String.t(), String.t() | nil) :: XML.node_t()
  def pong_iq(id, to), do: iq("result", id, to, [])

  @spec version_get(String.t(), String.t()) :: XML.node_t()
  def version_get(id, to), do: iq("get", id, to, [XML.elem("query", [{"xmlns", NS.version()}])])

  @spec version_result(String.t(), String.t() | nil) :: XML.node_t()
  def version_result(id, to) do
    q =
      XML.elem("query", [{"xmlns", NS.version()}], [
        XML.elem("name", [], ["romacs-jabber"]),
        XML.elem("version", [], ["0.2.0"]),
        XML.elem("os", [], ["BEAM/Elixir"])
      ])

    iq("result", id, to, [q])
  end

  @spec time_get(String.t(), String.t()) :: XML.node_t()
  def time_get(id, to), do: iq("get", id, to, [XML.elem("time", [{"xmlns", NS.time()}])])

  @spec time_result(String.t(), String.t() | nil) :: XML.node_t()
  def time_result(id, to) do
    utc = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    t = XML.elem("time", [{"xmlns", NS.time()}], [XML.elem("tzo", [], ["+00:00"]), XML.elem("utc", [], [utc])])
    iq("result", id, to, [t])
  end

  @spec last_activity_get(String.t(), String.t()) :: XML.node_t()
  def last_activity_get(id, to), do: iq("get", id, to, [XML.elem("query", [{"xmlns", NS.last_activity()}])])

  @spec last_activity_result(String.t(), String.t() | nil, non_neg_integer()) :: XML.node_t()
  def last_activity_result(id, to, seconds \\ 0) do
    q = XML.elem("query", [{"xmlns", NS.last_activity()}, {"seconds", Integer.to_string(seconds)}])
    iq("result", id, to, [q])
  end

  @spec disco_info_get(String.t(), String.t(), String.t() | nil) :: XML.node_t()
  def disco_info_get(id, to, node \\ nil) do
    iq("get", id, to, [XML.elem("query", [{"xmlns", NS.disco_info()}, {"node", node}])])
  end

  @spec disco_items_get(String.t(), String.t(), String.t() | nil) :: XML.node_t()
  def disco_items_get(id, to, node \\ nil) do
    iq("get", id, to, [XML.elem("query", [{"xmlns", NS.disco_items()}, {"node", node}])])
  end

  @spec disco_info_result(String.t(), String.t() | nil, [String.t()], String.t() | nil) :: XML.node_t()
  def disco_info_result(id, to, features, node \\ nil) do
    kids =
      [XML.elem("identity", [{"category", "client"}, {"type", "pc"}, {"name", "romacs-jabber"}])] ++
        Enum.map(features, &XML.elem("feature", [{"var", &1}]))

    iq("result", id, to, [XML.elem("query", [{"xmlns", NS.disco_info()}, {"node", node}], kids)])
  end

  @spec message(map()) :: XML.node_t()
  def message(opts) do
    id = opts[:id] || generate_id("msg")
    type = opts[:type] || "chat"

    children =
      [
        if(is_binary(opts[:subject]) and opts[:subject] != "", do: XML.elem("subject", [], [opts[:subject]])),
        XML.elem("body", [], [opts[:body]]),
        XML.elem("origin-id", [{"xmlns", NS.sid()}, {"id", id}]),
        if(type == "chat", do: XML.elem("request", [{"xmlns", NS.receipts()}])),
        if(opts[:markable] != false, do: XML.elem("markable", [{"xmlns", NS.chat_markers()}])),
        if(opts[:chatstate] != false, do: XML.elem("active", [{"xmlns", NS.chatstates()}])),
        build_thread(opts[:thread_id], opts[:thread_parent_id]),
        build_reply(opts[:reply_to_id], opts[:reply_to_jid]),
        build_replace(opts[:replace_id]),
        build_oob(opts[:oob_url], opts[:oob_desc]),
        build_hint(opts[:hint])
      ]

    XML.elem("message", [{"to", opts[:to]}, {"type", type}, {"id", id}], children)
  end

  @spec reaction_message(String.t(), String.t(), String.t(), [String.t()]) :: XML.node_t()
  def reaction_message(to, type, target_id, emojis) do
    id = generate_id("react")
    react_kids = Enum.map(emojis, &XML.elem("reaction", [], [&1]))

    XML.elem("message", [{"to", to}, {"type", type}, {"id", id}], [
      XML.elem("reactions", [{"xmlns", NS.reactions()}, {"id", target_id}], react_kids),
      XML.elem("store", [{"xmlns", NS.hints()}])
    ])
  end

  @spec retract_message(String.t(), String.t(), String.t(), String.t() | nil) :: XML.node_t()
  def retract_message(to, type, target_id, _reason \\ nil) do
    id = generate_id("retract")

    XML.elem("message", [{"to", to}, {"type", type}, {"id", id}], [
      XML.elem("retract", [{"xmlns", NS.retract()}, {"id", target_id}]),
      XML.elem("fallback", [{"xmlns", NS.fallback()}, {"for", NS.retract()}]),
      XML.elem("body", [], ["This person attempted to retract a previous message."]),
      XML.elem("store", [{"xmlns", NS.hints()}])
    ])
  end

  @spec moderate_iq(String.t(), String.t(), String.t(), String.t() | nil) :: XML.node_t()
  def moderate_iq(id, room, stanza_id, reason \\ nil) do
    reason_elem = if reason && reason != "", do: XML.elem("reason", [], [reason])

    mod =
      XML.elem("moderate", [{"xmlns", NS.moderate()}, {"id", stanza_id}], [
        XML.elem("retract", [{"xmlns", NS.retract()}]),
        reason_elem
      ])

    iq("set", id, room, [mod])
  end

  @spec receipt_ack(String.t(), String.t()) :: XML.node_t()
  def receipt_ack(to, msg_id) do
    XML.elem("message", [{"to", to}, {"id", generate_id("rcpt")}], [
      XML.elem("received", [{"xmlns", NS.receipts()}, {"id", msg_id}]),
      XML.elem("no-store", [{"xmlns", NS.hints()}])
    ])
  end

  @spec displayed_marker(String.t(), String.t(), String.t()) :: XML.node_t()
  def displayed_marker(to, type, msg_id) do
    XML.elem("message", [{"to", to}, {"type", type}, {"id", generate_id("mark")}], [
      XML.elem("displayed", [{"xmlns", NS.chat_markers()}, {"id", msg_id}]),
      XML.elem("store", [{"xmlns", NS.hints()}])
    ])
  end

  @spec chatstate(String.t(), String.t(), String.t(), String.t() | nil) :: XML.node_t()
  def chatstate(to, type, state, thread_id \\ nil)
      when state in ["active", "composing", "paused", "inactive", "gone"] do
    XML.elem("message", [{"to", to}, {"type", type}, {"id", generate_id("cs")}], [
      XML.elem(state, [{"xmlns", NS.chatstates()}]),
      build_thread(thread_id, nil),
      XML.elem("no-store", [{"xmlns", NS.hints()}])
    ])
  end

  @spec rtt_message(String.t(), String.t(), map()) :: XML.node_t()
  def rtt_message(to, type, opts) do
    attrs = [
      {"xmlns", NS.rtt()},
      {"seq", Integer.to_string(opts[:seq] || 0)},
      {"event", opts[:event]}
    ]

    actions =
      Enum.map(opts[:actions] || [], fn
        {:insert, pos, text} -> XML.elem("t", [{"p", if(pos, do: Integer.to_string(pos))}], [text])
        {:erase, pos, n} -> XML.elem("e", [{"p", if(pos, do: Integer.to_string(pos))}, {"n", if(n, do: Integer.to_string(n))}])
        {:wait, ms} -> XML.elem("w", [{"n", Integer.to_string(ms)}])
      end)

    XML.elem("message", [{"to", to}, {"type", type}, {"id", generate_id("rtt")}], [
      XML.elem("rtt", attrs, actions),
      XML.elem("no-store", [{"xmlns", NS.hints()}])
    ])
  end

  @spec http_upload_request(String.t(), String.t(), String.t(), non_neg_integer(), String.t()) :: XML.node_t()
  def http_upload_request(id, service_jid, filename, size, content_type) do
    req =
      XML.elem("request", [
        {"xmlns", NS.http_upload()},
        {"filename", filename},
        {"size", Integer.to_string(size)},
        {"content-type", content_type}
      ])

    iq("get", id, service_jid, [req])
  end

  @spec csi(String.t()) :: XML.node_t()
  def csi("active"), do: XML.elem("active", [{"xmlns", NS.csi()}])
  def csi("inactive"), do: XML.elem("inactive", [{"xmlns", NS.csi()}])

  @spec generate_id(String.t()) :: String.t()
  def generate_id(prefix \\ "rj") do
    rand = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    "#{prefix}-#{rand}"
  end

  defp build_thread(nil, _), do: nil
  defp build_thread("", _), do: nil

  defp build_thread(tid, parent_id) do
    attrs =
      if is_binary(parent_id) and parent_id != "" and parent_id != tid do
        [{"parent", parent_id}]
      else
        []
      end

    XML.elem("thread", attrs, [tid])
  end

  defp build_reply(nil, _), do: nil
  defp build_reply("", _), do: nil
  defp build_reply(id, to), do: XML.elem("reply", [{"xmlns", NS.reply()}, {"id", id}, {"to", to}])

  defp build_replace(nil), do: nil
  defp build_replace(""), do: nil
  defp build_replace(id), do: XML.elem("replace", [{"xmlns", NS.lmc()}, {"id", id}])

  defp build_oob(nil, _), do: nil
  defp build_oob("", _), do: nil

  defp build_oob(url, desc) do
    desc_elem = if desc && desc != "", do: XML.elem("desc", [], [desc])
    XML.elem("x", [{"xmlns", NS.oob()}], [XML.elem("url", [], [url]), desc_elem])
  end

  defp build_hint(tag) when tag in ["store", "no-store", "no-copy", "no-permanent-store"] do
    XML.elem(tag, [{"xmlns", NS.hints()}])
  end

  defp build_hint(_), do: nil
end
