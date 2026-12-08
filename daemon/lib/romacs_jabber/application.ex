defmodule RomacsJabber.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    if :ets.whereis(:romacs_jabber_accounts) == :undefined do
      :ets.new(:romacs_jabber_accounts, [:named_table, :public, :set, read_concurrency: true])
    end

    start_socket? = Application.get_env(:romacs_jabber, :start_socket_server, true)

    children =
      [
        {Registry, keys: :unique, name: RomacsJabber.AccountRegistry},
        {Task.Supervisor, name: RomacsJabber.TaskSupervisor},
        RomacsJabber.Store,
        RomacsJabber.EventBus,
        {DynamicSupervisor, name: RomacsJabber.AccountSupervisor, strategy: :one_for_one}
      ] ++ if(start_socket?, do: [RomacsJabber.SocketServer], else: [])

    opts = [strategy: :one_for_one, name: RomacsJabber.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
