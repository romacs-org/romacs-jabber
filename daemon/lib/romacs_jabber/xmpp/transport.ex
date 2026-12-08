defmodule RomacsJabber.XMPP.Transport do
  @moduledoc """
  XMPP network transport: DNS SRV discovery (XEP-0368 Direct TLS + RFC 6120
  STARTTLS), optional SOCKS5 proxy, TCP/TLS socket connection, and STARTTLS upgrade.
  """

  alias RomacsJabber.XMPP.Socks5

  @default_timeout 15_000

  @type mode :: :direct_tls | :starttls | :plain
  @type target :: %{host: String.t(), port: pos_integer(), mode: mode()}
  @type socket :: {:tcp, :gen_tcp.socket()} | {:tls, :ssl.sslsocket()}

  @spec resolve_targets(String.t(), map()) :: [target()]
  def resolve_targets(domain, opts \\ %{}) do
    proxy = Map.get(opts, :proxy)

    cond do
      is_binary(Map.get(opts, :server)) and Map.get(opts, :server) != "" ->
        port = Map.get(opts, :port) || default_port(Map.get(opts, :connection_type))
        mode = normalize_mode(Map.get(opts, :connection_type))
        [%{host: Map.get(opts, :server), port: port, mode: mode}]

      is_map(proxy) ->
        # Proxy resolves destination remotely; bypass local SRV lookup
        port = Map.get(opts, :port) || default_port(Map.get(opts, :connection_type))
        mode = normalize_mode(Map.get(opts, :connection_type))
        [%{host: domain, port: port, mode: mode}]

      true ->
        direct = srv_lookup("_xmpps-client._tcp.#{domain}", :direct_tls)
        starttls = srv_lookup("_xmpp-client._tcp.#{domain}", :starttls)
        fallback = [%{host: domain, port: 5222, mode: :starttls}]
        dedup_targets(direct ++ starttls ++ fallback)
    end
  end

  @spec connect(String.t(), map()) :: {:ok, socket(), mode()} | {:error, term()}
  def connect(domain, opts \\ %{}) do
    targets = resolve_targets(domain, opts)
    connect_first(targets, domain, opts, nil)
  end

  @spec upgrade_tls(socket(), String.t(), map()) :: {:ok, socket()} | {:error, term()}
  def upgrade_tls({:tcp, tcp_sock}, domain, opts \\ %{}) do
    :ok = :inet.setopts(tcp_sock, active: false)
    timeout = Map.get(opts, :connect_timeout) || @default_timeout

    case :ssl.connect(tcp_sock, tls_opts(domain, false, opts), timeout) do
      {:ok, ssl_sock} -> {:ok, {:tls, ssl_sock}}
      {:error, reason} -> {:error, {:tls_upgrade_failed, reason}}
    end
  end

  @spec send_data(socket(), iodata(), pos_integer()) :: :ok | {:error, term()}
  def send_data(socket, data, timeout_ms \\ 10_000)

  def send_data({:tcp, sock}, data, timeout_ms) do
    _ = :inet.setopts(sock, send_timeout: max(timeout_ms, 1), send_timeout_close: true)
    :gen_tcp.send(sock, data)
  end

  def send_data({:tls, sock}, data, timeout_ms) do
    _ = :ssl.setopts(sock, send_timeout: max(timeout_ms, 1), send_timeout_close: true)
    :ssl.send(sock, data)
  end

  @spec active_once(socket()) :: :ok | {:error, term()}
  def active_once({:tcp, sock}), do: :inet.setopts(sock, active: :once)
  def active_once({:tls, sock}), do: :ssl.setopts(sock, active: :once)

  @spec close(socket() | nil) :: :ok
  def close(nil), do: :ok
  def close({:tcp, sock}), do: :gen_tcp.close(sock)
  def close({:tls, sock}), do: :ssl.close(sock)

  defp connect_first([], _domain, _opts, last_err), do: {:error, last_err || :no_targets}

  defp connect_first([%{host: host, port: port, mode: mode} | rest], domain, opts, _err) do
    timeout = Map.get(opts, :connect_timeout) || @default_timeout

    result =
      case Map.get(opts, :proxy) do
        nil -> connect_direct(host, port, mode, domain, opts, timeout)
        %{host: _, port: _} = proxy -> connect_via_proxy(proxy, host, port, mode, domain, opts, timeout)
        _ -> {:error, :invalid_proxy}
      end

    case result do
      {:ok, socket} -> {:ok, socket, mode}
      {:error, reason} -> connect_first(rest, domain, opts, reason)
    end
  end

  defp connect_via_proxy(proxy, host, port, :direct_tls, domain, opts, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, tcp_sock} <- Socks5.connect(proxy, host, port, timeout) do
      rem_ms = deadline - System.monotonic_time(:millisecond)

      if rem_ms <= 0 do
        :gen_tcp.close(tcp_sock)
        {:error, :timeout}
      else
        case :ssl.connect(tcp_sock, tls_opts(domain, true, opts), rem_ms) do
          {:ok, ssl_sock} ->
            {:ok, {:tls, ssl_sock}}

          {:error, reason} ->
            :gen_tcp.close(tcp_sock)
            {:error, reason}
        end
      end
    end
  end

  defp connect_via_proxy(proxy, host, port, _mode, _domain, _opts, timeout) do
    with {:ok, tcp_sock} <- Socks5.connect(proxy, host, port, timeout) do
      {:ok, {:tcp, tcp_sock}}
    end
  end

  defp connect_direct(host, port, :direct_tls, domain, opts, timeout) do
    host_charlist = String.to_charlist(host)

    case :ssl.connect(host_charlist, port, [:binary, active: false] ++ tls_opts(domain, true, opts), timeout) do
      {:ok, ssl_sock} -> {:ok, {:tls, ssl_sock}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp connect_direct(host, port, _mode, _domain, _opts, timeout) do
    host_charlist = String.to_charlist(host)

    case :gen_tcp.connect(host_charlist, port, [:binary, active: false, keepalive: true], timeout) do
      {:ok, tcp_sock} -> {:ok, {:tcp, tcp_sock}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp srv_lookup(name, mode) do
    name
    |> String.to_charlist()
    |> :inet_res.lookup(:in, :srv, [], 4_000)
    |> Enum.reject(fn {_prio, _weight, _port, target} -> target == ~c"." end)
    |> Enum.sort_by(fn {prio, weight, _port, _target} -> {prio, -weight} end)
    |> Enum.map(fn {_prio, _weight, port, target} ->
      %{host: List.to_string(target) |> String.trim_trailing("."), port: port, mode: mode}
    end)
  rescue
    _ -> []
  end

  defp tls_opts(domain, alpn?, opts) do
    verify? = Map.get(opts, :verify_tls, true) != false

    base =
      if verify? do
        [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          depth: 4,
          server_name_indication: String.to_charlist(domain),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]
      else
        [
          verify: :verify_none,
          server_name_indication: String.to_charlist(domain)
        ]
      end

    if alpn?, do: [{:alpn_advertised_protocols, ["xmpp-client"]} | base], else: base
  end

  defp default_port(:direct_tls), do: 5223
  defp default_port("direct_tls"), do: 5223
  defp default_port(_), do: 5222

  defp normalize_mode(:direct_tls), do: :direct_tls
  defp normalize_mode("direct_tls"), do: :direct_tls
  defp normalize_mode(:plain), do: :plain
  defp normalize_mode("plain"), do: :plain
  defp normalize_mode("network"), do: :plain
  defp normalize_mode(_), do: :starttls

  defp dedup_targets(targets) do
    Enum.uniq_by(targets, fn %{host: h, port: p, mode: m} -> {h, p, m} end)
  end
end
