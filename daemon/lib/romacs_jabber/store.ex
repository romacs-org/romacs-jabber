defmodule RomacsJabber.Store do
  @moduledoc """
  Single-writer SQLite WAL + FTS5 persistence layer for messages, reactions,
  OOB attachments, unread state, MAM cursors, and link previews.
  """

  use GenServer

  alias Exqlite.Sqlite3

  @schema [
    """
    CREATE TABLE IF NOT EXISTS messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      account TEXT NOT NULL,
      peer TEXT NOT NULL,
      type TEXT NOT NULL DEFAULT 'chat',
      direction TEXT NOT NULL,
      sender_nick TEXT,
      stanza_id TEXT,
      origin_id TEXT,
      server_id TEXT,
      occupant_id TEXT,
      body TEXT NOT NULL,
      timestamp INTEGER NOT NULL,
      thread_id TEXT,
      reply_to_id TEXT,
      reply_to_jid TEXT,
      edited INTEGER NOT NULL DEFAULT 0,
      retracted INTEGER NOT NULL DEFAULT 0,
      retracted_by TEXT,
      retraction_reason TEXT,
      delivered_at INTEGER,
      displayed_at INTEGER
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(account, peer, timestamp DESC, id DESC)",
    "CREATE INDEX IF NOT EXISTS idx_messages_stanza ON messages(account, peer, stanza_id) WHERE stanza_id IS NOT NULL",
    "CREATE INDEX IF NOT EXISTS idx_messages_origin ON messages(account, peer, origin_id) WHERE origin_id IS NOT NULL",
    "CREATE INDEX IF NOT EXISTS idx_messages_server ON messages(account, peer, server_id) WHERE server_id IS NOT NULL",
    """
    CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
      body, content='messages', content_rowid='id'
    )
    """,
    """
    CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
      INSERT INTO messages_fts(rowid, body) VALUES (new.id, new.body);
    END
    """,
    """
    CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
      INSERT INTO messages_fts(messages_fts, rowid, body) VALUES ('delete', old.id, old.body);
    END
    """,
    """
    CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE OF body ON messages BEGIN
      INSERT INTO messages_fts(messages_fts, rowid, body) VALUES ('delete', old.id, old.body);
      INSERT INTO messages_fts(rowid, body) VALUES (new.id, new.body);
    END
    """,
    """
    CREATE TABLE IF NOT EXISTS message_oob (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      url TEXT NOT NULL,
      desc TEXT
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_oob_msg ON message_oob(message_id)",
    """
    CREATE TABLE IF NOT EXISTS message_reactions (
      message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      sender TEXT NOT NULL,
      emoji TEXT NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (message_id, sender, emoji)
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_reactions_msg ON message_reactions(message_id)",
    """
    CREATE TABLE IF NOT EXISTS conversation_state (
      account TEXT NOT NULL,
      peer TEXT NOT NULL,
      type TEXT NOT NULL DEFAULT 'chat',
      unread INTEGER NOT NULL DEFAULT 0,
      mentions INTEGER NOT NULL DEFAULT 0,
      last_read_id INTEGER,
      PRIMARY KEY (account, peer)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS mam_cursors (
      account TEXT NOT NULL,
      archive TEXT NOT NULL,
      last_id TEXT,
      last_ts INTEGER,
      PRIMARY KEY (account, archive)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS link_previews (
      url TEXT PRIMARY KEY,
      title TEXT,
      description TEXT,
      site_name TEXT,
      content_type TEXT,
      fetched_at INTEGER NOT NULL
    )
    """
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def db_path, do: GenServer.call(__MODULE__, :db_path)

  def insert_message(msg, opts \\ []) do
    GenServer.call(__MODULE__, {:insert_message, msg, opts})
  end

  def apply_edit(account, peer, target_id, new_body) do
    GenServer.call(__MODULE__, {:apply_edit, account, peer, target_id, new_body})
  end

  def apply_retract(account, peer, target_id, by, reason) do
    GenServer.call(__MODULE__, {:apply_retract, account, peer, target_id, by, reason})
  end

  def mark_delivered(account, peer, target_id) do
    GenServer.call(__MODULE__, {:mark_delivered, account, peer, target_id})
  end

  def mark_displayed(account, peer, target_id) do
    GenServer.call(__MODULE__, {:mark_displayed, account, peer, target_id})
  end

  def set_reactions(account, peer, target_id, sender, emojis) do
    GenServer.call(__MODULE__, {:set_reactions, account, peer, target_id, sender, emojis})
  end

  def list_messages(account, peer, before_id \\ nil, limit \\ 100) do
    GenServer.call(__MODULE__, {:list_messages, account, peer, before_id, limit})
  end

  def search_messages(query, opts \\ %{}) do
    GenServer.call(__MODULE__, {:search_messages, query, opts})
  end

  def list_conversations(account \\ nil) do
    GenServer.call(__MODULE__, {:list_conversations, account})
  end

  def mark_read(account, peer) do
    GenServer.call(__MODULE__, {:mark_read, account, peer})
  end

  def unread_summary do
    GenServer.call(__MODULE__, :unread_summary)
  end

  def get_mam_cursor(account, archive) do
    GenServer.call(__MODULE__, {:get_mam_cursor, account, archive})
  end

  def put_mam_cursor(account, archive, last_id, last_ts) do
    GenServer.call(__MODULE__, {:put_mam_cursor, account, archive, last_id, last_ts})
  end

  def get_preview(url), do: GenServer.call(__MODULE__, {:get_preview, url})
  def put_preview(preview), do: GenServer.call(__MODULE__, {:put_preview, preview})

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :db_path) || default_db_path()
    File.mkdir_p!(Path.dirname(path))
    {:ok, conn} = Sqlite3.open(path)
    exec!(conn, "PRAGMA journal_mode=WAL")
    exec!(conn, "PRAGMA synchronous=NORMAL")
    exec!(conn, "PRAGMA foreign_keys=ON")
    exec!(conn, "PRAGMA busy_timeout=5000")
    Enum.each(@schema, &exec!(conn, &1))
    {:ok, %{conn: conn, path: path}}
  end

  @impl true
  def terminate(_reason, %{conn: conn}) do
    Sqlite3.close(conn)
    :ok
  end

  @impl true
  def handle_call(:db_path, _from, state), do: {:reply, state.path, state}

  def handle_call({:insert_message, msg, opts}, _from, %{conn: conn} = state) do
    case find_duplicate(conn, msg) do
      {:ok, existing_id} ->
        maybe_backfill_server_id(conn, existing_id, msg[:server_id])
        {:reply, {:duplicate, fetch_message(conn, existing_id)}, state}

      :none ->
        id = do_insert_message(conn, msg)
        insert_oob(conn, id, msg[:oob] || [])

        if Keyword.get(opts, :count_unread, false) do
          mention? = Keyword.get(opts, :mention, false)
          increment_unread(conn, msg.account, msg.peer, msg.type, mention?)
        else
          ensure_conversation(conn, msg.account, msg.peer, msg.type)
        end

        {:reply, {:inserted, fetch_message(conn, id)}, state}
    end
  end

  def handle_call({:apply_edit, account, peer, target_id, new_body}, _from, %{conn: conn} = state) do
    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        {:reply, :not_found, state}

      id ->
        run!(conn, "UPDATE messages SET body = ?1, edited = 1 WHERE id = ?2", [new_body, id])
        {:reply, {:ok, fetch_message(conn, id)}, state}
    end
  end

  def handle_call({:apply_retract, account, peer, target_id, by, reason}, _from, %{conn: conn} = state) do
    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        {:reply, :not_found, state}

      id ->
        run!(
          conn,
          "UPDATE messages SET retracted = 1, retracted_by = ?1, retraction_reason = ?2 WHERE id = ?3",
          [by, reason, id]
        )

        {:reply, {:ok, fetch_message(conn, id)}, state}
    end
  end

  def handle_call({:mark_delivered, account, peer, target_id}, _from, %{conn: conn} = state) do
    now = System.system_time(:second)

    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        {:reply, :not_found, state}

      id ->
        run!(conn, "UPDATE messages SET delivered_at = COALESCE(delivered_at, ?1) WHERE id = ?2", [now, id])
        {:reply, {:ok, fetch_message(conn, id)}, state}
    end
  end

  def handle_call({:mark_displayed, account, peer, target_id}, _from, %{conn: conn} = state) do
    now = System.system_time(:second)

    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        {:reply, :not_found, state}

      id ->
        run!(
          conn,
          "UPDATE messages SET delivered_at = COALESCE(delivered_at, ?1), displayed_at = COALESCE(displayed_at, ?1) WHERE id = ?2",
          [now, id]
        )

        {:reply, {:ok, fetch_message(conn, id)}, state}
    end
  end

  def handle_call({:set_reactions, account, peer, target_id, sender, emojis}, _from, %{conn: conn} = state) do
    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        {:reply, :not_found, state}

      id ->
        now = System.system_time(:second)
        run!(conn, "DELETE FROM message_reactions WHERE message_id = ?1 AND sender = ?2", [id, sender])

        Enum.each(Enum.uniq(emojis), fn emoji ->
          run!(
            conn,
            "INSERT OR REPLACE INTO message_reactions(message_id, sender, emoji, updated_at) VALUES (?1, ?2, ?3, ?4)",
            [id, sender, emoji, now]
          )
        end)

        {:reply, {:ok, fetch_message(conn, id)}, state}
    end
  end

  def handle_call({:list_messages, account, peer, before_id, limit}, _from, %{conn: conn} = state) do
    lim = min(max(limit || 100, 1), 500)

    {sql, params} =
      if is_integer(before_id) do
        {
          "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 AND id < ?3 ORDER BY timestamp DESC, id DESC LIMIT ?4",
          [account, peer, before_id, lim + 1]
        }
      else
        {
          "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 ORDER BY timestamp DESC, id DESC LIMIT ?3",
          [account, peer, lim + 1]
        }
      end

    ids = query_all(conn, sql, params) |> Enum.map(&hd/1)
    has_more = length(ids) > lim
    page_ids = ids |> Enum.take(lim) |> Enum.reverse()
    messages = Enum.map(page_ids, &fetch_message(conn, &1))
    {:reply, %{messages: messages, has_more: has_more}, state}
  end

  def handle_call({:search_messages, query, opts}, _from, %{conn: conn} = state) do
    lim = min(max(Map.get(opts, :limit) || 50, 1), 200)
    fts_q = sanitize_fts(query)

    if fts_q == "" do
      {:reply, [], state}
    else
      {where, params} = build_search_filter(opts, [fts_q])

      sql = """
      SELECT m.id, m.account, m.peer, m.type, m.direction, m.sender_nick,
             m.body, m.timestamp, snippet(messages_fts, 0, '[', ']', '...', 18)
      FROM messages_fts
      JOIN messages m ON m.id = messages_fts.rowid
      WHERE messages_fts MATCH ?1 AND m.retracted = 0 #{where}
      ORDER BY m.timestamp DESC LIMIT ?#{length(params) + 1}
      """

      rows =
        try do
          query_all(conn, sql, params ++ [lim])
        rescue
          _ -> []
        end

      hits =
        Enum.map(rows, fn [id, acc, peer, type, dir, nick, body, ts, snip] ->
          %{
            id: id,
            account: acc,
            peer: peer,
            type: type,
            direction: dir,
            sender_nick: nick,
            body: body,
            timestamp: ts,
            snippet: snip
          }
        end)

      {:reply, hits, state}
    end
  end

  def handle_call({:list_conversations, account}, _from, %{conn: conn} = state) do
    {where, params} =
      if is_binary(account) and account != "" do
        {"WHERE cs.account = ?1", [account]}
      else
        {"", []}
      end

    sql = """
    SELECT cs.account, cs.peer, cs.type, cs.unread, cs.mentions,
           m.body, m.timestamp, m.sender_nick, m.direction
    FROM conversation_state cs
    LEFT JOIN messages m ON m.id = (
      SELECT id FROM messages
      WHERE account = cs.account AND peer = cs.peer
      ORDER BY timestamp DESC, id DESC LIMIT 1
    )
    #{where}
    ORDER BY COALESCE(m.timestamp, 0) DESC
    """

    rows =
      query_all(conn, sql, params)
      |> Enum.map(fn [acc, peer, type, unread, mentions, body, ts, nick, dir] ->
        %{
          account: acc,
          peer: peer,
          type: type,
          unread: unread,
          mentions: mentions,
          last_body: body,
          last_timestamp: ts,
          last_sender: nick,
          last_direction: dir
        }
      end)

    {:reply, rows, state}
  end

  def handle_call({:mark_read, account, peer}, _from, %{conn: conn} = state) do
    run!(
      conn,
      "UPDATE conversation_state SET unread = 0, mentions = 0 WHERE account = ?1 AND peer = ?2",
      [account, peer]
    )

    {:reply, compute_unread_summary(conn), state}
  end

  def handle_call(:unread_summary, _from, %{conn: conn} = state) do
    {:reply, compute_unread_summary(conn), state}
  end

  def handle_call({:get_mam_cursor, account, archive}, _from, %{conn: conn} = state) do
    res =
      case query_all(conn, "SELECT last_id, last_ts FROM mam_cursors WHERE account = ?1 AND archive = ?2", [account, archive]) do
        [[last_id, last_ts]] -> %{last_id: last_id, last_ts: last_ts}
        _ -> nil
      end

    {:reply, res, state}
  end

  def handle_call({:put_mam_cursor, account, archive, last_id, last_ts}, _from, %{conn: conn} = state) do
    run!(
      conn,
      "INSERT OR REPLACE INTO mam_cursors(account, archive, last_id, last_ts) VALUES (?1, ?2, ?3, ?4)",
      [account, archive, last_id, last_ts]
    )

    {:reply, :ok, state}
  end

  def handle_call({:get_preview, url}, _from, %{conn: conn} = state) do
    res =
      case query_all(
             conn,
             "SELECT url, title, description, site_name, content_type, fetched_at FROM link_previews WHERE url = ?1",
             [url]
           ) do
        [[u, title, desc, site, ct, at]] ->
          %{url: u, title: title, description: desc, site_name: site, content_type: ct, fetched_at: at}

        _ ->
          nil
      end

    {:reply, res, state}
  end

  def handle_call({:put_preview, p}, _from, %{conn: conn} = state) do
    run!(
      conn,
      """
      INSERT OR REPLACE INTO link_previews(url, title, description, site_name, content_type, fetched_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      """,
      [p.url, p[:title], p[:description], p[:site_name], p[:content_type], System.system_time(:second)]
    )

    {:reply, :ok, state}
  end

  defp do_insert_message(conn, msg) do
    run!(
      conn,
      """
      INSERT INTO messages(
        account, peer, type, direction, sender_nick,
        stanza_id, origin_id, server_id, occupant_id,
        body, timestamp, thread_id, reply_to_id, reply_to_jid
      ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
      """,
      [
        msg.account,
        msg.peer,
        msg.type || "chat",
        msg.direction || "in",
        msg[:sender_nick],
        msg[:stanza_id],
        msg[:origin_id],
        msg[:server_id],
        msg[:occupant_id],
        msg.body || "",
        msg.timestamp || System.system_time(:second),
        msg[:thread_id],
        msg[:reply_to_id],
        msg[:reply_to_jid]
      ]
    )

    [[id]] = query_all(conn, "SELECT last_insert_rowid()", [])
    id
  end

  defp insert_oob(_conn, _id, []), do: :ok

  defp insert_oob(conn, id, items) do
    Enum.each(items, fn item ->
      run!(conn, "INSERT INTO message_oob(message_id, url, desc) VALUES (?1, ?2, ?3)", [
        id,
        item.url,
        item[:desc]
      ])
    end)
  end

  defp find_duplicate(conn, msg) do
    checks = [
      {"server_id", msg[:server_id]},
      {"origin_id", msg[:origin_id]},
      {"stanza_id", msg[:stanza_id]}
    ]

    Enum.find_value(checks, :none, fn {col, val} ->
      if is_binary(val) and val != "" do
        case lookup_id(conn, "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 AND #{col} = ?3 LIMIT 1", [
               msg.account,
               msg.peer,
               val
             ]) do
          {:ok, id} -> {:ok, id}
          :none -> nil
        end
      end
    end)
  end

  defp maybe_backfill_server_id(_conn, _id, nil), do: :ok
  defp maybe_backfill_server_id(_conn, _id, ""), do: :ok

  defp maybe_backfill_server_id(conn, id, server_id) do
    run!(conn, "UPDATE messages SET server_id = COALESCE(server_id, ?1) WHERE id = ?2", [server_id, id])
  end

  defp find_by_any_id(conn, account, peer, target_id) when is_integer(target_id) do
    case query_all(conn, "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 AND id = ?3 LIMIT 1", [
           account,
           peer,
           target_id
         ]) do
      [[id]] -> id
      _ -> nil
    end
  end

  defp find_by_any_id(conn, account, peer, target_id) when is_binary(target_id) do
    sql = """
    SELECT id FROM messages
    WHERE account = ?1 AND peer = ?2
      AND (server_id = ?3 OR origin_id = ?3 OR stanza_id = ?3)
    ORDER BY id DESC LIMIT 1
    """

    case query_all(conn, sql, [account, peer, target_id]) do
      [[id]] -> id
      _ -> nil
    end
  end

  defp find_by_any_id(_conn, _account, _peer, _), do: nil

  defp fetch_message(conn, id) do
    sql = """
    SELECT id, account, peer, type, direction, sender_nick,
           stanza_id, origin_id, server_id, occupant_id,
           body, timestamp, thread_id, reply_to_id, reply_to_jid,
           edited, retracted, retracted_by, retraction_reason,
           delivered_at, displayed_at
    FROM messages WHERE id = ?1
    """

    [[
      id,
      acc,
      peer,
      type,
      dir,
      nick,
      sid,
      oid,
      srvid,
      occid,
      body,
      ts,
      thread,
      rep_id,
      rep_jid,
      edited,
      retracted,
      ret_by,
      ret_reason,
      deliv,
      disp
    ]] = query_all(conn, sql, [id])

    oob =
      query_all(conn, "SELECT url, desc FROM message_oob WHERE message_id = ?1", [id])
      |> Enum.map(fn [u, d] -> %{url: u, desc: d} end)

    reactions =
      query_all(conn, "SELECT emoji, sender FROM message_reactions WHERE message_id = ?1 ORDER BY emoji, sender", [id])
      |> Enum.group_by(&hd/1, &Enum.at(&1, 1))
      |> Enum.map(fn {emoji, senders} -> %{emoji: emoji, count: length(senders), senders: senders} end)

    reply_preview =
      if is_binary(rep_id) and rep_id != "" do
        case find_by_any_id(conn, acc, peer, rep_id) do
          nil ->
            nil

          ref_id ->
            case query_all(conn, "SELECT sender_nick, body FROM messages WHERE id = ?1", [ref_id]) do
              [[rn, rb]] -> %{sender_nick: rn, body: String.slice(rb || "", 0, 140)}
              _ -> nil
            end
        end
      end

    %{
      id: id,
      account: acc,
      peer: peer,
      type: type,
      direction: dir,
      sender_nick: nick,
      stanza_id: sid,
      origin_id: oid,
      server_id: srvid,
      occupant_id: occid,
      body: body,
      timestamp: ts,
      thread_id: thread,
      reply_to_id: rep_id,
      reply_to_jid: rep_jid,
      reply_preview: reply_preview,
      edited: edited == 1,
      retracted: retracted == 1,
      retracted_by: ret_by,
      retraction_reason: ret_reason,
      delivered_at: deliv,
      displayed_at: disp,
      oob: oob,
      reactions: reactions
    }
  end

  defp ensure_conversation(conn, account, peer, type) do
    run!(
      conn,
      """
      INSERT INTO conversation_state(account, peer, type, unread, mentions)
      VALUES (?1, ?2, ?3, 0, 0)
      ON CONFLICT(account, peer) DO NOTHING
      """,
      [account, peer, type || "chat"]
    )
  end

  defp increment_unread(conn, account, peer, type, mention?) do
    m_inc = if mention?, do: 1, else: 0

    run!(
      conn,
      """
      INSERT INTO conversation_state(account, peer, type, unread, mentions)
      VALUES (?1, ?2, ?3, 1, ?4)
      ON CONFLICT(account, peer) DO UPDATE SET
        unread = unread + 1,
        mentions = mentions + ?4
      """,
      [account, peer, type || "chat", m_inc]
    )
  end

  defp compute_unread_summary(conn) do
    rows =
      query_all(
        conn,
        """
        SELECT account, peer, type, unread, mentions
        FROM conversation_state
        WHERE unread > 0
        ORDER BY account ASC, peer ASC
        """,
        []
      )

    conversations =
      Enum.map(rows, fn [acc, peer, type, u, m] ->
        %{account: acc, peer: peer, type: type || "chat", count: u, mentions: m}
      end)

    total = Enum.reduce(conversations, 0, fn c, acc -> acc + c.count end)
    %{total: total, conversations: conversations}
  end

  defp build_search_filter(opts, params) do
    {clauses, params} =
      case Map.get(opts, :account) do
        a when is_binary(a) and a != "" ->
          {["AND m.account = ?#{length(params) + 1}"], params ++ [a]}

        _ ->
          {[], params}
      end

    {clauses, params} =
      case Map.get(opts, :peer) do
        p when is_binary(p) and p != "" ->
          {clauses ++ ["AND m.peer = ?#{length(params) + 1}"], params ++ [p]}

        _ ->
          {clauses, params}
      end

    {Enum.join(clauses, " "), params}
  end

  defp sanitize_fts(query) do
    query
    |> to_string()
    |> String.trim()
    |> String.split(~r/\s+/, trim: true)
    |> Enum.map(fn term ->
      clean = String.replace(term, "\"", "")
      "\"#{clean}\"*"
    end)
    |> Enum.join(" ")
  end

  defp lookup_id(conn, sql, params) do
    case query_all(conn, sql, params) do
      [[id]] -> {:ok, id}
      _ -> :none
    end
  end

  defp default_db_path do
    System.get_env("ROMACS_JABBER_DB") ||
      Path.join([
        System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"),
        "romacs-jabber",
        "jabber.db"
      ])
  end

  defp exec!(conn, sql) do
    :ok = Sqlite3.execute(conn, sql)
  end

  defp run!(conn, sql, params) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    :ok = Sqlite3.bind(stmt, params)
    :done = Sqlite3.step(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
  end

  defp query_all(conn, sql, params) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    :ok = Sqlite3.bind(stmt, params)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    rows
  end
end
