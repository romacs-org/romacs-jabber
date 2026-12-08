defmodule RomacsJabber.Store.Threads do
  @moduledoc """
  SQLite storage for XEP-0201 Message Threads: persistent thread sessions,
  parent-child hierarchy, local titles, and root-message previews.
  """

  alias RomacsJabber.Store.SQL

  @spec touch(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t(), String.t() | nil, integer() | nil) :: :ok
  def touch(conn, account, peer, thread_id, parent_id \\ nil, ts \\ nil) do
    now = ts || System.system_time(:second)

    SQL.run!(
      conn,
      """
      INSERT INTO threads(account, peer, thread_id, parent_id, created_at, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?5)
      ON CONFLICT(account, peer, thread_id) DO UPDATE SET
        parent_id = COALESCE(threads.parent_id, excluded.parent_id),
        updated_at = MAX(threads.updated_at, excluded.updated_at)
      """,
      [account, peer, thread_id, parent_id, now]
    )
  end

  @spec set_title(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t(), String.t()) :: map()
  def set_title(conn, account, peer, thread_id, title) do
    now = System.system_time(:second)

    SQL.run!(
      conn,
      """
      INSERT INTO threads(account, peer, thread_id, title, created_at, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?5)
      ON CONFLICT(account, peer, thread_id) DO UPDATE SET
        title = excluded.title,
        updated_at = MAX(threads.updated_at, excluded.updated_at)
      """,
      [account, peer, thread_id, title, now]
    )

    get(conn, account, peer, thread_id)
  end

  @spec get(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t()) :: map() | nil
  def get(conn, account, peer, thread_id) do
    sql = """
    SELECT t.account, t.peer, t.thread_id, t.parent_id, t.title, t.created_at, t.updated_at,
           (SELECT COUNT(*) FROM messages m WHERE m.account = t.account AND m.peer = t.peer AND m.thread_id = t.thread_id AND m.retracted = 0),
           (SELECT body FROM messages m WHERE m.account = t.account AND m.peer = t.peer AND m.thread_id = t.thread_id ORDER BY timestamp ASC, id ASC LIMIT 1),
           (SELECT sender_nick FROM messages m WHERE m.account = t.account AND m.peer = t.peer AND m.thread_id = t.thread_id ORDER BY timestamp ASC, id ASC LIMIT 1)
    FROM threads t
    WHERE t.account = ?1 AND t.peer = ?2 AND t.thread_id = ?3
    """

    case SQL.query_all(conn, sql, [account, peer, thread_id]) do
      [row] -> row_to_map(row)
      _ -> nil
    end
  end

  @spec list(Exqlite.Sqlite3.db(), String.t(), String.t()) :: [map()]
  def list(conn, account, peer) do
    sql = """
    SELECT t.account, t.peer, t.thread_id, t.parent_id, t.title, t.created_at, t.updated_at,
           (SELECT COUNT(*) FROM messages m WHERE m.account = t.account AND m.peer = t.peer AND m.thread_id = t.thread_id AND m.retracted = 0),
           (SELECT body FROM messages m WHERE m.account = t.account AND m.peer = t.peer AND m.thread_id = t.thread_id ORDER BY timestamp ASC, id ASC LIMIT 1),
           (SELECT sender_nick FROM messages m WHERE m.account = t.account AND m.peer = t.peer AND m.thread_id = t.thread_id ORDER BY timestamp ASC, id ASC LIMIT 1)
    FROM threads t
    WHERE t.account = ?1 AND t.peer = ?2
    ORDER BY t.updated_at DESC
    """

    SQL.query_all(conn, sql, [account, peer]) |> Enum.map(&row_to_map/1)
  end

  defp row_to_map([acc, peer, tid, pid, title, created, updated, count, root_body, root_sender]) do
    %{
      account: acc,
      peer: peer,
      thread_id: tid,
      parent_id: pid,
      title: title,
      created_at: created,
      updated_at: updated,
      message_count: count,
      root_preview: if(is_binary(root_body), do: String.slice(root_body, 0, 120), else: nil),
      root_sender: root_sender
    }
  end
end
