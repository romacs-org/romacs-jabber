defmodule RomacsJabber.XMPP.StanzaParse do
  @moduledoc """
  Pure decoders turning incoming XMPP XML trees into clean domain maps.
  """

  alias RomacsJabber.JID
  alias RomacsJabber.XMPP.{Caps, NS, XData, XML}

  @spec stream_features(XML.node_t()) :: map()
  def stream_features(node) do
    starttls = XML.child(node, "starttls", NS.tls())

    %{
      starttls: starttls != nil,
      starttls_required: starttls != nil and XML.child(starttls, "required") != nil,
      mechanisms: extract_mechanisms(node),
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
    vcard_x = XML.child(stanza, "x", NS.vcard_update())

    %{
      from: from,
      bare_jid: JID.bare(from),
      resource: JID.resource(from),
      type: type || "available",
      show: normalize_show(type, XML.child_text(stanza, "show")),
      status: XML.child_text(stanza, "status"),
      priority: parse_int(XML.child_text(stanza, "priority"), 0),
      muc: parse_muc_presence(muc_x),
      caps: Caps.parse_presence_caps(stanza),
      avatar_hash: vcard_x && XML.child_text(vcard_x, "photo")
    }
  end

  @spec message(XML.node_t(), String.t(), map()) :: map() | nil
  def message(stanza, own_bare_jid, rooms \\ %{}) do
    outer_from = XML.attr(stanza, "from")
    own_sender? = is_nil(outer_from) or outer_from == "" or JID.bare(outer_from) == JID.bare(own_bare_jid)

    cond do
      mam = XML.child(stanza, "result", NS.mam()) ->
        case parse_mam_result(mam, own_bare_jid, rooms, outer_from) do
          nil -> nil
          parsed -> Map.put(parsed, :mam_from, outer_from)
        end

      sent = XML.child(stanza, "sent", NS.carbons()) ->
        # XEP-0280 §8: reject carbons whose outer sender is not our own bare JID.
        if own_sender?, do: parse_carbon(sent, :out, own_bare_jid, rooms), else: nil

      recv = XML.child(stanza, "received", NS.carbons()) ->
        if own_sender?, do: parse_carbon(recv, :in, own_bare_jid, rooms), else: nil

      true ->
        parse_direct_message(stanza, own_bare_jid, rooms, nil, nil)
    end
  end

  @spec disco_info(XML.node_t()) :: map()
  def disco_info(iq) do
    q = XML.child(iq, "query", NS.disco_info())

    %{
      from: XML.attr(iq, "from"),
      node: XML.attr(q, "node"),
      identities:
        q
        |> XML.children("identity")
        |> Enum.map(fn i ->
          %{category: XML.attr(i, "category"), type: XML.attr(i, "type"), name: XML.attr(i, "name")}
        end),
      features: q |> XML.children("feature") |> Enum.map(&XML.attr(&1, "var")) |> Enum.reject(&is_nil/1),
      forms: q |> XML.children("x", NS.xdata()) |> Enum.map(&XData.parse/1)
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

  @allowed_upload_headers MapSet.new(["authorization", "cookie", "expires"])

  @spec upload_slot(XML.node_t()) :: {:ok, map()} | {:error, term()}
  def upload_slot(iq) do
    case XML.child(iq, "slot", NS.http_upload()) do
      nil ->
        {:error, :no_slot}

      slot ->
        put_el = XML.child(slot, "put")
        get_el = XML.child(slot, "get")
        put_url = XML.attr(put_el, "url")
        get_url = XML.attr(get_el, "url")

        with true <- valid_https_url?(put_url),
             true <- valid_https_url?(get_url) do
          headers =
            put_el
            |> XML.children("header")
            |> Enum.flat_map(fn h ->
              name = XML.attr(h, "name", "")
              val = h |> XML.text() |> String.replace(~r/[\r\n]/, "")

              if MapSet.member?(@allowed_upload_headers, String.downcase(name)) do
                [{name, val}]
              else
                []
              end
            end)

          {:ok, %{put_url: put_url, get_url: get_url, headers: headers}}
        else
          false -> {:error, :insecure_upload_url}
        end
    end
  end

  defp valid_https_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" -> true
      _ -> false
    end
  end

  defp valid_https_url?(_), do: false

  @spec stanza_error_condition(XML.node_t()) :: String.t() | nil
  def stanza_error_condition(stanza) do
    case XML.child(stanza, "error") do
      nil ->
        nil

      err ->
        err
        |> XML.children()
        |> Enum.find_value(fn {t, attrs, _} ->
          local = XML.strip_prefix(t)
          ns = XML.attr({t, attrs, []}, "xmlns")
          if local != "text" and (ns == NS.stanzas() or is_nil(ns)), do: local
        end)
    end
  end

  @spec stanza_error(XML.node_t()) :: String.t()
  def stanza_error(stanza) do
    case XML.child(stanza, "error") do
      nil ->
        "unknown error"

      err ->
        text = XML.child_text(err, "text")
        cond_tag = stanza_error_condition(stanza)
        [cond_tag, text] |> Enum.reject(&is_nil/1) |> Enum.join(": ")
    end
  end

  defp extract_mechanisms(node) do
    case XML.child(node, "mechanisms", NS.sasl()) do
      nil -> []
      el -> el |> XML.children("mechanism") |> Enum.map(&XML.text/1)
    end
  end

  defp parse_mam_result(mam_el, own_bare_jid, rooms, outer_from) do
    query_id = XML.attr(mam_el, "queryid")
    mam_id = XML.attr(mam_el, "id")
    fwd = XML.child(mam_el, "forwarded", NS.forward())
    delay_ts = parse_delay(XML.child(fwd, "delay", NS.delay()))
    inner = XML.child(fwd, "message")

    if inner do
      inner
      |> parse_direct_message(own_bare_jid, rooms, delay_ts, {mam_id, outer_from})
      |> Map.put(:mam_query_id, query_id)
      |> Map.put(:is_mam, true)
    end
  end

  defp parse_carbon(carbon_el, dir, own_bare_jid, rooms) do
    fwd = XML.child(carbon_el, "forwarded", NS.forward())
    delay_ts = parse_delay(XML.child(fwd, "delay", NS.delay()))
    inner = XML.child(fwd, "message")

    if inner do
      inner
      |> parse_direct_message(own_bare_jid, rooms, delay_ts, nil)
      |> Map.put(:direction, Atom.to_string(dir))
      |> Map.put(:is_carbon, true)
    end
  end

  defp parse_direct_message(stanza, own_bare_jid, rooms, override_ts, mam_ctx) do
    from = XML.attr(stanza, "from", "")
    to = XML.attr(stanza, "to", "")
    type = XML.attr(stanza, "type", "normal")
    {direction, peer, sender_nick, is_muc_pm} = resolve_peer(type, from, to, JID.bare(from), JID.bare(to), own_bare_jid, rooms)
    delay_el = XML.child(stanza, "delay", NS.delay())
    {thread_id, thread_parent_id} = parse_thread(stanza)

    {server_id, server_id_verified} =
      extract_authoritative_server_id(stanza, normalize_msg_type(type), peer, own_bare_jid, mam_ctx)

    base = %{
      account: own_bare_jid, peer: peer, from: from, to: to,
      type: normalize_msg_type(type), is_muc_pm: is_muc_pm,
      direction: direction, sender_nick: sender_nick,
      stanza_id: XML.attr(stanza, "id"),
      origin_id: stanza |> XML.child("origin-id", NS.sid()) |> XML.attr("id"),
      server_id: server_id,
      server_id_verified: server_id_verified,
      occupant_id: stanza |> XML.child("occupant-id", NS.occupant_id()) |> XML.attr("id"),
      body: XML.child_text(stanza, "body"), subject: XML.child_text(stanza, "subject"),
      thread_id: thread_id, thread_parent_id: thread_parent_id,
      timestamp: override_ts || parse_delay(delay_el) || System.system_time(:second),
      is_delayed: delay_el != nil, is_mam: false, is_carbon: false
    }

    Map.merge(base, parse_message_extensions(stanza))
  end

  # XEP-0359 / XEP-0425: only accept stanza-id stamped by the EXACT authoritative
  # issuer JID (bare room JID for MUC, never an occupant full JID; own bare JID for 1:1).
  defp extract_authoritative_server_id(stanza, "groupchat", room_jid, _own_bare, mam_ctx) do
    room_sid = find_stanza_id_by(stanza, room_jid)

    case {room_sid, mam_ctx} do
      {sid, _} when is_binary(sid) and sid != "" ->
        {sid, true}

      {_, {mam_id, outer_from}} when is_binary(mam_id) and mam_id != "" ->
        if outer_from == room_jid, do: {mam_id, true}, else: {nil, false}

      _ ->
        {nil, false}
    end
  end

  defp extract_authoritative_server_id(stanza, _type, _peer, own_bare, mam_ctx) do
    case mam_ctx do
      {mam_id, _} when is_binary(mam_id) and mam_id != "" ->
        {mam_id, true}

      _ ->
        case find_stanza_id_by(stanza, own_bare) do
          sid when is_binary(sid) and sid != "" -> {sid, true}
          _ -> {nil, false}
        end
    end
  end

  defp find_stanza_id_by(stanza, expected_by) do
    stanza
    |> XML.children("stanza-id")
    |> Enum.find_value(fn el ->
      if XML.attr(el, "xmlns") == NS.sid() and XML.attr(el, "by") == expected_by do
        XML.attr(el, "id")
      end
    end)
  end

  defp parse_message_extensions(stanza) do
    reply_el = XML.child(stanza, "reply", NS.reply())
    replace_el = XML.child(stanza, "replace", NS.lmc())
    retract_el = XML.child(stanza, "retract", NS.retract()) || XML.child(stanza, "retract", NS.retract_0())
    reactions_el = XML.child(stanza, "reactions", NS.reactions())
    receipt_el = XML.child(stanza, "received", NS.receipts())
    displayed_el = XML.child(stanza, "displayed", NS.chat_markers())
    rtt_el = XML.child(stanza, "rtt", NS.rtt())
    invite = parse_invite(stanza)

    %{
      kind: classify_message(stanza, receipt_el, displayed_el, reactions_el, retract_el, invite, rtt_el),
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
      rtt: parse_rtt(rtt_el),
      invite_room: invite && invite.room,
      invite_from: invite && invite.from,
      invite_reason: invite && invite.reason,
      invite_password: invite && invite.password
    }
  end

  defp resolve_peer("groupchat", from, _to, from_bare, _to_bare, _own, _rooms) do
    {"in", from_bare, JID.resource(from), false}
  end

  defp resolve_peer(_type, from, to, from_bare, to_bare, own_bare, rooms) do
    from_res = JID.resource(from)
    to_res = JID.resource(to)

    cond do
      from_bare == own_bare and Map.has_key?(rooms, to_bare) and is_binary(to_res) and to_res != "" ->
        {"out", "#{to_bare}/#{to_res}", JID.local(own_bare) || own_bare, true}

      from_bare != own_bare and Map.has_key?(rooms, from_bare) and is_binary(from_res) and from_res != "" ->
        {"in", "#{from_bare}/#{from_res}", from_res, true}

      from_bare == own_bare ->
        {"out", to_bare, JID.local(own_bare) || own_bare, false}

      true ->
        {"in", from_bare, JID.local(from_bare) || from_bare, false}
    end
  end

  defp classify_message(stanza, receipt_el, displayed_el, reactions_el, retract_el, invite, rtt_el) do
    cond do
      XML.child(stanza, "event", NS.pubsub_event()) != nil -> :pubsub_event
      retract_el != nil or XML.child(stanza, "apply-to", NS.fastening()) != nil -> :retract
      reactions_el != nil -> :reactions
      XML.child_text(stanza, "body") != nil -> :body
      XML.child_text(stanza, "subject") != nil -> :subject
      receipt_el != nil -> :receipt
      displayed_el != nil -> :displayed
      invite != nil -> :invite
      rtt_el != nil -> :rtt
      extract_chatstate(stanza) != nil -> :chatstate
      true -> :other
    end
  end

  defp parse_invite(stanza) do
    cond do
      direct = XML.child(stanza, "x", NS.direct_invite()) ->
        %{
          room: XML.attr(direct, "jid"),
          from: XML.attr(stanza, "from"),
          reason: XML.attr(direct, "reason"),
          password: XML.attr(direct, "password")
        }

      muc_x = XML.child(stanza, "x", NS.muc_user()) ->
        if inv = XML.child(muc_x, "invite") do
          %{
            room: JID.bare(XML.attr(stanza, "from", "")),
            from: XML.attr(inv, "from") || XML.attr(stanza, "from"),
            reason: XML.child_text(inv, "reason"),
            password: XML.child_text(muc_x, "password")
          }
        end

      true ->
        nil
    end
  end

  defp parse_thread(stanza) do
    case XML.child(stanza, "thread") do
      nil ->
        {nil, nil}

      el ->
        tid = XML.text(el)
        parent = XML.attr(el, "parent")

        if tid == "" do
          {nil, nil}
        else
          valid_parent = if is_binary(parent) and parent != "" and parent != tid, do: parent, else: nil
          {tid, valid_parent}
        end
    end
  end

  defp parse_rtt(nil), do: nil

  defp parse_rtt(el) do
    actions =
      el
      |> XML.children()
      |> Enum.flat_map(fn {tag, _attrs, _kids} = child ->
        case XML.strip_prefix(tag) do
          "t" -> [%{op: "insert", pos: parse_int(XML.attr(child, "p"), nil), text: XML.text(child)}]
          "e" -> [%{op: "erase", pos: parse_int(XML.attr(child, "p"), nil), n: parse_int(XML.attr(child, "n"), 1)}]
          "w" -> [%{op: "wait", ms: parse_int(XML.attr(child, "n"), 0)}]
          _ -> []
        end
      end)

    %{
      seq: parse_int(XML.attr(el, "seq"), 0),
      event: XML.attr(el, "event", "edit"),
      actions: actions
    }
  end

  defp parse_retract_target(stanza, retract_el) do
    cond do
      retract_el != nil and XML.attr(retract_el, "id") != nil ->
        XML.attr(retract_el, "id")

      fasten = XML.child(stanza, "apply-to", NS.fastening()) ->
        if XML.child(fasten, "retract", NS.retract_0()) != nil, do: XML.attr(fasten, "id")

      true ->
        nil
    end
  end

  defp parse_reactions(nil), do: nil

  defp parse_reactions(el) do
    %{target_id: XML.attr(el, "id"), emojis: el |> XML.children("reaction") |> Enum.map(&XML.text/1)}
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
    case Integer.parse(String.trim(to_string(str))) do
      {n, _} -> n
      :error -> default
    end
  end
end
