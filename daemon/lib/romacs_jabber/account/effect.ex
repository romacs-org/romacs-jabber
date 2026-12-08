defmodule RomacsJabber.Account.Effect do
  @moduledoc """
  Explicit effect values returned by pure XMPP extension handlers and
  executed by `RomacsJabber.Account.Session`.
  """

  alias RomacsJabber.XMPP.XML

  @type iq_handler ::
          {:reply, GenServer.from()}
          | {:cb, (map(), XML.node_t() -> {map(), [t()]})}
          | {:cb_with_err, (map(), {:ok, XML.node_t()} | {:error, term()} -> {map(), [t()]})}
          | {:cb_iq, (map(), {:ok, XML.node_t()} | {:error_iq, XML.node_t(), term()} | {:error, term()} -> {map(), [t()]})}

  @type t ::
          {:send_stanza, XML.node_t()}
          | {:send_raw, XML.node_t()}
          | {:send_iq, String.t(), XML.node_t(), iq_handler()}
          | {:send_iq, String.t(), XML.node_t(), iq_handler(), pos_integer()}
          | {:publish, String.t(), map()}
          | {:schedule, term(), pos_integer()}
          | {:cancel_timer, term()}
          | {:reply, GenServer.from(), term()}
          | {:task, (-> any())}

  @spec send_stanza(XML.node_t()) :: t()
  def send_stanza(node), do: {:send_stanza, node}

  @spec send_raw(XML.node_t()) :: t()
  def send_raw(node), do: {:send_raw, node}

  @spec send_iq(String.t(), XML.node_t(), iq_handler()) :: t()
  def send_iq(id, node, handler), do: {:send_iq, id, node, handler}

  @spec send_iq(String.t(), XML.node_t(), iq_handler(), pos_integer()) :: t()
  def send_iq(id, node, handler, timeout_ms), do: {:send_iq, id, node, handler, timeout_ms}

  @spec publish(String.t(), map()) :: t()
  def publish(event, payload), do: {:publish, event, payload}

  @spec schedule(term(), pos_integer()) :: t()
  def schedule(tag, ms), do: {:schedule, tag, ms}

  @spec cancel_timer(term()) :: t()
  def cancel_timer(tag), do: {:cancel_timer, tag}

  @spec reply(GenServer.from(), term()) :: t()
  def reply(from, value), do: {:reply, from, value}

  @spec task((-> any())) :: t()
  def task(fun) when is_function(fun, 0), do: {:task, fun}
end
