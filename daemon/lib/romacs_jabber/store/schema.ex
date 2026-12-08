defmodule RomacsJabber.Store.Schema do
  @moduledoc """
  Versioned SQLite WAL + FTS5 schema and non-destructive migrations.
  """

  alias RomacsJabber.Store.SQL

  @v1_statements [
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

  @v2_tables [
    """
    CREATE TABLE IF NOT EXISTS threads (
      account TEXT NOT NULL,
      peer TEXT NOT NULL,
      thread_id TEXT NOT NULL,
      parent_id TEXT,
      title TEXT,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (account, peer, thread_id)
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_threads_conv ON threads(account, peer, updated_at DESC)",
    "CREATE INDEX IF NOT EXISTS idx_messages_thread ON messages(account, peer, thread_id) WHERE thread_id IS NOT NULL",
    "CREATE INDEX IF NOT EXISTS idx_messages_occupant ON messages(account, peer, occupant_id) WHERE occupant_id IS NOT NULL",
    """
    CREATE TABLE IF NOT EXISTS message_reaction_state (
      message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      sender TEXT NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (message_id, sender)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS avatars (
      hash TEXT PRIMARY KEY,
      content_type TEXT,
      path TEXT NOT NULL,
      bytes INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS jid_avatars (
      account TEXT NOT NULL,
      jid TEXT NOT NULL,
      hash TEXT NOT NULL,
      source TEXT NOT NULL DEFAULT 'pep',
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (account, jid)
    )
    """
  ]

  @spec migrate!(Exqlite.Sqlite3.db()) :: :ok
  def migrate!(conn) do
    SQL.exec!(conn, "PRAGMA journal_mode=WAL")
    SQL.exec!(conn, "PRAGMA synchronous=NORMAL")
    SQL.exec!(conn, "PRAGMA foreign_keys=ON")
    SQL.exec!(conn, "PRAGMA busy_timeout=5000")

    Enum.each(@v1_statements, &SQL.exec!(conn, &1))

    [[version]] = SQL.query_all(conn, "PRAGMA user_version", [])

    if version < 2 do
      migrate_to_v2!(conn)
    end

    if version < 3 do
      migrate_to_v3!(conn)
    end

    :ok
  end

  defp migrate_to_v3!(conn) do
    SQL.with_tx(conn, fn ->
      cols =
        SQL.query_all(conn, "PRAGMA table_info(messages)", [])
        |> MapSet.new(fn row -> Enum.at(row, 1) end)

      if not MapSet.member?(cols, "server_id_verified") do
        SQL.exec!(conn, "ALTER TABLE messages ADD COLUMN server_id_verified INTEGER NOT NULL DEFAULT 0")
      end

      SQL.exec!(conn, "PRAGMA user_version = 3")
    end)
  end

  defp migrate_to_v2!(conn) do
    SQL.with_tx(conn, fn ->
      cols =
        SQL.query_all(conn, "PRAGMA table_info(messages)", [])
        |> MapSet.new(fn row -> Enum.at(row, 1) end)

      if not MapSet.member?(cols, "thread_parent_id") do
        SQL.exec!(conn, "ALTER TABLE messages ADD COLUMN thread_parent_id TEXT")
      end

      if not MapSet.member?(cols, "encryption") do
        SQL.exec!(conn, "ALTER TABLE messages ADD COLUMN encryption TEXT")
      end

      Enum.each(@v2_tables, &SQL.exec!(conn, &1))

      # Preserve reaction ordering for rows migrated from v1.
      SQL.exec!(conn, """
      INSERT OR IGNORE INTO message_reaction_state(message_id, sender, updated_at)
      SELECT message_id, sender, MAX(updated_at)
      FROM message_reactions
      GROUP BY message_id, sender
      """)

      SQL.exec!(conn, "PRAGMA user_version = 2")
    end)
  end
end
