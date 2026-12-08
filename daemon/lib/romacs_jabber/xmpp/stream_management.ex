defmodule RomacsJabber.XMPP.StreamManagement do
  @moduledoc """
  Pure XEP-0198 Stream Management state machine: stanza counters with
  modulo-2^32 arithmetic, bounded unacked queue, ack validation, and replay.
  """

  @mod32 4_294_967_296
  @max_unacked 500

  defstruct enabled: false,
            resumed: false,
            sm_id: nil,
            in_h: 0,
            out_h: 0,
            last_acked_h: 0,
            unacked: :queue.new(),
            unacked_count: 0

  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec enable(t(), String.t() | nil) :: t()
  def enable(_sm, sm_id) do
    %__MODULE__{enabled: true, resumed: false, sm_id: sm_id}
  end

  @spec can_resume?(t()) :: boolean()
  def can_resume?(%__MODULE__{sm_id: id}), do: is_binary(id) and id != ""

  @spec reset(t()) :: t()
  def reset(_sm), do: new()

  @spec inc_in(t()) :: t()
  def inc_in(%__MODULE__{enabled: false} = sm), do: sm

  def inc_in(%__MODULE__{in_h: h} = sm) do
    %{sm | in_h: rem(h + 1, @mod32)}
  end

  @spec track_out(t(), binary()) :: {:ok, t()} | {:error, :queue_full}
  def track_out(%__MODULE__{enabled: false} = sm, _raw), do: {:ok, sm}

  def track_out(%__MODULE__{unacked_count: n}, _raw) when n >= @max_unacked do
    {:error, :queue_full}
  end

  def track_out(%__MODULE__{out_h: h, unacked: q, unacked_count: n} = sm, raw) do
    next_h = rem(h + 1, @mod32)
    {:ok, %{sm | out_h: next_h, unacked: :queue.in({next_h, raw}, q), unacked_count: n + 1}}
  end

  @spec max_unacked() :: pos_integer()
  def max_unacked, do: @max_unacked

  @spec ack(t(), non_neg_integer()) :: {:ok, t()} | {:error, :invalid_handled}
  def ack(%__MODULE__{enabled: false} = sm, _h), do: {:ok, sm}

  def ack(%__MODULE__{} = sm, h) when is_integer(h) and h >= 0 and h < @mod32 do
    delta = mod_diff(h, sm.last_acked_h)
    outstanding = mod_diff(sm.out_h, sm.last_acked_h)

    if delta > outstanding do
      {:error, :invalid_handled}
    else
      {q2, n2} = drop_acked(sm.unacked, sm.unacked_count, delta)
      {:ok, %{sm | last_acked_h: h, unacked: q2, unacked_count: n2}}
    end
  end

  def ack(_sm, _h), do: {:error, :invalid_handled}

  @spec resume(t(), non_neg_integer()) :: {:ok, t(), [binary()]} | {:error, :invalid_handled}
  def resume(%__MODULE__{} = sm, h) do
    with {:ok, acked} <- ack(%{sm | enabled: true}, h) do
      replay = acked.unacked |> :queue.to_list() |> Enum.map(&elem(&1, 1))
      {:ok, %{acked | resumed: true}, replay}
    end
  end

  @spec mod_diff(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def mod_diff(a, b), do: rem(a - b + @mod32, @mod32)

  defp drop_acked(q, n, 0), do: {q, n}

  defp drop_acked(q, n, count) when n > 0 and count > 0 do
    {_, q_rest} = :queue.out(q)
    drop_acked(q_rest, n - 1, count - 1)
  end

  defp drop_acked(q, n, _count), do: {q, n}
end
