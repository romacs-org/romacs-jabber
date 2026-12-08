defmodule RomacsJabber.Account.Manager do
  @moduledoc """
  DynamicSupervisor manager for all configured per-account supervision trees.
  """

  alias RomacsJabber.JID
  alias RomacsJabber.Account.{Connection, Session, State, Supervisor}

  @accounts_table :romacs_jabber_accounts

  @spec get_config(String.t(), map()) :: map()
  def get_config(bare, fallback \\ %{}) do
    case :ets.lookup(@accounts_table, {:config, bare}) do
      [{_, cfg}] -> cfg
      [] -> fallback
    end
  rescue
    ArgumentError -> fallback
  end

  @spec put_config(String.t(), map()) :: :ok
  def put_config(bare, cfg) do
    :ets.insert(@accounts_table, {{:config, bare}, cfg})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec want_connected?(String.t(), boolean()) :: boolean()
  def want_connected?(bare, default \\ false) do
    case :ets.lookup(@accounts_table, {:want_connected, bare}) do
      [{_, val}] -> val
      [] -> default
    end
  rescue
    ArgumentError -> default
  end

  @spec set_want_connected(String.t(), boolean()) :: :ok
  def set_want_connected(bare, val) do
    :ets.insert(@accounts_table, {{:want_connected, bare}, val == true})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec configure([map()]) :: {:ok, [String.t()]} | {:error, term()}
  def configure(accounts) when is_list(accounts) do
    with {:ok, parsed_list} <- validate_accounts(accounts) do
      configured =
        Enum.map(parsed_list, fn {bare, cfg} ->
          ensure_started(bare, cfg)
          bare
        end)

      {:ok, configured}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp validate_accounts(accounts) do
    Enum.reduce_while(accounts, {:ok, []}, fn raw, {:ok, acc} ->
      jid_str = raw["jid"] || raw[:jid]

      with {:ok, parsed} <- JID.parse(jid_str),
           bare = JID.bare(parsed),
           {:ok, cfg} <- normalize_config(raw, jid_str, bare, parsed) do
        {:cont, {:ok, acc ++ [{bare, cfg}]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @spec list_accounts() :: [String.t()]
  def list_accounts do
    Registry.select(RomacsJabber.AccountRegistry, [{{{:session, :"$1"}, :_, :_}, [], [:"$1"]}])
    |> Enum.sort()
  end

  @spec exists?(String.t()) :: boolean()
  def exists?(account) do
    Registry.lookup(RomacsJabber.AccountRegistry, {:session, JID.bare(account)}) != []
  end

  @spec connect(String.t() | nil) :: [String.t()]
  def connect(nil), do: Enum.map(list_accounts(), &do_connect/1)
  def connect(""), do: connect(nil)
  def connect(account), do: [do_connect(JID.bare(account))]

  @spec disconnect(String.t() | nil) :: [String.t()]
  def disconnect(nil), do: Enum.map(list_accounts(), &do_disconnect/1)
  def disconnect(""), do: disconnect(nil)
  def disconnect(account), do: [do_disconnect(JID.bare(account))]

  @spec statuses() :: [map()]
  def statuses do
    list_accounts()
    |> Enum.map(fn acc -> acc |> Session.snapshot() |> State.status_summary() end)
  end

  @spec snapshots(String.t() | nil) :: [State.t()]
  def snapshots(nil), do: Enum.map(list_accounts(), &Session.snapshot/1)
  def snapshots(""), do: snapshots(nil)

  def snapshots(account) do
    bare = JID.bare(account)
    if exists?(bare), do: [Session.snapshot(bare)], else: []
  end

  defp normalize_config(raw, jid_str, bare, parsed) do
    raw_proxy = fetch_opt(raw, "proxy", :proxy, nil)

    with {:ok, proxy} <- normalize_proxy(raw_proxy) do
      {:ok,
       %{
         jid: jid_str,
         bare: bare,
         password: raw["password"] || raw[:password] || "",
         resource: raw["resource"] || raw[:resource] || parsed.resource || "romacs",
         server: raw["server"] || raw[:server] || raw["network_server"],
         port: raw["port"] || raw[:port],
         connection_type: raw["connection_type"] || raw[:connection_type],
         auto_connect: raw["auto_connect"] || raw[:auto_connect] || false,
         proxy: proxy,
         verify_tls: Map.get(raw, "verify_tls", Map.get(raw, :verify_tls, true)),
         connect_timeout: raw["connect_timeout"] || raw[:connect_timeout]
       }}
    end
  end

  defp fetch_opt(map, str_key, atom_key, default) do
    cond do
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      true -> default
    end
  end

  defp normalize_proxy(nil), do: {:ok, nil}

  defp normalize_proxy(p) when is_map(p) do
    host = p["host"] || p[:host]
    port = p["port"] || p[:port]
    type = p["type"] || p[:type] || "socks5"
    user = p["username"] || p[:username]
    pass = p["password"] || p[:password]

    valid_type? = type in ["socks5", :socks5]
    valid_host? = is_binary(host) and host != ""
    valid_port? = is_integer(port) and port >= 1 and port <= 65_535
    valid_creds? = (is_nil(user) or is_binary(user)) and (is_nil(pass) or is_binary(pass))

    if valid_type? and valid_host? and valid_port? and valid_creds? do
      {:ok, %{type: "socks5", host: host, port: port, username: user, password: pass}}
    else
      {:error, :invalid_proxy}
    end
  end

  defp normalize_proxy(_), do: {:error, :invalid_proxy}

  defp ensure_started(bare, cfg) do
    put_config(bare, cfg)

    case Registry.lookup(RomacsJabber.AccountRegistry, {:supervisor, bare}) do
      [{_pid, _}] ->
        Session.update_config(bare, cfg)
        Connection.update_config(bare, cfg)

      [] ->
        spec = %{
          id: {Supervisor, bare},
          start: {Supervisor, :start_link, [cfg]},
          type: :supervisor,
          restart: :transient
        }

        case DynamicSupervisor.start_child(RomacsJabber.AccountSupervisor, spec) do
          {:ok, _pid} ->
            :ok

          {:error, {:already_started, _pid}} ->
            Session.update_config(bare, cfg)
            Connection.update_config(bare, cfg)
        end
    end
  end

  defp do_connect(bare) do
    set_want_connected(bare, true)
    if exists?(bare), do: Connection.connect(bare)
    bare
  end

  defp do_disconnect(bare) do
    set_want_connected(bare, false)
    if exists?(bare), do: Connection.disconnect(bare)
    bare
  end
end
