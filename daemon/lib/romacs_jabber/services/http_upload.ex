defmodule RomacsJabber.Services.HttpUpload do
  @moduledoc """
  XEP-0363 HTTP File Upload service: requests a slot over XMPP and uploads
  the local file over HTTPS PUT.
  """

  alias RomacsJabber.Account.Session
  alias RomacsJabber.XMPP.{StanzaBuild, StanzaParse}

  @mime_map %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp",
    ".svg" => "image/svg+xml",
    ".pdf" => "application/pdf",
    ".txt" => "text/plain",
    ".md" => "text/markdown",
    ".org" => "text/plain",
    ".json" => "application/json",
    ".mp4" => "video/mp4",
    ".webm" => "video/webm",
    ".mp3" => "audio/mpeg",
    ".ogg" => "audio/ogg",
    ".opus" => "audio/opus",
    ".zip" => "application/zip",
    ".tar" => "application/x-tar",
    ".gz" => "application/gzip"
  }

  @spec upload(String.t(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def upload(account, path, content_type \\ nil) do
    expanded = Path.expand(path)

    with {:ok, stat} <- File.stat(expanded),
         {:ok, body} <- File.read(expanded),
         snap <- Session.snapshot(account),
         service when is_binary(service) <- snap.discovery.upload_service || {:error, :no_upload_service},
         ctype <- content_type || guess_mime(expanded),
         filename <- Path.basename(expanded),
         id <- StanzaBuild.generate_id("up"),
         iq <- StanzaBuild.http_upload_request(id, service, filename, stat.size, ctype),
         {:ok, reply_iq} <- Session.request_iq(account, iq, 20_000),
         {:ok, slot} <- StanzaParse.upload_slot(reply_iq),
         :ok <- do_put(slot.put_url, body, ctype, slot.headers) do
      {:ok, %{get_url: slot.get_url, content_type: ctype, size: stat.size, filename: filename}}
    end
  end

  defp do_put(url, body, content_type, extra_headers) do
    headers = Enum.map(extra_headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    # Always verify TLS independently for HTTPS upload hosts (XEP-0363 security).
    ssl_opts = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    http_opts = [timeout: 60_000, connect_timeout: 15_000, autoredirect: false, ssl: ssl_opts]
    req = {String.to_charlist(url), headers, String.to_charlist(content_type), body}

    case :httpc.request(:put, req, http_opts, body_format: :binary) do
      {:ok, {{_, code, _}, _resp_headers, _resp_body}} when code in 200..299 ->
        :ok

      {:ok, {{_, code, _}, _resp_headers, resp_body}} ->
        {:error, "HTTP upload failed with status #{code}: #{String.slice(to_string(resp_body), 0, 120)}"}

      {:error, reason} ->
        {:error, "HTTP upload error: #{inspect(reason)}"}
    end
  end

  defp guess_mime(path) do
    ext = path |> Path.extname() |> String.downcase()
    Map.get(@mime_map, ext, "application/octet-stream")
  end
end
