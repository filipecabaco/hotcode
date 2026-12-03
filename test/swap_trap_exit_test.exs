defmodule Hotcode.SwapTrapExitTest do
  @moduledoc """
  A worker that traps exits runs `terminate/2` when `Swap.child/3` stops it. By then its sockets
  belong to the holder, but `:gen_tcp.close/1` works from any process that knows the port, so a
  `terminate/2` that closes its socket closes the one the new process is about to receive.
  `Hotcode.Swap.swapping?/0` tells `terminate/2` it is being stopped for a swap.
  """
  use ExUnit.Case, async: false

  alias Hotcode.{Holder, Swap}

  defmodule Worker do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      Process.flag(:trap_exit, true)

      {:ok,
       %{
         sock: nil,
         count: 0,
         honour_signal: Keyword.fetch!(opts, :honour_signal),
         report: Keyword.fetch!(opts, :report)
       }}
    end

    @impl true
    def handle_call({:adopt, sock}, _, st) do
      :ok = :inet.setopts(sock, active: true)
      {:reply, :ok, %{st | sock: sock}}
    end

    @impl true
    def handle_info({:tcp, s, _}, %{sock: s} = st) do
      count = st.count + 1
      :gen_tcp.send(s, "n=#{count}\n")
      {:noreply, %{st | count: count}}
    end

    def handle_info(_, st), do: {:noreply, st}

    @impl true
    def terminate(reason, st) do
      swapping = Swap.swapping?()
      send(st.report, {:terminated, self(), reason, swapping})

      # the usual cleanup, skipped for what was handed over to the replacement
      unless st.honour_signal and swapping do
        if st.sock, do: :gen_tcp.close(st.sock)
      end

      :ok
    end
  end

  setup do
    for k <- Holder.keys(), do: Holder.drop(k)
    :ok
  end

  defp worker_with_client(honour_signal) do
    spec = %{
      id: :w,
      start: {Worker, :start_link, [[honour_signal: honour_signal, report: self()]]}
    }

    {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
    [{:w, pid, _, _}] = Supervisor.which_children(sup)

    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)

    {:ok, client} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false], 1_000)

    {:ok, server_side} = :gen_tcp.accept(l, 1_000)
    :gen_tcp.close(l)
    :ok = :gen_tcp.controlling_process(server_side, pid)
    :ok = GenServer.call(pid, {:adopt, server_side})
    {sup, pid, client, server_side}
  end

  defp ask(client, line) do
    :ok = :gen_tcp.send(client, line <> "\n")
    {:ok, reply} = :gen_tcp.recv(client, 0, 2_000)
    String.trim(reply)
  end

  defp restarts(sup), do: :sys.get_state(sup) |> elem(7)

  test "the root cause: any process that knows the port can close it, owner or not" do
    {_sup, pid, _client, sock} = worker_with_client(true)
    {:connected, ^pid} = Port.info(sock, :connected)

    stranger = Task.async(fn -> :gen_tcp.close(sock) end)
    assert :ok = Task.await(stranger)
    assert Port.info(sock) == nil
  end

  test "terminate/2 that checks swapping?/0 keeps the connection, and terminate/2 still runs" do
    {sup, old, client, _} = worker_with_client(true)
    assert ask(client, "x") == "n=1"
    before = restarts(sup)

    assert {:ok, new} = Swap.child(sup, :w)
    assert new != old

    # the user's terminate/2 ran, saw the signal, and the supervisor's own :shutdown
    assert_received {:terminated, ^old, :shutdown, true}
    assert ask(client, "x") == "n=2"
    assert [] = Holder.keys()

    # an ordinary terminate and restart: no restart intensity consumed
    assert restarts(sup) == before
  end

  test "terminate/2 that ignores the signal: a clear error naming swapping?/0, not a mystery" do
    {sup, old, client, sock} = worker_with_client(false)
    assert ask(client, "x") == "n=1"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:closed_in_terminate, [^sock]}} = Swap.child(sup, :w)
      end)

    assert_received {:terminated, ^old, :shutdown, true}
    assert log =~ "Hotcode.Swap.swapping?/0"

    # the child is running (fresh state, as the log says), nothing is left in the holder
    assert [{:w, new, _, _}] = Supervisor.which_children(sup)
    assert is_pid(new) and new != old
    assert %{count: 0, sock: nil} = :sys.get_state(new)
    assert [] = Holder.keys()
  end

  test "a normal shutdown (not a swap) runs terminate/2 with swapping?/0 false" do
    {sup, old, client, _} = worker_with_client(true)
    assert ask(client, "x") == "n=1"

    :ok = Supervisor.terminate_child(sup, :w)
    assert_received {:terminated, ^old, :shutdown, false}
    # and its normal cleanup closed the connection
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
  end

  test "swapping?/0 is false outside a swap, and after a refused swap" do
    refute Swap.swapping?()

    {sup, old, client, _} = worker_with_client(true)
    _helper = spawn_link_into(old)
    assert {:error, {:unsafe_state, _}} = Swap.child(sup, :w)

    assert ask(client, "x") == "n=1"
    {:dictionary, dict} = Process.info(old, :dictionary)
    refute Enum.any?(dict, fn {k, _} -> k == :"$hotcode_swapping" end)
  end

  # make the old process's state point at a linked pid so the swap is refused before any change
  defp spawn_link_into(pid) do
    :sys.replace_state(pid, fn st ->
      helper = spawn_link(fn -> Process.sleep(:infinity) end)
      Map.put(st, :helper, helper)
    end)
  end
end
