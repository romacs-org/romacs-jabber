defmodule RomacsJabber.Store do
  @moduledoc """
  Single-writer SQLite WAL + FTS5 GenServer delegating to focused query modules.
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias RomacsJabber.Store.{Conversations, Importer, Media, Messages, Schema, Threads}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def db_path, do: GenServer.call(__MODULE__, :db_path)

  # Messages
  def insert_message(msg, opts \\ [], call_timeout \\ 15_000), do: GenServer.call(__MODULE__, {:insert_message, msg, opts}, call_timeout)
  def apply_edit(acc, peer, tid, body, opts \\ [], call_timeout \\ 15_000), do: GenServer.call(__MODULE__, {:apply_edit, acc, peer, tid, body, opts}, call_timeout)
  def apply_retract(acc, peer, tid, by, reason, opts \\ []), do: GenServer.call(__MODULE__, {:apply_retract, acc, peer, tid, by, reason, opts})
  def list_ids_by_occupant(acc, peer, occ, lim \\ 50), do: GenServer.call(__MODULE__, {:list_ids_by_occupant, acc, peer, occ, lim})
  def mark_delivered(acc, peer, tid), do: GenServer.call(__MODULE__, {:mark_delivered, acc, peer, tid})
  def mark_displayed(acc, peer, tid), do: GenServer.call(__MODULE__, {:mark_displayed, acc, peer, tid})
  def set_reactions(acc, peer, tid, sender, emojis, ts \\ nil), do: GenServer.call(__MODULE__, {:set_reactions, acc, peer, tid, sender, emojis, ts})
  def list_messages(acc, peer, before_id \\ nil, limit \\ 100, thread_id \\ nil), do: GenServer.call(__MODULE__, {:list_messages, acc, peer, before_id, limit, thread_id})
  def search_messages(query, opts \\ %{}), do: GenServer.call(__MODULE__, {:search_messages, query, opts})

  # Threads
  def touch_thread(acc, peer, tid, parent_id \\ nil, ts \\ nil), do: GenServer.call(__MODULE__, {:touch_thread, acc, peer, tid, parent_id, ts})
  def set_thread_title(acc, peer, tid, title), do: GenServer.call(__MODULE__, {:set_thread_title, acc, peer, tid, title})
  def list_threads(acc, peer), do: GenServer.call(__MODULE__, {:list_threads, acc, peer})
  def get_thread(acc, peer, tid), do: GenServer.call(__MODULE__, {:get_thread, acc, peer, tid})

  # Conversations & MAM
  def list_conversations(acc \\ nil), do: GenServer.call(__MODULE__, {:list_conversations, acc})
  def mark_read(acc, peer), do: GenServer.call(__MODULE__, {:mark_read, acc, peer})
  def unread_summary, do: GenServer.call(__MODULE__, :unread_summary)
  def get_mam_cursor(acc, archive), do: GenServer.call(__MODULE__, {:get_mam_cursor, acc, archive})
  def put_mam_cursor(acc, archive, last_id, last_ts), do: GenServer.call(__MODULE__, {:put_mam_cursor, acc, archive, last_id, last_ts})

  # Media & Avatars
  def get_preview(url), do: GenServer.call(__MODULE__, {:get_preview, url})
  def put_preview(p), do: GenServer.call(__MODULE__, {:put_preview, p})
  def get_avatar(hash), do: GenServer.call(__MODULE__, {:get_avatar, hash})
  def put_avatar(av), do: GenServer.call(__MODULE__, {:put_avatar, av})
  def put_jid_avatar(acc, jid, hash, source \\ "pep"), do: GenServer.call(__MODULE__, {:put_jid_avatar, acc, jid, hash, source})
  def get_jid_avatar(acc, jid), do: GenServer.call(__MODULE__, {:get_jid_avatar, acc, jid})

  # Migration
  def import_emacs_jabber(path, default_acc \\ nil), do: GenServer.call(__MODULE__, {:import_emacs_jabber, path, default_acc}, 60_000)

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :db_path) || default_db_path()
    File.mkdir_p!(Path.dirname(path))
    {:ok, conn} = Sqlite3.open(path)
    Schema.migrate!(conn)
    {:ok, %{conn: conn, path: path}}
  end

  @impl true
  def terminate(_reason, %{conn: conn}) do
    Sqlite3.close(conn)
    :ok
  end

  @impl true
  def handle_call(:db_path, _from, s), do: {:reply, s.path, s}
  def handle_call({:insert_message, m, o}, _from, s), do: {:reply, Messages.insert(s.conn, m, o), s}
  def handle_call({:apply_edit, a, p, t, b, o}, _from, s), do: {:reply, Messages.apply_edit(s.conn, a, p, t, b, o), s}
  def handle_call({:apply_retract, a, p, t, by, r, o}, _from, s), do: {:reply, Messages.apply_retract(s.conn, a, p, t, by, r, o), s}
  def handle_call({:list_ids_by_occupant, a, p, o, l}, _from, s), do: {:reply, Messages.list_ids_by_occupant(s.conn, a, p, o, l), s}
  def handle_call({:mark_delivered, a, p, t}, _from, s), do: {:reply, Messages.mark_delivered(s.conn, a, p, t), s}
  def handle_call({:mark_displayed, a, p, t}, _from, s), do: {:reply, Messages.mark_displayed(s.conn, a, p, t), s}
  def handle_call({:set_reactions, a, p, t, snd, em, ts}, _from, s), do: {:reply, Messages.set_reactions(s.conn, a, p, t, snd, em, ts), s}
  def handle_call({:list_messages, a, p, b, l, tid}, _from, s), do: {:reply, Messages.list(s.conn, a, p, b, l, tid), s}
  def handle_call({:search_messages, q, o}, _from, s), do: {:reply, Messages.search(s.conn, q, o), s}

  def handle_call({:touch_thread, a, p, tid, pid, ts}, _from, s), do: {:reply, Threads.touch(s.conn, a, p, tid, pid, ts), s}
  def handle_call({:set_thread_title, a, p, tid, title}, _from, s), do: {:reply, Threads.set_title(s.conn, a, p, tid, title), s}
  def handle_call({:list_threads, a, p}, _from, s), do: {:reply, Threads.list(s.conn, a, p), s}
  def handle_call({:get_thread, a, p, tid}, _from, s), do: {:reply, Threads.get(s.conn, a, p, tid), s}

  def handle_call({:list_conversations, a}, _from, s), do: {:reply, Conversations.list(s.conn, a), s}
  def handle_call({:mark_read, a, p}, _from, s), do: {:reply, Conversations.mark_read(s.conn, a, p), s}
  def handle_call(:unread_summary, _from, s), do: {:reply, Conversations.unread_summary(s.conn), s}
  def handle_call({:get_mam_cursor, a, ar}, _from, s), do: {:reply, Conversations.get_mam_cursor(s.conn, a, ar), s}
  def handle_call({:put_mam_cursor, a, ar, id, ts}, _from, s), do: {:reply, Conversations.put_mam_cursor(s.conn, a, ar, id, ts), s}

  def handle_call({:get_preview, u}, _from, s), do: {:reply, Media.get_preview(s.conn, u), s}
  def handle_call({:put_preview, p}, _from, s), do: {:reply, Media.put_preview(s.conn, p), s}
  def handle_call({:get_avatar, h}, _from, s), do: {:reply, Media.get_avatar(s.conn, h), s}
  def handle_call({:put_avatar, av}, _from, s), do: {:reply, Media.put_avatar(s.conn, av), s}
  def handle_call({:put_jid_avatar, a, j, h, src}, _from, s), do: {:reply, Media.put_jid_avatar(s.conn, a, j, h, src), s}
  def handle_call({:get_jid_avatar, a, j}, _from, s), do: {:reply, Media.get_jid_avatar(s.conn, a, j), s}

  def handle_call({:import_emacs_jabber, path, acc}, _from, s), do: {:reply, Importer.import_emacs_jabber(s.conn, path, acc), s}

  defp default_db_path do
    System.get_env("ROMACS_JABBER_DB") ||
      Path.join([
        System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"),
        "romacs-jabber",
        "jabber.db"
      ])
  end
end
