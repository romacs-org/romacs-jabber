defmodule RomacsJabber.Protocol do
  @moduledoc """
  Pure NDJSON JSON-RPC 2.0 framing and error formatting per CONTRACT.md.
  """

  @max_line 1_048_576
  @protocol_version [1, 0]

  @capabilities [
    "accounts.configure",
    "accounts.connect",
    "accounts.disconnect",
    "accounts.status",
    "presence.set",
    "csi.set",
    "roster.list",
    "roster.add",
    "roster.remove",
    "roster.rename",
    "roster.subscription",
    "conversations.list",
    "messages.list",
    "messages.send",
    "messages.correct",
    "messages.react",
    "messages.retract",
    "messages.mark_read",
    "messages.search",
    "chatstate.send",
    "mam.sync",
    "muc.join",
    "muc.leave",
    "muc.subject",
    "muc.participants",
    "muc.invite",
    "muc.kick",
    "muc.ban",
    "bookmarks.list",
    "bookmarks.set",
    "bookmarks.remove",
    "upload.file",
    "blocking.list",
    "blocking.block",
    "blocking.unblock",
    "disco.info",
    "disco.items",
    "vcard.get",
    "preview.fetch",
    "debug.subscribe_xml",
    "debug.xml_tail"
  ]

  def max_line, do: @max_line
  def capabilities, do: @capabilities

  @spec encode_hello(String.t(), String.t()) :: binary()
  def encode_hello(db_path, epoch) do
    encode_line(%{
      "hello" => "romacs-jabber",
      "version" => @protocol_version,
      "capabilities" => @capabilities,
      "max_line" => @max_line,
      "db" => db_path,
      "epoch" => epoch
    })
  end

  @spec decode_request(binary()) ::
          {:ok, %{id: term(), method: String.t(), params: map()}}
          | {:error, integer(), String.t(), String.t(), term()}
  def decode_request(line) when byte_size(line) > @max_line do
    {:error, -32600, "frame_too_large", "Frame exceeds max_line (#{@max_line} bytes)", nil}
  end

  def decode_request(line) do
    case :json.decode(line) do
      %{"method" => method} = msg when is_binary(method) ->
        params =
          case Map.get(msg, "params") do
            p when is_map(p) -> p
            nil -> %{}
            _ -> :invalid
          end

        if params == :invalid do
          {:error, -32602, "invalid_params", "params must be a JSON object", Map.get(msg, "id")}
        else
          {:ok, %{id: Map.get(msg, "id"), method: method, params: params}}
        end

      msg when is_map(msg) ->
        {:error, -32600, "invalid_request", "Missing string method", Map.get(msg, "id")}

      _ ->
        {:error, -32600, "invalid_request", "Request must be a JSON object", nil}
    end
  rescue
    _ -> {:error, -32700, "parse_error", "Malformed JSON line", nil}
  end

  @spec encode_result(term(), term()) :: binary()
  def encode_result(id, result) do
    encode_line(%{"jsonrpc" => "2.0", "id" => id, "result" => normalize(result)})
  end

  @spec encode_error(term(), integer(), String.t(), String.t()) :: binary()
  def encode_error(id, code, kind, message) do
    encode_line(%{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{
        "code" => code,
        "message" => to_string(message),
        "data" => %{"kind" => to_string(kind)}
      }
    })
  end

  @spec encode_event(String.t(), map()) :: binary()
  def encode_event(method, params) do
    encode_line(%{"jsonrpc" => "2.0", "method" => method, "params" => normalize(params)})
  end

  defp encode_line(map) do
    [map |> :json.encode(), "\n"] |> IO.iodata_to_binary()
  end

  defp normalize(val) when is_struct(val), do: val |> Map.from_struct() |> normalize()

  defp normalize(val) when is_map(val) do
    Map.new(val, fn {k, v} -> {to_string(k), normalize(v)} end)
  end

  defp normalize(val) when is_list(val), do: Enum.map(val, &normalize/1)
  defp normalize(nil), do: :null
  defp normalize(val) when is_boolean(val), do: val
  defp normalize(val) when is_atom(val), do: Atom.to_string(val)
  defp normalize(val), do: val
end
