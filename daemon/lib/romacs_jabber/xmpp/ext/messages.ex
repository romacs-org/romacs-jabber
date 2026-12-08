defmodule RomacsJabber.XMPP.Ext.Messages do
  @moduledoc """
  Core messaging extension: 1:1, groupchat, and MUC private messages, XEP-0280
  Carbons, XEP-0184 receipts, XEP-0333 displayed markers, XEP-0308 corrections,
  XEP-0444 reactions, XEP-0424/0425 retractions/moderation, XEP-0461 replies,
  XEP-0085 chatstates, XEP-0201 threads, and XEP-0301 In-Band Real-Time Text.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.{JID, Store}
  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XML}
  alias RomacsJabber.XMPP.Ext.Mam

  @impl true
  def name, do: :messages

  @impl true
  def disco_features(_state) do
    [
      NS.chatstates(),
      NS.receipts(),
      NS.chat_markers(),
      NS.carbons(),
      NS.lmc(),
      NS.reactions(),
      NS.retract(),
      NS.reply(),
      NS.oob(),
      NS.rtt()
    ]
  end

  @impl true
  def rpc_methods do
    [
      "messages.send",
      "messages.correct",
      "messages.react",
      "messages.retract",
      "chatstate.send",
      "rtt.send"
    ]
  end

  @impl true
  def on_connect(state) do
    id = StanzaBuild.generate_id("carb")
    {state, [Effect.send_iq(id, StanzaBuild.carbons_enable(id), {:cb, fn s, _ -> {s, []} end})]}
  end

  @impl true
  def handle_message(_stanza, %{is_mam: true} = msg, state) do
    # XEP-0313 §5: reject unsolicited/forged MAM results not matching an active query.
    if Mam.valid_result?(state, msg) do
      dispatch_parsed_message(msg, state)
    else
      {:handled, state, []}
    end
  end

  def handle_message(_stanza, parsed, state) when is_map(parsed) do
    dispatch_parsed_message(parsed, state)
  end

  def handle_message(_stanza, _parsed, _state), do: :pass

  defp dispatch_parsed_message(%{kind: :body, replace_id: rid} = msg, state) when is_binary(rid) do
    opts =
      if msg.type == "groupchat" do
        [sender_nick: msg.sender_nick, occupant_id: msg.occupant_id]
      else
        [direction: msg.direction]
      end

    case Store.apply_edit(msg.account, msg.peer, rid, msg.body, opts) do
      {:ok, updated} ->
        {:handled, state, [Effect.publish("message.updated", %{change: "edit", message: updated})]}

      {:error, :sender_mismatch} ->
        {:handled, state, []}

      :not_found ->
        store_and_emit(state, msg)
    end
  end

  defp dispatch_parsed_message(%{kind: :body} = msg, state) do
    # Clear any active RTT preview for this peer once the full body arrives
    s2 = %{state | rtt: Map.delete(state.rtt, msg.peer)}
    store_and_emit(s2, msg)
  end

  defp dispatch_parsed_message(%{kind: :receipt, receipt_id: rid} = msg, state) do
    effs =
      case Store.mark_delivered(msg.account, msg.peer, rid) do
        {:ok, updated} -> [Effect.publish("message.updated", %{change: "delivered", message: updated})]
        _ -> []
      end

    {:handled, state, effs}
  end

  defp dispatch_parsed_message(%{kind: :displayed, displayed_id: did} = msg, state) do
    effs =
      case Store.mark_displayed(msg.account, msg.peer, did) do
        {:ok, updated} -> [Effect.publish("message.updated", %{change: "displayed", message: updated})]
        _ -> []
      end

    {:handled, state, effs}
  end

  defp dispatch_parsed_message(%{kind: :reactions, reactions: %{target_id: tid, emojis: emojis}} = msg, state) do
    sender = if msg.type == "groupchat", do: msg.occupant_id || msg.sender_nick || msg.peer, else: msg.peer

    effs =
      case Store.set_reactions(msg.account, msg.peer, tid, sender, emojis, msg.timestamp) do
        {:ok, updated} -> [Effect.publish("message.updated", %{change: "reactions", message: updated})]
        _ -> []
      end

    {:handled, state, effs}
  end

  defp dispatch_parsed_message(%{kind: :retract, retract_id: tid} = msg, state) when is_binary(tid) do
    # XEP-0425 moderation is ONLY valid when sent by the bare room service itself.
    is_room_moderation? = msg.type == "groupchat" and msg.from == msg.peer

    opts =
      cond do
        is_room_moderation? -> [moderate: true]
        msg.type == "groupchat" -> [sender_nick: msg.sender_nick, occupant_id: msg.occupant_id]
        true -> [direction: msg.direction]
      end

    effs =
      case Store.apply_retract(msg.account, msg.peer, tid, msg.sender_nick || msg.peer, nil, opts) do
        {:ok, updated} -> [Effect.publish("message.updated", %{change: "retract", message: updated})]
        _ -> []
      end

    {:handled, state, effs}
  end

  defp dispatch_parsed_message(%{kind: :chatstate, chatstate: cs} = msg, state) do
    s2 = State.set_typing(state, msg.peer, msg.sender_nick, cs)

    eff =
      Effect.publish("chatstate.changed", %{
        account: msg.account,
        peer: msg.peer,
        nick: msg.sender_nick,
        thread_id: msg.thread_id,
        state: cs
      })

    {:handled, s2, [eff]}
  end

  defp dispatch_parsed_message(%{kind: :rtt, rtt: rtt} = msg, state) when is_map(rtt) do
    {text, s2} = apply_rtt_event(state, msg.peer, rtt)

    eff =
      Effect.publish("rtt.updated", %{
        account: msg.account,
        peer: msg.peer,
        nick: msg.sender_nick,
        event: rtt.event,
        text: text
      })

    {:handled, s2, [eff]}
  end

  defp dispatch_parsed_message(_parsed, _state), do: :pass

  @impl true
  def handle_rpc(method, params, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      do_rpc(method, params, from, state)
    end
  end

  @doc false
  def prepare_send(%{"peer" => raw_peer, "body" => body} = p, state)
      when is_binary(raw_peer) and is_binary(body) do
    type = p["type"] || "chat"

    with {:ok, wire_to, storage_peer} <- resolve_target(state, raw_peer, type, p["is_muc_pm"] == true) do
      id = StanzaBuild.generate_id("msg")
      record = build_outbound_record(state, storage_peer, type, id, body, p)
      stanza = build_stanza_from_record(record, wire_to, p)
      {:ok, %{stanza: stanza, stanza_xml: XML.encode(stanza), record: record}}
    end
  end

  def prepare_send(_, _state), do: {:error, :invalid_params}

  @doc false
  def prepare_edit(%{"peer" => raw_peer, "replace_id" => rid, "body" => body} = p, state)
      when is_binary(raw_peer) and is_binary(rid) and is_binary(body) do
    type = p["type"] || "chat"

    with {:ok, wire_to, storage_peer} <- resolve_target(state, raw_peer, type, p["is_muc_pm"] == true) do
      id = StanzaBuild.generate_id("edit")

      stanza =
        StanzaBuild.message(%{
          id: id,
          to: wire_to,
          type: type,
          body: body,
          replace_id: rid,
          thread_id: p["thread_id"],
          markable: false
        })

      {:ok, %{stanza: stanza, stanza_xml: XML.encode(stanza), to: wire_to, storage_peer: storage_peer, replace_id: rid, body: body}}
    end
  end

  def prepare_edit(_, _state), do: {:error, :invalid_params}

  defp do_rpc("messages.send", params, _from, state) do
    case prepare_send(params, state) do
      {:ok, %{stanza: stanza, record: record}} ->
        {_, saved} = Store.insert_message(record, count_unread: false)
        {:reply, {:ok, %{message: saved}}, state, [Effect.send_stanza(stanza), Effect.publish("message.received", %{message: saved})]}

      {:error, reason} ->
        {:reply, {:error, reason}, state, []}
    end
  end

  defp do_rpc("messages.correct", params, _from, state) do
    case prepare_edit(params, state) do
      {:ok, %{stanza: stanza, storage_peer: peer, replace_id: rid, body: body}} ->
        case Store.apply_edit(state.account, peer, rid, body, direction: "out") do
          {:ok, updated} ->
            {:reply, {:ok, %{message: updated}}, state,
             [Effect.send_stanza(stanza), Effect.publish("message.updated", %{change: "edit", message: updated})]}

          _ ->
            {:reply, {:ok, %{message: %{replaced: rid}}}, state, [Effect.send_stanza(stanza)]}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state, []}
    end
  end

  defp do_rpc("messages.react", %{"peer" => raw_peer, "target_id" => tid, "emojis" => emojis} = p, _from, state) do
    type = p["type"] || "chat"

    case resolve_target(state, raw_peer, type, p["is_muc_pm"] == true) do
      {:error, reason} ->
        {:reply, {:error, reason}, state, []}

      {:ok, wire_to, storage_peer} ->
        stanza = StanzaBuild.reaction_message(wire_to, type, tid, emojis)

        sender =
          if type == "groupchat" do
            get_in(state.muc.rooms, [storage_peer, :nick]) || state.account
          else
            state.account
          end

        effs =
          case Store.set_reactions(state.account, storage_peer, tid, sender, emojis) do
            {:ok, updated} -> [Effect.send_stanza(stanza), Effect.publish("message.updated", %{change: "reactions", message: updated})]
            _ -> [Effect.send_stanza(stanza)]
          end

        {:reply, {:ok, %{ok: true}}, state, effs}
    end
  end

  defp do_rpc("messages.retract", %{"peer" => raw_peer, "target_id" => tid} = p, from, state) do
    type = p["type"] || "chat"

    case resolve_target(state, raw_peer, type, p["is_muc_pm"] == true) do
      {:error, reason} ->
        {:reply, {:error, reason}, state, []}

      {:ok, wire_to, storage_peer} ->
        reason = p["reason"]

        if type == "groupchat" and p["moderate"] == true do
          # XEP-0425 moderation: explicit action; only mark retracted locally after server IQ succeeds.
          mod_id = StanzaBuild.generate_id("mod")
          req = StanzaBuild.moderate_iq(mod_id, wire_to, tid, reason)

          cb = fn s, res ->
            case res do
              {:ok, _} ->
                effs =
                  case Store.apply_retract(s.account, storage_peer, tid, s.account, reason, moderate: true) do
                    {:ok, updated} -> [Effect.publish("message.updated", %{change: "retract", message: updated})]
                    _ -> []
                  end

                {s, effs ++ [Effect.reply(from, {:ok, %{ok: true}})]}

              {:error, err} ->
                {s, [Effect.reply(from, {:error, err})]}
            end
          end

          {:noreply, state, [Effect.send_iq(mod_id, req, {:cb_with_err, cb})]}
        else
          stanza = StanzaBuild.retract_message(wire_to, type, tid, reason)

          effs =
            case Store.apply_retract(state.account, storage_peer, tid, state.account, reason, direction: "out") do
              {:ok, updated} -> [Effect.send_stanza(stanza), Effect.publish("message.updated", %{change: "retract", message: updated})]
              _ -> [Effect.send_stanza(stanza)]
            end

          {:reply, {:ok, %{ok: true}}, state, effs}
        end
    end
  end

  defp do_rpc("chatstate.send", %{"peer" => raw_peer, "state" => cs} = p, _from, state) do
    type = p["type"] || "chat"

    case resolve_target(state, raw_peer, type, p["is_muc_pm"] == true) do
      {:ok, wire_to, _storage_peer} ->
        {:reply, {:ok, %{ok: true}}, state, [Effect.send_stanza(StanzaBuild.chatstate(wire_to, type, cs, p["thread_id"]))]}

      {:error, reason} ->
        {:reply, {:error, reason}, state, []}
    end
  end

  defp do_rpc("rtt.send", %{"peer" => raw_peer} = p, _from, state) do
    type = p["type"] || "chat"

    case resolve_target(state, raw_peer, type, p["is_muc_pm"] == true) do
      {:ok, wire_to, storage_peer} ->
        handle_rtt_send(state, wire_to, storage_peer, type, p)

      {:error, reason} ->
        {:reply, {:error, reason}, state, []}
    end
  end

  defp do_rpc(_method, _params, _from, state) do
    {:reply, {:error, :invalid_params}, state, []}
  end

  defp handle_rtt_send(state, wire_to, storage_peer, type, p) do
    client_id = p["_client_id"] || :direct
    client_seq = p["_client_seq"]
    sender_key = {client_id, to_string(p["rtt_session"] || "default")}
    seq = p["seq"] || 0
    event = p["event"] || "reset"
    peers = Map.get(state.extensions, :out_rtt_seq, %{})
    entry = Map.get(peers, storage_peer, %{active: nil, seqs: %{}, client_seqs: %{}})
    prev_seq = Map.get(entry.seqs, sender_key, -1)
    prev_cseq = Map.get(Map.get(entry, :client_seqs, %{}), client_id, -1)

    stale_composer? = is_integer(seq) and seq <= prev_seq
    stale_client? = is_integer(client_seq) and client_seq <= prev_cseq

    if stale_composer? or stale_client? do
      {:reply, {:ok, %{ok: true, dropped: true}}, state, []}
    else
      {next_active, emit?} = rtt_transition(entry.active, sender_key, event)
      next_seqs = put_capped_rtt_seq(entry.seqs, sender_key, seq, next_active)

      next_cseqs =
        if emit? and is_integer(client_seq),
          do: put_capped_rtt_seq(Map.get(entry, :client_seqs, %{}), client_id, client_seq, client_id),
          else: Map.get(entry, :client_seqs, %{})

      next_peers = Map.put(peers, storage_peer, %{active: next_active, seqs: next_seqs, client_seqs: next_cseqs})
      next_state = %{state | extensions: Map.put(state.extensions, :out_rtt_seq, next_peers)}

      effs =
        if emit? do
          actions = if is_binary(p["text"]) and p["text"] != "", do: [{:insert, nil, p["text"]}], else: []
          [Effect.send_stanza(StanzaBuild.rtt_message(wire_to, type, %{seq: seq, event: event, actions: actions}))]
        else
          []
        end

      {:reply, {:ok, %{ok: true}}, next_state, effs}
    end
  end

  defp rtt_transition(active, sender_key, "cancel") do
    if is_nil(active) or active == sender_key, do: {nil, true}, else: {active, false}
  end

  defp rtt_transition(_active, sender_key, _event), do: {sender_key, true}

  defp put_capped_rtt_seq(seqs, key, val, active) do
    updated = Map.put(seqs, key, val)

    if map_size(updated) <= 16 do
      updated
    else
      drop_key = updated |> Map.keys() |> Enum.find(&(&1 != key and &1 != active))
      if drop_key, do: Map.delete(updated, drop_key), else: updated
    end
  end

  # Helpers

  defp build_outbound_record(state, to, type, id, body, p) do
    own_nick =
      if type == "groupchat" do
        get_in(state.muc.rooms, [to, :nick]) || state.jid.local
      else
        state.jid.local
      end

    %{
      account: state.account,
      peer: to,
      type: type,
      direction: "out",
      sender_nick: own_nick,
      stanza_id: id,
      origin_id: id,
      body: body,
      timestamp: System.system_time(:second),
      thread_id: p["thread_id"],
      thread_parent_id: p["thread_parent_id"],
      reply_to_id: p["reply_to_id"],
      reply_to_jid: p["reply_to_jid"],
      oob: if(p["oob_url"], do: [%{url: p["oob_url"], desc: p["oob_desc"]}], else: [])
    }
  end

  defp build_stanza_from_record(r, wire_to, p) do
    StanzaBuild.message(%{
      id: r.stanza_id,
      to: wire_to,
      type: r.type,
      body: r.body,
      subject: p["subject"],
      reply_to_id: r.reply_to_id,
      reply_to_jid: r.reply_to_jid,
      thread_id: r.thread_id,
      thread_parent_id: r.thread_parent_id,
      oob_url: p["oob_url"],
      oob_desc: p["oob_desc"]
    })
  end

  # Returns {:ok, wire_to, storage_peer}: normal full-JID 1:1 sends keep their
  # resource on the wire while storing under the bare JID so receipts/replies align.
  defp resolve_target(state, raw_peer, "chat", is_muc_pm?) do
    bare = JID.bare(raw_peer)
    res = JID.resource(raw_peer)
    room = Map.get(state.muc.rooms, bare)
    bookmarked_room? = Enum.any?(state.bookmarks.items, &(&1.jid == bare))

    cond do
      is_binary(res) and res != "" and (room != nil or is_muc_pm? or bookmarked_room?) ->
        if room != nil and room.joined do
          {:ok, raw_peer, raw_peer}
        else
          {:error, :room_not_joined}
        end

      is_binary(res) and res != "" ->
        {:ok, raw_peer, bare}

      true ->
        {:ok, bare, bare}
    end
  end

  defp resolve_target(_state, raw_peer, _type, _is_muc_pm?) do
    bare = JID.bare(raw_peer)
    {:ok, bare, bare}
  end

  defp store_and_emit(state, msg) do
    own_room_nick = get_in(state.muc.rooms, [msg.peer, :nick])

    msg =
      if msg.type == "groupchat" and own_room_nick != nil and msg.sender_nick == own_room_nick do
        %{msg | direction: "out"}
      else
        msg
      end

    is_history = msg.is_mam or (msg.type == "groupchat" and msg[:is_delayed] == true)
    count_unread = msg.direction == "in" and not is_history
    mention? = msg.type == "groupchat" and is_binary(own_room_nick) and literal_mention?(msg.body || "", own_room_nick)
    s2 = if msg.is_mam, do: Mam.bump_fetched(state, msg[:mam_query_id]), else: state

    case Store.insert_message(msg, count_unread: count_unread, mention: mention?) do
      {:inserted, saved} ->
        effs =
          []
          |> maybe_append(not is_history, Effect.publish("message.received", %{message: saved}))
          |> maybe_append(count_unread, Effect.publish("unread.changed", Store.unread_summary()))
          |> maybe_append(should_ack_receipt?(msg), Effect.send_stanza(StanzaBuild.receipt_ack(msg.from, msg.stanza_id)))

        {:handled, s2, effs}

      {:duplicate, _saved} ->
        {:handled, s2, []}
    end
  end

  defp literal_mention?(body, nick) do
    esc = Regex.escape(nick)
    Regex.match?(~r/(?:^|[^\p{L}\p{N}_])#{esc}(?:$|[^\p{L}\p{N}_])/u, body)
  end

  defp should_ack_receipt?(%{receipt_request: true, direction: "in", is_mam: false, is_carbon: false, stanza_id: id, from: from})
       when is_binary(id) and from != "",
       do: true

  defp should_ack_receipt?(_), do: false

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list

  # Pure XEP-0301 RTT state application

  defp apply_rtt_event(state, peer, %{event: "cancel"}) do
    {nil, %{state | rtt: Map.delete(state.rtt, peer)}}
  end

  defp apply_rtt_event(state, peer, %{event: ev, seq: seq, actions: actions}) when ev in ["new", "reset"] do
    text = apply_rtt_actions("", actions)
    {text, %{state | rtt: Map.put(state.rtt, peer, %{seq: seq, text: text})}}
  end

  defp apply_rtt_event(state, peer, %{seq: seq, actions: actions}) do
    case Map.get(state.rtt, peer) do
      %{seq: prev_seq, text: prev_text} when seq == prev_seq + 1 ->
        text = apply_rtt_actions(prev_text, actions)
        {text, %{state | rtt: Map.put(state.rtt, peer, %{seq: seq, text: text})}}

      _ ->
        {nil, state}
    end
  end

  defp apply_rtt_actions(text, actions) do
    Enum.reduce(actions, text, fn
      %{op: "insert", pos: nil, text: ins}, acc ->
        acc <> ins

      %{op: "insert", pos: pos, text: ins}, acc ->
        graphemes = String.graphemes(acc)
        {head, tail} = Enum.split(graphemes, max(pos, 0))
        Enum.join(head) <> ins <> Enum.join(tail)

      %{op: "erase", pos: pos, n: n}, acc ->
        graphemes = String.graphemes(acc)
        len = length(graphemes)
        end_pos = min(pos || len, len)
        start_pos = max(end_pos - max(n || 1, 0), 0)
        Enum.join(Enum.take(graphemes, start_pos) ++ Enum.drop(graphemes, end_pos))

      _, acc ->
        acc
    end)
  end
end
