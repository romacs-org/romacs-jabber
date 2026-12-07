defmodule RomacsJabber.RpcRouter do
  @moduledoc """
  Dispatches JSON-RPC 2.0 requests defined in PROTOCOL.md to account sessions,
  the SQLite store, and async services.
  """

  alias RomacsJabber.{EventBus, JID, Store}
  alias RomacsJabber.Account.{Manager, Session, State}
  alias RomacsJabber.Services.{HttpUpload, LinkPreview}
  alias RomacsJabber.XMPP.{StanzaBuild, StanzaParse}

  @spec dispatch(String.t(), map(), pid()) :: {:ok, map()} | {:error, integer(), String.t(), String.t()}
  def dispatch(method, params, client_pid) do
    case do_dispatch(method, params, client_pid) do
      {:ok, result} -> {:ok, result}
      {:error, code, kind, msg} -> {:error, code, kind, msg}
      {:error, :not_connected} -> {:error, -32001, "not_connected", "Account is not connected"}
      {:error, :unknown_account} -> {:error, -32002, "unknown_account", "Unknown account"}
      {:error, :timeout} -> {:error, -32003, "timeout", "XMPP request timed out"}
      {:error, reason} -> {:error, -32000, "xmpp_error", format_reason(reason)}
    end
  end

  # Accounts & presence

  defp do_dispatch("accounts.configure", %{"accounts" => accounts}, _pid) when is_list(accounts) do
    with {:ok, list} <- Manager.configure(accounts) do
      {:ok, %{accounts: list}}
    end
  end

  defp do_dispatch("accounts.connect", params, _pid) do
    {:ok, %{connecting: Manager.connect(params["account"])}}
  end

  defp do_dispatch("accounts.disconnect", params, _pid) do
    {:ok, %{disconnected: Manager.disconnect(params["account"])}}
  end

  defp do_dispatch("accounts.status", _params, _pid) do
    {:ok, %{accounts: Manager.statuses(), unread: Store.unread_summary()}}
  end

  defp do_dispatch("presence.set", params, _pid) do
    show = params["show"] || "online"
    status = params["status"]
    priority = params["priority"]

    targets =
      case params["account"] do
        acc when is_binary(acc) and acc != "" -> [JID.bare(acc)]
        _ -> Manager.list_accounts()
      end

    Enum.each(targets, fn acc ->
      if Manager.exists?(acc), do: Session.set_presence(acc, show, status, priority)
    end)

    {:ok, %{ok: true}}
  end

  defp do_dispatch("csi.set", %{"state" => csi_state} = params, _pid) do
    targets =
      case params["account"] do
        acc when is_binary(acc) and acc != "" -> [JID.bare(acc)]
        _ -> Manager.list_accounts()
      end

    Enum.each(targets, fn acc ->
      if Manager.exists?(acc), do: Session.send_csi(acc, csi_state)
    end)

    {:ok, %{ok: true}}
  end

  # Roster & conversations

  defp do_dispatch("roster.list", params, _pid) do
    snaps = Manager.snapshots(params["account"])
    unread_map = unread_by_conv()

    contacts =
      Enum.flat_map(snaps, fn snap ->
        snap
        |> State.contacts_view()
        |> Enum.map(&attach_unread(&1, unread_map))
      end)

    rooms =
      Enum.flat_map(snaps, fn snap ->
        snap
        |> State.rooms_view()
        |> Enum.map(&attach_unread(&1, unread_map))
      end)

    bookmarks =
      Enum.flat_map(snaps, fn snap ->
        Enum.map(snap.bookmarks, &Map.put(&1, :account, snap.account))
      end)

    pending =
      Enum.flat_map(snaps, fn snap ->
        snap.pending_subscriptions
        |> Map.values()
        |> Enum.map(&Map.put(&1, :account, snap.account))
      end)

    {:ok,
     %{
       accounts: Enum.map(snaps, &State.status_summary/1),
       contacts: contacts,
       rooms: rooms,
       bookmarks: bookmarks,
       pending_subscriptions: pending,
       unread: Store.unread_summary()
     }}
  end

  defp do_dispatch("roster.add", %{"account" => acc, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.roster_add(a, jid, p["name"], p["groups"] || []) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("roster.rename", %{"account" => acc, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.roster_add(a, jid, p["name"], p["groups"] || []) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("roster.remove", %{"account" => acc, "jid" => jid}, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.roster_remove(a, jid) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("roster.subscription", %{"account" => acc, "jid" => jid, "action" => action}, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.roster_subscription(a, jid, action) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("conversations.list", params, _pid) do
    snaps = Manager.snapshots(params["account"]) |> Map.new(&{&1.account, &1})
    stored = Store.list_conversations(params["account"])

    enriched =
      Enum.map(stored, fn conv ->
        snap = Map.get(snaps, conv.account)
        enrich_conversation(conv, snap)
      end)

    {:ok, %{conversations: enriched}}
  end

  # Messages

  defp do_dispatch("messages.list", %{"account" => acc, "peer" => peer} = p, _pid) do
    {:ok, Store.list_messages(JID.bare(acc), JID.bare(peer), p["before_id"], p["limit"] || 100)}
  end

  defp do_dispatch("messages.send", %{"account" => acc, "peer" => peer, "body" => body} = p, _pid) do
    with_account(acc, fn a ->
      opts = %{
        peer: JID.bare(peer),
        type: p["type"] || "chat",
        body: body,
        reply_to_id: p["reply_to_id"],
        reply_to_jid: p["reply_to_jid"],
        thread_id: p["thread_id"],
        oob_url: p["oob_url"],
        oob_desc: p["oob_desc"]
      }

      with {:ok, msg} <- Session.send_message(a, opts) do
        {:ok, %{message: msg}}
      end
    end)
  end

  defp do_dispatch("messages.correct", %{"account" => acc, "peer" => peer, "replace_id" => rid, "body" => body} = p, _pid) do
    with_account(acc, fn a ->
      opts = %{peer: JID.bare(peer), type: p["type"] || "chat", replace_id: rid, body: body}

      with {:ok, msg} <- Session.send_correction(a, opts) do
        {:ok, %{message: msg}}
      end
    end)
  end

  defp do_dispatch("messages.react", %{"account" => acc, "peer" => peer, "target_id" => tid, "emojis" => emojis} = p, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.send_reaction(a, JID.bare(peer), p["type"] || "chat", tid, emojis) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("messages.retract", %{"account" => acc, "peer" => peer, "target_id" => tid} = p, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.send_retract(a, JID.bare(peer), p["type"] || "chat", tid, p["reason"]) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("messages.mark_read", %{"account" => acc, "peer" => peer} = p, _pid) do
    bare_acc = JID.bare(acc)
    bare_peer = JID.bare(peer)
    summary = Store.mark_read(bare_acc, bare_peer)
    EventBus.publish("unread.changed", summary)

    if is_binary(p["message_id"]) and p["message_id"] != "" and Manager.exists?(bare_acc) do
      Session.send_displayed(bare_acc, bare_peer, p["type"] || "chat", p["message_id"])
    end

    {:ok, %{unread_total: summary.total, unread: summary}}
  end

  defp do_dispatch("messages.search", %{"query" => q} = p, _pid) do
    opts = %{account: p["account"], peer: p["peer"], limit: p["limit"]}
    {:ok, %{hits: Store.search_messages(q, opts)}}
  end

  defp do_dispatch("chatstate.send", %{"account" => acc, "peer" => peer, "state" => cs} = p, _pid) do
    with_account(acc, fn a ->
      :ok = Session.send_chatstate(a, JID.bare(peer), p["type"] || "chat", cs)
      {:ok, %{ok: true}}
    end)
  end

  defp do_dispatch("mam.sync", %{"account" => acc} = p, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.mam_sync(a, p["peer"], p["max"] || 50) do
        {:ok, %{started: true}}
      end
    end)
  end

  # MUC & Bookmarks

  defp do_dispatch("muc.join", %{"account" => acc, "room" => room} = p, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.muc_join(a, room, p["nick"], p["password"]) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("muc.leave", %{"account" => acc, "room" => room} = p, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.muc_leave(a, room, p["reason"]) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("muc.subject", %{"account" => acc, "room" => room, "subject" => subj}, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.muc_subject(a, room, subj) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("muc.participants", %{"account" => acc, "room" => room}, _pid) do
    with_account(acc, fn a ->
      snap = Session.snapshot(a)
      r = Map.get(snap.rooms, JID.bare(room))
      parts = if r, do: Map.values(r.participants), else: []
      {:ok, %{participants: parts, subject: r && r.subject, joined: (r && r.joined) || false}}
    end)
  end

  defp do_dispatch("muc.invite", %{"account" => acc, "room" => room, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      with :ok <- Session.muc_invite(a, room, jid, p["reason"]) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("muc.kick", %{"account" => acc, "room" => room, "nick" => nick} = p, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.muc_kick(a, room, nick, p["reason"]) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("muc.ban", %{"account" => acc, "room" => room, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.muc_ban(a, room, jid, p["reason"]) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("bookmarks.list", %{"account" => acc}, _pid) do
    with_account(acc, fn a ->
      {:ok, %{bookmarks: Session.snapshot(a).bookmarks}}
    end)
  end

  defp do_dispatch("bookmarks.set", %{"account" => acc, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      bm = %{jid: JID.bare(jid), name: p["name"], nick: p["nick"], autojoin: p["autojoin"] != false, password: p["password"]}

      with {:ok, _} <- Session.bookmark_set(a, bm) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("bookmarks.remove", %{"account" => acc, "jid" => jid}, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.bookmark_remove(a, jid) do
        {:ok, %{ok: true}}
      end
    end)
  end

  # Uploads, Blocking, Disco, vCard, Previews, Debug

  defp do_dispatch("upload.file", %{"account" => acc, "path" => path} = p, _pid) do
    with_account(acc, fn a ->
      HttpUpload.upload(a, path, p["content_type"])
    end)
  end

  defp do_dispatch("blocking.list", %{"account" => acc}, _pid) do
    with_account(acc, fn a ->
      {:ok, %{blocked: Session.snapshot(a).blocked}}
    end)
  end

  defp do_dispatch("blocking.block", %{"account" => acc, "jid" => jid}, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.block_jid(a, jid) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("blocking.unblock", %{"account" => acc, "jid" => jid}, _pid) do
    with_account(acc, fn a ->
      with {:ok, _} <- Session.unblock_jid(a, jid) do
        {:ok, %{ok: true}}
      end
    end)
  end

  defp do_dispatch("disco.info", %{"account" => acc, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      id = StanzaBuild.generate_id("di")

      with {:ok, iq} <- Session.request_iq(a, StanzaBuild.disco_info_get(id, jid, p["node"])) do
        {:ok, StanzaParse.disco_info(iq)}
      end
    end)
  end

  defp do_dispatch("disco.items", %{"account" => acc, "jid" => jid} = p, _pid) do
    with_account(acc, fn a ->
      id = StanzaBuild.generate_id("dit")

      with {:ok, iq} <- Session.request_iq(a, StanzaBuild.disco_items_get(id, jid, p["node"])) do
        {:ok, %{items: StanzaParse.disco_items(iq)}}
      end
    end)
  end

  defp do_dispatch("vcard.get", %{"account" => acc, "jid" => jid}, _pid) do
    with_account(acc, fn a ->
      id = StanzaBuild.generate_id("vc")

      with {:ok, iq} <- Session.request_iq(a, StanzaBuild.vcard_get(id, jid)) do
        {:ok, %{vcard: StanzaParse.vcard(iq)}}
      end
    end)
  end

  defp do_dispatch("preview.fetch", %{"url" => url}, _pid) do
    LinkPreview.fetch(url)
  end

  defp do_dispatch("debug.subscribe_xml", %{"enabled" => enabled?}, pid) do
    EventBus.set_xml_subscription(pid, !!enabled?)
    {:ok, %{ok: true}}
  end

  defp do_dispatch("debug.xml_tail", params, _pid) do
    {:ok, %{entries: EventBus.xml_tail(params["limit"] || 50)}}
  end

  defp do_dispatch(method, _params, _pid) do
    {:error, -32601, "method_not_found", "Unknown method: #{method}"}
  end

  defp with_account(acc, fun) when is_binary(acc) do
    bare = JID.bare(acc)
    if Manager.exists?(bare), do: fun.(bare), else: {:error, :unknown_account}
  end

  defp with_account(_, _), do: {:error, -32602, "invalid_params", "Missing account"}

  defp unread_by_conv do
    Store.unread_summary().conversations
    |> Map.new(fn c -> {{c.account, c.peer}, c} end)
  end

  defp attach_unread(item, unread_map) do
    u = Map.get(unread_map, {item.account, item.jid})
    item |> Map.put(:unread, (u && u.count) || 0) |> Map.put(:mentions, (u && u.mentions) || 0)
  end

  defp enrich_conversation(conv, nil), do: Map.merge(conv, %{name: nil, show: "offline", status: nil, typing: false})

  defp enrich_conversation(conv, snap) do
    typing = Map.has_key?(snap.typing, conv.peer)

    if conv.type == "groupchat" or Map.has_key?(snap.rooms, conv.peer) do
      r = Map.get(snap.rooms, conv.peer)
      bm = Enum.find(snap.bookmarks, &(&1.jid == conv.peer))

      Map.merge(conv, %{
        type: "groupchat",
        name: (bm && bm.name) || nil,
        joined: (r && r.joined) || false,
        subject: r && r.subject,
        participant_count: (r && map_size(r.participants)) || 0,
        show: if(r && r.joined, do: "online", else: "offline"),
        status: r && r.subject,
        typing: typing
      })
    else
      roster_item = Map.get(snap.roster, conv.peer)
      pres = State.best_presence(snap, conv.peer)

      Map.merge(conv, %{
        name: roster_item && roster_item.name,
        show: pres.show,
        status: pres.status,
        typing: typing
      })
    end
  end

  defp format_reason(r) when is_binary(r), do: r
  defp format_reason(r), do: inspect(r)
end
