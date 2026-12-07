defmodule RomacsJabber.Services.LinkPreview do
  @moduledoc """
  Bounded, cached OpenGraph / HTML title preview fetcher.
  """

  alias RomacsJabber.Store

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
    uri = URI.parse(url)

    if uri.scheme not in ["http", "https"] or not is_binary(uri.host) do
      {:error, :invalid_url}
    else
      http_opts = [
        timeout: 6_000,
        connect_timeout: 4_000,
        autoredirect: true,
        ssl: [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          depth: 4,
          customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
        ]
      ]

      headers = [{~c"user-agent", ~c"romacs-jabber/0.1"}]

      case :httpc.request(:get, {String.to_charlist(url), headers}, http_opts, body_format: :binary) do
        {:ok, {{_, code, _}, resp_headers, body}} when code in 200..299 ->
          ct = find_header(resp_headers, "content-type")
          preview = parse_preview(url, ct, binary_part(body, 0, min(byte_size(body), @max_bytes)))
          Store.put_preview(preview)
          {:ok, preview}

        {:ok, {{_, code, _}, _, _}} ->
          {:error, "HTTP #{code}"}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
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

  defp find_header(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == name, do: to_string(v)
    end)
  end
end
