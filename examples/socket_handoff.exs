#!/usr/bin/env elixir
#
# Replace a running process WITHOUT closing its TCP connection or losing its state.
#
#   elixir examples/socket_handoff.exs
#
# A restart normally closes every socket the old process owned and forgets its state.
# Hotcode.Swap moves both through the Hotcode.Holder instead:
#
#   old process --extract--> Holder <--attach-- new process (fresh init)
#
# This is what Hotcode uses when a child spec changes or a supervision tree is reshaped.
# You can also call it yourself.

Mix.install([{:hotcode, path: Path.expand("..", __DIR__)}])
Logger.configure(level: :warning)

defmodule Greeter do
  @moduledoc "Owns one client socket and counts the lines it receives."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  def adopt(pid, socket), do: GenServer.call(pid, {:adopt, socket})
  def link_helper(pid), do: GenServer.call(pid, :link_helper)

  @impl true
  def init(_), do: {:ok, %{socket: nil, seen: 0}}

  @impl true
  def handle_call({:adopt, socket}, _from, state) do
    :ok = :inet.setopts(socket, active: true)
    {:reply, :ok, %{state | socket: socket}}
  end

  # a helper linked to us: state that points at it cannot move to a new process
  def handle_call(:link_helper, _from, state) do
    {:reply, :ok, Map.put(state, :helper, spawn_link(fn -> Process.sleep(:infinity) end))}
  end

  @impl true
  def handle_info({:tcp, socket, _line}, state) do
    seen = state.seen + 1
    :gen_tcp.send(socket, "line #{seen} handled by #{inspect(self())}\n")
    {:noreply, %{state | seen: seen}}
  end

  def handle_info({:tcp_closed, _}, state), do: {:stop, :normal, state}
end

defmodule Example do
  def say(text), do: IO.puts("\n\e[1m#{text}\e[0m")

  def ask(client, text) do
    :ok = :gen_tcp.send(client, text <> "\n")
    {:ok, reply} = :gen_tcp.recv(client, 0, 2_000)
    String.trim(reply)
  end

  def run do
    say("1. A supervised worker owns a live TCP connection")

    {:ok, supervisor} =
      Supervisor.start_link([%{id: :greeter, start: {Greeter, :start_link, [nil]}}],
        strategy: :one_for_one
      )

    [{:greeter, worker, _, _}] = Supervisor.which_children(supervisor)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false])
    {:ok, server_side} = :gen_tcp.accept(listener, 1_000)
    :ok = :gen_tcp.controlling_process(server_side, worker)
    :ok = Greeter.adopt(worker, server_side)

    IO.puts("  worker  #{inspect(worker)}")
    IO.puts("  client  #{ask(client, "hello")}")
    IO.puts("  client  #{ask(client, "hello")}")

    say("2. Swap the worker for a fresh process. The client never reconnects.")
    {:ok, replacement} = Hotcode.Swap.child(supervisor, :greeter)

    IO.puts(
      "  worker  #{inspect(worker)} -> #{inspect(replacement)} (old one alive? #{Process.alive?(worker)})"
    )

    IO.puts("  client  #{ask(client, "hello")}   <- same socket, counter carried over")

    say("3. Swap while the client is hammering the connection (300 pipelined lines)")
    parent = self()

    spawn_link(fn ->
      for _ <- 1..300, do: :gen_tcp.send(client, "x\n")

      numbers =
        for _ <- 1..300 do
          {:ok, line} = :gen_tcp.recv(client, 0, 5_000)
          line |> String.split() |> Enum.at(1) |> String.to_integer()
        end

      send(parent, {:numbers, numbers})
    end)

    Process.sleep(2)
    {:ok, _} = Hotcode.Swap.child(supervisor, :greeter)

    receive do
      {:numbers, numbers} ->
        in_order? = numbers == Enum.to_list(4..303)
        IO.puts("  300 replies received, none lost, none repeated, in order: #{in_order?}")
    end

    say("4. A state that cannot safely move is refused, and NOTHING is touched")
    [{:greeter, current, _, _}] = Supervisor.which_children(supervisor)
    :ok = Greeter.link_helper(current)

    case Hotcode.Swap.child(supervisor, :greeter) do
      {:error, {:unsafe_state, reasons}} ->
        IO.puts("  refused: #{inspect(reasons, limit: 3)}")

        IO.puts(
          "  worker still alive and serving: #{Process.alive?(current)}  #{ask(client, "still here?")}"
        )
    end
  end
end

Example.run()
