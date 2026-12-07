defmodule RomacsJabber.XMPP.StanzaParse do
  @moduledoc """
  Pure decoders turning incoming XMPP XML trees into clean domain maps.
  """

  alias RomacsJabber.JID
  alias RomacsJabber.XMPP.{NS, XML}

  @spec stream_features(XML.node_t()) :: map()
  def stream_features(node) do
    starttls = XML.child(node, "starttls", NS.tls())
    mechs = extract_mechanisms(node)

    %{
      starttls: starttls != nil,
      starttls_required: starttls != nil and XML.child(starttls, "required") != nil,
      mechanisms: mechs,
      bind: XML.child(node, "bind", NS.bind()) != nil,
      session: XML.child(node, "session", NS.session()) != nil,
      sm: XML.child(node, "sm", NS.sm()) != nil,
      csi: XML.child(node, "csi", NS.csi()) != nil
    }
  end

  @spec roster_items(XML.node_t()) :: [map()]
  def roster_items(query_node) do
    query_node
    |> XML.children("item")
    |> Enum.map(fn item ->
      %{
        jid: JID.bare(XML.attr(item, "jid", "")),
        name: XML.attr(item, "name"),
        subscription: XML.attr(item, "subscription", "none"),
        ask: XML.attr(item, "ask"),
        groups: item |> XML.children("group") |> Enum.map(&XML.text/1)
      }
    end)
  end

  @spec presence(XML.node_t()) :: map()
  def presence(stanza) do
    from = XML.attr(stanza, "from", "")
    type = XML.attr(stanza, "type")
    muc_x = XML.child(stanza, "x", NS.muc_user())

    %{
      from: from,
      bare_jid: JID.bare(from),
      resource: JID.resource(from),
      type: type || "available",
      show: normalize_show(type, XML.child_text(stanza, "show")),
      status: XML.child_text(stanza, "status"),
      priority: parse_int(XML.child_text(stanza, "priority"), 0),
      muc: parse_muc_presence(muc_x)
    }
  end

  @spec message(XML.node_t(), String.t()) :: map() | nil
  def message(stanza, own_bare_jid) do
    cond do
      mam = XML.child(stanza, "result", NS.mam()) ->
        parse_mam_result(mam, own_bare_jid)

      sent = XML.child(stanza, "sent", NS.carbons()) ->
        parse_carbon(sent, :out, own_bare_jid)

      recv = XML.child(stanza, "received", NS.carbons()) ->
        parse_carbon(recv, :in, own_bare_jid)

      true ->
        parse_direct_message(stanza, own_bare_jid, nil, nil)
    end
  end

  @spec bookmarks2(XML.node_t()) :: [map()]
  def bookmarks2(iq_or_event) do
    items_node =
      case XML.child(iq_or_event, "pubsub", NS.pubsub()) do
        nil -> iq_or_event |> XML.child("event", NS.pubsub_event()) |> XML.child("items")
        ps -> XML.child(ps, "items")
      end

    items_node
    |> XML.children("item")
    |> Enum.flat_map(&parse_bookmark_item/1)
  end

  @spec disco_info(XML.node_t()) :: map()
  def disco_info(iq) do
    q = XML.child(iq, "query", NS.disco_info())

    %{
      from: XML.attr(iq, "from"),
      identities:
        q
        |> XML.children("identity")
        |> Enum.map(fn i ->
          %{
            category: XML.attr(i, "category"),
            type: XML.attr(i, "type"),
            name: XML.attr(i, "name")
          }
        end),
      features: q |> XML.children("feature") |> Enum.map(&XML.attr(&1, "var")) |> Enum.reject(&is_nil/1)
    }
  end

  @spec disco_items(XML.node_t()) :: [map()]
  def disco_items(iq) do
    iq
    |> XML.child("query", NS.disco_items())
    |> XML.children("item")
    |> Enum.map(fn i ->
      %{jid: XML.attr(i, "jid"), name: XML.attr(i, "name"), node: XML.attr(i, "node")}
    end)
  end

  @spec mam_fin(XML.node_t()) :: map()
  def mam_fin(iq) do
    fin = XML.child(iq, "fin", NS.mam())
    rsm = XML.child(fin, "set", NS.rsm())

    %{
      complete: XML.attr(fin, "complete") == "true",
      first: XML.child_text(rsm, "first"),
      last: XML.child_text(rsm, "last"),
      count: parse_int(XML.child_text(rsm, "count"), nil)
    }
  end

  @spec upload_slot(XML.node_t()) :: {:ok, map()} | {:error, :no_slot}
  def upload_slot(iq) do
    case XML.child(iq, "slot", NS.http_upload()) do
      nil ->
        {:error, :no_slot}

      slot ->
        put_el = XML.child(slot, "put")
        get_el = XML.child(slot, "get")

        headers =
          put_el
          |> XML.children("header")
          |> Enum.map(fn h -> {XML.attr(h, "name"), XML.text(h)} end)

        {:ok,
         %{
           put_url: XML.attr(put_el, "url"),
           get_url: XML.attr(get_el, "url"),
           headers: headers
         }}
    end
  end

  @spec blocking_list(XML.node_t()) :: [String.t()]
  def blocking_list(iq) do
    iq
    |> XML.child("blocklist", NS.blocking())
    |> XML.children("item")
    |> Enum.map(&JID.bare(XML.attr(&1, "jid", "")))
    |> Enum.reject(&(&1 == ""))
  end

  @spec vcard(XML.node_t()) :: map()
  def vcard(iq) do
    vc = XML.child(iq, "vCard", NS.vcard())

    %{
      full_name: XML.child_text(vc, "FN"),
      nickname: XML.child_text(vc, "NICKNAME"),
      url: XML.child_text(vc, "URL"),
      desc: XML.child_text(vc, "DESC"),
      email: vc |> XML.child("EMAIL") |> XML.child_text("USERID")
    }
  end

  @spec stanza_error(XML.node_t()) :: String.t()
  def stanza_error(stanza) do
    case XML.child(stanza, "error") do
      nil ->
        "unknown error"

      err ->
        text = XML.child_text(err, "text")
        cond_tag =
          err
          |> XML.children()
          |> Enum.map(fn {t, _, _} -> XML.strip_prefix(t) end)
          |> Enum.reject(&(&1 == "text"))
          |> List.first()

        [cond_tag, text] |> Enum.reject(&is_nil/1) |> Enum.join(": ")
    end
  end

  defp extract_mechanisms(node) do
    case XML.child(node, "mechanisms", NS.sasl()) do
      nil -> []
      el -> el |> XML.children("mechanism") |> Enum.map(&XML.text/1)
    end
  end

  defp parse_mam_result(mam_el, own_bare_jid) do
    query_id = XML.attr(mam_el, "queryid")
    mam_id = XML.attr(mam_el, "id")
    fwd = XML.child(mam_el, "forwarded", NS.forward())
    delay_ts = parse_delay(XML.child(fwd, "delay", NS.delay()))
    inner = XML.child(fwd, "message")

    if inner do
      inner
      |> parse_direct_message(own_bare_jid, delay_ts, mam_id)
      |> Map.put(:mam_query_id, query_id)
      |> Map.put(:is_mam, true)
    end
  end

  defp parse_carbon(carbon_el, dir, own_bare_jid) do
    fwd = XML.child(carbon_el, "forwarded", NS.forward())
    delay_ts = parse_delay(XML.child(fwd, "delay", NS.delay()))
    inner = XML.child(fwd, "message")

    if inner do
      inner
      |> parse_direct_message(own_bare_jid, delay_ts, nil)
      |> Map.put(:direction, Atom.to_string(dir))
      |> Map.put(:is_carbon, true)
    end
  end

  defp parse_direct_message(stanza, own_bare_jid, override_ts, mam_id) do
    from = XML.attr(stanza, "from", "")
    to = XML.attr(stanza, "to", "")
    type = XML.attr(stanza, "type", "normal")
    from_bare = JID.bare(from)
    to_bare = JID.bare(to)

    {direction, peer, sender_nick} = resolve_peer(type, from, from_bare, to_bare, own_bare_jid)
    delay_el = XML.child(stanza, "delay", NS.delay())
    ts = override_ts || parse_delay(delay_el) || System.system_time(:second)
    stanza_id_el = XML.child(stanza, "stanza-id", NS.sid())
    origin_id_el = XML.child(stanza, "origin-id", NS.sid())
    reply_el = XML.child(stanza, "reply", NS.reply())
    replace_el = XML.child(stanza, "replace", NS.lmc())
    retract_el = XML.child(stanza, "retract", NS.retract()) || XML.child(stanza, "retract", NS.retract_0())
    reactions_el = XML.child(stanza, "reactions", NS.reactions())
    receipt_el = XML.child(stanza, "received", NS.receipts())
    displayed_el = XML.child(stanza, "displayed", NS.chat_markers())
    occupant_el = XML.child(stanza, "occupant-id", NS.occupant_id())
    invite_el = XML.child(stanza, "x", NS.direct_invite())

    %{
      kind: classify_message(stanza, receipt_el, displayed_el, reactions_el, retract_el, invite_el),
      account: own_bare_jid,
      peer: peer,
      from: from,
      to: to,
      type: normalize_msg_type(type),
      direction: direction,
      sender_nick: sender_nick,
      stanza_id: XML.attr(stanza, "id"),
      origin_id: XML.attr(origin_id_el, "id"),
      server_id: mam_id || XML.attr(stanza_id_el, "id"),
      occupant_id: XML.attr(occupant_el, "id"),
      body: XML.child_text(stanza, "body"),
      subject: XML.child_text(stanza, "subject"),
      thread_id: XML.child_text(stanza, "thread"),
      timestamp: ts,
      receipt_request: XML.child(stanza, "request", NS.receipts()) != nil,
      receipt_id: XML.attr(receipt_el, "id"),
      displayed_id: XML.attr(displayed_el, "id"),
      replace_id: XML.attr(replace_el, "id"),
      retract_id: parse_retract_target(stanza, retract_el),
      reactions: parse_reactions(reactions_el),
      reply_to_id: XML.attr(reply_el, "id"),
      reply_to_jid: XML.attr(reply_el, "to"),
      chatstate: extract_chatstate(stanza),
      oob: extract_oob(stanza),
      invite_room: XML.attr(invite_el, "jid"),
      invite_reason: XML.attr(invite_el, "reason"),
      is_delayed: delay_el != nil,
      is_mam: false,
      is_carbon: false
    }
  end

  defp resolve_peer("groupchat", from, from_bare, _to_bare, _own) do
    {"in", from_bare, JID.resource(from)}
  end

  defp resolve_peer(_type, _from, from_bare, to_bare, own_bare) do
    if from_bare == own_bare do
      {"out", to_bare, JID.local(own_bare) || own_bare}
    else
      {"in", from_bare, JID.local(from_bare) || from_bare}
    end
  end

  defp classify_message(stanza, receipt_el, displayed_el, reactions_el, retract_el, invite_el) do
    cond do
      retract_el != nil or XML.child(stanza, "apply-to", NS.fastening()) != nil -> :retract
      reactions_el != nil -> :reactions
      XML.child_text(stanza, "body") != nil -> :body
      XML.child_text(stanza, "subject") != nil -> :subject
      receipt_el != nil -> :receipt
      displayed_el != nil -> :displayed
      invite_el != nil -> :invite
      extract_chatstate(stanza) != nil -> :chatstate
      true -> :other
    end
  end

  defp parse_retract_target(stanza, retract_el) do
    cond do
      retract_el != nil and XML.attr(retract_el, "id") != nil ->
        XML.attr(retract_el, "id")

      fasten = XML.child(stanza, "apply-to", NS.fastening()) ->
        if XML.child(fasten, "retract", NS.retract_0()) != nil do
          XML.attr(fasten, "id")
        end

      true ->
        nil
    end
  end

  defp parse_reactions(nil), do: nil

  defp parse_reactions(el) do
    %{
      target_id: XML.attr(el, "id"),
      emojis: el |> XML.children("reaction") |> Enum.map(&XML.text/1)
    }
  end

  defp extract_chatstate(stanza) do
    Enum.find(["composing", "paused", "active", "inactive", "gone"], fn s ->
      XML.child(stanza, s, NS.chatstates()) != nil
    end)
  end

  defp extract_oob(stanza) do
    stanza
    |> XML.children("x", NS.oob())
    |> Enum.map(fn x -> %{url: XML.child_text(x, "url"), desc: XML.child_text(x, "desc")} end)
    |> Enum.reject(&is_nil(&1.url))
  end

  defp parse_muc_presence(nil), do: nil

  defp parse_muc_presence(x) do
    item = XML.child(x, "item")
    statuses = x |> XML.children("status") |> Enum.map(&XML.attr(&1, "code"))

    %{
      affiliation: XML.attr(item, "affiliation"),
      role: XML.attr(item, "role"),
      jid: XML.attr(item, "jid"),
      nick: XML.attr(item, "nick"),
      self: "110" in statuses,
      statuses: statuses
    }
  end

  defp parse_bookmark_item(item) do
    jid = JID.bare(XML.attr(item, "id", ""))
    conf = XML.child(item, "conference", NS.bookmarks2())

    if jid != "" and conf != nil do
      [
        %{
          jid: jid,
          name: XML.attr(conf, "name"),
          autojoin: XML.attr(conf, "autojoin") in ["true", "1"],
          nick: XML.child_text(conf, "nick"),
          password: XML.child_text(conf, "password")
        }
      ]
    else
      []
    end
  end

  defp parse_delay(nil), do: nil

  defp parse_delay(delay_el) do
    case XML.attr(delay_el, "stamp") do
      nil ->
        nil

      stamp ->
        case DateTime.from_iso8601(stamp) do
          {:ok, dt, _} -> DateTime.to_unix(dt)
          _ -> nil
        end
    end
  end

  defp normalize_show("unavailable", _), do: "offline"
  defp normalize_show("error", _), do: "offline"
  defp normalize_show(_, show) when show in ["chat", "away", "xa", "dnd"], do: show
  defp normalize_show(_, _), do: "online"

  defp normalize_msg_type("groupchat"), do: "groupchat"
  defp normalize_msg_type("headline"), do: "headline"
  defp normalize_msg_type(_), do: "chat"

  defp parse_int(nil, default), do: default

  defp parse_int(str, default) do
    case Integer.parse(String.trim(str)) do
      {n, _} -> n
      :error -> default
    end
  end
end
