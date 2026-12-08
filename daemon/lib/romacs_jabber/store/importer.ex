defmodule RomacsJabber.Store.Importer do
  @moduledoc """
  Imports historical messages from an `emacs-jabber` (`jabber-db.el`) SQLite
  database non-destructively into `romacs-jabber`'s Store.
  """

  alias Exqlite.Sqlite3
  alias RomacsJabber.JID
  alias RomacsJabber.Store.{Messages, SQL}

  @spec import_emacs_jabber(Exqlite.Sqlite3.db(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def import_emacs_jabber(dest_conn, source_path, default_account \\ nil) do
    expanded = Path.expand(source_path)

    if not File.exists?(expanded) do
      {:error, "Source database not found: #{expanded}"}
    else
      with {:ok, src} <- Sqlite3.open(expanded, mode: :readonly) do
        try do
          do_import(dest_conn, src, default_account)
        after
          Sqlite3.close(src)
        end
      end
    end
  end

  defp do_import(dest, src, default_account) do
    tables =
      SQL.query_all(src, "SELECT name FROM sqlite_master WHERE type='table'", [])
      |> MapSet.new(&hd/1)

    table =
      cond do
        MapSet.member?(tables, "message") -> "message"
        MapSet.member?(tables, "messages") -> "messages"
        true -> nil
      end

    if is_nil(table) do
      {:error, "Source database has no message/messages table"}
    else
      cols =
        SQL.query_all(src, "PRAGMA table_info(#{table})", [])
        |> Enum.map(&Enum.at(&1, 1))

      rows = SQL.query_all(src, "SELECT #{Enum.join(cols, ", ")} FROM #{table} ORDER BY id ASC", [])

      {inserted, skipped} =
        Enum.reduce(rows, {0, 0}, fn row, {ins, skip} ->
          map = Enum.zip(cols, row) |> Map.new()

          case row_to_record(map, default_account) do
            nil ->
              {ins, skip + 1}

            {record, meta} ->
              case Messages.insert(dest, record, count_unread: false) do
                {:inserted, saved} ->
                  apply_import_metadata(dest, saved.id, meta)
                  {ins + 1, skip}

                {:duplicate, _} ->
                  {ins, skip + 1}
              end
          end
        end)

      maybe_import_threads(dest, src, tables, default_account)
      {:ok, %{inserted: inserted, skipped: skipped, total: length(rows)}}
    end
  end

  defp maybe_import_threads(dest, src, tables, default_account) do
    if MapSet.member?(tables, "message_thread") do
      rows =
        SQL.query_all(
          src,
          "SELECT account, peer, thread_id, parent_thread_id, title, created_at FROM message_thread",
          []
        )

      Enum.each(rows, fn [acc, peer, tid, pid, title, ts] ->
        acc = acc || default_account

        if is_binary(acc) and is_binary(peer) and is_binary(tid) and tid != "" do
          RomacsJabber.Store.Threads.touch(dest, JID.bare(acc), JID.bare(peer), tid, pid, parse_ts(ts))

          if is_binary(title) and title != "" do
            RomacsJabber.Store.Threads.set_title(dest, JID.bare(acc), JID.bare(peer), tid, title)
          end
        end
      end)
    end
  end

  defp apply_import_metadata(dest, id, meta) do
    if meta.edited or meta.retracted or not is_nil(meta.delivered_at) or not is_nil(meta.displayed_at) do
      SQL.run!(
        dest,
        """
        UPDATE messages
        SET edited = ?1,
            retracted = ?2,
            retracted_by = ?3,
            retraction_reason = ?4,
            delivered_at = COALESCE(delivered_at, ?5),
            displayed_at = COALESCE(displayed_at, ?6)
        WHERE id = ?7
        """,
        [
          if(meta.edited, do: 1, else: 0),
          if(meta.retracted, do: 1, else: 0),
          meta.retracted_by,
          meta.retraction_reason,
          meta.delivered_at,
          meta.displayed_at,
          id
        ]
      )
    end
  end

  defp row_to_record(row, default_account) do
    account = row["account"] || row["account_jid"] || default_account
    peer = row["peer"] || row["jid"] || row["chat_jid"] || row["from_jid"]
    body = row["body"] || row["text"]
    retracted? = row["retracted"] in [1, true, "1", "true"]

    if is_binary(account) and is_binary(peer) and (is_binary(body) or retracted?) do
      {build_import_record(row, JID.bare(account), JID.bare(peer), body || ""), build_import_meta(row, retracted?)}
    end
  end

  defp build_import_record(row, bare_acc, bare_peer, text) do
    dir = normalize_dir(row["direction"])
    ts = parse_ts(row["timestamp"] || row["ts"])
    thread_id = blank_to_nil(row["thread_id"])
    stanza_id = blank_to_nil(row["stanza_id"] || row["xmpp_id"])
    origin_id = blank_to_nil(row["origin_id"])
    server_id = blank_to_nil(row["server_id"] || row["archive_uid"] || row["mam_id"])

    %{
      account: bare_acc,
      peer: bare_peer,
      type: normalize_type(row["type"] || row["chat_type"]),
      direction: dir,
      sender_nick: row["sender_nick"] || row["nick"] || row["sender"] || row["resource"],
      stanza_id: stanza_id,
      origin_id: maybe_synthetic_origin(row["id"], stanza_id, origin_id, server_id, bare_acc, bare_peer, ts, dir, thread_id, text),
      server_id: server_id,
      occupant_id: row["occupant_id"],
      body: text,
      timestamp: ts,
      thread_id: thread_id,
      thread_parent_id: blank_to_nil(row["thread_parent_id"]),
      reply_to_id: blank_to_nil(row["reply_to_id"]),
      reply_to_jid: blank_to_nil(row["reply_to_jid"]),
      oob: []
    }
  end

  defp maybe_synthetic_origin(row_id, nil, nil, nil, bare_acc, bare_peer, ts, dir, thread_id, text) do
    digest =
      :crypto.hash(:sha256, "#{bare_acc}\0#{bare_peer}\0#{ts}\0#{dir}\0#{thread_id || ""}\0#{text}")
      |> Base.encode16(case: :lower)

    "import-#{row_id || "0"}-" <> String.slice(digest, 0, 24)
  end

  defp maybe_synthetic_origin(_row_id, _sid, origin_id, _srvid, _acc, _peer, _ts, _dir, _tid, _text), do: origin_id

  defp build_import_meta(row, retracted?) do
    %{
      edited: row["edited"] in [1, true, "1", "true"],
      retracted: retracted?,
      retracted_by: row["retracted_by"],
      retraction_reason: row["retraction_reason"],
      delivered_at: row["delivered_at"],
      displayed_at: row["displayed_at"]
    }
  end

  defp blank_to_nil(s) when is_binary(s) and s != "", do: s
  defp blank_to_nil(_), do: nil

  defp normalize_dir(d) when d in ["out", "sent", "outgoing"], do: "out"
  defp normalize_dir(_), do: "in"

  defp normalize_type(t) when t in ["groupchat", "muc"], do: "groupchat"
  defp normalize_type(_), do: "chat"

  defp parse_ts(n) when is_integer(n), do: n
  defp parse_ts(f) when is_float(f), do: trunc(f)

  defp parse_ts(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} ->
        n

      _ ->
        case DateTime.from_iso8601(s) do
          {:ok, dt, _} -> DateTime.to_unix(dt)
          _ -> System.system_time(:second)
        end
    end
  end

  defp parse_ts(_), do: System.system_time(:second)
end
