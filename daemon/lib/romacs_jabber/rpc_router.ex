defmodule RomacsJabber.RpcRouter do
  @moduledoc """
  Declarative JSON-RPC 2.0 router.
  Handles global, multi-account, store, and service routes directly, and
  delegates all extension-owned methods automatically through `Extension.Registry`.
  """

  alias RomacsJabber.{EventBus, JID, Store}
  alias RomacsJabber.Account.{Connection, Manager, Session, State}
  alias RomacsJabber.Services.{HttpUpload, LinkPreview, MediaFetch}
  alias RomacsJabber.XMPP.Extension

  @core_methods [
    "accounts.configure",
    "accounts.connect",
    "accounts.disconnect",
    "accounts.status",
    "roster.list",
    "conversations.list",
    "messages.list",
    "messages.mark_read",
    "messages.search",
    "threads.list",
    "threads.create",
    "threads.set_title",
    "upload.file",
    "preview.fetch",
    "media.fetch",
    "history.import",
    "debug.subscribe_xml",
    "debug.xml_tail"
  ]

  @spec core_methods() :: [String.t()]
  def core_methods, do: @core_methods

  @spec dispatch(String.t(), map(), pid(), non_neg_integer() | nil) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t()}
  def dispatch(method, params, client_pid, client_seq \\ nil) do
    case dispatch_with_seq(method, params, client_pid, client_seq) do
      {:ok, result} -> {:ok, result}
      {:error, code, kind, msg} -> {:error, code, kind, msg}
      {:error, :not_connected} -> {:error, -32001, "not_connected", "Account is not connected"}
      {:error, :unknown_account} -> {:error, -32002, "unknown_account", "Unknown account"}
      {:error, :timeout} -> {:error, -32003, "timeout", "XMPP request timed out"}
      {:error, :timeout_unsent} -> {:error, -32003, "timeout", "XMPP request timed out"}
      {:error, :invalid_params} -> {:error, -32602, "invalid_params", "Invalid or missing parameters"}
      {:error, :invalid_proxy} -> {:error, -32602, "invalid_params", "Invalid proxy configuration"}
      {:error, :room_not_joined} -> {:error, -32004, "room_not_joined", "MUC room is not currently joined"}
      {:error, :queue_full} -> {:error, -32005, "queue_full", "Outbound stream queue is full; try again shortly"}
      {:error, :sent_persist_failed} -> {:error, -32006, "sent_persist_failed", "Stanza sent on wire but local persistence failed"}
      {:error, {:unknown_method, m}} -> {:error, -32601, "method_not_found", "Unknown method: #{m}"}
      {:error, reason} -> {:error, -32000, "xmpp_error", format_reason(reason)}
    end
  end

  # Accounts

  defp do_dispatch("accounts.configure", %{"accounts" => accounts}, _pid) when is_list(accounts) do
    with {:ok, list} <- Manager.configure(accounts), do: {:ok, %{accounts: list}}
  end

  defp do_dispatch("accounts.connect", p, _pid), do: {:ok, %{connecting: Manager.connect(p["account"])}}
  defp do_dispatch("accounts.disconnect", p, _pid), do: {:ok, %{disconnected: Manager.disconnect(p["account"])}}
  defp do_dispatch("accounts.status", _p, _pid), do: {:ok, %{accounts: Manager.statuses(), unread: Store.unread_summary()}}

  # Multi-account broadcast helpers for presence.set / csi.set when account omitted

  defp do_dispatch(method, params, _pid) when method in ["presence.set", "csi.set"] do
    targets =
      case params["account"] do
        acc when is_binary(acc) and acc != "" -> [JID.bare(acc)]
        _ -> Manager.list_accounts()
      end

    Enum.each(targets, fn acc ->
      if Manager.exists?(acc), do: Session.rpc(acc, method, params)
    end)

    {:ok, %{ok: true}}
  end

  # Roster & conversations aggregate views

  defp do_dispatch("roster.list", params, _pid) do
    snaps = Manager.snapshots(params["account"])
    unread_map = unread_by_conv()

    contacts = Enum.flat_map(snaps, fn s -> s |> State.contacts_view() |> Enum.map(&attach_unread(&1, unread_map)) end)
    rooms = Enum.flat_map(snaps, fn s -> s |> State.rooms_view() |> Enum.map(&attach_unread(&1, unread_map)) end)
    bookmarks = Enum.flat_map(snaps, fn s -> Enum.map(s.bookmarks.items, &Map.put(&1, :account, s.account)) end)
    pending = Enum.flat_map(snaps, fn s -> s.roster.pending_subscriptions |> Map.values() |> Enum.map(&Map.put(&1, :account, s.account)) end)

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

  defp do_dispatch("conversations.list", params, _pid) do
    snaps = Manager.snapshots(params["account"]) |> Map.new(&{&1.account, &1})
    stored = Store.list_conversations(params["account"])
    {:ok, %{conversations: Enum.map(stored, &enrich_conversation(&1, Map.get(snaps, &1.account)))}}
  end

  # Store-backed message & thread queries

  defp do_dispatch("messages.list", %{"account" => acc, "peer" => peer} = p, _pid) do
    norm = normalize_peer(acc, peer, p["is_muc_pm"] == true)
    res = Store.list_messages(JID.bare(acc), norm, p["before_id"], p["limit"] || 100, p["thread_id"])
    {:ok, Map.merge(res, %{peer: norm, is_muc_pm: String.contains?(norm, "/")})}
  end

  defp do_dispatch("messages.mark_read", %{"account" => acc, "peer" => peer} = p, _pid) do
    bare_acc = JID.bare(acc)
    norm_peer = normalize_peer(bare_acc, peer, p["is_muc_pm"] == true)
    summary = Store.mark_read(bare_acc, norm_peer)
    EventBus.publish("unread.changed", summary)

    if is_binary(p["message_id"]) and p["message_id"] != "" and Manager.exists?(bare_acc) do
      Session.send_displayed(bare_acc, norm_peer, p["type"] || "chat", p["message_id"])
    end

    {:ok, %{unread_total: summary.total, unread: summary}}
  end

  defp do_dispatch("messages.search", %{"query" => q} = p, _pid) do
    {:ok, %{hits: Store.search_messages(q, %{account: p["account"], peer: p["peer"], limit: p["limit"]})}}
  end

  defp do_dispatch("threads.list", %{"account" => acc, "peer" => peer}, _pid) do
    {:ok, %{threads: Store.list_threads(JID.bare(acc), normalize_peer(acc, peer))}}
  end

  defp do_dispatch("threads.create", %{"account" => acc, "peer" => peer} = p, _pid) do
    bare_acc = JID.bare(acc)
    norm_peer = normalize_peer(bare_acc, peer)
    tid = p["thread_id"] || RomacsJabber.XMPP.StanzaBuild.generate_id("thr")
    Store.touch_thread(bare_acc, norm_peer, tid, p["parent_id"])

    thread =
      if is_binary(p["title"]) and p["title"] != "" do
        Store.set_thread_title(bare_acc, norm_peer, tid, p["title"])
      else
        Store.get_thread(bare_acc, norm_peer, tid)
      end

    EventBus.publish("thread.updated", %{thread: thread})
    {:ok, %{thread: thread}}
  end

  defp do_dispatch("threads.set_title", %{"account" => acc, "peer" => peer, "thread_id" => tid, "title" => title}, _pid) do
    thread = Store.set_thread_title(JID.bare(acc), normalize_peer(acc, peer), tid, title)
    EventBus.publish("thread.updated", %{thread: thread})
    {:ok, %{thread: thread}}
  end

  # Services, History Import & Debug

  defp do_dispatch("upload.file", %{"account" => acc, "path" => path} = p, _pid) do
    with_account(acc, fn a -> HttpUpload.upload(a, path, p["content_type"]) end)
  end

  defp do_dispatch("preview.fetch", %{"url" => url}, _pid), do: LinkPreview.fetch(url)
  defp do_dispatch("media.fetch", %{"url" => url} = p, _pid), do: MediaFetch.fetch(url, p["max_bytes"] || 5_242_880)

  defp do_dispatch("history.import", %{"path" => path} = p, _pid) do
    Store.import_emacs_jabber(path, p["account"])
  end

  defp do_dispatch("debug.subscribe_xml", %{"enabled" => enabled?}, pid) do
    EventBus.set_xml_subscription(pid, !!enabled?)
    {:ok, %{ok: true}}
  end

  defp do_dispatch("debug.xml_tail", p, _pid), do: {:ok, %{entries: EventBus.xml_tail(p["limit"] || 50)}}

  # Synchronous wire-accepted message send & edit (1-way DAG: RpcTask -> Session -> Connection -> Store)
  # Committing inside Connection.send_stanza_sync guarantees socket wire order == SQLite commit order
  # and prevents fast inbound receipts from racing ahead of the local insert.

  defp do_dispatch("messages.send", params, _pid) do
    with_account(params["account"], fn acc ->
      with {:ok, %{stanza_xml: xml, record: record}} <- Session.prepare_send(acc, params) do
        commit = fn ->
          {_, saved} = Store.insert_message(record, count_unread: false)
          EventBus.publish("message.received", %{message: saved})
          {:ok, %{message: saved}}
        end

        Connection.send_stanza_sync(acc, xml, commit)
      end
    end)
  end

  defp do_dispatch("messages.correct", params, _pid) do
    with_account(params["account"], fn acc ->
      with {:ok, %{stanza_xml: xml, storage_peer: peer, replace_id: rid, body: body}} <- Session.prepare_edit(acc, params) do
        commit = fn ->
          case Store.apply_edit(acc, peer, rid, body, direction: "out") do
            {:ok, updated} ->
              EventBus.publish("message.updated", %{change: "edit", message: updated})
              {:ok, %{message: updated}}

            _ ->
              {:ok, %{message: %{replaced: rid}}}
          end
        end

        Connection.send_stanza_sync(acc, xml, commit)
      end
    end)
  end

  # Extension-owned RPC dispatch

  defp do_dispatch(method, params, _pid) do
    case Extension.Registry.extension_for_rpc(method) do
      nil -> {:error, {:unknown_method, method}}
      _mod -> with_account(params["account"], fn a -> Session.rpc(a, method, params) end)
    end
  end

  defp dispatch_with_seq("rtt.send", params, client_pid, client_seq) do
    with_account(params["account"], fn a ->
      p2 =
        params
        |> Map.put("_client_id", inspect(client_pid))
        |> then(fn m -> if is_integer(client_seq), do: Map.put(m, "_client_seq", client_seq), else: m end)

      Session.rpc(a, "rtt.send", p2)
    end)
  end

  defp dispatch_with_seq(method, params, client_pid, _client_seq) do
    do_dispatch(method, params, client_pid)
  end

  # Helpers

  defp with_account(acc, fun) when is_binary(acc) do
    bare = JID.bare(acc)
    if Manager.exists?(bare), do: fun.(bare), else: {:error, :unknown_account}
  end

  defp with_account(_, _), do: {:error, -32602, "invalid_params", "Missing account"}

  defp normalize_peer(acc, peer, force_pm \\ false) do
    bare_acc = JID.bare(acc)

    cond do
      not String.contains?(peer, "/") ->
        JID.bare(peer)

      force_pm ->
        peer

      Manager.exists?(bare_acc) and muc_pm_peer?(Session.snapshot(bare_acc), peer) ->
        peer

      Enum.any?(Store.list_conversations(bare_acc), &(&1.peer == peer)) ->
        peer

      true ->
        JID.bare(peer)
    end
  end

  defp muc_pm_peer?(snap, full_jid) do
    bare = JID.bare(full_jid)
    State.room_occupant?(snap, full_jid) or Enum.any?(snap.bookmarks.items, &(&1.jid == bare))
  end

  defp unread_by_conv do
    Store.unread_summary().conversations |> Map.new(fn c -> {{c.account, c.peer}, c} end)
  end

  defp attach_unread(item, unread_map) do
    u = Map.get(unread_map, {item.account, item.jid})
    item |> Map.put(:unread, (u && u.count) || 0) |> Map.put(:mentions, (u && u.mentions) || 0)
  end

  defp enrich_conversation(conv, nil), do: Map.merge(conv, %{name: nil, show: "offline", status: nil, typing: false})

  defp enrich_conversation(conv, snap) do
    typing = Map.has_key?(snap.typing, conv.peer)

    if conv.type == "groupchat" or Map.has_key?(snap.muc.rooms, conv.peer) do
      r = Map.get(snap.muc.rooms, conv.peer)
      bm = Enum.find(snap.bookmarks.items, &(&1.jid == conv.peer))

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
      roster_item = Map.get(snap.roster.items, conv.peer)
      pres = State.best_presence(snap, conv.peer)
      Map.merge(conv, %{name: roster_item && roster_item.name, show: pres.show, status: pres.status, typing: typing})
    end
  end

  defp format_reason(r) when is_binary(r), do: r
  defp format_reason(r), do: inspect(r)
end
