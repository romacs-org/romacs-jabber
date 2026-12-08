defmodule RomacsJabber.Account.Supervisor do
  @moduledoc """
  Per-account `:rest_for_one` OTP supervision tree:
  1. `Account.Session` — domain state, IQ table, and XEP extension pipeline.
  2. `Account.Connection` — socket, TLS/SOCKS5, SASL, Stream Management, keepalive.
  3. `CallSupervisor` — DynamicSupervisor slot for future Jingle A/V call sessions.
  """

  use Supervisor

  alias RomacsJabber.JID
  alias RomacsJabber.Account.{Connection, Session}

  def start_link(config) do
    bare = JID.bare(config.jid)
    Supervisor.start_link(__MODULE__, config, name: via(bare))
  end

  def via(account), do: {:via, Registry, {RomacsJabber.AccountRegistry, {:supervisor, JID.bare(account)}}}
  def calls_via(account), do: {:via, Registry, {RomacsJabber.AccountRegistry, {:calls, JID.bare(account)}}}

  @impl true
  def init(config) do
    bare = JID.bare(config.jid)

    children = [
      {Session, config},
      {Connection, config},
      {DynamicSupervisor, name: calls_via(bare), strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
