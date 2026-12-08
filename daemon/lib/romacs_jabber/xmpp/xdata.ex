defmodule RomacsJabber.XMPP.XData do
  @moduledoc """
  Pure XEP-0004 Data Forms parser, normalizer, and XML submit builder.
  Shared across MUC configuration, Ad-Hoc Commands, Registration, Jabber Search,
  and XEP-0128 Disco Extensions.
  """

  alias RomacsJabber.XMPP.{NS, XML}

  @field_types ~w(boolean fixed hidden jid-multi jid-single list-multi list-single text-multi text-private text-single)

  @spec parse(XML.node_t() | nil) :: map() | nil
  def parse(nil), do: nil

  def parse(x_node) do
    reported = parse_reported(XML.child(x_node, "reported"))
    items = x_node |> XML.children("item") |> Enum.map(&parse_item/1)

    %{
      type: XML.attr(x_node, "type", "form"),
      title: XML.child_text(x_node, "title"),
      instructions: x_node |> XML.children("instructions") |> Enum.map(&XML.text/1),
      fields: x_node |> XML.children("field") |> Enum.map(&parse_field/1),
      reported: reported,
      items: items
    }
  end

  @spec build_submit([map()]) :: XML.node_t()
  def build_submit(fields) when is_list(fields) do
    field_elems =
      fields
      |> Enum.reject(&(&1["type"] == "fixed" or &1[:type] == "fixed"))
      |> Enum.map(&build_field/1)

    XML.elem("x", [{"xmlns", NS.xdata()}, {"type", "submit"}], field_elems)
  end

  @spec build_cancel() :: XML.node_t()
  def build_cancel, do: XML.elem("x", [{"xmlns", NS.xdata()}, {"type", "cancel"}], [])

  defp parse_field(field) do
    type = normalize_type(XML.attr(field, "type"))
    options = field |> XML.children("option") |> Enum.flat_map(&parse_option/1)
    raw_values = field |> XML.children("value") |> Enum.map(&XML.text/1)

    %{
      var: XML.attr(field, "var"),
      type: type,
      label: XML.attr(field, "label"),
      description: XML.child_text(field, "desc"),
      required: XML.child(field, "required") != nil,
      options: options,
      values: normalize_values(type, raw_values, options)
    }
  end

  defp parse_option(opt) do
    case XML.child_text(opt, "value") do
      nil -> []
      val -> [%{label: XML.attr(opt, "label") || val, value: val}]
    end
  end

  defp parse_reported(nil), do: []

  defp parse_reported(node) do
    node
    |> XML.children("field")
    |> Enum.map(fn f ->
      %{var: XML.attr(f, "var"), label: XML.attr(f, "label") || XML.attr(f, "var"), type: normalize_type(XML.attr(f, "type"))}
    end)
  end

  defp parse_item(item) do
    item
    |> XML.children("field")
    |> Map.new(fn f ->
      vals = f |> XML.children("value") |> Enum.map(&XML.text/1)
      {XML.attr(f, "var") || "", vals}
    end)
  end

  defp build_field(f) do
    var = f["var"] || f[:var]
    type = f["type"] || f[:type]
    vals = List.wrap(f["values"] || f[:values] || [])
    val_elems = Enum.map(vals, &XML.elem("value", [], [to_string(&1)]))
    attrs = [{"var", var}] ++ if(is_binary(type) and type != "", do: [{"type", type}], else: [])
    XML.elem("field", attrs, val_elems)
  end

  defp normalize_type(t) when t in @field_types, do: t
  defp normalize_type(_), do: "text-single"

  defp normalize_values("boolean", [v | _], _), do: [if(v in ["1", "true"], do: "1", else: "0")]
  defp normalize_values("boolean", [], _), do: []

  defp normalize_values("list-multi", vals, opts) do
    set = MapSet.new(vals)
    opts |> Enum.map(& &1.value) |> Enum.filter(&MapSet.member?(set, &1))
  end

  defp normalize_values("list-single", vals, opts) do
    case normalize_values("list-multi", vals, opts) do
      [first | _] -> [first]
      [] -> Enum.take(vals, 1)
    end
  end

  defp normalize_values(t, vals, _) when t in ["text-multi", "hidden", "jid-multi"], do: vals
  defp normalize_values(_, vals, _), do: Enum.take(vals, 1)
end
