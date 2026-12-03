defmodule Pulse.Feed do
  @moduledoc """
  A raw TCP feed beside the websocket (port 4044, line based). A client sends lines; each is
  answered with `"<n> <line> <pid>"`: `n` counts the lines this connection has sent, `pid` is
  the process that answered.

  ONE process owns every feed connection. Its state holds the sockets; the counts are rows of
  the `Pulse.Feed.Lines` table. That is the shape `Hotcode.Swap` can replace: when versions/v9
  changes this child's spec, the process is replaced by a new one, its state and its sockets
  travel through the `Hotcode.Holder` (config `retain_state: [Pulse.Feed]`), and the table
  waits with Hotcode's table keeper until the new process takes it over. Clients keep their
  connection and their count; only the `pid` in the answers changes.

  `terminate/2` tells the two shutdowns apart with `Hotcode.Swap.swapping?/0`: when the process
  is being replaced its sockets already belong to the replacement, so it closes nothing; on a
  real shutdown it says `"bye"` to every client and closes the connection.
  """
  use GenServer
  alias Pulse.Feed.Lines

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Takes over a connected socket (the caller has made this process its owner)."
  def adopt(pid, socket), do: GenServer.call(pid, {:adopt, socket})

  @impl true
  # v9: the mailbox lives off the process heap (many connections, bursts of lines). A
  # process flag can only be set by the process itself: code_change/3 cannot do it, a NEW
  # process started from this init/1 can. Its state, sockets and table are then handed over.
  def init(nil) do
    Process.flag(:message_queue_data, :off_heap)
    # terminate/2 runs on a supervisor's shutdown only in a process that traps exits
    Process.flag(:trap_exit, true)
    # a new table, or the one the keeper held since the previous owner stopped
    {:ok, _} = Lines.create()
    {:ok, %{conns: %{}}}
  end

  @impl true
  def handle_call({:adopt, socket}, _from, st) do
    :ok = :inet.setopts(socket, active: true)
    # v12: rows are {socket, lines, bytes, last_at} (Pulse.Feed.Lines, vsn 3)
    :ets.insert(:pulse_feed, {socket, 0, 0, 0})
    {:reply, :ok, put_in(st.conns[socket], true)}
  end

  @impl true
  def handle_info({:tcp, socket, line}, st) do
    [n, _bytes] = :ets.update_counter(:pulse_feed, socket, [{2, 1}, {3, byte_size(line)}])
    :ets.update_element(:pulse_feed, socket, {4, System.os_time(:millisecond)})
    me = self() |> :erlang.pid_to_list() |> to_string()
    :gen_tcp.send(socket, [Integer.to_string(n), " ", String.trim_trailing(line), " ", me, "\n"])
    {:noreply, st}
  end

  def handle_info({:tcp_closed, socket}, st), do: {:noreply, forget(st, socket)}
  def handle_info({:tcp_error, socket, _reason}, st), do: {:noreply, forget(st, socket)}
  # the exits of closed sockets (it traps exits) and the table handed over by the keeper
  def handle_info(_other, st), do: {:noreply, st}

  @impl true
  def terminate(reason, st) do
    if Hotcode.Swap.swapping?() do
      # the sockets were handed to the process that replaces this one: closing them here
      # would drop the clients
      Pulse.Hooks.log(
        "feed: terminate/2 while swapping: #{map_size(st.conns)} connection(s) handed over, none closed"
      )
    else
      for socket <- Map.keys(st.conns) do
        :gen_tcp.send(socket, "bye\n")
        :gen_tcp.close(socket)
      end

      Pulse.Hooks.log(
        "feed: terminate/2 on #{inspect(reason)}: said bye to #{map_size(st.conns)} connection(s) and closed them"
      )
    end
  end

  defp forget(st, socket) do
    :ets.delete(:pulse_feed, socket)
    %{st | conns: Map.delete(st.conns, socket)}
  end
end
