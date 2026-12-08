defmodule RomacsJabber.XMPP.Ext.Bookmarks do
  @moduledoc """
  XEP-0402 Bookmarks 2 (PEP) with automatic fallback to XEP-0048 over
  XEP-0049 Private XML Storage, live PEP push handling, and room autojoin.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.JID
  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XML}
  alias RomacsJabber.XMPP.Ext.Muc

  @impl true
  def name, do: :bookmarks

  @impl true
  def disco_features(_state), do: [NS.bookmarks2() <> "+notify"]

  @impl true
  def rpc_methods, do: ["bookmarks.list", "bookmarks.set", "bookmarks.remove"]

  @impl true
  def on_connect(state) do
    id = StanzaBuild.generate_id("bm")
    s2 = %{state | bookmarks: %{state.bookmarks | private_busy: false, private_stale: true, private_queue: []}}
    {s2, [Effect.send_iq(id, bookmarks2_get(id), {:cb, &on_bookmarks2_reply/2})]}
  end

  @impl true
  def handle_message(stanza, %{kind: :pubsub_event, from: from}, state) do
    items_el = stanza |> XML.child("event", NS.pubsub_event()) |> XML.child("items")
    own_sender? = is_nil(from) or from == "" or JID.bare(from) == state.account

    if own_sender? and XML.attr(items_el, "node") == NS.bookmarks2() do
      updated = apply_pep_event(state.bookmarks.items, items_el)
      s2 = %{state | bookmarks: %{state.bookmarks | items: updated, backend: :pep}}
      {:handled, s2, [Effect.publish("bookmarks.updated", %{account: s2.account, bookmarks: updated})]}
    else
      :pass
    end
  end

  def handle_message(_stanza, _parsed, _state), do: :pass

  @impl true
  def handle_rpc("bookmarks.list", _params, _from, state) do
    {:reply, {:ok, %{bookmarks: state.bookmarks.items, backend: Atom.to_string(state.bookmarks.backend)}}, state, []}
  end

  def handle_rpc("bookmarks.set", %{"jid" => jid} = p, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      bm = %{
        jid: JID.bare(jid),
        name: p["name"],
        nick: p["nick"],
        autojoin: p["autojoin"] != false,
        password: p["password"]
      }

      save_bookmark(state, bm, from)
    end
  end

  def handle_rpc("bookmarks.remove", %{"jid" => jid}, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      remove_bookmark(state, JID.bare(jid), from)
    end
  end

  defp on_bookmarks2_reply(state, iq) do
    if XML.attr(iq, "type") == "result" do
      bms = parse_bookmarks2(iq)
      finish_loaded(state, bms, :pep)
    else
      # Fallback to XEP-0048 over XEP-0049 Private XML
      id = StanzaBuild.generate_id("bmpriv")
      {state, [Effect.send_iq(id, private_bookmarks_get(id), {:cb, &on_private_reply/2})]}
    end
  end

  defp on_private_reply(state, iq) do
    if XML.attr(iq, "type") == "result" do
      bms = parse_legacy_bookmarks(iq)
      finish_loaded(state, bms, :private)
    else
      {state, []}
    end
  end

  defp finish_loaded(state, bms, backend) do
    s2 = %{state | bookmarks: %{state.bookmarks | items: bms, backend: backend, private_stale: false}}
    {s3, join_effs} = autojoin(s2, bms)
    {s3, [Effect.publish("bookmarks.updated", %{account: s3.account, bookmarks: bms}) | join_effs]}
  end

  defp autojoin(state, bms) do
    Enum.reduce(bms, {state, []}, fn bm, {acc, effs} ->
      if bm.autojoin do
        nick = bm.nick || acc.jid.local || "user"
        acc2 = State.ensure_room(acc, bm.jid, nick, bm.password)
        {acc2, effs ++ [Effect.send_stanza(Muc.build_join(bm.jid, nick, bm.password))]}
      else
        {acc, effs}
      end
    end)
  end

  @rpc_budget_ms 24_000

  defp rpc_deadline(state) do
    Map.get(state.extensions, :rpc_deadline) || (System.monotonic_time(:millisecond) + @rpc_budget_ms)
  end

  defp save_bookmark(%{bookmarks: %{backend: :private}} = state, bm, from) do
    enqueue_private(state, {:set, bm, from, rpc_deadline(state)})
  end

  defp save_bookmark(state, bm, from) do
    id = StanzaBuild.generate_id("bm")

    cb = fn s, res ->
      case res do
        {:ok, _} ->
          updated = upsert_list(s.bookmarks.items, bm)
          s2 = %{s | bookmarks: %{s.bookmarks | items: updated, backend: :pep}}
          {s2, [Effect.publish("bookmarks.updated", %{account: s2.account, bookmarks: updated}), Effect.reply(from, {:ok, %{ok: true}})]}

        {:error, reason} ->
          # Never silently overwrite XEP-0049 Private XML on a transient PEP failure.
          {s, [Effect.reply(from, {:error, reason})]}
      end
    end

    {:noreply, state, [Effect.send_iq(id, bookmarks2_set(id, bm), {:cb_with_err, cb})]}
  end

  defp remove_bookmark(%{bookmarks: %{backend: :private}} = state, room, from) do
    enqueue_private(state, {:remove, room, from, rpc_deadline(state)})
  end

  defp remove_bookmark(state, room, from) do
    id = StanzaBuild.generate_id("bmret")

    cb = fn s, res ->
      case res do
        {:ok, _} ->
          updated = Enum.reject(s.bookmarks.items, &(&1.jid == room))
          s2 = %{s | bookmarks: %{s.bookmarks | items: updated}}
          {s2, [Effect.publish("bookmarks.updated", %{account: s2.account, bookmarks: updated}), Effect.reply(from, {:ok, %{ok: true}})]}

        {:error, reason} ->
          {s, [Effect.reply(from, {:error, reason})]}
      end
    end

    {:noreply, state, [Effect.send_iq(id, bookmarks2_retract(id, room), {:cb_with_err, cb})]}
  end

  defp enqueue_private(state, op) do
    cond do
      state.bookmarks.private_busy ->
        q = state.bookmarks.private_queue ++ [op]
        {:noreply, %{state | bookmarks: %{state.bookmarks | private_queue: q}}, []}

      Map.get(state.bookmarks, :private_stale, false) ->
        s2 = %{state | bookmarks: %{state.bookmarks | private_busy: true, private_queue: [op]}}
        {s3, effs} = start_private_refresh(s2, [])
        {:noreply, s3, effs}

      true ->
        s2 = %{state | bookmarks: %{state.bookmarks | private_busy: true}}
        {s3, effs} = send_private_op(s2, op)
        {:noreply, s3, effs}
    end
  end

  defp send_private_op(state, {kind, arg, from, deadline}) do
    rem_ms = deadline - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      drain_private_queue(state, [Effect.reply(from, {:error, :timeout})])
    else
      list =
        case kind do
          :set -> upsert_list(state.bookmarks.items, arg)
          :remove -> Enum.reject(state.bookmarks.items, &(&1.jid == arg))
        end

      id = StanzaBuild.generate_id("bmpriv")

      cb = fn s, res ->
        case res do
          {:ok, _} ->
            next = %{s | bookmarks: %{s.bookmarks | items: list, backend: :private, private_stale: false}}
            effs = [Effect.publish("bookmarks.updated", %{account: next.account, bookmarks: list}), Effect.reply(from, {:ok, %{ok: true}})]
            drain_private_queue(next, effs)

          {:error, :timeout_unsent} ->
            handle_private_error(s, :timeout, [Effect.reply(from, {:error, :timeout})])

          {:error, reason} ->
            s_stale = %{s | bookmarks: %{s.bookmarks | private_stale: true}}
            handle_private_error(s_stale, reason, [Effect.reply(from, {:error, reason})])
        end
      end

      {state, [Effect.send_iq(id, private_bookmarks_set(id, list), {:cb_with_err, cb}, min(rem_ms, 20_000))]}
    end
  end

  defp handle_private_error(state, reason, effs) do
    cond do
      state.connection.status != :connected ->
        fail_private_queue(state, reason, effs)

      state.bookmarks.private_queue == [] ->
        {%{state | bookmarks: %{state.bookmarks | private_busy: false}}, effs}

      Map.get(state.bookmarks, :private_stale, false) ->
        start_private_refresh(state, effs)

      true ->
        drain_private_queue(state, effs)
    end
  end

  defp start_private_refresh(state, effs) do
    {live_q, expired_effs} = split_expired_private(state.bookmarks.private_queue)
    s1 = %{state | bookmarks: %{state.bookmarks | private_queue: live_q}}

    case live_q do
      [] ->
        {%{s1 | bookmarks: %{s1.bookmarks | private_busy: false}}, effs ++ expired_effs}

      [{_, _, _, deadline} | _] ->
        rem_ms = max(deadline - System.monotonic_time(:millisecond), 50)
        id = StanzaBuild.generate_id("bmref")

        cb = fn s, res ->
          case res do
            {:ok, iq} ->
              bms = parse_legacy_bookmarks(iq)
              s2 = %{s | bookmarks: %{s.bookmarks | items: bms, backend: :private, private_stale: false}}
              drain_private_queue(s2, [Effect.publish("bookmarks.updated", %{account: s2.account, bookmarks: bms})])

            {:error, err} ->
              fail_private_queue(%{s | bookmarks: %{s.bookmarks | private_stale: true}}, err, [])
          end
        end

        {s1, effs ++ expired_effs ++ [Effect.send_iq(id, private_bookmarks_get(id), {:cb_with_err, cb}, min(rem_ms, 20_000))]}
    end
  end

  defp split_expired_private(queue) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(queue, {[], []}, fn {_, _, caller, deadline} = op, {live, exp} ->
      if deadline <= now, do: {live, exp ++ [Effect.reply(caller, {:error, :timeout})]}, else: {live ++ [op], exp}
    end)
  end

  defp drain_private_queue(state, effs) do
    cond do
      state.connection.status != :connected ->
        fail_private_queue(state, :not_connected, effs)

      state.bookmarks.private_queue == [] ->
        {%{state | bookmarks: %{state.bookmarks | private_busy: false}}, effs}

      Map.get(state.bookmarks, :private_stale, false) ->
        start_private_refresh(state, effs)

      true ->
        [next_op | rest] = state.bookmarks.private_queue
        s2 = %{state | bookmarks: %{state.bookmarks | private_queue: rest, private_busy: true}}
        {s3, next_effs} = send_private_op(s2, next_op)
        {s3, effs ++ next_effs}
    end
  end

  defp fail_private_queue(state, reason, effs) do
    replies = Enum.map(state.bookmarks.private_queue, fn {_kind, _arg, caller, _dl} -> Effect.reply(caller, {:error, reason}) end)
    s2 = %{state | bookmarks: %{state.bookmarks | private_busy: false, private_queue: []}}
    {s2, effs ++ replies}
  end

  defp upsert_list(list, bm) do
    [bm | Enum.reject(list, &(&1.jid == bm.jid))] |> Enum.sort_by(& &1.jid)
  end

  defp apply_pep_event(existing, items_el) do
    retracted =
      items_el
      |> XML.children("retract")
      |> Enum.map(&JID.bare(XML.attr(&1, "id", "")))
      |> MapSet.new()

    added = items_el |> XML.children("item") |> Enum.flat_map(&parse_bm2_item/1)
    added_jids = MapSet.new(added, & &1.jid)

    kept = Enum.reject(existing, &(MapSet.member?(retracted, &1.jid) or MapSet.member?(added_jids, &1.jid)))
    (added ++ kept) |> Enum.sort_by(& &1.jid)
  end

  # XML builders & parsers

  defp bookmarks2_get(id) do
    StanzaBuild.iq("get", id, nil, [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [XML.elem("items", [{"node", NS.bookmarks2()}])])])
  end

  defp bookmarks2_set(id, bm) do
    auto = if bm[:autojoin], do: "true", else: "false"
    kids = [if(bm[:nick], do: XML.elem("nick", [], [bm[:nick]])), if(bm[:password], do: XML.elem("password", [], [bm[:password]]))]
    conf = XML.elem("conference", [{"xmlns", NS.bookmarks2()}, {"name", bm[:name]}, {"autojoin", auto}], kids)
    pub = XML.elem("publish", [{"node", NS.bookmarks2()}], [XML.elem("item", [{"id", bm[:jid]}], [conf])])

    # XEP-0402 §4.2: enforce whitelist + persistence so room passwords are never public.
    pub_opts =
      XML.elem("publish-options", [], [
        XML.elem("x", [{"xmlns", NS.xdata()}, {"type", "submit"}], [
          XML.elem("field", [{"var", "FORM_TYPE"}, {"type", "hidden"}], [XML.elem("value", [], ["http://jabber.org/protocol/pubsub#publish-options"])]),
          XML.elem("field", [{"var", "pubsub#persist_items"}], [XML.elem("value", [], ["true"])]),
          XML.elem("field", [{"var", "pubsub#access_model"}], [XML.elem("value", [], ["whitelist"])]),
          XML.elem("field", [{"var", "pubsub#max_items"}], [XML.elem("value", [], ["max"])])
        ])
      ])

    StanzaBuild.iq("set", id, nil, [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [pub, pub_opts])])
  end

  defp bookmarks2_retract(id, room_jid) do
    ret = XML.elem("retract", [{"node", NS.bookmarks2()}, {"notify", "true"}], [XML.elem("item", [{"id", room_jid}])])
    StanzaBuild.iq("set", id, nil, [XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [ret])])
  end

  defp private_bookmarks_get(id) do
    StanzaBuild.iq("get", id, nil, [
      XML.elem("query", [{"xmlns", NS.private_xml()}], [XML.elem("storage", [{"xmlns", NS.bookmarks_legacy()}])])
    ])
  end

  defp private_bookmarks_set(id, bms) do
    confs =
      Enum.map(bms, fn bm ->
        auto = if bm[:autojoin], do: "true", else: "false"
        kids = [if(bm[:nick], do: XML.elem("nick", [], [bm[:nick]])), if(bm[:password], do: XML.elem("password", [], [bm[:password]]))]
        XML.elem("conference", [{"jid", bm.jid}, {"name", bm[:name]}, {"autojoin", auto}], kids)
      end)

    StanzaBuild.iq("set", id, nil, [
      XML.elem("query", [{"xmlns", NS.private_xml()}], [XML.elem("storage", [{"xmlns", NS.bookmarks_legacy()}], confs)])
    ])
  end

  defp parse_bookmarks2(iq) do
    iq
    |> XML.child("pubsub", NS.pubsub())
    |> XML.child("items")
    |> XML.children("item")
    |> Enum.flat_map(&parse_bm2_item/1)
  end

  defp parse_bm2_item(item) do
    jid = JID.bare(XML.attr(item, "id", ""))
    conf = XML.child(item, "conference", NS.bookmarks2())

    if jid != "" and conf != nil do
      [
        %{
          jid: jid,
          name: XML.attr(conf, "name"),
          autojoin: XML.attr(conf, "autojoin") in ["true", "1"],
          nick: XML.child_text(conf, "nick"),
          password: XML.child_text(conf, "password")
        }
      ]
    else
      []
    end
  end

  defp parse_legacy_bookmarks(iq) do
    iq
    |> XML.child("query", NS.private_xml())
    |> XML.child("storage", NS.bookmarks_legacy())
    |> XML.children("conference")
    |> Enum.flat_map(fn conf ->
      jid = JID.bare(XML.attr(conf, "jid", ""))

      if jid != "" do
        [
          %{
            jid: jid,
            name: XML.attr(conf, "name"),
            autojoin: XML.attr(conf, "autojoin") in ["true", "1"],
            nick: XML.child_text(conf, "nick"),
            password: XML.child_text(conf, "password")
          }
        ]
      else
        []
      end
    end)
  end
end
