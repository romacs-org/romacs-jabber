defmodule RomacsJabber.Services.SafeHttp do
  @moduledoc """
  SSRF-safe, IP-pinned, byte-bounded HTTP/1.1 client shared by `MediaFetch` and
  `LinkPreview`. Resolves DNS once, rejects private/loopback/link-local/ULA IPs
  across all records and redirect hops, connects directly to the validated IP
  (preventing DNS rebinding), and enforces `max_bytes` across every status code.
  """

  @max_redirects 3
  @max_header_bytes 16_384

  @spec get(String.t(), keyword()) :: {:ok, %{status: integer(), headers: list(), body: binary(), url: String.t()}} | {:error, term()}
  def get(url, opts \\ []) when is_binary(url) do
    max_bytes = Keyword.get(opts, :max_bytes, 65_536)
    timeout = Keyword.get(opts, :timeout, 10_000)
    deadline = System.monotonic_time(:millisecond) + timeout
    do_get(url, max_bytes, deadline, 0)
  end

  @spec public_host?(String.t()) :: boolean()
  def public_host?(host) when is_binary(host) and host != "" do
    match?({:ok, _ip}, resolve_public_ip(host))
  end

  def public_host?(_), do: false

  @spec resolve_public_ip(String.t(), integer() | nil) :: {:ok, :inet.ip_address()} | {:error, :blocked_destination | :timeout}
  def resolve_public_ip(host, deadline \\ nil)

  def resolve_public_ip(host, deadline) when is_binary(host) and host != "" do
    cl = String.to_charlist(host)

    case :inet.parse_address(cl) do
      {:ok, ip} ->
        if public_ip?(ip), do: {:ok, ip}, else: {:error, :blocked_destination}

      {:error, _} ->
        resolve_dns_bounded(cl, deadline)
    end
  end

  def resolve_public_ip(_, _), do: {:error, :blocked_destination}

  defp resolve_dns_bounded(cl, deadline) do
    rem_ms =
      case deadline do
        nil -> 5_000
        d -> d - System.monotonic_time(:millisecond)
      end

    if rem_ms <= 0 do
      {:error, :timeout}
    else
      task =
        Task.async(fn ->
          v4 = case :inet.getaddrs(cl, :inet), do: ({:ok, ips} -> ips; _ -> [])
          v6 = case :inet.getaddrs(cl, :inet6), do: ({:ok, ips} -> ips; _ -> [])
          v4 ++ v6
        end)

      case Task.yield(task, min(rem_ms, 5_000)) || Task.shutdown(task, :brutal_kill) do
        {:ok, addrs} when addrs != [] ->
          if Enum.all?(addrs, &public_ip?/1), do: {:ok, hd(addrs)}, else: {:error, :blocked_destination}

        {:ok, []} ->
          {:error, :blocked_destination}

        _ ->
          {:error, :timeout}
      end
    end
  end

  @spec public_ip?(:inet.ip_address()) :: boolean()
  def public_ip?({0, _, _, _}), do: false
  def public_ip?({10, _, _, _}), do: false
  def public_ip?({100, b, _, _}) when b >= 64 and b <= 127, do: false
  def public_ip?({127, _, _, _}), do: false
  def public_ip?({169, 254, _, _}), do: false
  def public_ip?({172, b, _, _}) when b >= 16 and b <= 31, do: false
  def public_ip?({192, 168, _, _}), do: false
  def public_ip?({192, 0, 0, _}), do: false
  def public_ip?({192, 0, 2, _}), do: false
  def public_ip?({198, 18, _, _}), do: false
  def public_ip?({198, 19, _, _}), do: false
  def public_ip?({198, 51, 100, _}), do: false
  def public_ip?({203, 0, 113, _}), do: false
  def public_ip?({a, _, _, _}) when a >= 224, do: false
  def public_ip?({_, _, _, _}), do: true

  # Fail-closed IANA IPv6 policy: allow ONLY Global Unicast (2000::/3), excluding
  # special-purpose / translation / documentation / benchmarking sub-ranges.
  def public_ip?({0x2001, 0x0000, _, _, _, _, _, _}), do: false
  def public_ip?({0x2001, 0x0002, 0x0000, _, _, _, _, _}), do: false
  def public_ip?({0x2001, 0x0DB8, _, _, _, _, _, _}), do: false
  def public_ip?({0x2001, b, _, _, _, _, _, _}) when b >= 0x0010 and b <= 0x002F, do: false
  def public_ip?({0x2002, _, _, _, _, _, _, _}), do: false
  def public_ip?({a, _, _, _, _, _, _, _}) when Bitwise.band(a, 0xE000) == 0x2000, do: true
  def public_ip?({_, _, _, _, _, _, _, _}), do: false

  @spec find_header(list(), String.t()) :: String.t() | nil
  def find_header(headers, name) do
    down = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == down, do: to_string(v)
    end)
  end

  @doc false
  def fetch_pinned(%URI{} = uri, ip, max_bytes, deadline) do
    with {:ok, sock} <- connect_pinned(uri, ip, deadline) do
      try do
        with :ok <- send_request(sock, uri, deadline),
             {:ok, status, headers, rest} <- read_headers(sock, deadline, "") do
          handle_response(sock, uri, status, headers, rest, max_bytes, deadline)
        end
      after
        close_sock(sock)
      end
    end
  end

  defp do_get(_url, _max_bytes, _deadline, depth) when depth > @max_redirects do
    {:error, :too_many_redirects}
  end

  defp do_get(url, max_bytes, deadline, depth) do
    with {:ok, uri} <- validate_uri(url),
         {:ok, ip} <- resolve_public_ip(uri.host, deadline) do
      case fetch_pinned(uri, ip, max_bytes, deadline) do
        {:redirect, loc} ->
          next_url = URI.merge(uri, loc) |> URI.to_string()
          do_get(next_url, max_bytes, deadline, depth + 1)

        other ->
          other
      end
    end
  end

  defp handle_response(sock, uri, status, headers, rest, max_bytes, deadline) do
    if status in 301..308 do
      case find_header(headers, "location") do
        loc when is_binary(loc) and loc != "" -> {:redirect, loc}
        _ -> read_and_wrap(sock, uri, status, headers, rest, max_bytes, deadline)
      end
    else
      read_and_wrap(sock, uri, status, headers, rest, max_bytes, deadline)
    end
  end

  defp read_and_wrap(sock, uri, status, headers, rest, max_bytes, deadline) do
    with :ok <- check_content_length(headers, max_bytes),
         {:ok, body} <- read_body(sock, headers, rest, max_bytes, deadline) do
      {:ok, %{status: status, headers: headers, body: body, url: URI.to_string(uri)}}
    end
  end

  defp validate_uri(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} = uri when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, uri}

      _ ->
        {:error, :invalid_url}
    end
  end

  defp connect_pinned(%URI{scheme: scheme, host: host, port: port}, ip, deadline) do
    port = port || if(scheme == "https", do: 443, else: 80)
    family = if tuple_size(ip) == 8, do: :inet6, else: :inet
    tcp_opts = [family, :binary, active: false, packet: :raw]

    with {:ok, rem1} <- remaining_ms(deadline),
         {:ok, tcp} <- :gen_tcp.connect(ip, port, tcp_opts, min(rem1, 6_000)) do
      if scheme == "https" do
        upgrade_ssl(tcp, host, deadline)
      else
        {:ok, {:tcp, tcp}}
      end
    end
  end

  defp upgrade_ssl(tcp, host, deadline) do
    ssl_opts = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    with {:ok, rem_ms} <- remaining_ms(deadline),
         {:ok, ssl} <- :ssl.connect(tcp, ssl_opts, rem_ms) do
      {:ok, {:tls, ssl}}
    else
      {:error, reason} ->
        :gen_tcp.close(tcp)
        {:error, reason}
    end
  end

  defp send_request(sock, %URI{host: host, port: port, path: path, query: query}, deadline) do
    req_path = (if path in [nil, ""], do: "/", else: path) <> if(query, do: "?" <> query, else: "")
    host_val = if String.contains?(host, ":"), do: "[#{host}]", else: host
    host_hdr = if port && port not in [80, 443], do: "#{host_val}:#{port}", else: host_val

    req =
      "GET #{req_path} HTTP/1.1\r\n" <>
        "Host: #{host_hdr}\r\n" <>
        "User-Agent: romacs-jabber/0.2\r\n" <>
        "Accept-Encoding: identity\r\n" <>
        "Connection: close\r\n\r\n"

    with {:ok, rem_ms} <- remaining_ms(deadline) do
      case sock do
        {:tcp, s} ->
          _ = :inet.setopts(s, send_timeout: max(rem_ms, 50), send_timeout_close: true)
          :gen_tcp.send(s, req)

        {:tls, s} ->
          _ = :ssl.setopts(s, send_timeout: max(rem_ms, 50), send_timeout_close: true)
          :ssl.send(s, req)
      end
    end
  end

  defp read_headers(sock, deadline, buf) do
    case :binary.match(buf, "\r\n\r\n") do
      {pos, 4} ->
        <<head::binary-size(pos), "\r\n\r\n", rest::binary>> = buf
        parse_head(head, rest)

      :nomatch ->
        if byte_size(buf) > @max_header_bytes do
          {:error, :headers_too_large}
        else
          case recv_chunk(sock, deadline) do
            {:ok, chunk} -> read_headers(sock, deadline, buf <> chunk)
            {:error, :closed} -> {:error, :unexpected_eof}
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  defp parse_head(head, rest) do
    case String.split(head, "\r\n") do
      [status_line | hdr_lines] ->
        case Regex.run(~r/^HTTP\/\d\.\d\s+(\d{3})/, status_line) do
          [_, code_str] ->
            headers = Enum.flat_map(hdr_lines, &parse_header_line/1)
            {:ok, String.to_integer(code_str), headers, rest}

          _ ->
            {:error, :invalid_http_response}
        end

      _ ->
        {:error, :invalid_http_response}
    end
  end

  defp parse_header_line(line) do
    case String.split(line, ":", parts: 2) do
      [k, v] -> [{String.downcase(String.trim(k)), String.trim(v)}]
      _ -> []
    end
  end

  defp read_body(sock, headers, rest, max_bytes, deadline) do
    te = find_header(headers, "transfer-encoding") || ""

    cond do
      String.contains?(String.downcase(te), "chunked") ->
        read_chunked(sock, rest, max_bytes, deadline, [], 0)

      cl = parse_content_length(headers) ->
        read_exact(sock, rest, min(cl, max_bytes), cl, deadline)

      true ->
        read_until_eof(sock, rest, max_bytes, deadline)
    end
  end

  defp read_exact(_sock, buf, _limit, target, _deadline) when byte_size(buf) >= target do
    {:ok, binary_part(buf, 0, target)}
  end

  defp read_exact(sock, buf, limit, target, deadline) do
    case recv_chunk(sock, deadline) do
      {:ok, chunk} ->
        next = buf <> chunk

        if byte_size(next) > limit and target > limit do
          {:error, {:body_too_large, limit}}
        else
          read_exact(sock, next, limit, target, deadline)
        end

      {:error, :closed} ->
        {:error, :unexpected_eof}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_until_eof(_sock, buf, max_bytes, _deadline) when byte_size(buf) > max_bytes do
    {:error, {:body_too_large, max_bytes}}
  end

  defp read_until_eof(sock, buf, max_bytes, deadline) do
    case recv_chunk(sock, deadline) do
      {:ok, chunk} -> read_until_eof(sock, buf <> chunk, max_bytes, deadline)
      {:error, :closed} -> {:ok, buf}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_chunked(sock, buf, max_bytes, deadline, acc, total) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        <<size_line::binary-size(pos), "\r\n", after_size::binary>> = buf
        hex = size_line |> String.split(";", parts: 2) |> hd() |> String.trim()

        case Integer.parse(hex, 16) do
          {0, ""} ->
            {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

          {size, ""} when total + size > max_bytes ->
            {:error, {:body_too_large, max_bytes}}

          {size, ""} ->
            with {:ok, chunk, tail} <- read_chunk_data(sock, after_size, size + 2, deadline) do
              data = binary_part(chunk, 0, size)
              read_chunked(sock, tail, max_bytes, deadline, [data | acc], total + size)
            end

          _ ->
            {:error, :invalid_chunk}
        end

      :nomatch ->
        if byte_size(buf) > 128 do
          {:error, :invalid_chunk}
        else
          case recv_chunk(sock, deadline) do
            {:ok, chunk} -> read_chunked(sock, buf <> chunk, max_bytes, deadline, acc, total)
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  defp read_chunk_data(_sock, buf, need, _deadline) when byte_size(buf) >= need do
    <<chunk::binary-size(need), tail::binary>> = buf
    {:ok, chunk, tail}
  end

  defp read_chunk_data(sock, buf, need, deadline) do
    case recv_chunk(sock, deadline) do
      {:ok, more} -> read_chunk_data(sock, buf <> more, need, deadline)
      {:error, :closed} -> {:error, :unexpected_eof}
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_content_length(headers, max_bytes) do
    case parse_content_length(headers) do
      n when is_integer(n) and n > max_bytes -> {:error, {:body_too_large, max_bytes}}
      _ -> :ok
    end
  end

  defp parse_content_length(headers) do
    with val when is_binary(val) <- find_header(headers, "content-length"),
         {n, ""} when n >= 0 <- Integer.parse(String.trim(val)) do
      n
    else
      _ -> nil
    end
  end

  defp recv_chunk(sock, deadline) do
    with {:ok, rem_ms} <- remaining_ms(deadline) do
      case sock do
        {:tcp, s} -> :gen_tcp.recv(s, 0, rem_ms)
        {:tls, s} -> :ssl.recv(s, 0, rem_ms)
      end
    end
  end

  defp remaining_ms(deadline) do
    rem_ms = deadline - System.monotonic_time(:millisecond)
    if rem_ms > 0, do: {:ok, rem_ms}, else: {:error, :timeout}
  end

  defp close_sock({:tcp, s}), do: :gen_tcp.close(s)
  defp close_sock({:tls, s}), do: :ssl.close(s)
end
