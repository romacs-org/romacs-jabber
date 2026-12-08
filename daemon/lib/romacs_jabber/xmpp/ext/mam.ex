defmodule RomacsJabber.XMPP.Ext.Mam do
  @moduledoc """
  XEP-0313 Message Archive Management with multi-page RSM pagination,
  per-archive cursors, and MUC archive sync.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Store
  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{NS, StanzaBuild, StanzaParse, XML}

  @default_page_size 50
  @default_max_pages 10

  @impl true
  def name, do: :mam

  @impl true
  def rpc_methods, do: ["mam.sync"]

  @impl true
  def on_connect(state) do
    start_sync(state, nil, @default_page_size, @default_max_pages)
  end

  @impl true
  def handle_rpc("mam.sync", p, _from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      dir = if p["direction"] == "backfill", do: :backfill, else: :sync
      {s2, effs} = start_sync(state, p["peer"], p["max"] || @default_page_size, p["max_pages"] || @default_max_pages, dir)
      {:reply, {:ok, %{started: true}}, s2, effs}
    end
  end

  @spec valid_result?(map(), map()) :: boolean()
  def valid_result?(state, %{is_mam: true, mam_query_id: qid} = msg) when is_binary(qid) do
    case Map.get(state.mam.queries, qid) do
      nil ->
        false

      ctx ->
        from = msg[:mam_from]

        if ctx.is_room do
          # Require exact bare room JID (never accept an occupant full JID).
          from == ctx.peer
        else
          is_nil(from) or from == "" or from == state.account
        end
    end
  end

  def valid_result?(_state, _msg), do: false

  @spec bump_fetched(map(), String.t() | nil) :: map()
  def bump_fetched(state, qid) when is_binary(qid) do
    case Map.get(state.mam.queries, qid) do
      nil ->
        state

      ctx ->
        queries = Map.put(state.mam.queries, qid, %{ctx | fetched: ctx.fetched + 1})
        %{state | mam: %{state.mam | queries: queries}}
    end
  end

  def bump_fetched(state, _), do: state

  @spec start_sync(map(), String.t() | nil, pos_integer(), pos_integer(), :sync | :backfill) :: {map(), [Effect.t()]}
  def start_sync(state, peer, page_size, max_pages, direction \\ :sync) do
    archive = peer || state.account
    newest_cursor = Store.get_mam_cursor(state.account, archive)
    oldest_cursor = Store.get_mam_cursor(state.account, archive <> "#oldest")
    is_room = is_binary(peer) and Map.has_key?(state.muc.rooms, peer)

    mode =
      case direction do
        :backfill ->
          if oldest_cursor && is_binary(oldest_cursor.last_id) do
            {:backward, oldest_cursor.last_id}
          else
            {:backward, :last}
          end

        :sync ->
          if newest_cursor && is_binary(newest_cursor.last_id) do
            {:forward, newest_cursor.last_id}
          else
            {:backward, :last}
          end
      end

    request_page(state, %{
      archive: archive,
      peer: peer,
      is_room: is_room,
      page_size: page_size,
      pages_left: max_pages,
      fetched: 0,
      mode: mode,
      newest_id: newest_cursor && newest_cursor.last_id,
      oldest_id: oldest_cursor && oldest_cursor.last_id
    })
  end

  defp request_page(state, ctx) do
    qid = StanzaBuild.generate_id("mam")
    id = StanzaBuild.generate_id("mamiq")

    opts =
      %{to: if(ctx.is_room, do: ctx.peer), with: if(not ctx.is_room, do: ctx.peer), max: ctx.page_size}
      |> put_rsm_cursor(ctx.mode)

    s2 = %{state | mam: %{syncing: true, queries: Map.put(state.mam.queries, qid, ctx)}}

    start_eff =
      Effect.publish("mam.progress", %{
        account: s2.account,
        peer: ctx.peer,
        status: "syncing",
        fetched: ctx.fetched,
        done: false
      })

    cb = fn s, res -> on_page_fin(s, qid, res) end
    {s2, [start_eff, Effect.send_iq(id, build_mam_query(id, qid, opts), {:cb_with_err, cb})]}
  end

  defp on_page_fin(state, qid, res) do
    {ctx, rest} = Map.pop(state.mam.queries, qid)
    s2 = %{state | mam: %{state.mam | queries: rest}}

    case {ctx, res} do
      {nil, _} -> {s2, []}
      {ctx, {:error, reason}} -> finish_sync_error(s2, ctx, reason)
      {ctx, {:ok, iq}} -> handle_page_ok(s2, ctx, StanzaParse.mam_fin(iq))
    end
  end

  defp finish_sync_error(state, ctx, reason) do
    s2 = %{state | mam: %{state.mam | syncing: map_size(state.mam.queries) > 0}}

    eff =
      Effect.publish("mam.progress", %{
        account: s2.account,
        peer: ctx.peer,
        status: "error",
        error: to_string(reason),
        fetched: ctx.fetched,
        done: true
      })

    {s2, [eff]}
  end

  defp handle_page_ok(state, ctx, fin) do
    newest = pick_newest(ctx.mode, ctx.newest_id, fin.last)
    oldest = pick_oldest(ctx.mode, ctx.oldest_id, fin.first)

    if not fin.complete and ctx.pages_left > 1 and next_cursor(ctx.mode, fin) != nil do
      next_ctx = %{ctx | pages_left: ctx.pages_left - 1, mode: next_cursor(ctx.mode, fin), newest_id: newest, oldest_id: oldest}
      request_page(state, next_ctx)
    else
      finish_sync_ok(state, ctx, newest, oldest, fin.complete)
    end
  end

  defp finish_sync_ok(state, ctx, newest, oldest, complete?) do
    now = System.system_time(:second)
    if is_binary(newest), do: Store.put_mam_cursor(state.account, ctx.archive, newest, now)
    if is_binary(oldest), do: Store.put_mam_cursor(state.account, ctx.archive <> "#oldest", oldest, now)
    s2 = %{state | mam: %{state.mam | syncing: map_size(state.mam.queries) > 0}}

    eff =
      Effect.publish("mam.progress", %{
        account: s2.account,
        peer: ctx.peer,
        status: "done",
        fetched: ctx.fetched,
        complete: complete?,
        done: true
      })

    {s2, [eff]}
  end

  defp put_rsm_cursor(opts, {:forward, after_id}), do: Map.put(opts, :after, after_id)
  defp put_rsm_cursor(opts, {:backward, before_id}), do: Map.put(opts, :before, before_id)

  defp pick_newest({:forward, _}, prev, last), do: last || prev
  defp pick_newest({:backward, :last}, prev, last), do: last || prev
  defp pick_newest({:backward, _}, prev, _last), do: prev

  defp pick_oldest({:backward, _}, prev, first), do: first || prev
  defp pick_oldest({:forward, _}, prev, _first), do: prev

  defp next_cursor({:forward, _}, %{last: last}) when is_binary(last) and last != "", do: {:forward, last}
  defp next_cursor({:backward, _}, %{first: first}) when is_binary(first) and first != "", do: {:backward, first}
  defp next_cursor(_, _), do: nil

  defp build_mam_query(id, query_id, opts) do
    fields =
      [xdata_field("FORM_TYPE", NS.mam(), "hidden")] ++
        maybe_field("with", opts[:with]) ++
        maybe_field("start", opts[:start]) ++
        maybe_field("end", opts[:end])

    form = XML.elem("x", [{"xmlns", NS.xdata()}, {"type", "submit"}], fields)
    rsm = build_rsm(opts[:max] || 50, opts[:before], opts[:after])
    query = XML.elem("query", [{"xmlns", NS.mam()}, {"queryid", query_id}], [form, rsm])
    StanzaBuild.iq("set", id, opts[:to], [query])
  end

  defp xdata_field(var, value, type \\ nil) do
    XML.elem("field", [{"var", var}, {"type", type}], [XML.elem("value", [], [value])])
  end

  defp maybe_field(_var, nil), do: []
  defp maybe_field(_var, ""), do: []
  defp maybe_field(var, val), do: [xdata_field(var, val)]

  defp build_rsm(max, before_id, after_id) do
    kids = [
      XML.elem("max", [], [Integer.to_string(max)]),
      case before_id do
        :last -> XML.elem("before", [], [])
        b when is_binary(b) -> XML.elem("before", [], [b])
        _ -> nil
      end,
      if(is_binary(after_id), do: XML.elem("after", [], [after_id]))
    ]

    XML.elem("set", [{"xmlns", NS.rsm()}], kids)
  end
end
