defmodule Hotcode.SwapMailboxTest do
  @moduledoc "A swapped process's unhandled messages are not lost: the new process gets them."
  use ExUnit.Case, async: false

  alias Hotcode.Swap

  defmodule Worker do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def log(pid), do: GenServer.call(pid, :log)

    @impl true
    def init(nil), do: {:ok, []}
    @impl true
    def handle_call(:log, _from, log), do: {:reply, Enum.reverse(log), log}
    @impl true
    def handle_cast({:note, n}, log), do: {:noreply, [n | log]}
    @impl true
    def handle_info(:tick, log), do: {:noreply, [:tick | log]}
  end

  test "casts and plain messages queued at the old process are handled, in order, by the new" do
    {:ok, sup} =
      Supervisor.start_link([%{id: :w, start: {Worker, :start_link, [nil]}}],
        strategy: :one_for_one
      )

    [{:w, old, _, _}] = Supervisor.which_children(sup)

    # handled before: part of the state that moves
    GenServer.cast(old, {:note, 0})
    assert Worker.log(old) == [0]

    # queued while it is suspended: nobody has handled them
    :sys.suspend(old)
    for n <- 1..50, do: GenServer.cast(old, {:note, n})
    send(old, :tick)

    assert {:ok, new} = Swap.child(sup, :w)
    assert new != old

    expected = Enum.to_list(0..50) ++ [:tick]
    assert Worker.log(new) == expected
  end

  test "system messages and monitors of the old process are not replayed" do
    {:ok, sup} =
      Supervisor.start_link([%{id: :w, start: {Worker, :start_link, [nil]}}],
        strategy: :one_for_one
      )

    [{:w, old, _, _}] = Supervisor.which_children(sup)

    :sys.suspend(old)
    send(old, {:DOWN, make_ref(), :process, self(), :normal})
    send(old, {:EXIT, self(), :normal})
    GenServer.cast(old, {:note, 1})

    assert {:ok, new} = Swap.child(sup, :w)
    assert Worker.log(new) == [1]
  end
end
