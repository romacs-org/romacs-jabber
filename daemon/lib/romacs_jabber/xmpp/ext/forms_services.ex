defmodule RomacsJabber.XMPP.Ext.FormsServices do
  @moduledoc """
  Interactive XEP-0004 form-driven services:
  - XEP-0050 Ad-Hoc Commands (list, multi-stage execute/prev/next/complete/cancel)
  - XEP-0077 In-Band Registration (get form, submit, unregister)
  - XEP-0055 Jabber Search (get search fields/form, execute search)
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{NS, StanzaBuild, StanzaParse, XData, XML}

  @impl true
  def name, do: :forms_services

  @impl true
  def disco_features(_state), do: [NS.xdata()]

  @impl true
  def rpc_methods do
    [
      "ahc.list",
      "ahc.execute",
      "register.get",
      "register.submit",
      "register.remove",
      "directory.get",
      "directory.search"
    ]
  end

  @impl true
  def handle_rpc(method, params, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      do_rpc(method, params, from, state)
    end
  end

  # XEP-0050 Ad-Hoc Commands

  defp do_rpc("ahc.list", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("ahcl")
    req = StanzaBuild.disco_items_get(id, jid, NS.commands())

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} -> {:ok, %{jid: jid, commands: StanzaParse.disco_items(iq)}}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  defp do_rpc("ahc.execute", %{"jid" => jid, "node" => node} = p, from, state) do
    id = StanzaBuild.generate_id("ahc")
    action = p["action"] || "execute"
    attrs = [{"xmlns", NS.commands()}, {"node", node}, {"action", action}]
    attrs = if is_binary(p["sessionid"]), do: attrs ++ [{"sessionid", p["sessionid"]}], else: attrs
    kids = if is_list(p["fields"]), do: [XData.build_submit(p["fields"])], else: []
    req = StanzaBuild.iq("set", id, jid, [XML.elem("command", attrs, kids)])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} -> {:ok, parse_command_result(jid, iq)}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  # XEP-0077 In-Band Registration

  defp do_rpc("register.get", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("reg")
    req = StanzaBuild.iq("get", id, jid, [XML.elem("query", [{"xmlns", NS.register()}])])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} -> {:ok, parse_register_form(jid, iq)}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  defp do_rpc("register.submit", %{"jid" => jid} = p, from, state) do
    id = StanzaBuild.generate_id("regset")

    kids =
      cond do
        is_list(p["fields"]) and p["use_xdata"] != false ->
          [XData.build_submit(p["fields"])]

        is_list(p["fields"]) ->
          Enum.map(p["fields"], fn f ->
            val = List.first(List.wrap(f["values"] || [])) || ""
            XML.elem(f["var"], [], [val])
          end)

        true ->
          []
      end

    req = StanzaBuild.iq("set", id, jid, [XML.elem("query", [{"xmlns", NS.register()}], kids)])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  defp do_rpc("register.remove", %{"jid" => jid}, from, state) do
    id = StanzaBuild.generate_id("regdel")
    req = StanzaBuild.iq("set", id, jid, [XML.elem("query", [{"xmlns", NS.register()}], [XML.elem("remove")])])
    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, &reply_ok(from, &1, &2)})]}
  end

  # XEP-0055 Jabber Search

  defp do_rpc("directory.get", params, from, state) do
    jid = params["jid"] || state.discovery.search_service || state.jid.domain
    id = StanzaBuild.generate_id("sget")
    req = StanzaBuild.iq("get", id, jid, [XML.elem("query", [{"xmlns", NS.search()}])])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} -> {:ok, parse_search_form(jid, iq)}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  defp do_rpc("directory.search", %{"fields" => fields} = p, from, state) do
    jid = p["jid"] || state.discovery.search_service || state.jid.domain
    id = StanzaBuild.generate_id("srun")

    kids =
      if p["use_xdata"] != false do
        [XData.build_submit(fields)]
      else
        Enum.map(fields, fn f ->
          val = List.first(List.wrap(f["values"] || [])) || ""
          XML.elem(f["var"], [], [val])
        end)
      end

    req = StanzaBuild.iq("set", id, jid, [XML.elem("query", [{"xmlns", NS.search()}], kids)])

    cb = fn s, res ->
      reply =
        case res do
          {:ok, iq} -> {:ok, parse_search_results(jid, iq)}
          {:error, reason} -> {:error, reason}
        end

      {s, [Effect.reply(from, reply)]}
    end

    {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
  end

  # Parsing helpers

  defp parse_command_result(jid, iq) do
    cmd = XML.child(iq, "command", NS.commands())
    actions_el = XML.child(cmd, "actions")

    actions =
      if actions_el do
        actions_el |> XML.children() |> Enum.map(fn {t, _, _} -> XML.strip_prefix(t) end)
      else
        []
      end

    default_action =
      if actions_el do
        XML.attr(actions_el, "execute") ||
          cond do
            "next" in actions -> "next"
            "complete" in actions -> "complete"
            true -> List.first(actions)
          end
      else
        if XML.attr(cmd, "status") == "executing", do: "complete", else: nil
      end

    notes =
      cmd
      |> XML.children("note")
      |> Enum.map(fn n -> %{type: XML.attr(n, "type", "info"), text: XML.text(n)} end)

    %{
      jid: jid,
      node: XML.attr(cmd, "node"),
      sessionid: XML.attr(cmd, "sessionid"),
      status: XML.attr(cmd, "status"),
      actions: actions,
      default_action: default_action,
      notes: notes,
      form: cmd |> XML.child("x", NS.xdata()) |> XData.parse()
    }
  end

  defp parse_register_form(jid, iq) do
    q = XML.child(iq, "query", NS.register())
    xdata = XML.child(q, "x", NS.xdata())
    registered = XML.child(q, "registered") != nil

    if xdata do
      %{jid: jid, registered: registered, use_xdata: true, form: XData.parse(xdata)}
    else
      legacy_fields =
        q
        |> XML.children()
        |> Enum.reject(fn {t, _, _} -> XML.strip_prefix(t) in ["instructions", "registered", "x"] end)
        |> Enum.map(fn {t, _, _} = el ->
          var = XML.strip_prefix(t)
          %{var: var, label: String.capitalize(var), type: if(var == "password", do: "text-private", else: "text-single"), values: [XML.text(el)], required: false, options: []}
        end)

      %{
        jid: jid,
        registered: registered,
        use_xdata: false,
        form: %{type: "form", title: "Register with #{jid}", instructions: List.wrap(XML.child_text(q, "instructions")), fields: legacy_fields, reported: [], items: []}
      }
    end
  end

  defp parse_search_form(jid, iq) do
    q = XML.child(iq, "query", NS.search())
    xdata = XML.child(q, "x", NS.xdata())

    if xdata do
      %{jid: jid, use_xdata: true, form: XData.parse(xdata)}
    else
      fields =
        q
        |> XML.children()
        |> Enum.reject(fn {t, _, _} -> XML.strip_prefix(t) in ["instructions", "x"] end)
        |> Enum.map(fn {t, _, _} = el ->
          var = XML.strip_prefix(t)
          %{var: var, label: String.capitalize(var), type: "text-single", values: [XML.text(el)], required: false, options: []}
        end)

      %{
        jid: jid,
        use_xdata: false,
        form: %{type: "form", title: "Search #{jid}", instructions: List.wrap(XML.child_text(q, "instructions")), fields: fields, reported: [], items: []}
      }
    end
  end

  defp parse_search_results(jid, iq) do
    q = XML.child(iq, "query", NS.search())

    case XML.child(q, "x", NS.xdata()) do
      nil ->
        items =
          q
          |> XML.children("item")
          |> Enum.map(fn it ->
            %{
              "jid" => [XML.attr(it, "jid", "")],
              "first" => [XML.child_text(it, "first") || ""],
              "last" => [XML.child_text(it, "last") || ""],
              "nick" => [XML.child_text(it, "nick") || ""],
              "email" => [XML.child_text(it, "email") || ""]
            }
          end)

        reported = Enum.map(["jid", "nick", "first", "last", "email"], &%{var: &1, label: String.capitalize(&1)})
        %{jid: jid, reported: reported, items: items}

      xdata ->
        parsed = XData.parse(xdata)
        %{jid: jid, reported: parsed.reported, items: parsed.items}
    end
  end

  defp reply_ok(from, s, {:ok, _}), do: {s, [Effect.reply(from, {:ok, %{ok: true}})]}
  defp reply_ok(from, s, {:error, reason}), do: {s, [Effect.reply(from, {:error, reason})]}
end
