defmodule RomacsJabber.XMPP.Transport do
  @moduledoc """
  XMPP network transport: DNS SRV discovery (XEP-0368 Direct TLS + RFC 6120
  STARTTLS), TCP/TLS socket connection, and STARTTLS upgrade.
  """

  @connect_timeout 15_000

  @type mode :: :direct_tls | :starttls | :plain
  @type target :: %{host: String.t(), port: pos_integer(), mode: mode()}
  @type socket :: {:tcp, :gen_tcp.socket()} | {:tls, :ssl.sslsocket()}

  @spec resolve_targets(String.t(), map()) :: [target()]
  def resolve_targets(domain, opts \\ %{}) do
    case Map.get(opts, :server) do
      server when is_binary(server) and server != "" ->
        port = Map.get(opts, :port) || default_port(Map.get(opts, :connection_type))
        mode = normalize_mode(Map.get(opts, :connection_type))
        [%{host: server, port: port, mode: mode}]

      _ ->
        direct = srv_lookup("_xmpps-client._tcp.#{domain}", :direct_tls)
        starttls = srv_lookup("_xmpp-client._tcp.#{domain}", :starttls)
        fallback = [%{host: domain, port: 5222, mode: :starttls}]
        dedup_targets(direct ++ starttls ++ fallback)
    end
  end

  @spec connect(String.t(), map()) :: {:ok, socket(), mode()} | {:error, term()}
  def connect(domain, opts \\ %{}) do
    targets = resolve_targets(domain, opts)
    connect_first(targets, domain, nil)
  end

  @spec upgrade_tls(socket(), String.t()) :: {:ok, socket()} | {:error, term()}
  def upgrade_tls({:tcp, tcp_sock}, domain) do
    :ok = :inet.setopts(tcp_sock, active: false)

    case :ssl.connect(tcp_sock, tls_opts(domain, false), @connect_timeout) do
      {:ok, ssl_sock} -> {:ok, {:tls, ssl_sock}}
      {:error, reason} -> {:error, {:tls_upgrade_failed, reason}}
    end
  end

  @spec send_data(socket(), iodata()) :: :ok | {:error, term()}
  def send_data({:tcp, sock}, data), do: :gen_tcp.send(sock, data)
  def send_data({:tls, sock}, data), do: :ssl.send(sock, data)

  @spec active_once(socket()) :: :ok | {:error, term()}
  def active_once({:tcp, sock}), do: :inet.setopts(sock, active: :once)
  def active_once({:tls, sock}), do: :ssl.setopts(sock, active: :once)

  @spec close(socket() | nil) :: :ok
  def close(nil), do: :ok
  def close({:tcp, sock}), do: :gen_tcp.close(sock)
  def close({:tls, sock}), do: :ssl.close(sock)

  defp connect_first([], _domain, last_err), do: {:error, last_err || :no_targets}

  defp connect_first([%{host: host, port: port, mode: :direct_tls} | rest], domain, _err) do
    host_charlist = String.to_charlist(host)

    case :ssl.connect(host_charlist, port, [:binary, active: false] ++ tls_opts(domain, true), @connect_timeout) do
      {:ok, ssl_sock} -> {:ok, {:tls, ssl_sock}, :direct_tls}
      {:error, reason} -> connect_first(rest, domain, reason)
    end
  end

  defp connect_first([%{host: host, port: port, mode: mode} | rest], domain, _err) do
    host_charlist = String.to_charlist(host)

    case :gen_tcp.connect(host_charlist, port, [:binary, active: false, keepalive: true], @connect_timeout) do
      {:ok, tcp_sock} -> {:ok, {:tcp, tcp_sock}, mode}
      {:error, reason} -> connect_first(rest, domain, reason)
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

  defp tls_opts(domain, alpn?) do
    base = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      server_name_indication: String.to_charlist(domain),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    if alpn? do
      [{:alpn_advertised_protocols, ["xmpp-client"]} | base]
    else
      base
    end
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
