defmodule RomacsJabber.EventBus do
  @moduledoc """
  Fan-out event bus to connected Unix socket clients and XML debug ring buffer.
  """

  use GenServer

  @max_xml_ring 200

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec register(pid()) :: :ok
  def register(pid \\ self()), do: GenServer.call(__MODULE__, {:register, pid})

  @spec set_xml_subscription(pid(), boolean()) :: :ok
  def set_xml_subscription(pid, enabled?) do
    GenServer.call(__MODULE__, {:xml_sub, pid, enabled?})
  end

  @spec publish(String.t(), map()) :: :ok
  def publish(method, params) do
    GenServer.cast(__MODULE__, {:publish, method, params})
  end

  @spec log_xml(String.t(), :in | :out, binary()) :: :ok
  def log_xml(account, direction, xml) do
    entry = %{
      account: account,
      direction: Atom.to_string(direction),
      xml: xml,
      timestamp: System.system_time(:millisecond)
    }

    GenServer.cast(__MODULE__, {:xml, entry})
  end

  @spec xml_tail(pos_integer()) :: [map()]
  def xml_tail(limit \\ 50) do
    GenServer.call(__MODULE__, {:xml_tail, min(max(limit, 1), @max_xml_ring)})
  end

  @impl true
  def init(_opts) do
    {:ok, %{clients: %{}, xml_subs: MapSet.new(), xml_ring: :queue.new(), xml_count: 0}}
  end

  @impl true
  def handle_call({:register, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, %{state | clients: Map.put(state.clients, pid, ref)}}
  end

  def handle_call({:xml_sub, pid, true}, _from, state) do
    {:reply, :ok, %{state | xml_subs: MapSet.put(state.xml_subs, pid)}}
  end

  def handle_call({:xml_sub, pid, false}, _from, state) do
    {:reply, :ok, %{state | xml_subs: MapSet.delete(state.xml_subs, pid)}}
  end

  def handle_call({:xml_tail, limit}, _from, state) do
    entries = state.xml_ring |> :queue.to_list() |> Enum.take(-limit)
    {:reply, entries, state}
  end

  @impl true
  def handle_cast({:publish, method, params}, state) do
    Enum.each(Map.keys(state.clients), fn pid ->
      send(pid, {:event, method, params})
    end)

    {:noreply, state}
  end

  def handle_cast({:xml, entry}, state) do
    {ring, count} = push_ring(state.xml_ring, state.xml_count, entry)

    Enum.each(state.xml_subs, fn pid ->
      send(pid, {:event, "xml.stanza", entry})
    end)

    {:noreply, %{state | xml_ring: ring, xml_count: count}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply,
     %{
       state
       | clients: Map.delete(state.clients, pid),
         xml_subs: MapSet.delete(state.xml_subs, pid)
     }}
  end

  defp push_ring(queue, count, item) when count >= @max_xml_ring do
    {_, q} = :queue.out(queue)
    {:queue.in(item, q), @max_xml_ring}
  end

  defp push_ring(queue, count, item) do
    {:queue.in(item, queue), count + 1}
  end
end
