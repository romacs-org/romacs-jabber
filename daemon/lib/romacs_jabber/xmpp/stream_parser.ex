defmodule RomacsJabber.XMPP.StreamParser do
  @moduledoc """
  Incremental XMPP XML stream parser built on `Saxy.Partial`.

  Produces `{:stream_start, attrs}`, `{:stanza, xml_node}`, and `:stream_end`
  events from arbitrary TCP/TLS byte chunks without ever blocking or losing
  partial framing across chunk boundaries.
  """

  defmodule Handler do
    @moduledoc false
    @behaviour Saxy.Handler

    defstruct depth: 0, stack: [], events: []

    @impl true
    def handle_event(:start_document, _prolog, state), do: {:ok, state}

    def handle_event(:end_document, _data, state), do: {:ok, state}

    def handle_event(:start_element, {tag, attrs}, %{depth: 0} = state) do
      {:ok, %{state | depth: 1, events: [{:stream_start, tag, attrs} | state.events]}}
    end

    def handle_event(:start_element, {tag, attrs}, %{depth: depth, stack: stack} = state) do
      frame = {tag, attrs, []}
      {:ok, %{state | depth: depth + 1, stack: [frame | stack]}}
    end

    def handle_event(:characters, _chars, %{depth: depth} = state) when depth <= 1 do
      {:ok, state}
    end

    def handle_event(:characters, chars, %{stack: [{tag, attrs, children} | rest]} = state) do
      {:ok, %{state | stack: [{tag, attrs, [chars | children]} | rest]}}
    end

    def handle_event(:cdata, cdata, %{depth: depth, stack: [{tag, attrs, children} | rest]} = state)
        when depth > 1 do
      {:ok, %{state | stack: [{tag, attrs, [cdata | children]} | rest]}}
    end

    def handle_event(:cdata, _cdata, state), do: {:ok, state}

    def handle_event(:end_element, _tag, %{depth: 1} = state) do
      {:ok, %{state | depth: 0, events: [:stream_end | state.events]}}
    end

    def handle_event(:end_element, _tag, %{depth: 2, stack: [{tag, attrs, children}]} = state) do
      stanza = {tag, attrs, merge_children(children)}
      {:ok, %{state | depth: 1, stack: [], events: [{:stanza, stanza} | state.events]}}
    end

    def handle_event(
          :end_element,
          _tag,
          %{depth: depth, stack: [{tag, attrs, children}, {ptag, pattrs, pchildren} | rest]} = state
        )
        when depth > 2 do
      node = {tag, attrs, merge_children(children)}
      {:ok, %{state | depth: depth - 1, stack: [{ptag, pattrs, [node | pchildren]} | rest]}}
    end

    defp merge_children(rev_children) do
      rev_children
      |> Enum.reverse()
      |> coalesce_binaries([])
    end

    defp coalesce_binaries([], acc), do: Enum.reverse(acc)

    defp coalesce_binaries([a, b | rest], acc) when is_binary(a) and is_binary(b) do
      coalesce_binaries([a <> b | rest], acc)
    end

    defp coalesce_binaries([item | rest], acc) do
      coalesce_binaries(rest, [item | acc])
    end
  end

  @type event ::
          {:stream_start, String.t(), [{String.t(), String.t()}]}
          | {:stanza, RomacsJabber.XMPP.XML.node_t()}
          | :stream_end

  @type t :: %__MODULE__{partial: Saxy.Partial.t()}
  defstruct [:partial]

  @spec new() :: t()
  def new do
    {:ok, partial} = Saxy.Partial.new(Handler, %Handler{}, expand_entity: :keep)
    %__MODULE__{partial: partial}
  end

  @spec feed(t(), binary()) :: {:ok, [event()], t()} | {:error, term()}
  def feed(%__MODULE__{partial: partial} = parser, chunk) when is_binary(chunk) do
    case Saxy.Partial.parse(partial, chunk) do
      {:cont, next_partial} ->
        {events, clean_partial} = drain_events(next_partial)
        {:ok, events, %{parser | partial: clean_partial}}

      {:halt, handler_state, _rest} ->
        {:ok, Enum.reverse(handler_state.events), new()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drain_events(%Saxy.Partial{state: %Saxy.State{user_state: user_state} = saxy_state} = partial) do
    events = Enum.reverse(user_state.events)
    clean_user = %{user_state | events: []}
    {events, %{partial | state: %{saxy_state | user_state: clean_user}}}
  end
end
