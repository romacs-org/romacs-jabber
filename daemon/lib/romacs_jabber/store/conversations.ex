defmodule RomacsJabber.Store.Conversations do
  @moduledoc """
  Conversation metadata, unread/mention counters, and MAM cursor persistence.
  """

  alias RomacsJabber.Store.SQL

  @spec ensure(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t() | nil) :: :ok
  def ensure(conn, account, peer, type) do
    SQL.run!(
      conn,
      """
      INSERT INTO conversation_state(account, peer, type, unread, mentions)
      VALUES (?1, ?2, ?3, 0, 0)
      ON CONFLICT(account, peer) DO NOTHING
      """,
      [account, peer, type || "chat"]
    )
  end

  @spec increment_unread(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t() | nil, boolean()) :: :ok
  def increment_unread(conn, account, peer, type, mention?) do
    m_inc = if mention?, do: 1, else: 0

    SQL.run!(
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

  @spec list(Exqlite.Sqlite3.db(), String.t() | nil) :: [map()]
  def list(conn, account) do
    {where, params} =
      if is_binary(account) and account != "", do: {"WHERE cs.account = ?1", [account]}, else: {"", []}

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

    SQL.query_all(conn, sql, params)
    |> Enum.map(fn [acc, peer, type, unread, mentions, body, ts, nick, dir] ->
      %{
        account: acc,
        peer: peer,
        type: type,
        is_muc_pm: type == "chat" and String.contains?(peer, "/"),
        unread: unread,
        mentions: mentions,
        last_body: body,
        last_timestamp: ts,
        last_sender: nick,
        last_direction: dir
      }
    end)
  end

  @spec mark_read(Exqlite.Sqlite3.db(), String.t(), String.t()) :: map()
  def mark_read(conn, account, peer) do
    SQL.run!(
      conn,
      "UPDATE conversation_state SET unread = 0, mentions = 0 WHERE account = ?1 AND peer = ?2",
      [account, peer]
    )

    unread_summary(conn)
  end

  @spec unread_summary(Exqlite.Sqlite3.db()) :: map()
  def unread_summary(conn) do
    rows =
      SQL.query_all(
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
        t = type || "chat"
        %{account: acc, peer: peer, type: t, is_muc_pm: t == "chat" and String.contains?(peer, "/"), count: u, mentions: m}
      end)

    total = Enum.reduce(conversations, 0, fn c, acc -> acc + c.count end)
    %{total: total, conversations: conversations}
  end

  @spec get_mam_cursor(Exqlite.Sqlite3.db(), String.t(), String.t()) :: map() | nil
  def get_mam_cursor(conn, account, archive) do
    case SQL.query_all(conn, "SELECT last_id, last_ts FROM mam_cursors WHERE account = ?1 AND archive = ?2", [account, archive]) do
      [[last_id, last_ts]] -> %{last_id: last_id, last_ts: last_ts}
      _ -> nil
    end
  end

  @spec put_mam_cursor(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t(), integer()) :: :ok
  def put_mam_cursor(conn, account, archive, last_id, last_ts) do
    SQL.run!(
      conn,
      "INSERT OR REPLACE INTO mam_cursors(account, archive, last_id, last_ts) VALUES (?1, ?2, ?3, ?4)",
      [account, archive, last_id, last_ts]
    )
  end
end
