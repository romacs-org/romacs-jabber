defmodule RomacsJabber.Services.MediaFetch do
  @moduledoc """
  Bounded HTTPS image/media fetcher with deterministic disk caching for inline
  chat image display.
  """

  alias RomacsJabber.Services.SafeHttp

  @default_max_bytes 5_242_880

  @spec fetch(String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def fetch(url, max_bytes \\ @default_max_bytes) when is_binary(url) do
    limit = min(max(max_bytes || @default_max_bytes, 1_024), 20_971_520)
    uri = URI.parse(url)

    if uri.scheme not in ["http", "https"] or not is_binary(uri.host) do
      {:error, :invalid_url}
    else
      hash = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)
      dir = cache_dir()
      File.mkdir_p!(dir)

      case find_cached(dir, hash) do
        {:ok, path, ct, size} when size <= limit ->
          {:ok, %{url: url, path: path, content_type: ct, size: size, cached: true}}

        {:ok, _path, _ct, size} ->
          {:error, "Cached media exceeds max size (#{size} > #{limit} bytes)"}

        :miss ->
          download_and_cache(url, dir, hash, limit)
      end
    end
  end

  defp download_and_cache(url, dir, hash, max_bytes) do
    case SafeHttp.get(url, max_bytes: max_bytes, timeout: 15_000) do
      {:ok, %{status: code, headers: resp_headers, body: body}} when code in 200..299 ->
        size = byte_size(body)
        ct = SafeHttp.find_header(resp_headers, "content-type") || "application/octet-stream"

        cond do
          size > max_bytes ->
            {:error, "Media exceeds max size (#{size} > #{max_bytes} bytes)"}

          not String.starts_with?(String.downcase(ct), "image/") ->
            {:error, "Unsupported media content-type: #{ct}"}

          true ->
            ext = ext_for_ct(ct)
            path = Path.join(dir, "#{hash}#{ext}")

            case File.write(path, body) do
              :ok -> {:ok, %{url: url, path: path, content_type: ct, size: size, cached: false}}
              {:error, reason} -> {:error, "Cache write failed: #{inspect(reason)}"}
            end
        end

      {:ok, %{status: code}} ->
        {:error, "HTTP #{code}"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp find_cached(dir, hash) do
    Enum.find_value([".png", ".jpg", ".gif", ".webp", ".svg"], :miss, fn ext ->
      path = Path.join(dir, "#{hash}#{ext}")

      case File.stat(path) do
        {:ok, %{size: sz}} -> {:ok, path, ct_for_ext(ext), sz}
        _ -> nil
      end
    end)
  end

  defp cache_dir do
    Path.join([System.get_env("XDG_CACHE_HOME") || Path.expand("~/.cache"), "romacs-jabber", "media"])
  end

  defp ext_for_ct(ct) do
    down = String.downcase(ct)

    cond do
      String.contains?(down, "jpeg") or String.contains?(down, "jpg") -> ".jpg"
      String.contains?(down, "gif") -> ".gif"
      String.contains?(down, "webp") -> ".webp"
      String.contains?(down, "svg") -> ".svg"
      true -> ".png"
    end
  end

  defp ct_for_ext(".jpg"), do: "image/jpeg"
  defp ct_for_ext(".gif"), do: "image/gif"
  defp ct_for_ext(".webp"), do: "image/webp"
  defp ct_for_ext(".svg"), do: "image/svg+xml"
  defp ct_for_ext(_), do: "image/png"
end
