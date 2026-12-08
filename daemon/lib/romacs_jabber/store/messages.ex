defmodule RomacsJabber.Store.Messages do
  @moduledoc """
  SQLite message storage: atomic per-message transactions, indexed identity
  dedup, XEP-0308 edits, XEP-0424/0425 retractions & retract-by-occupant,
  XEP-0444 atomic reaction snapshots, XEP-0201 thread filtering, and FTS5 search.
  """

  alias RomacsJabber.Store.{Conversations, SQL, Threads}

  @spec insert(Exqlite.Sqlite3.db(), map(), keyword()) :: {:inserted | :duplicate, map()}
  def insert(conn, msg, opts \\ []) do
    SQL.with_tx(conn, fn ->
      case find_duplicate(conn, msg) do
        {:ok, existing_id} ->
          maybe_backfill_ids(conn, existing_id, msg[:server_id], msg[:server_id_verified] == true, msg[:occupant_id])
          {:duplicate, fetch(conn, existing_id)}

        :none ->
          id = do_insert(conn, msg)
          insert_oob(conn, id, msg[:oob] || [])

          if is_binary(msg[:thread_id]) and msg[:thread_id] != "" do
            Threads.touch(conn, msg.account, msg.peer, msg[:thread_id], msg[:thread_parent_id], msg[:timestamp])
          end

          if Keyword.get(opts, :count_unread, false) do
            Conversations.increment_unread(conn, msg.account, msg.peer, msg.type, Keyword.get(opts, :mention, false))
          else
            Conversations.ensure(conn, msg.account, msg.peer, msg.type)
          end

          {:inserted, fetch(conn, id)}
      end
    end)
  end

  @spec apply_edit(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t() | integer(), String.t(), keyword()) ::
          {:ok, map()} | :not_found | {:error, :sender_mismatch}
  def apply_edit(conn, account, peer, target_id, new_body, opts \\ []) do
    case find_by_any_id_for_author(conn, account, peer, target_id, opts) do
      {:ok, id} ->
        SQL.run!(conn, "UPDATE messages SET body = ?1, edited = 1 WHERE id = ?2", [new_body, id])
        {:ok, fetch(conn, id)}

      other ->
        other
    end
  end

  @spec apply_retract(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t() | integer(), String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, map()} | :not_found | {:error, :sender_mismatch}
  def apply_retract(conn, account, peer, target_id, by, reason, opts \\ []) do
    moderate? = Keyword.get(opts, :moderate, false)

    found =
      if moderate? do
        case find_by_server_id(conn, account, peer, target_id) do
          nil -> :not_found
          id -> {:ok, id}
        end
      else
        find_by_any_id_for_author(conn, account, peer, target_id, opts)
      end

    case found do
      {:ok, id} ->
        SQL.run!(
          conn,
          "UPDATE messages SET retracted = 1, retracted_by = ?1, retraction_reason = ?2 WHERE id = ?3",
          [by, reason, id]
        )

        {:ok, fetch(conn, id)}

      other ->
        other
    end
  end

  @spec list_ids_by_occupant(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t(), pos_integer()) :: [map()]
  def list_ids_by_occupant(conn, account, peer, occupant_or_nick, limit \\ 50) do
    sql = """
    SELECT id, CASE WHEN server_id_verified = 1 THEN server_id ELSE NULL END, stanza_id, origin_id FROM messages
    WHERE account = ?1 AND peer = ?2 AND retracted = 0
      AND (occupant_id = ?3 OR sender_nick = ?3)
    ORDER BY timestamp DESC, id DESC LIMIT ?4
    """

    SQL.query_all(conn, sql, [account, peer, occupant_or_nick, limit])
    |> Enum.map(fn [id, srv, sid, oid] -> %{id: id, server_id: srv, stanza_id: sid, origin_id: oid} end)
  end

  @spec mark_delivered(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t()) :: {:ok, map()} | :not_found
  def mark_delivered(conn, account, peer, target_id) do
    now = System.system_time(:second)

    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        :not_found

      id ->
        SQL.run!(conn, "UPDATE messages SET delivered_at = COALESCE(delivered_at, ?1) WHERE id = ?2", [now, id])
        {:ok, fetch(conn, id)}
    end
  end

  @spec mark_displayed(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t()) :: {:ok, map()} | :not_found
  def mark_displayed(conn, account, peer, target_id) do
    now = System.system_time(:second)

    case find_by_any_id(conn, account, peer, target_id) do
      nil ->
        :not_found

      id ->
        SQL.run!(
          conn,
          "UPDATE messages SET delivered_at = COALESCE(delivered_at, ?1), displayed_at = COALESCE(displayed_at, ?1) WHERE id = ?2",
          [now, id]
        )

        {:ok, fetch(conn, id)}
    end
  end

  @spec set_reactions(Exqlite.Sqlite3.db(), String.t(), String.t(), String.t(), String.t(), [String.t()], integer() | nil) ::
          {:ok, map()} | :not_found | :stale
  def set_reactions(conn, account, peer, target_id, sender, emojis, ts \\ nil) do
    now = ts || System.system_time(:second)

    SQL.with_tx(conn, fn ->
      case find_by_any_id(conn, account, peer, target_id) do
        nil ->
          :not_found

        id ->
          prev_ts =
            case SQL.query_all(conn, "SELECT updated_at FROM message_reaction_state WHERE message_id = ?1 AND sender = ?2", [id, sender]) do
              [[t]] -> t
              _ -> nil
            end

          if prev_ts != nil and now < prev_ts do
            :stale
          else
            SQL.run!(
              conn,
              "INSERT OR REPLACE INTO message_reaction_state(message_id, sender, updated_at) VALUES (?1, ?2, ?3)",
              [id, sender, now]
            )

            SQL.run!(conn, "DELETE FROM message_reactions WHERE message_id = ?1 AND sender = ?2", [id, sender])

            Enum.each(Enum.uniq(emojis), fn emoji ->
              SQL.run!(
                conn,
                "INSERT OR REPLACE INTO message_reactions(message_id, sender, emoji, updated_at) VALUES (?1, ?2, ?3, ?4)",
                [id, sender, emoji, now]
              )
            end)

            {:ok, fetch(conn, id)}
          end
      end
    end)
  end

  @spec list(Exqlite.Sqlite3.db(), String.t(), String.t(), integer() | nil, pos_integer(), String.t() | nil) :: map()
  def list(conn, account, peer, before_id, limit, thread_id \\ nil) do
    lim = min(max(limit || 100, 1), 500)
    {where, params} = list_where(conn, account, peer, before_id, thread_id)
    sql = "SELECT id FROM messages WHERE #{where} ORDER BY timestamp DESC, id DESC LIMIT ?#{length(params) + 1}"
    ids = SQL.query_all(conn, sql, params ++ [lim + 1]) |> Enum.map(&hd/1)
    has_more = length(ids) > lim
    messages = ids |> Enum.take(lim) |> Enum.reverse() |> Enum.map(&fetch(conn, &1))
    %{messages: messages, has_more: has_more}
  end

  @spec search(Exqlite.Sqlite3.db(), String.t(), map()) :: [map()]
  def search(conn, query, opts \\ %{}) do
    lim = min(max(Map.get(opts, :limit) || 50, 1), 200)
    fts_q = sanitize_fts(query)

    if fts_q == "" do
      []
    else
      {where, params} = build_search_filter(opts, [fts_q])

      sql = """
      SELECT m.id, m.account, m.peer, m.type, m.direction, m.sender_nick,
             m.body, m.timestamp, m.thread_id, snippet(messages_fts, 0, '[', ']', '...', 18)
      FROM messages_fts
      JOIN messages m ON m.id = messages_fts.rowid
      WHERE messages_fts MATCH ?1 AND m.retracted = 0 #{where}
      ORDER BY m.timestamp DESC LIMIT ?#{length(params) + 1}
      """

      rows =
        try do
          SQL.query_all(conn, sql, params ++ [lim])
        rescue
          _ -> []
        end

      Enum.map(rows, fn [id, acc, peer, type, dir, nick, body, ts, tid, snip] ->
        %{
          id: id,
          account: acc,
          peer: peer,
          type: type,
          is_muc_pm: type == "chat" and String.contains?(peer, "/"),
          direction: dir,
          sender_nick: nick,
          body: body,
          timestamp: ts,
          thread_id: tid,
          snippet: snip
        }
      end)
    end
  end

  @spec fetch(Exqlite.Sqlite3.db(), integer()) :: map()
  def fetch(conn, id) do
    sql = """
    SELECT id, account, peer, type, direction, sender_nick,
           stanza_id, origin_id, server_id, occupant_id,
           body, timestamp, thread_id, thread_parent_id, reply_to_id, reply_to_jid,
           edited, retracted, retracted_by, retraction_reason,
           delivered_at, displayed_at, encryption
    FROM messages WHERE id = ?1
    """

    [row] = SQL.query_all(conn, sql, [id])
    row_to_message(conn, row)
  end

  defp row_to_message(conn, [
         id, acc, peer, type, dir, nick,
         sid, oid, srvid, occid,
         body, ts, thread, thread_parent, rep_id, rep_jid,
         edited, retracted, ret_by, ret_reason,
         deliv, disp, encryption
       ]) do
    %{
      id: id, account: acc, peer: peer, type: type,
      is_muc_pm: type == "chat" and String.contains?(peer, "/"),
      direction: dir, sender_nick: nick,
      stanza_id: sid, origin_id: oid, server_id: srvid, occupant_id: occid,
      body: body, timestamp: ts, thread_id: thread, thread_parent_id: thread_parent,
      reply_to_id: rep_id, reply_to_jid: rep_jid,
      reply_preview: fetch_reply_preview(conn, acc, peer, rep_id),
      edited: edited == 1, retracted: retracted == 1, retracted_by: ret_by, retraction_reason: ret_reason,
      delivered_at: deliv, displayed_at: disp, encryption: encryption,
      oob: fetch_oob(conn, id),
      reactions: fetch_reactions(conn, id)
    }
  end

  defp fetch_oob(conn, id) do
    SQL.query_all(conn, "SELECT url, desc FROM message_oob WHERE message_id = ?1", [id])
    |> Enum.map(fn [u, d] -> %{url: u, desc: d} end)
  end

  defp fetch_reactions(conn, id) do
    SQL.query_all(conn, "SELECT emoji, sender FROM message_reactions WHERE message_id = ?1 ORDER BY emoji, sender", [id])
    |> Enum.group_by(&hd/1, &Enum.at(&1, 1))
    |> Enum.map(fn {emoji, senders} -> %{emoji: emoji, count: length(senders), senders: senders} end)
  end

  defp do_insert(conn, msg) do
    enc_label =
      case msg[:encryption] do
        %{name: n} when is_binary(n) -> n
        s when is_binary(s) -> s
        _ -> nil
      end

    SQL.run!(
      conn,
      """
      INSERT INTO messages(
        account, peer, type, direction, sender_nick,
        stanza_id, origin_id, server_id, server_id_verified, occupant_id,
        body, timestamp, thread_id, thread_parent_id, reply_to_id, reply_to_jid, encryption
      ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)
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
        if(msg[:server_id_verified] == true, do: 1, else: 0),
        msg[:occupant_id],
        msg.body || "",
        msg.timestamp || System.system_time(:second),
        msg[:thread_id],
        msg[:thread_parent_id],
        msg[:reply_to_id],
        msg[:reply_to_jid],
        enc_label
      ]
    )

    [[id]] = SQL.query_all(conn, "SELECT last_insert_rowid()", [])
    id
  end

  defp insert_oob(_conn, _id, []), do: :ok

  defp insert_oob(conn, id, items) do
    Enum.each(items, fn item ->
      SQL.run!(conn, "INSERT INTO message_oob(message_id, url, desc) VALUES (?1, ?2, ?3)", [id, item.url, item[:desc]])
    end)
  end

  defp find_duplicate(conn, msg) do
    find_server_id_duplicate(conn, msg) ||
      find_client_id_duplicate(conn, msg, "origin_id", msg[:origin_id]) ||
      find_client_id_duplicate(conn, msg, "stanza_id", msg[:stanza_id]) ||
      :none
  end

  defp find_server_id_duplicate(conn, msg) do
    val = msg[:server_id]

    if is_binary(val) and val != "" do
      if msg[:server_id_verified] == true do
        case SQL.query_all(conn, "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 AND server_id = ?3 AND server_id_verified = 1 LIMIT 1", [msg.account, msg.peer, val]) do
          [[id]] -> {:ok, id}
          _ -> find_author_matching_row(conn, msg, "server_id", val)
        end
      else
        find_author_matching_row(conn, msg, "server_id", val)
      end
    end
  end

  defp find_client_id_duplicate(conn, msg, col, val) do
    if is_binary(val) and val != "" do
      find_author_matching_row(conn, msg, col, val)
    end
  end

  defp find_author_matching_row(conn, msg, col, val) do
    opts =
      if msg[:type] == "groupchat" do
        [sender_nick: msg[:sender_nick], occupant_id: msg[:occupant_id], exact_groupchat_nil: true]
      else
        [direction: msg[:direction]]
      end

    {clauses, params} = build_author_sql(opts, 4)

    {clauses, params} =
      if msg[:server_id_verified] == true and is_binary(msg[:server_id]) and msg[:server_id] != "" do
        idx = 4 + length(params)
        {clauses ++ ["NOT (server_id_verified = 1 AND server_id IS NOT NULL AND server_id != '' AND server_id != ?#{idx})"],
         params ++ [msg[:server_id]]}
      else
        {clauses, params}
      end

    extra = if clauses == [], do: "", else: " AND " <> Enum.join(clauses, " AND ")
    sql = "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 AND #{col} = ?3#{extra} ORDER BY id DESC LIMIT 1"

    case SQL.query_all(conn, sql, [msg.account, msg.peer, val | params]) do
      [[id]] -> {:ok, id}
      _ -> nil
    end
  end

  defp maybe_backfill_ids(conn, id, server_id, verified?, occupant_id) do
    if is_binary(server_id) and server_id != "" do
      if verified? do
        # Authoritative room/archive stanza-id always repairs NULL or unverified legacy values.
        SQL.run!(
          conn,
          "UPDATE messages SET server_id = ?1, server_id_verified = 1 WHERE id = ?2 AND (server_id IS NULL OR server_id_verified = 0)",
          [server_id, id]
        )
      else
        SQL.run!(conn, "UPDATE messages SET server_id = ?1 WHERE id = ?2 AND server_id IS NULL", [server_id, id])
      end
    end

    if is_binary(occupant_id) and occupant_id != "" do
      SQL.run!(conn, "UPDATE messages SET occupant_id = ?1 WHERE id = ?2 AND occupant_id IS NULL", [occupant_id, id])
    end

    :ok
  end

  defp find_by_server_id(conn, account, peer, target_id) when is_binary(target_id) do
    sql = """
    SELECT id FROM messages
    WHERE account = ?1 AND peer = ?2 AND server_id = ?3 AND server_id_verified = 1
    ORDER BY id DESC LIMIT 1
    """

    case SQL.query_all(conn, sql, [account, peer, target_id]) do
      [[id]] -> id
      _ -> nil
    end
  end

  defp find_by_server_id(_, _, _, _), do: nil

  defp find_by_any_id_for_author(conn, account, peer, target_id, opts) when is_integer(target_id) do
    case find_by_any_id(conn, account, peer, target_id) do
      nil -> :not_found
      id -> if author_matches?(conn, id, opts), do: {:ok, id}, else: {:error, :sender_mismatch}
    end
  end

  defp find_by_any_id_for_author(conn, account, peer, target_id, opts) when is_binary(target_id) do
    {clauses, params} = build_author_sql(opts, 4)
    extra = if clauses == [], do: "", else: " AND " <> Enum.join(clauses, " AND ")

    sql = """
    SELECT id FROM messages
    WHERE account = ?1 AND peer = ?2
      AND (server_id = ?3 OR origin_id = ?3 OR stanza_id = ?3)#{extra}
    ORDER BY id DESC LIMIT 1
    """

    case SQL.query_all(conn, sql, [account, peer, target_id | params]) do
      [[id]] ->
        {:ok, id}

      _ ->
        if find_by_any_id(conn, account, peer, target_id), do: {:error, :sender_mismatch}, else: :not_found
    end
  end

  defp find_by_any_id_for_author(_, _, _, _, _), do: :not_found

  defp build_author_sql(opts, start_idx) do
    dir = Keyword.get(opts, :direction)
    nick = Keyword.get(opts, :sender_nick)
    occ = Keyword.get(opts, :occupant_id)
    exact_nil? = Keyword.get(opts, :exact_groupchat_nil, false)

    {c1, p1, idx} =
      if is_binary(dir), do: {["direction = ?#{start_idx}"], [dir], start_idx + 1}, else: {[], [], start_idx}

    {c2, p2} =
      cond do
        is_binary(occ) and occ != "" and is_binary(nick) ->
          {["((occupant_id IS NOT NULL AND occupant_id != '' AND occupant_id = ?#{idx}) OR ((occupant_id IS NULL OR occupant_id = '') AND sender_nick = ?#{idx + 1}))"],
           [occ, nick]}

        is_binary(occ) and occ != "" ->
          {["occupant_id = ?#{idx}"], [occ]}

        is_binary(nick) ->
          {["(occupant_id IS NULL OR occupant_id = '') AND sender_nick = ?#{idx}"], [nick]}

        exact_nil? ->
          {["(occupant_id IS NULL OR occupant_id = '') AND sender_nick IS NULL"], []}

        true ->
          {[], []}
      end

    {c1 ++ c2, p1 ++ p2}
  end

  defp find_by_any_id(conn, account, peer, target_id) when is_integer(target_id) do
    case SQL.query_all(conn, "SELECT id FROM messages WHERE account = ?1 AND peer = ?2 AND id = ?3 LIMIT 1", [account, peer, target_id]) do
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

    case SQL.query_all(conn, sql, [account, peer, target_id]) do
      [[id]] -> id
      _ -> nil
    end
  end

  defp find_by_any_id(_, _, _, _), do: nil

  defp author_matches?(conn, id, opts) do
    expected_dir = Keyword.get(opts, :direction)
    expected_nick = Keyword.get(opts, :sender_nick)
    expected_occ = Keyword.get(opts, :occupant_id)

    if is_nil(expected_dir) and is_nil(expected_nick) and is_nil(expected_occ) do
      true
    else
      case SQL.query_all(conn, "SELECT direction, sender_nick, occupant_id FROM messages WHERE id = ?1", [id]) do
        [[dir, nick, occ]] ->
          dir_ok? = is_nil(expected_dir) or dir == expected_dir

          sender_ok? =
            cond do
              is_binary(occ) -> is_binary(expected_occ) and occ == expected_occ
              is_binary(expected_nick) and is_binary(nick) -> nick == expected_nick
              is_binary(expected_nick) or is_binary(expected_occ) -> false
              true -> true
            end

          dir_ok? and sender_ok?

        _ ->
          false
      end
    end
  end

  defp fetch_reply_preview(conn, acc, peer, rep_id) when is_binary(rep_id) and rep_id != "" do
    case find_by_any_id(conn, acc, peer, rep_id) do
      nil ->
        nil

      ref_id ->
        case SQL.query_all(conn, "SELECT id, sender_nick, body FROM messages WHERE id = ?1", [ref_id]) do
          [[id, rn, rb]] -> %{id: id, sender_nick: rn, body: String.slice(rb || "", 0, 140)}
          _ -> nil
        end
    end
  end

  defp fetch_reply_preview(_, _, _, _), do: nil

  defp list_where(conn, account, peer, before_id, thread_id) do
    clauses = ["account = ?1", "peer = ?2"]
    params = [account, peer]

    {clauses, params} =
      if is_integer(before_id) do
        case SQL.query_all(conn, "SELECT timestamp FROM messages WHERE id = ?1", [before_id]) do
          [[before_ts]] ->
            p_ts = length(params) + 1
            p_id = length(params) + 2
            clause = "(timestamp < ?#{p_ts} OR (timestamp = ?#{p_ts} AND id < ?#{p_id}))"
            {clauses ++ [clause], params ++ [before_ts, before_id]}

          _ ->
            {clauses ++ ["id < ?#{length(params) + 1}"], params ++ [before_id]}
        end
      else
        {clauses, params}
      end

    {clauses, params} =
      if is_binary(thread_id) and thread_id != "" do
        {clauses ++ ["thread_id = ?#{length(params) + 1}"], params ++ [thread_id]}
      else
        {clauses, params}
      end

    {Enum.join(clauses, " AND "), params}
  end

  defp build_search_filter(opts, params) do
    {clauses, params} =
      case Map.get(opts, :account) do
        a when is_binary(a) and a != "" -> {["AND m.account = ?#{length(params) + 1}"], params ++ [a]}
        _ -> {[], params}
      end

    {clauses, params} =
      case Map.get(opts, :peer) do
        p when is_binary(p) and p != "" -> {clauses ++ ["AND m.peer = ?#{length(params) + 1}"], params ++ [p]}
        _ -> {clauses, params}
      end

    {Enum.join(clauses, " "), params}
  end

  defp sanitize_fts(query) do
    query
    |> to_string()
    |> String.trim()
    |> String.split(~r/\s+/, trim: true)
    |> Enum.map(fn term -> "\"#{String.replace(term, "\"", "")}\"*" end)
    |> Enum.join(" ")
  end
end
