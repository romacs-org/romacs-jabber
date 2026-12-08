defmodule RomacsJabber.XMPP.Ext.Info do
  @moduledoc """
  Entity info extensions: XEP-0199 Ping (with RTT measurement), XEP-0092 Version,
  XEP-0202 Entity Time, XEP-0012 Last Activity, and XEP-0054 vCard get & set.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.{NS, StanzaBuild, StanzaParse, XML}

  @impl true
  def name, do: :info

  @impl true
  def disco_features(_state), do: [NS.ping(), NS.version(), NS.time(), NS.last_activity(), NS.vcard()]

  @impl true
  def rpc_methods, do: ["info.ping", "info.version", "info.time", "info.last_activity", "info.resources", "vcard.get", "vcard.set"]

  @impl true
  def handle_iq(iq, state) do
    type = XML.attr(iq, "type")
    id = XML.attr(iq, "id")
    from = XML.attr(iq, "from")

    cond do
      type == "get" and XML.child(iq, "ping", NS.ping()) != nil ->
        {:handled, state, [Effect.send_stanza(StanzaBuild.pong_iq(id, from))]}

      type == "get" and XML.child(iq, "query", NS.version()) != nil ->
        {:handled, state, [Effect.send_stanza(StanzaBuild.version_result(id, from))]}

      type == "get" and XML.child(iq, "time", NS.time()) != nil ->
        {:handled, state, [Effect.send_stanza(StanzaBuild.time_result(id, from))]}

      type == "get" and XML.child(iq, "query", NS.last_activity()) != nil ->
        {:handled, state, [Effect.send_stanza(StanzaBuild.last_activity_result(id, from, 0))]}

      true ->
        :pass
    end
  end

  @impl true
  def handle_rpc("info.resources", %{"jid" => jid}, _from, state) do
    {:reply, {:ok, %{resources: State.connected_resources(state, jid)}}, state, []}
  end

  def handle_rpc(method, params, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      do_rpc(method, params, from, state)
    end
  end

  defp do_rpc("info.ping", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("ping")
    t0 = System.monotonic_time(:millisecond)

    cb = fn s, res ->
      rtt = System.monotonic_time(:millisecond) - t0

      reply =
        case res do
          {:ok, _iq} -> {:ok, %{jid: jid, rtt_ms: rtt, ok: true}}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, StanzaBuild.ping_iq(id, jid), {:cb_with_err, cb})]}
  end

  defp do_rpc("info.version", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("ver")

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} ->
            q = XML.child(iq, "query", NS.version())
            {:ok, %{jid: jid, name: XML.child_text(q, "name"), version: XML.child_text(q, "version"), os: XML.child_text(q, "os")}}

          {:error, reason} ->
            {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, StanzaBuild.version_get(id, jid), {:cb_with_err, cb})]}
  end

  defp do_rpc("info.time", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("time")

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} ->
            t = XML.child(iq, "time", NS.time())
            {:ok, %{jid: jid, tzo: XML.child_text(t, "tzo"), utc: XML.child_text(t, "utc")}}

          {:error, reason} ->
            {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, StanzaBuild.time_get(id, jid), {:cb_with_err, cb})]}
  end

  defp do_rpc("info.last_activity", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("last")

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} ->
            q = XML.child(iq, "query", NS.last_activity())
            secs = case Integer.parse(to_string(XML.attr(q, "seconds", "0"))) do
              {n, _} -> n
              _ -> 0
            end
            {:ok, %{jid: jid, seconds: secs, status: XML.text(q)}}

          {:error, reason} ->
            {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, StanzaBuild.last_activity_get(id, jid), {:cb_with_err, cb})]}
  end

  defp do_rpc("vcard.get", params, from, state) do
    jid = params["jid"]
    id = StanzaBuild.generate_id("vc")
    req = StanzaBuild.iq("get", id, jid, [XML.elem("vCard", [{"xmlns", NS.vcard()}])])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} -> {:ok, %{vcard: parse_vcard(iq)}}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  @vcard_rpc_budget_ms 24_000

  defp do_rpc("vcard.set", %{"vcard" => vc}, from, state) when is_map(vc) do
    # Serialize per-account GET -> patch -> SET with a shared caller deadline.
    deadline = Map.get(state.extensions, :rpc_deadline) || (System.monotonic_time(:millisecond) + @vcard_rpc_budget_ms)
    vc_state = Map.get(state.extensions, :vcard_write, %{busy: false, queue: []})

    if vc_state.busy do
      next_ext = Map.put(state.extensions, :vcard_write, %{vc_state | queue: vc_state.queue ++ [{vc, from, deadline}]})
      {:noreply, %{state | extensions: next_ext}, []}
    else
      next_ext = Map.put(state.extensions, :vcard_write, %{vc_state | busy: true})
      {s2, effs} = start_vcard_save(%{state | extensions: next_ext}, vc, from, deadline)
      {:noreply, s2, effs}
    end
  end

  defp start_vcard_save(state, vc, from, deadline) do
    rem_ms = deadline - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      finish_vcard_save(state, from, {:error, :timeout})
    else
      get_id = StanzaBuild.generate_id("vcget")
      get_req = StanzaBuild.iq("get", get_id, nil, [XML.elem("vCard", [{"xmlns", NS.vcard()}])])

      cb_get = fn s, res ->
        case res do
          {:ok, iq} ->
            send_patched_vcard(s, XML.child(iq, "vCard", NS.vcard()), vc, from, deadline)

          {:error_iq, iq, reason} ->
            if StanzaParse.stanza_error_condition(iq) == "item-not-found" do
              send_patched_vcard(s, nil, vc, from, deadline)
            else
              finish_vcard_save(s, from, {:error, reason})
            end

          {:error, reason} ->
            finish_vcard_save(s, from, {:error, reason})
        end
      end

      {state, [Effect.send_iq(get_id, get_req, {:cb_iq, cb_get}, min(rem_ms, 20_000))]}
    end
  end

  defp send_patched_vcard(state, existing_vc, vc, from, deadline) do
    rem_ms = deadline - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      finish_vcard_save(state, from, {:error, :timeout})
    else
      patched = patch_vcard(existing_vc, vc)
      set_id = StanzaBuild.generate_id("vcset")
      set_req = StanzaBuild.iq("set", set_id, nil, [patched])

      cb_set = fn s2, set_res ->
        reply =
          case set_res do
            {:ok, _} -> {:ok, %{ok: true}}
            {:error, reason} -> {:error, reason}
          end

        finish_vcard_save(s2, from, reply)
      end

      {state, [Effect.send_iq(set_id, set_req, {:cb_with_err, cb_set}, min(rem_ms, 20_000))]}
    end
  end

  defp finish_vcard_save(state, from, reply) do
    vc_state = Map.get(state.extensions, :vcard_write, %{busy: false, queue: []})
    base_effs = [Effect.reply(from, reply)]

    cond do
      state.connection.status != :connected ->
        err_replies = Enum.map(vc_state.queue, fn {_vc, caller, _dl} -> Effect.reply(caller, {:error, :not_connected}) end)
        next_ext = Map.put(state.extensions, :vcard_write, %{busy: false, queue: []})
        {%{state | extensions: next_ext}, base_effs ++ err_replies}

      vc_state.queue == [] ->
        next_ext = Map.put(state.extensions, :vcard_write, %{busy: false, queue: []})
        {%{state | extensions: next_ext}, base_effs}

      true ->
        [{next_vc, next_from, next_dl} | rest] = vc_state.queue
        next_ext = Map.put(state.extensions, :vcard_write, %{busy: true, queue: rest})
        {s2, next_effs} = start_vcard_save(%{state | extensions: next_ext}, next_vc, next_from, next_dl)
        {s2, base_effs ++ next_effs}
    end
  end

  @spec parse_vcard(XML.node_t()) :: map()
  def parse_vcard(iq) do
    vc = XML.child(iq, "vCard", NS.vcard())
    n = XML.child(vc, "N")
    photo = XML.child(vc, "PHOTO")

    emails =
      vc
      |> XML.children("EMAIL")
      |> Enum.map(fn e -> XML.child_text(e, "USERID") end)
      |> Enum.reject(&is_nil/1)

    phones =
      vc
      |> XML.children("TEL")
      |> Enum.map(fn t -> XML.child_text(t, "NUMBER") end)
      |> Enum.reject(&is_nil/1)

    addresses =
      vc
      |> XML.children("ADR")
      |> Enum.map(fn a ->
        %{
          street: XML.child_text(a, "STREET"),
          locality: XML.child_text(a, "LOCALITY"),
          region: XML.child_text(a, "REGION"),
          pcode: XML.child_text(a, "PCODE"),
          country: XML.child_text(a, "CTRY")
        }
      end)

    %{
      full_name: XML.child_text(vc, "FN"),
      nickname: XML.child_text(vc, "NICKNAME"),
      family: XML.child_text(n, "FAMILY"),
      given: XML.child_text(n, "GIVEN"),
      middle: XML.child_text(n, "MIDDLE"),
      url: XML.child_text(vc, "URL"),
      desc: XML.child_text(vc, "DESC"),
      org: vc |> XML.child("ORG") |> XML.child_text("ORGNAME"),
      title: XML.child_text(vc, "TITLE"),
      email: List.first(emails),
      emails: emails,
      phones: phones,
      addresses: addresses,
      photo_type: photo && XML.child_text(photo, "TYPE"),
      photo_b64: photo && XML.child_text(photo, "BINVAL")
    }
  end

  @spec patch_vcard(XML.node_t() | nil, map()) :: XML.node_t()
  def patch_vcard(nil, vc), do: build_vcard(vc)

  def patch_vcard({_tag, attrs, existing_kids}, vc) do
    updated_kids =
      existing_kids
      |> maybe_patch_simple("FN", vc, "full_name")
      |> maybe_patch_simple("NICKNAME", vc, "nickname")
      |> maybe_patch_simple("URL", vc, "url")
      |> maybe_patch_simple("DESC", vc, "desc")
      |> maybe_patch_simple("TITLE", vc, "title")
      |> maybe_patch_n(vc)
      |> maybe_patch_org(vc)
      |> maybe_patch_emails(vc)
      |> maybe_patch_phones(vc)
      |> maybe_patch_photo(vc)

    {"vCard", attrs, updated_kids}
  end

  defp maybe_patch_simple(kids, tag, vc, key) do
    if Map.has_key?(vc, key) do
      rest = reject_tag(kids, tag)
      case opt_elem(tag, vc[key]) do
        nil -> rest
        el -> rest ++ [el]
      end
    else
      kids
    end
  end

  defp maybe_patch_n(kids, vc) do
    if Enum.any?(["family", "given", "middle"], &Map.has_key?(vc, &1)) do
      old_n = Enum.find(kids, &tag_is?(&1, "N"))
      old_kids = if old_n, do: elem(old_n, 2), else: []

      new_n_kids =
        old_kids
        |> maybe_patch_simple("FAMILY", vc, "family")
        |> maybe_patch_simple("GIVEN", vc, "given")
        |> maybe_patch_simple("MIDDLE", vc, "middle")

      rest = reject_tag(kids, "N")
      if new_n_kids == [], do: rest, else: rest ++ [XML.elem("N", [], new_n_kids)]
    else
      kids
    end
  end

  defp maybe_patch_org(kids, vc) do
    if Map.has_key?(vc, "org") do
      rest = reject_tag(kids, "ORG")
      if is_binary(vc["org"]) and vc["org"] != "" do
        rest ++ [XML.elem("ORG", [], [XML.elem("ORGNAME", [], [vc["org"]])])]
      else
        rest
      end
    else
      kids
    end
  end

  defp maybe_patch_emails(kids, vc) do
    if Map.has_key?(vc, "emails") or Map.has_key?(vc, "email") do
      rest = reject_tag(kids, "EMAIL")

      emails =
        List.wrap(vc["emails"] || if(vc["email"], do: [vc["email"]], else: []))
        |> Enum.reject(&(&1 == "" or is_nil(&1)))
        |> Enum.map(&XML.elem("EMAIL", [], [XML.elem("INTERNET"), XML.elem("USERID", [], [&1])]))

      rest ++ emails
    else
      kids
    end
  end

  defp maybe_patch_phones(kids, vc) do
    if Map.has_key?(vc, "phones") do
      rest = reject_tag(kids, "TEL")

      phones =
        List.wrap(vc["phones"] || [])
        |> Enum.reject(&(&1 == "" or is_nil(&1)))
        |> Enum.map(&XML.elem("TEL", [], [XML.elem("VOICE"), XML.elem("NUMBER", [], [&1])]))

      rest ++ phones
    else
      kids
    end
  end

  defp maybe_patch_photo(kids, vc) do
    if Map.has_key?(vc, "photo_b64") do
      rest = reject_tag(kids, "PHOTO")

      if is_binary(vc["photo_b64"]) and vc["photo_b64"] != "" do
        rest ++
          [
            XML.elem("PHOTO", [], [
              XML.elem("TYPE", [], [vc["photo_type"] || "image/png"]),
              XML.elem("BINVAL", [], [vc["photo_b64"]])
            ])
          ]
      else
        rest
      end
    else
      kids
    end
  end

  defp reject_tag(kids, tag), do: Enum.reject(kids, &tag_is?(&1, tag))
  defp tag_is?({t, _, _}, tag), do: XML.strip_prefix(t) == tag
  defp tag_is?(_, _), do: false

  @spec build_vcard(map()) :: XML.node_t()
  def build_vcard(vc) do
    n_kids = [
      opt_elem("FAMILY", vc["family"]),
      opt_elem("GIVEN", vc["given"]),
      opt_elem("MIDDLE", vc["middle"])
    ]

    n_elem = if Enum.any?(n_kids), do: XML.elem("N", [], n_kids)

    emails =
      List.wrap(vc["emails"] || if(vc["email"], do: [vc["email"]], else: []))
      |> Enum.reject(&(&1 == "" or is_nil(&1)))
      |> Enum.map(fn e ->
        XML.elem("EMAIL", [], [XML.elem("INTERNET"), XML.elem("USERID", [], [e])])
      end)

    phones =
      List.wrap(vc["phones"] || [])
      |> Enum.reject(&(&1 == "" or is_nil(&1)))
      |> Enum.map(fn num ->
        XML.elem("TEL", [], [XML.elem("VOICE"), XML.elem("NUMBER", [], [num])])
      end)

    photo_elem =
      if is_binary(vc["photo_b64"]) and vc["photo_b64"] != "" do
        XML.elem("PHOTO", [], [
          XML.elem("TYPE", [], [vc["photo_type"] || "image/png"]),
          XML.elem("BINVAL", [], [vc["photo_b64"]])
        ])
      end

    kids =
      [
        opt_elem("FN", vc["full_name"]),
        n_elem,
        opt_elem("NICKNAME", vc["nickname"]),
        opt_elem("URL", vc["url"]),
        opt_elem("DESC", vc["desc"]),
        opt_elem("TITLE", vc["title"]),
        if(is_binary(vc["org"]) and vc["org"] != "", do: XML.elem("ORG", [], [XML.elem("ORGNAME", [], [vc["org"]])])),
        photo_elem
      ] ++ emails ++ phones

    XML.elem("vCard", [{"xmlns", NS.vcard()}], kids)
  end

  defp opt_elem(_tag, nil), do: nil
  defp opt_elem(_tag, ""), do: nil
  defp opt_elem(tag, val), do: XML.elem(tag, [], [to_string(val)])
end
