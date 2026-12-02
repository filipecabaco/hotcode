defmodule TcpCounter.Session.State do
  @moduledoc false
  defstruct socket: nil, count: 0
end

defmodule TcpCounter.Session do
  @moduledoc """
  One process per TCP connection. Version 1: a counter.

      inc      -> count=N
      get      -> count=N
      version  -> v1

  An ordinary GenServer: no Hotcode macros, no `code_change/3`. When version 2 adds a
  field to `State`, Hotcode migrates every live session's state by itself.
  """
  use GenServer

  alias TcpCounter.Session.State

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %State{socket: socket}}

  @impl true
  def handle_info(:go, state) do
    :ok = :inet.setopts(state.socket, active: true)
    {:noreply, state}
  end

  def handle_info({:tcp, _socket, line}, state), do: command(String.trim(line), state)
  def handle_info({:tcp_closed, _socket}, state), do: {:stop, :normal, state}

  defp command("inc", state) do
    state = %{state | count: state.count + 1}
    reply(state, "count=#{state.count}")
  end

  defp command("get", state), do: reply(state, "count=#{state.count}")
  defp command("version", state), do: reply(state, "v1")
  defp command(other, state), do: reply(state, "error unknown command #{inspect(other)}")

  defp reply(state, text) do
    :gen_tcp.send(state.socket, text <> "\n")
    {:noreply, state}
  end
end
