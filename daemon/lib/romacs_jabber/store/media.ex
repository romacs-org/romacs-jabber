defmodule RomacsJabber.Store.Media do
  @moduledoc """
  SQLite metadata cache for link previews and contact/own avatars (XEP-0084/0153).
  """

  alias RomacsJabber.Store.SQL

  @spec get_preview(Exqlite.Sqlite3.db(), String.t()) :: map() | nil
  def get_preview(conn, url) do
    case SQL.query_all(
           conn,
           "SELECT url, title, description, site_name, content_type, fetched_at FROM link_previews WHERE url = ?1",
           [url]
         ) do
      [[u, title, desc, site, ct, at]] ->
        %{url: u, title: title, description: desc, site_name: site, content_type: ct, fetched_at: at}

      _ ->
        nil
    end
  end

  @spec put_preview(Exqlite.Sqlite3.db(), map()) :: :ok
  def put_preview(conn, p) do
    SQL.run!(
      conn,
      """
      INSERT OR REPLACE INTO link_previews(url, title, description, site_name, content_type, fetched_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      """,
      [p.url, p[:title], p[:description], p[:site_name], p[:content_type], System.system_time(:second)]
    )
  end

  @spec get_avatar(Exqlite.Sqlite3.db(), String.t()) :: map() | nil
  def get_avatar(conn, hash) do
    case SQL.query_all(conn, "SELECT hash, content_type, path, bytes, updated_at FROM avatars WHERE hash = ?1", [hash]) do
      [[h, ct, path, bytes, at]] -> %{hash: h, content_type: ct, path: path, bytes: bytes, updated_at: at}
      _ -> nil
    end
  end

  @spec put_avatar(Exqlite.Sqlite3.db(), map()) :: :ok
  def put_avatar(conn, av) do
    SQL.run!(
      conn,
      """
      INSERT OR REPLACE INTO avatars(hash, content_type, path, bytes, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?5)
      """,
      [av.hash, av[:content_type], av.path, av[:bytes] || 0, System.system_time(:second)]
    )
  end

  @spec put_jid_avatar(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t(), String.t()) :: :ok
  def put_jid_avatar(conn, account, jid, hash, source \\ "pep") do
    SQL.run!(
      conn,
      """
      INSERT OR REPLACE INTO jid_avatars(account, jid, hash, source, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?5)
      """,
      [account, jid, hash, source, System.system_time(:second)]
    )
  end

  @spec get_jid_avatar(Exqlite.Sqlite3.db(), String.t(), String.t()) :: map() | nil
  def get_jid_avatar(conn, account, jid) do
    sql = """
    SELECT ja.hash, ja.source, a.content_type, a.path, a.bytes
    FROM jid_avatars ja
    LEFT JOIN avatars a ON a.hash = ja.hash
    WHERE ja.account = ?1 AND ja.jid = ?2
    """

    case SQL.query_all(conn, sql, [account, jid]) do
      [[h, src, ct, path, bytes]] -> %{hash: h, source: src, content_type: ct, path: path, bytes: bytes}
      _ -> nil
    end
  end
end
