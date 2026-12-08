defmodule RomacsJabber.XMPP.Caps do
  @moduledoc """
  Pure XEP-0115 Entity Capabilities hash (`ver`) calculation and `<c>` builder.
  """

  alias RomacsJabber.XMPP.{NS, XML}

  @node_uri "https://github.com/romacs-org/romacs-jabber"

  @spec node_uri() :: String.t()
  def node_uri, do: @node_uri

  @spec identity() :: map()
  def identity do
    %{category: "client", type: "pc", lang: "", name: "romacs-jabber"}
  end

  @spec compute_ver([map()], [String.t()], [map()]) :: String.t()
  def compute_ver(identities, features, forms \\ []) do
    id_part =
      identities
      |> Enum.map(fn i ->
        "#{i[:category] || ""}/#{i[:type] || ""}/#{i[:lang] || ""}/#{i[:name] || ""}<"
      end)
      |> Enum.uniq()
      |> Enum.sort()

    feat_part =
      features
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(&"#{&1}<")

    form_part =
      forms
      |> Enum.sort_by(&form_type/1)
      |> Enum.map(&encode_form/1)

    s = IO.iodata_to_binary([id_part, feat_part, form_part])
    :crypto.hash(:sha, s) |> Base.encode64()
  end

  @spec presence_element([String.t()]) :: XML.node_t()
  def presence_element(features) do
    ver = compute_ver([identity()], features)
    XML.elem("c", [{"xmlns", NS.caps()}, {"hash", "sha-1"}, {"node", @node_uri}, {"ver", ver}])
  end

  @spec parse_presence_caps(XML.node_t()) :: map() | nil
  def parse_presence_caps(stanza) do
    case XML.child(stanza, "c", NS.caps()) do
      nil ->
        nil

      c ->
        %{
          hash: XML.attr(c, "hash"),
          node: XML.attr(c, "node"),
          ver: XML.attr(c, "ver")
        }
    end
  end

  defp form_type(form) do
    case Enum.find(form[:fields] || [], &(&1[:var] == "FORM_TYPE")) do
      %{values: [ft | _]} -> ft
      _ -> ""
    end
  end

  defp encode_form(form) do
    ft = form_type(form)

    fields =
      (form[:fields] || [])
      |> Enum.reject(&(&1[:var] == "FORM_TYPE"))
      |> Enum.sort_by(&(&1[:var] || ""))
      |> Enum.map(fn f ->
        vals = (f[:values] || []) |> Enum.sort() |> Enum.map(&"#{&1}<")
        ["#{f[:var]}<", vals]
      end)

    ["#{ft}<", fields]
  end
end
