defmodule RomacsJabber.XMPP.Socks5 do
  @moduledoc """
  RFC 1928 SOCKS5 TCP proxy connector with remote DNS resolution (ATYP 0x03)
  and optional RFC 1929 username/password authentication.
  """

  @ver 0x05
  @cmd_connect 0x01
  @atyp_ipv4 0x01
  @atyp_domain 0x03
  @atyp_ipv6 0x04
  @auth_none 0x00
  @auth_userpass 0x02

  @spec connect(map(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, :gen_tcp.socket()} | {:error, term()}
  def connect(%{host: proxy_host, port: proxy_port} = proxy, target_host, target_port, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    with :ok <- validate_port(proxy_port),
         :ok <- validate_port(target_port),
         :ok <- validate_credentials(proxy),
         {:ok, sock} <-
           :gen_tcp.connect(
             String.to_charlist(proxy_host),
             proxy_port,
             [:binary, active: false, keepalive: true],
             remaining_ms(deadline)
           ) do
      case negotiate_and_connect(sock, proxy, target_host, target_port, deadline) do
        :ok ->
          {:ok, sock}

        {:error, _} = err ->
          :gen_tcp.close(sock)
          err
      end
    end
  end

  defp negotiate_and_connect(sock, proxy, target_host, target_port, deadline) do
    with :ok <- negotiate_auth(sock, proxy, deadline),
         :ok <- send_connect_request(sock, target_host, target_port, deadline) do
      :ok
    end
  end

  defp validate_port(p) when is_integer(p) and p >= 1 and p <= 65_535, do: :ok
  defp validate_port(_), do: {:error, :invalid_port}

  defp validate_credentials(proxy) do
    u = proxy[:username]
    p = proxy[:password] || ""

    cond do
      is_nil(u) or u == "" -> :ok
      is_binary(u) and is_binary(p) and byte_size(u) <= 255 and byte_size(p) <= 255 -> :ok
      true -> {:error, :invalid_credentials}
    end
  end

  defp remaining_ms(deadline), do: max(1, deadline - System.monotonic_time(:millisecond))

  @spec encode_connect_request(String.t(), pos_integer()) :: {:ok, binary()} | {:error, term()}
  def encode_connect_request(host, port) when is_binary(host) and is_integer(port) do
    len = byte_size(host)

    cond do
      port < 1 or port > 65_535 -> {:error, :invalid_port}
      len == 0 or len > 255 -> {:error, :host_too_long}
      true -> {:ok, <<@ver, @cmd_connect, 0x00, @atyp_domain, len, host::binary, port::16>>}
    end
  end

  defp negotiate_auth(sock, proxy, deadline) do
    has_creds = is_binary(proxy[:username]) and proxy[:username] != ""
    methods = if has_creds, do: <<@auth_none, @auth_userpass>>, else: <<@auth_none>>

    with :ok <- :gen_tcp.send(sock, <<@ver, byte_size(methods), methods::binary>>),
         {:ok, <<@ver, chosen>>} <- :gen_tcp.recv(sock, 2, remaining_ms(deadline)) do
      case chosen do
        @auth_none -> :ok
        @auth_userpass when has_creds -> do_userpass(sock, proxy[:username], proxy[:password] || "", deadline)
        _ -> {:error, {:socks5_auth_rejected, chosen}}
      end
    else
      {:ok, other} -> {:error, {:socks5_bad_greeting, other}}
      {:error, reason} -> {:error, {:socks5_greeting_failed, reason}}
    end
  end

  defp do_userpass(sock, user, pass, deadline) do
    u_len = byte_size(user)
    p_len = byte_size(pass)

    with :ok <- :gen_tcp.send(sock, <<0x01, u_len, user::binary, p_len, pass::binary>>),
         {:ok, <<0x01, 0x00>>} <- :gen_tcp.recv(sock, 2, remaining_ms(deadline)) do
      :ok
    else
      {:ok, <<0x01, code>>} -> {:error, {:socks5_userpass_failed, code}}
      {:ok, other} -> {:error, {:socks5_bad_userpass_reply, other}}
      {:error, reason} -> {:error, {:socks5_userpass_error, reason}}
    end
  end

  defp send_connect_request(sock, host, port, deadline) do
    with {:ok, req} <- encode_connect_request(host, port),
         :ok <- :gen_tcp.send(sock, req),
         {:ok, <<@ver, 0x00, 0x00, atyp>>} <- :gen_tcp.recv(sock, 4, remaining_ms(deadline)),
         :ok <- consume_bound_addr(sock, atyp, deadline) do
      :ok
    else
      {:ok, <<@ver, rep, _::16>>} -> {:error, {:socks5_connect_refused, rep}}
      {:ok, other} -> {:error, {:socks5_bad_connect_reply, other}}
      {:error, reason} -> {:error, {:socks5_connect_failed, reason}}
    end
  end

  defp consume_bound_addr(sock, @atyp_ipv4, deadline), do: discard(sock, 6, deadline)
  defp consume_bound_addr(sock, @atyp_ipv6, deadline), do: discard(sock, 18, deadline)

  defp consume_bound_addr(sock, @atyp_domain, deadline) do
    with {:ok, <<len>>} <- :gen_tcp.recv(sock, 1, remaining_ms(deadline)) do
      discard(sock, len + 2, deadline)
    end
  end

  defp consume_bound_addr(_sock, atyp, _deadline), do: {:error, {:socks5_unknown_atyp, atyp}}

  defp discard(sock, n, deadline) do
    case :gen_tcp.recv(sock, n, remaining_ms(deadline)) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
