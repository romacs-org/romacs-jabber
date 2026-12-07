defmodule RomacsJabber.Account.Manager do
  @moduledoc """
  DynamicSupervisor manager for all configured XMPP account sessions.
  """

  alias RomacsJabber.JID
  alias RomacsJabber.Account.{Session, State}

  @spec configure([map()]) :: {:ok, [String.t()]} | {:error, term()}
  def configure(accounts) when is_list(accounts) do
    configured =
      Enum.map(accounts, fn raw ->
        jid_str = raw["jid"] || raw[:jid]
        {:ok, parsed} = JID.parse(jid_str)
        bare = JID.bare(parsed)

        cfg = %{
          jid: jid_str,
          bare: bare,
          password: raw["password"] || raw[:password] || "",
          resource: raw["resource"] || raw[:resource] || parsed.resource || "romacs",
          server: raw["server"] || raw[:server] || raw["network_server"],
          port: raw["port"] || raw[:port],
          connection_type: raw["connection_type"] || raw[:connection_type],
          auto_connect: raw["auto_connect"] || raw[:auto_connect] || false
        }

        ensure_started(bare, cfg)
        bare
      end)

    {:ok, configured}
  rescue
    e -> {:error, Exception.message(e)}
  end

  @spec list_accounts() :: [String.t()]
  def list_accounts do
    Registry.select(RomacsJabber.AccountRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.sort()
  end

  @spec exists?(String.t()) :: boolean()
  def exists?(account) do
    Registry.lookup(RomacsJabber.AccountRegistry, JID.bare(account)) != []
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

  defp ensure_started(bare, cfg) do
    case Registry.lookup(RomacsJabber.AccountRegistry, bare) do
      [{_pid, _}] ->
        Session.update_config(bare, cfg)

      [] ->
        spec = %{
          id: {Session, bare},
          start: {Session, :start_link, [cfg]},
          restart: :transient
        }

        {:ok, _pid} = DynamicSupervisor.start_child(RomacsJabber.AccountSupervisor, spec)
    end
  end

  defp do_connect(bare) do
    if exists?(bare), do: Session.connect(bare)
    bare
  end

  defp do_disconnect(bare) do
    if exists?(bare), do: Session.disconnect(bare)
    bare
  end
end
