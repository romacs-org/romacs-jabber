defmodule RomacsJabber.XMPP.Extension do
  @moduledoc """
  Behaviour for modular, pure XMPP XEP extensions.

  Each extension declares its disco features (feeding XEP-0115 caps automatically),
  its JSON-RPC methods, lifecycle hooks (`on_connect`, `on_resume`), and stanza
  handlers returning `{next_state, effects}` without side effects.
  """

  alias RomacsJabber.Account.{Effect, State}
  alias RomacsJabber.XMPP.XML

  @type handler_result :: :pass | {:handled, State.t(), [Effect.t()]}
  @type rpc_result ::
          {:reply, {:ok, map()} | {:error, term()}, State.t(), [Effect.t()]}
          | {:noreply, State.t(), [Effect.t()]}

  @callback name() :: atom()
  @callback disco_features(State.t()) :: [String.t()]
  @callback on_connect(State.t()) :: {State.t(), [Effect.t()]}
  @callback on_resume(State.t()) :: {State.t(), [Effect.t()]}
  @callback handle_iq(XML.node_t(), State.t()) :: handler_result()
  @callback handle_presence(XML.node_t(), map(), State.t()) :: handler_result()
  @callback handle_message(XML.node_t(), map(), State.t()) :: handler_result()
  @callback handle_timer(term(), State.t()) :: handler_result()
  @callback rpc_methods() :: [String.t()]
  @callback handle_rpc(String.t(), map(), GenServer.from(), State.t()) :: rpc_result()

  defmacro __using__(_opts) do
    quote do
      @behaviour RomacsJabber.XMPP.Extension

      @impl true
      def disco_features(_state), do: []

      @impl true
      def on_connect(state), do: {state, []}

      @impl true
      def on_resume(state), do: {state, []}

      @impl true
      def handle_iq(_stanza, _state), do: :pass

      @impl true
      def handle_presence(_stanza, _parsed, _state), do: :pass

      @impl true
      def handle_message(_stanza, _parsed, _state), do: :pass

      @impl true
      def handle_timer(_tag, _state), do: :pass

      @impl true
      def rpc_methods, do: []

      @impl true
      def handle_rpc(method, _params, _from, state) do
        {:reply, {:error, {:unknown_method, method}}, state, []}
      end

      defoverridable disco_features: 1,
                     on_connect: 1,
                     on_resume: 1,
                     handle_iq: 2,
                     handle_presence: 3,
                     handle_message: 3,
                     handle_timer: 2,
                     rpc_methods: 0,
                     handle_rpc: 4
    end
  end
end

defmodule RomacsJabber.XMPP.Extension.Registry do
  @moduledoc """
  Ordered registry of active XMPP extensions and pure dispatch helpers.
  Adding a new XEP (including future OMEMO or Jingle A/V) is adding a module here.
  """

  alias RomacsJabber.XMPP.Ext

  @default_extensions [
    Ext.Disco,
    Ext.Info,
    Ext.Roster,
    Ext.Presence,
    Ext.PubSub,
    Ext.Avatars,
    Ext.Bookmarks,
    Ext.Blocking,
    Ext.Muc,
    Ext.Mam,
    Ext.Messages,
    Ext.FormsServices,
    Ext.Jingle
  ]

  @spec extensions() :: [module()]
  def extensions do
    Application.get_env(:romacs_jabber, :xmpp_extensions, @default_extensions)
  end

  @spec all_disco_features(map()) :: [String.t()]
  def all_disco_features(state) do
    extensions()
    |> Enum.flat_map(& &1.disco_features(state))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec all_rpc_methods() :: [String.t()]
  def all_rpc_methods do
    extensions()
    |> Enum.flat_map(& &1.rpc_methods())
    |> Enum.uniq()
  end

  @spec extension_for_rpc(String.t()) :: module() | nil
  def extension_for_rpc(method) do
    Enum.find(extensions(), fn mod -> method in mod.rpc_methods() end)
  end

  @spec run_connect(map()) :: {map(), list()}
  def run_connect(state) do
    Enum.reduce(extensions(), {state, []}, fn mod, {acc, effs} ->
      {next, more} = mod.on_connect(acc)
      {next, effs ++ more}
    end)
  end

  @spec run_resume(map()) :: {map(), list()}
  def run_resume(state) do
    Enum.reduce(extensions(), {state, []}, fn mod, {acc, effs} ->
      {next, more} = mod.on_resume(acc)
      {next, effs ++ more}
    end)
  end

  @spec dispatch_iq(tuple(), map()) :: :pass | {:handled, map(), list()}
  def dispatch_iq(stanza, state) do
    Enum.find_value(extensions(), :pass, fn mod ->
      case mod.handle_iq(stanza, state) do
        :pass -> nil
        {:handled, _, _} = handled -> handled
      end
    end)
  end

  @spec dispatch_presence(tuple(), map(), map()) :: {map(), list()}
  def dispatch_presence(stanza, parsed, state) do
    Enum.reduce(extensions(), {state, []}, fn mod, {acc, effs} ->
      case mod.handle_presence(stanza, parsed, acc) do
        :pass -> {acc, effs}
        {:handled, next, more} -> {next, effs ++ more}
      end
    end)
  end

  @spec dispatch_message(tuple(), map(), map()) :: :pass | {:handled, map(), list()}
  def dispatch_message(stanza, parsed, state) do
    Enum.find_value(extensions(), :pass, fn mod ->
      case mod.handle_message(stanza, parsed, state) do
        :pass -> nil
        {:handled, _, _} = handled -> handled
      end
    end)
  end

  @spec dispatch_timer(term(), map()) :: :pass | {:handled, map(), list()}
  def dispatch_timer(tag, state) do
    Enum.find_value(extensions(), :pass, fn mod ->
      case mod.handle_timer(tag, state) do
        :pass -> nil
        {:handled, _, _} = handled -> handled
      end
    end)
  end
end
