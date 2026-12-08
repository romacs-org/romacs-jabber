defmodule RomacsJabber.Services.LinkPreview do
  @moduledoc """
  Bounded, cached OpenGraph / HTML title preview fetcher.
  """

  alias RomacsJabber.Store
  alias RomacsJabber.Services.SafeHttp

  @max_bytes 65_536

  @spec fetch(String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(url) when is_binary(url) do
    case Store.get_preview(url) do
      %{} = cached ->
        {:ok, cached}

      nil ->
        do_fetch(url)
    end
  end

  defp do_fetch(url) do
    case SafeHttp.get(url, max_bytes: @max_bytes, timeout: 6_000) do
      {:ok, %{status: code, headers: resp_headers, body: body}} when code in 200..299 ->
        ct = SafeHttp.find_header(resp_headers, "content-type")
        preview = parse_preview(url, ct, binary_part(body, 0, min(byte_size(body), @max_bytes)))
        Store.put_preview(preview)
        {:ok, preview}

      {:ok, %{status: code}} ->
        {:error, "HTTP #{code}"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp parse_preview(url, ct, chunk) do
    if is_binary(ct) and String.contains?(String.downcase(ct), "html") do
      %{
        url: url,
        title: extract_meta(chunk, "og:title") || extract_title(chunk),
        description: extract_meta(chunk, "og:description") || extract_meta(chunk, "description"),
        site_name: extract_meta(chunk, "og:site_name"),
        content_type: ct
      }
    else
      %{url: url, title: nil, description: nil, site_name: nil, content_type: ct}
    end
  end

  defp extract_title(html) do
    case Regex.run(~r/<title[^>]*>(.*?)<\/title>/is, html) do
      [_, t] -> clean_text(t)
      _ -> nil
    end
  end

  defp extract_meta(html, key) do
    esc = Regex.escape(key)

    patterns = [
      ~r/<meta[^>]+(?:property|name)=["']#{esc}["'][^>]+content=["']([^"']+)["']/i,
      ~r/<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name)=["']#{esc}["']/i
    ]

    Enum.find_value(patterns, fn rx ->
      case Regex.run(rx, html) do
        [_, val] -> clean_text(val)
        _ -> nil
      end
    end)
  end

  defp clean_text(str) do
    str
    |> String.replace(~r/\s+/, " ")
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.trim()
    |> String.slice(0, 240)
  end
end
