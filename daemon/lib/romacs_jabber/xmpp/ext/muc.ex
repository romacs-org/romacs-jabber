defmodule RomacsJabber.XMPP.Ext.Muc do
  @moduledoc """
  Full XEP-0045 Multi-User Chat, XEP-0249 Direct & Mediated Invitations,
  XEP-0410 MUC Self-Ping, XEP-0004 Room Configuration, Roles/Affiliations & Lists,
  Nick Change, Room Recovery across transient reconnects, and XEP-0425 Retract-by-Occupant.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.{JID, Store}
  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XData, XML}

  @self_ping_interval_ms 120_000
  @muc_state_debounce_ms 250

  @impl true
  def name, do: :muc

  @impl true
  def disco_features(_state), do: [NS.muc(), NS.direct_invite()]

  @impl true
  def rpc_methods do
    [
      "muc.join",
      "muc.leave",
      "muc.nick",
      "muc.subject",
      "muc.participants",
      "muc.invite",
      "muc.kick",
      "muc.ban",
      "muc.set_role",
      "muc.set_affiliation",
      "muc.affiliations_list",
      "muc.config_get",
      "muc.config_set",
      "muc.config_cancel",
      "muc.retract_by_occupant"
    ]
  end

  @impl true
  def on_connect(state) do
    # Rejoin rooms that were active before a non-resumed reconnect, using remembered passwords
    effs =
      state.muc.rooms
      |> Map.values()
      |> Enum.map(fn r ->
        pw = Map.get(state.muc.passwords, r.jid)
        Effect.send_stanza(build_join(r.jid, r.nick || state.jid.local || "user", pw))
      end)

    {state, effs ++ [Effect.schedule(:muc_self_ping, @self_ping_interval_ms)]}
  end

  @impl true
  def on_resume(state) do
    {state, [Effect.schedule(:muc_self_ping, @self_ping_interval_ms)]}
  end

  @impl true
  def handle_timer(:muc_self_ping, state) do
    if state.connection.status == :connected do
      effs =
        state.muc.rooms
        |> Map.values()
        |> Enum.filter(& &1.joined)
        |> Enum.map(&self_ping_effect/1)

      {:handled, state, effs ++ [Effect.schedule(:muc_self_ping, @self_ping_interval_ms)]}
    else
      {:handled, state, []}
    end
  end

  def handle_timer({:muc_state_flush, bare}, state) do
    case Map.get(state.muc.rooms, bare) do
      nil -> {:handled, state, []}
      room -> {:handled, state, [muc_state_event(state.account, room)]}
    end
  end

  def handle_timer(_tag, _state), do: :pass

  @impl true
  def handle_presence(stanza, %{muc: muc, bare_jid: bare, type: "error"}, state) do
    if muc != nil or Map.has_key?(state.muc.rooms, bare) do
      err = RomacsJabber.XMPP.StanzaParse.stanza_error(stanza)
      {:handled, state, [Effect.publish("muc.error", %{account: state.account, room: bare, error: err})]}
    else
      :pass
    end
  end

  def handle_presence(_stanza, %{muc: muc, bare_jid: bare, type: type} = p, state) do
    in_rooms? = Map.has_key?(state.muc.rooms, bare)
    explicitly_left? = not in_rooms? and MapSet.member?(state.muc.left, bare)
    stray_unavailable? = not in_rooms? and type == "unavailable" and muc != nil

    cond do
      explicitly_left? and (muc != nil or type == "unavailable") ->
        {:handled, state, []}

      stray_unavailable? ->
        {:handled, state, []}

      muc != nil or in_rooms? ->
        prev_room = Map.get(state.muc.rooms, bare)
        prev_joined = prev_room != nil and prev_room.joined
        prev_nick = prev_room && prev_room.nick
        {s2, room} = State.apply_muc_presence(state, p)

        unlock_eff =
          if muc && muc.self && "201" in (muc.statuses || []) do
            id = StanzaBuild.generate_id("mucunlock")
            [Effect.send_iq(id, build_unlock_instant(id, bare), {:cb, fn s, _ -> {s, []} end})]
          else
            []
          end

        # Avoid O(N^2) event storms on large rooms: hold intermediate pre-join
        # occupant presences until our own 110/self presence arrives, and debounce
        # steady-state join/part churn while emitting self transitions immediately.
        pub_effs =
          cond do
            room.joined != prev_joined or room.nick != prev_nick ->
              [Effect.cancel_timer({:muc_state_flush, bare}), muc_state_event(s2.account, room)]

            room.joined ->
              [Effect.schedule({:muc_state_flush, bare}, @muc_state_debounce_ms)]

            true ->
              []
          end

        {:handled, s2, unlock_eff ++ pub_effs}

      true ->
        :pass
    end
  end

  defp muc_state_event(account, room) do
    Effect.publish("muc.state", %{
      account: account,
      room: room.jid,
      joined: room.joined,
      nick: room.nick,
      subject: room.subject,
      participants: Map.values(room.participants)
    })
  end

  @impl true
  def handle_message(_stanza, %{kind: :subject, type: "groupchat", peer: room, subject: subject}, state) do
    s2 = State.set_room_subject(state, room, subject)

    effs =
      case Map.get(s2.muc.rooms, room) do
        nil ->
          []

        r ->
          [
            Effect.publish("muc.state", %{
              account: s2.account,
              room: r.jid,
              joined: r.joined,
              nick: r.nick,
              subject: r.subject,
              participants: Map.values(r.participants)
            })
          ]
      end

    {:handled, s2, effs}
  end

  def handle_message(_stanza, %{kind: :invite, invite_room: room} = msg, state) when is_binary(room) do
    eff =
      Effect.publish("muc.invite", %{
        account: state.account,
        from: msg.invite_from || msg.peer,
        room: room,
        reason: msg.invite_reason,
        password: msg.invite_password
      })

    {:handled, state, [eff]}
  end

  def handle_message(_stanza, _parsed, _state), do: :pass

  @impl true
  def handle_rpc("muc.participants", %{"room" => room}, _from, state) do
    r = Map.get(state.muc.rooms, JID.bare(room))
    parts = if r, do: Map.values(r.participants), else: []
    {:reply, {:ok, %{participants: parts, subject: r && r.subject, nick: r && r.nick, joined: (r && r.joined) || false}}, state, []}
  end

  def handle_rpc(method, params, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      do_rpc(method, params, from, state)
    end
  end

  defp do_rpc("muc.join", %{"room" => room} = p, _from, state) do
    bare = JID.bare(room)
    nick = if is_binary(p["nick"]) and p["nick"] != "", do: p["nick"], else: state.jid.local || "user"
    pw = p["password"] || Map.get(state.muc.passwords, bare)
    s2 = State.ensure_room(state, bare, nick, pw)
    {:reply, {:ok, %{ok: true}}, s2, [Effect.send_stanza(build_join(bare, nick, pw))]}
  end

  defp do_rpc("muc.leave", %{"room" => room} = p, _from, state) do
    bare = JID.bare(room)
    nick = get_in(state.muc.rooms, [bare, :nick]) || state.jid.local || "user"
    s2 = State.leave_room(state, bare)

    {:reply, {:ok, %{ok: true}}, s2,
     [
       Effect.send_stanza(build_leave(bare, nick, p["reason"])),
       Effect.publish("muc.state", %{account: s2.account, room: bare, joined: false, participants: []})
     ]}
  end

  defp do_rpc("muc.nick", %{"room" => room, "nick" => new_nick}, _from, state) do
    bare = JID.bare(room)
    {:reply, {:ok, %{ok: true}}, state, [Effect.send_stanza(XML.elem("presence", [{"to", "#{bare}/#{new_nick}"}]))]}
  end

  defp do_rpc("muc.subject", %{"room" => room, "subject" => subj}, _from, state) do
    stanza =
      XML.elem("message", [{"to", JID.bare(room)}, {"type", "groupchat"}, {"id", StanzaBuild.generate_id("subj")}], [
        XML.elem("subject", [], [subj])
      ])

    {:reply, {:ok, %{ok: true}}, state, [Effect.send_stanza(stanza)]}
  end

  defp do_rpc("muc.invite", %{"room" => room, "jid" => jid} = p, _from, state) do
    bare_room = JID.bare(room)
    bare_jid = JID.bare(jid)
    pw = p["password"] || Map.get(state.muc.passwords, bare_room)

    stanza =
      if p["mediated"] == true do
        reason_el = if is_binary(p["reason"]) and p["reason"] != "", do: XML.elem("reason", [], [p["reason"]])
        pw_el = if is_binary(pw) and pw != "", do: XML.elem("password", [], [pw])
        inv = XML.elem("invite", [{"to", bare_jid}], [reason_el])
        XML.elem("message", [{"to", bare_room}, {"id", StanzaBuild.generate_id("minv")}], [XML.elem("x", [{"xmlns", NS.muc_user()}], [inv, pw_el])])
      else
        x = XML.elem("x", [{"xmlns", NS.direct_invite()}, {"jid", bare_room}, {"reason", p["reason"]}, {"password", pw}])
        XML.elem("message", [{"to", bare_jid}, {"id", StanzaBuild.generate_id("inv")}], [x])
      end

    {:reply, {:ok, %{ok: true}}, state, [Effect.send_stanza(stanza)]}
  end

  defp do_rpc("muc.kick", %{"room" => room, "nick" => nick} = p, from, state) do
    send_admin_item(state, JID.bare(room), [{"nick", nick}, {"role", "none"}], p["reason"], from)
  end

  defp do_rpc("muc.ban", %{"room" => room, "jid" => jid} = p, from, state) do
    send_admin_item(state, JID.bare(room), [{"jid", JID.bare(jid)}, {"affiliation", "outcast"}], p["reason"], from)
  end

  defp do_rpc("muc.set_role", %{"room" => room, "nick" => nick, "role" => role} = p, from, state) do
    send_admin_item(state, JID.bare(room), [{"nick", nick}, {"role", role}], p["reason"], from)
  end

  defp do_rpc("muc.set_affiliation", %{"room" => room, "jid" => jid, "affiliation" => aff} = p, from, state) do
    send_admin_item(state, JID.bare(room), [{"jid", JID.bare(jid)}, {"affiliation", aff}], p["reason"], from)
  end

  defp do_rpc("muc.affiliations_list", %{"room" => room, "affiliation" => aff}, from, state) do
    id = StanzaBuild.generate_id("affl")
    req = StanzaBuild.iq("get", id, JID.bare(room), [XML.elem("query", [{"xmlns", NS.muc_admin()}], [XML.elem("item", [{"affiliation", aff}])])])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} ->
            items =
              iq
              |> XML.child("query", NS.muc_admin())
              |> XML.children("item")
              |> Enum.map(fn it ->
                %{jid: XML.attr(it, "jid"), nick: XML.attr(it, "nick"), affiliation: XML.attr(it, "affiliation"), reason: XML.child_text(it, "reason")}
              end)

            {:ok, %{items: items}}

          {:error, reason} ->
            {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  defp do_rpc("muc.config_get", %{"room" => room}, from, state) do
    id = StanzaBuild.generate_id("mcfg")
    req = StanzaBuild.iq("get", id, JID.bare(room), [XML.elem("query", [{"xmlns", NS.muc_owner()}])])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} ->
            form = iq |> XML.child("query", NS.muc_owner()) |> XML.child("x", NS.xdata()) |> XData.parse()
            {:ok, %{room: JID.bare(room), form: form}}

          {:error, reason} ->
            {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  defp do_rpc("muc.config_set", %{"room" => room, "fields" => fields}, from, state) do
    id = StanzaBuild.generate_id("mcfgset")
    req = StanzaBuild.iq("set", id, JID.bare(room), [XML.elem("query", [{"xmlns", NS.muc_owner()}], [XData.build_submit(fields)])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("muc.config_cancel", %{"room" => room}, from, state) do
    id = StanzaBuild.generate_id("mcfgcan")
    req = StanzaBuild.iq("set", id, JID.bare(room), [XML.elem("query", [{"xmlns", NS.muc_owner()}], [XData.build_cancel()])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("muc.retract_by_occupant", %{"room" => room, "occupant" => occ} = p, _from, state) do
    bare = JID.bare(room)
    reason = p["reason"] || "Moderated"
    msgs = Store.list_ids_by_occupant(state.account, bare, occ, p["limit"] || 50)

    effs =
      Enum.flat_map(msgs, fn m ->
        # XEP-0425 moderation targets only the room-assigned stanza-id (server_id).
        target = m.server_id

        if is_binary(target) and target != "" do
          mod_id = StanzaBuild.generate_id("mod")
          mod_iq = StanzaBuild.moderate_iq(mod_id, bare, target, reason)

          cb = fn s, res ->
            case res do
              {:ok, _} ->
                case Store.apply_retract(s.account, bare, target, s.account, reason, moderate: true) do
                  {:ok, updated} -> {s, [Effect.publish("message.updated", %{change: "retract", message: updated})]}
                  _ -> {s, []}
                end

              {:error, _} ->
                {s, []}
            end
          end

          [Effect.send_iq(mod_id, mod_iq, {:cb_with_err, cb})]
        else
          []
        end
      end)

    {:reply, {:ok, %{requested: length(effs)}}, state, effs}
  end

  defp send_admin_item(state, room, attrs, reason, from) do
    id = StanzaBuild.generate_id("madm")
    reason_el = if is_binary(reason) and reason != "", do: XML.elem("reason", [], [reason])
    item = XML.elem("item", attrs, [reason_el])
    req = StanzaBuild.iq("set", id, room, [XML.elem("query", [{"xmlns", NS.muc_admin()}], [item])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp self_ping_effect(room) do
    id = StanzaBuild.generate_id("mping")
    target = "#{room.jid}/#{room.nick}"

    cb = fn s, res ->
      case res do
        {:ok, _} ->
          {s, []}

        {:error, reason} ->
          # XEP-0410: only rejoin if this room/nick is still our active join.
          current = Map.get(s.muc.rooms, room.jid)

          if current != nil and current.joined and current.nick == room.nick and
               is_binary(reason) and
               (String.contains?(reason, "not-acceptable") or String.contains?(reason, "item-not-found")) do
            pw = Map.get(s.muc.passwords, room.jid)
            {s, [Effect.send_stanza(build_join(room.jid, room.nick, pw))]}
          else
            {s, []}
          end
      end
    end

    Effect.send_iq(id, StanzaBuild.ping_iq(id, target), {:cb_with_err, cb})
  end

  defp reply_ok(from, s, {:ok, _}), do: {s, [Effect.reply(from, {:ok, %{ok: true}})]}
  defp reply_ok(from, s, {:error, reason}), do: {s, [Effect.reply(from, {:error, reason})]}

  @spec build_join(String.t(), String.t(), String.t() | nil, non_neg_integer()) :: XML.node_t()
  def build_join(room, nick, password \\ nil, maxstanzas \\ 50) do
    pass_el = if is_binary(password) and password != "", do: XML.elem("password", [], [password])
    hist = XML.elem("history", [{"maxstanzas", Integer.to_string(maxstanzas)}])
    XML.elem("presence", [{"to", "#{room}/#{nick}"}], [XML.elem("x", [{"xmlns", NS.muc()}], [pass_el, hist])])
  end

  defp build_leave(room, nick, reason) do
    status = if is_binary(reason) and reason != "", do: XML.elem("status", [], [reason])
    XML.elem("presence", [{"to", "#{room}/#{nick}"}, {"type", "unavailable"}], [status])
  end

  defp build_unlock_instant(id, room) do
    x = XML.elem("x", [{"xmlns", NS.xdata()}, {"type", "submit"}], [])
    StanzaBuild.iq("set", id, room, [XML.elem("query", [{"xmlns", NS.muc_owner()}], [x])])
  end
end
