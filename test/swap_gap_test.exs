defmodule Hotcode.SwapGapTest do
  @moduledoc """
  What reaches a *registered* process while `Swap.child/3` replaces it. The old mailbox is
  re-sent (a call in it is run by the new process, but its caller has already exited); what is
  sent by name after it was read and before the new process is suspended is not buffered (see the `Hotcode.Swap` moduledoc for why). Each window is held open with a gate
  so the documented behaviour is checked deterministically, not by timing.
  """
  use ExUnit.Case, async: false

  alias Hotcode.{Holder, Swap}

  @name Hotcode.SwapGapTest.Named

  defmodule Worker do
    @moduledoc false
    use GenServer

    @name Hotcode.SwapGapTest.Named

    # the supervisor calls this: with a gate set, it stops before or after registering the name
    def start_link(test) do
      gate(test, :before_register)
      result = GenServer.start_link(__MODULE__, test, name: @name)
      gate(test, :after_register)
      result
    end

    defp gate(test, where) do
      if :persistent_term.get({__MODULE__, :gate}, nil) == where do
        :persistent_term.erase({__MODULE__, :gate})
        send(test, {:gate, where, self()})
        receive do: (:go -> :ok)
      end
    end

    def log, do: GenServer.call(@name, :log)

    @impl true
    def init(test) do
      Process.flag(:trap_exit, true)
      {:ok, %{log: [], test: test}}
    end

    @impl true
    def handle_call(:log, _from, st), do: {:reply, Enum.reverse(st.log), st}

    # a request with a side effect: it is in the log only if a process ran it
    def handle_call({:note, n}, _from, st), do: {:reply, :noted, %{st | log: [n | st.log]}}

    @impl true
    def handle_cast({:note, n}, st), do: {:noreply, %{st | log: [n | st.log]}}

    @impl true
    def terminate(_reason, st) do
      # hold the old process alive in terminate/2: registered, mailbox already read
      if Swap.swapping?() and :persistent_term.get({__MODULE__, :gate}, nil) == :terminate do
        :persistent_term.erase({__MODULE__, :gate})
        send(st.test, {:gate, :terminate, self()})
        receive do: (:go -> :ok)
      end

      :ok
    end
  end

  setup do
    for k <- Holder.keys(), do: Holder.drop(k)
    on_exit(fn -> :persistent_term.erase({Worker, :gate}) end)

    {:ok, sup} =
      Supervisor.start_link([%{id: :w, start: {Worker, :start_link, [self()]}}],
        strategy: :one_for_one
      )

    # the supervisor is linked to the test process and stops after it; the next test must not
    # start while the old worker still holds the name
    on_exit(fn ->
      ref = Process.monitor(sup)
      Process.exit(sup, :shutdown)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 -> :ok
      end

      wait_gone(100)
    end)

    GenServer.cast(@name, {:note, :before})
    assert Worker.log() == [:before]
    %{sup: sup}
  end

  defp wait_gone(0), do: :ok

  defp wait_gone(tries) do
    if Process.whereis(@name) do
      Process.sleep(20)
      wait_gone(tries - 1)
    end
  end

  defp swap_async(sup), do: Task.async(fn -> Swap.child(sup, :w) end)

  defp call_async, do: Task.async(fn -> catch_exit(Worker.log()) end)

  defp queued?(pid, msg), do: msg in elem(Process.info(pid, :messages), 1)

  defp call_queued?(pid, request) do
    pid
    |> Process.info(:messages)
    |> elem(1)
    |> Enum.any?(&match?({:"$gen_call", _, ^request}, &1))
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(5) && wait_until(fun, tries - 1)
    end
  end

  test "queued in the old mailbox: delivered; sent by name while the old one terminates: lost",
       %{sup: sup} do
    old = Process.whereis(@name)
    :sys.suspend(old)
    GenServer.cast(@name, {:note, :queued})

    :persistent_term.put({Worker, :gate}, :terminate)
    swap = swap_async(sup)
    assert_receive {:gate, :terminate, ^old}, 2_000

    # the name still points at the old process, whose mailbox was already read
    assert Process.whereis(@name) == old
    GenServer.cast(@name, {:note, :lost})
    caller = call_async()
    wait_until(fn -> queued?(old, {:"$gen_cast", {:note, :lost}}) and call_queued?(old, :log) end)
    send(old, :go)

    assert {:ok, new} = Task.await(swap)
    # the call reached the old process (it is in its mailbox), so its caller monitors the old
    # process and exits with that process's :shutdown. It was sent after the mailbox was read:
    # it is not replayed, nobody runs it
    assert {:shutdown, {GenServer, :call, _}} = Task.await(caller)
    assert Process.whereis(@name) == new
    assert Worker.log() == [:before, :queued]
  end

  test "a call queued in the old mailbox: the new process runs it, but its caller has exited",
       %{sup: sup} do
    old = Process.whereis(@name)
    :sys.suspend(old)
    caller = Task.async(fn -> catch_exit(GenServer.call(@name, {:note, :queued_call})) end)
    wait_until(fn -> call_queued?(old, {:note, :queued_call}) end)

    assert {:ok, new} = Swap.child(sup, :w)

    # gen:call monitors the pid it called: the old one. It went down with :shutdown before the
    # new process existed, so the caller exits, always, and the reply the new process sends
    # later goes nowhere (the monitor's alias is gone with it)
    assert {:shutdown, {GenServer, :call, [@name, {:note, :queued_call}, _]}} =
             Task.await(caller)

    # and yet the request was re-sent and run, by the new process: a caller that retries on
    # this exit runs it a second time
    assert Worker.log() == [:before, :queued_call]
    assert Process.whereis(@name) == new
  end

  test "between the old process's exit and the new one's registration the name is free",
       %{sup: sup} do
    :persistent_term.put({Worker, :gate}, :before_register)
    swap = swap_async(sup)
    assert_receive {:gate, :before_register, starter}, 2_000

    assert Process.whereis(@name) == nil
    # a cast is dropped without an error, a call exits, a plain send raises
    assert :ok = GenServer.cast(@name, {:note, :lost})
    assert {:noproc, {GenServer, :call, _}} = Task.await(call_async())
    assert_raise ArgumentError, fn -> send(@name, :hello) end
    send(starter, :go)

    assert {:ok, _new} = Task.await(swap)
    assert Worker.log() == [:before]
  end

  test "once registered and before the swap suspends it, the new process answers with fresh state",
       %{sup: sup} do
    :persistent_term.put({Worker, :gate}, :after_register)
    swap = swap_async(sup)
    assert_receive {:gate, :after_register, starter}, 2_000

    new = Process.whereis(@name)
    assert is_pid(new)
    # its own init/1 state, not the old one's yet
    assert Worker.log() == []
    send(starter, :go)

    assert {:ok, ^new} = Task.await(swap)
    assert Worker.log() == [:before]
  end
end
