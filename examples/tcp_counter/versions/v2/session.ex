defmodule TcpCounter.Session.State do
  @moduledoc false
  # v2: a new field. Nothing else is needed: Hotcode rebuilds every live State with it.
  defstruct socket: nil, count: 0, history: []
end

defmodule TcpCounter.Session do
  @moduledoc """
  Version 2: the same counter, now remembering what it was asked.

      inc      -> v2 count=N
      get      -> v2 count=N
      history  -> history=inc,inc,...
      version  -> v2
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
    state = %{state | count: state.count + 1, history: [:inc | state.history]}
    reply(state, "v2 count=#{state.count}")
  end

  defp command("get", state), do: reply(state, "v2 count=#{state.count}")

  defp command("history", state),
    do: reply(state, "history=#{state.history |> Enum.reverse() |> Enum.join(",")}")

  defp command("version", state), do: reply(state, "v2")
  defp command(other, state), do: reply(state, "error unknown command #{inspect(other)}")

  defp reply(state, text) do
    :gen_tcp.send(state.socket, text <> "\n")
    {:noreply, state}
  end
end
