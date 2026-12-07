defmodule RomacsJabber.XMPP.XML do
  @moduledoc """
  Pure XML tree representation (`{tag, attrs, children}`) and helpers.
  Matches `Saxy.SimpleForm` directly for zero-copy stanza processing.
  """

  @type attr :: {String.t(), String.t()}
  @type node_t :: {String.t(), [attr()], [node_t() | String.t()]}

  @spec elem(String.t(), [attr()], [node_t() | String.t()]) :: node_t()
  def elem(tag, attrs \\ [], children \\ []) do
    {tag, filter_attrs(attrs), Enum.reject(children, &is_nil/1)}
  end

  @spec encode(node_t()) :: binary()
  def encode(tree) do
    tree
    |> Saxy.encode!()
    |> IO.iodata_to_binary()
  end

  @spec stream_header(String.t(), String.t() | nil) :: binary()
  def stream_header(to_domain, from \\ nil) do
    from_attr = if from, do: " from='#{escape_attr(from)}'", else: ""

    "<?xml version='1.0'?>" <>
      "<stream:stream to='#{escape_attr(to_domain)}'#{from_attr}" <>
      " xmlns='jabber:client'" <>
      " xmlns:stream='http://etherx.jabber.org/streams'" <>
      " version='1.0'>"
  end

  @spec stream_close() :: binary()
  def stream_close, do: "</stream:stream>"

  @spec attr(node_t() | [attr()] | nil, String.t(), term()) :: String.t() | term()
  def attr(nil, _name, default), do: default
  def attr({_tag, attrs, _children}, name, default), do: attr(attrs, name, default)

  def attr(attrs, name, default) when is_list(attrs) do
    case List.keyfind(attrs, name, 0) do
      {^name, val} -> val
      nil -> default
    end
  end

  @spec attr(node_t() | [attr()] | nil, String.t()) :: String.t() | nil
  def attr(node_or_attrs, name), do: attr(node_or_attrs, name, nil)

  @spec xmlns(node_t() | nil) :: String.t() | nil
  def xmlns(node), do: attr(node, "xmlns")

  @spec children(node_t() | nil) :: [node_t()]
  def children(nil), do: []

  def children({_tag, _attrs, kids}) do
    Enum.filter(kids, &is_tuple/1)
  end

  @spec children(node_t() | nil, String.t()) :: [node_t()]
  def children(node, tag) do
    node
    |> children()
    |> Enum.filter(fn {t, _, _} -> strip_prefix(t) == tag or t == tag end)
  end

  @spec children(node_t() | nil, String.t(), String.t()) :: [node_t()]
  def children(node, tag, ns) do
    node
    |> children(tag)
    |> Enum.filter(fn child -> xmlns(child) == ns end)
  end

  @spec child(node_t() | nil, String.t()) :: node_t() | nil
  def child(node, tag), do: List.first(children(node, tag))

  @spec child(node_t() | nil, String.t(), String.t()) :: node_t() | nil
  def child(node, tag, ns), do: List.first(children(node, tag, ns))

  @spec text(node_t() | nil) :: String.t()
  def text(nil), do: ""

  def text({_tag, _attrs, kids}) do
    kids
    |> Enum.filter(&is_binary/1)
    |> IO.iodata_to_binary()
  end

  @spec child_text(node_t() | nil, String.t()) :: String.t() | nil
  def child_text(node, tag) do
    case child(node, tag) do
      nil -> nil
      c -> text(c)
    end
  end

  @spec child_text(node_t() | nil, String.t(), String.t()) :: String.t() | nil
  def child_text(node, tag, ns) do
    case child(node, tag, ns) do
      nil -> nil
      c -> text(c)
    end
  end

  @spec strip_prefix(String.t()) :: String.t()
  def strip_prefix(tag) do
    case String.split(tag, ":", parts: 2) do
      [_, local] -> local
      [local] -> local
    end
  end

  defp filter_attrs(attrs) do
    Enum.reject(attrs, fn {_k, v} -> is_nil(v) end)
  end

  defp escape_attr(str) do
    str
    |> String.replace("&", "&amp;")
    |> String.replace("'", "&apos;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
