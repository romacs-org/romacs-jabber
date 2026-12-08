defmodule RomacsJabber.SocketServer do
  @moduledoc """
  Private AF_UNIX stream socket server speaking NDJSON JSON-RPC 2.0 per CONTRACT.md.
  """

  use GenServer
  require Logger

  alias RomacsJabber.{EventBus, Protocol, RpcRouter, Store}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def socket_path do
    System.get_env("ROMACS_JABBER_SOCKET") ||
      Path.join([
        System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
        "romacs",
        "services",
        "jabber.sock"
      ])
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :socket_path) || socket_path()
    epoch = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)

    with :ok <- prepare_socket_path(path),
         {:ok, listen_sock} <-
           :gen_tcp.listen(0, [
             {:ifaddr, {:local, String.to_charlist(path)}},
             :binary,
             {:packet, :line},
             {:buffer, 1_048_576},
             {:active, false},
             {:reuseaddr, true}
           ]) do
      File.chmod(path, 0o600)
      send(self(), :accept)
      {:ok, %{listen_sock: listen_sock, path: path, epoch: epoch}}
    else
      {:error, :already_running} ->
        Logger.info("romacs-jabber already listening at #{path}")
        :ignore

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, state) do
    if state.listen_sock, do: :gen_tcp.close(state.listen_sock)
    if state.path && File.exists?(state.path), do: File.rm(state.path)
    :ok
  end

  @impl true
  def handle_info(:accept, %{listen_sock: lsock, epoch: epoch} = state) do
    case :gen_tcp.accept(lsock, 250) do
      {:ok, client_sock} ->
        {:ok, pid} =
          Task.Supervisor.start_child(RomacsJabber.TaskSupervisor, fn ->
            serve_client(client_sock, epoch)
          end)

        :ok = :gen_tcp.controlling_process(client_sock, pid)
        send(pid, :socket_ready)
        send(self(), :accept)
        {:noreply, state}

      {:error, :timeout} ->
        send(self(), :accept)
        {:noreply, state}

      {:error, :closed} ->
        {:stop, :normal, state}

      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  defp serve_client(sock, epoch) do
    receive do
      :socket_ready -> :ok
    after
      5_000 -> exit(:timeout)
    end

    EventBus.register(self())
    hello = Protocol.encode_hello(Store.db_path(), epoch)
    :ok = :gen_tcp.send(sock, hello)
    :ok = :inet.setopts(sock, active: :once)
    client_loop(sock)
  end

  defp client_loop(sock) do
    receive do
      {:tcp, ^sock, line} ->
        handle_line(sock, String.trim_trailing(line, "\n") |> String.trim_trailing("\r"))
        :ok = :inet.setopts(sock, active: :once)
        client_loop(sock)

      {:event, method, params} ->
        case encode_event_safe(method, params) do
          {:ok, frame} ->
            case :gen_tcp.send(sock, frame) do
              :ok ->
                client_loop(sock)

              {:error, reason} ->
                Logger.warning("Socket send event #{method} failed: #{inspect(reason)}")
                :gen_tcp.close(sock)
            end

          :error ->
            client_loop(sock)
        end

      {:reply_frame, frame} ->
        case :gen_tcp.send(sock, frame) do
          :ok ->
            client_loop(sock)

          {:error, reason} ->
            Logger.warning("Socket send reply failed: #{inspect(reason)}")
            :gen_tcp.close(sock)
        end

      {:tcp_closed, ^sock} ->
        :ok

      {:tcp_error, ^sock, reason} ->
        Logger.warning("Socket tcp_error: #{inspect(reason)}")
        :gen_tcp.close(sock)
    end
  end

  defp encode_event_safe(method, params) do
    {:ok, Protocol.encode_event(method, params)}
  rescue
    e ->
      Logger.error("Failed to encode event #{method}: #{Exception.message(e)} params=#{inspect(params, limit: 10)}")
      :error
  end

  defp handle_line(_sock, ""), do: :ok

  defp handle_line(_sock, line) do
    client_pid = self()
    client_seq = (Process.get(:rpc_frame_seq) || 0) + 1
    Process.put(:rpc_frame_seq, client_seq)

    case Protocol.decode_request(line) do
      {:ok, %{id: id, method: method, params: params}} ->
        Task.Supervisor.start_child(RomacsJabber.TaskSupervisor, fn ->
          frame =
            try do
              case RpcRouter.dispatch(method, params, client_pid, client_seq) do
                {:ok, res} -> Protocol.encode_result(id, res)
                {:error, code, kind, msg} -> Protocol.encode_error(id, code, kind, msg)
              end
            rescue
              e ->
                Logger.error("RPC #{method} raised: #{Exception.format(:error, e, __STACKTRACE__)}")
                Protocol.encode_error(id, -32603, "internal_error", Exception.message(e))
            catch
              :exit, reason ->
                Logger.error("RPC #{method} exited: #{inspect(reason)}")
                Protocol.encode_error(id, -32603, "internal_error", "RPC exited: #{inspect(reason)}")
            end

          if not is_nil(id), do: send(client_pid, {:reply_frame, frame})
        end)

      {:error, code, kind, msg, id} ->
        send(client_pid, {:reply_frame, Protocol.encode_error(id, code, kind, msg)})
    end
  end

  defp prepare_socket_path(path) do
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    File.chmod(dir, 0o700)

    if File.exists?(path) do
      case :gen_tcp.connect({:local, String.to_charlist(path)}, 0, [:binary], 500) do
        {:ok, sock} ->
          :gen_tcp.close(sock)
          {:error, :already_running}

        {:error, _} ->
          File.rm(path)
          :ok
      end
    else
      :ok
    end
  end
end
