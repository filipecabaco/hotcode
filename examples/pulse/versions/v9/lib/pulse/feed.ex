defmodule Pulse.Feed do
  @moduledoc """
  A raw TCP feed beside the websocket (port 4044, line based). A client sends lines; each is
  answered with `"<n> <line> <pid>"`: `n` counts the lines this connection has sent, `pid` is
  the process that answered.

  ONE process owns every feed connection, and its state maps each socket to its count. That
  is the shape `Hotcode.Swap` can replace: when versions/v9 changes this child's spec, the
  process is replaced by a new one, and its state and its sockets travel through the
  `Hotcode.Holder` (config `retain_state: [Pulse.Feed]`). Clients keep their connection and
  their count; only the `pid` in the answers changes.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Takes over a connected socket (the caller has made this process its owner)."
  def adopt(pid, socket), do: GenServer.call(pid, {:adopt, socket})

  @impl true
  # v9: the mailbox lives off the process heap (many connections, bursts of lines). A
  # process flag can only be set by the process itself: code_change/3 cannot do it, a NEW
  # process started from this init/1 can. Its state and sockets are then handed over.
  def init(nil) do
    Process.flag(:message_queue_data, :off_heap)
    {:ok, %{conns: %{}}}
  end

  @impl true
  def handle_call({:adopt, socket}, _from, st) do
    :ok = :inet.setopts(socket, active: true)
    {:reply, :ok, put_in(st.conns[socket], 0)}
  end

  @impl true
  def handle_info({:tcp, socket, line}, st) do
    n = st.conns[socket] + 1
    me = self() |> :erlang.pid_to_list() |> to_string()
    :gen_tcp.send(socket, [Integer.to_string(n), " ", String.trim_trailing(line), " ", me, "\n"])
    {:noreply, put_in(st.conns[socket], n)}
  end

  def handle_info({:tcp_closed, socket}, st),
    do: {:noreply, %{st | conns: Map.delete(st.conns, socket)}}

  def handle_info({:tcp_error, socket, _reason}, st),
    do: {:noreply, %{st | conns: Map.delete(st.conns, socket)}}
end
