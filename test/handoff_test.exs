defmodule Hotcode.HandoffTest do
  @moduledoc "Replacing processes without restarting the node or closing sockets."
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Handoff, Holder, Loader, Swap}
  alias Hotcode.Demo.{Box, Echo}

  # connects in init/1, like many protocol clients
  defmodule Dialer do
    use GenServer
    def start_link(port), do: GenServer.start_link(__MODULE__, port)
    def say(pid, line), do: GenServer.call(pid, {:say, line})

    def init(port) do
      {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: true])
      {:ok, %{sock: sock}}
    end

    def handle_call({:say, line}, _from, st), do: {:reply, :gen_tcp.send(st.sock, line), st}
    def handle_info(_msg, st), do: {:noreply, st}
  end

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    for k <- Hotcode.Holder.keys(), do: Hotcode.Holder.drop(k)
    on_exit(&reset/0)
    :ok
  end

  defp deploy!(key) do
    {:ok, report} = Loader.deploy(unpack!(bundles()[key]))
    report
  end

  # A static supervisor with one Echo worker that owns one live client connection.
  defp echo_with_client do
    {:ok, sup} =
      Supervisor.start_link([%{id: :echo, start: {Echo, :start_link, [nil]}}],
        strategy: :one_for_one
      )

    [{:echo, pid, _, _}] = Supervisor.which_children(sup)

    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    client = connect(port)
    {:ok, server_side} = :gen_tcp.accept(l, 1_000)
    :ok = :gen_tcp.controlling_process(server_side, pid)
    :ok = Echo.adopt(pid, server_side)
    {sup, pid, client}
  end

  describe "Swap: replace a process, keep its state and its socket" do
    test "new pid, same state, same connection" do
      {sup, old, client} = echo_with_client()
      assert ask(client, "x") == "n=1"
      assert ask(client, "x") == "n=2"

      assert {:ok, new} = Swap.child(sup, :echo)
      assert new != old
      refute Process.alive?(old)

      # the client never reconnected, and the counter carried over
      assert ask(client, "x") == "n=3"
      assert [] = Holder.keys()
    end

    test "a TCP client keeps its connection, and the one the new init/1 opened is closed" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)
      child = %{id: :dialer, start: {Dialer, :start_link, [port]}}
      {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)
      {:ok, first} = :gen_tcp.accept(l, 1_000)

      assert {:ok, new} = Swap.child(sup, :dialer)
      {:ok, second} = :gen_tcp.accept(l, 1_000)

      assert {:error, :closed} = :gen_tcp.recv(second, 0, 1_000)
      assert :ok = Dialer.say(new, "hello")
      assert {:ok, "hello"} = :gen_tcp.recv(first, 5, 1_000)
      assert [_only] = Handoff.owned_ports(new)
    end

    test "bytes sent while the process is being replaced are not lost or reordered" do
      {sup, _old, client} = echo_with_client()
      parent = self()

      spawn_link(fn ->
        # pipeline 300 requests without waiting, so many are in flight during the swap
        for _ <- 1..300, do: :gen_tcp.send(client, "x\n")
        replies = for _ <- 1..300, do: elem(:gen_tcp.recv(client, 0, 5_000), 1) |> String.trim()
        send(parent, {:replies, replies})
      end)

      Process.sleep(2)
      assert {:ok, _} = Swap.child(sup, :echo)
      assert_receive {:replies, replies}, 10_000

      assert replies == for(n <- 1..300, do: "n=#{n}")
    end

    test "refuses, and touches nothing, when the state points at processes that die with it" do
      {sup, old, client} = echo_with_client()
      helper = Echo.link_helper(old)
      assert ask(client, "x") == "n=1"

      assert {:error, {:unsafe_state, [{:linked_pids, [^helper]}]}} = Swap.child(sup, :echo)

      assert Process.alive?(old)
      assert ask(client, "x") == "n=2"
    end
  end

  describe "Holder" do
    test "a handoff that fails halfway does not leak the sockets it was holding" do
      {_sup, pid, client} = echo_with_client()
      :sys.suspend(pid)
      key = {:test, :leak}
      assert :ok = Handoff.extract(pid, key, 60_000)

      dead = spawn(fn -> :ok end)
      Process.sleep(20)
      assert {:error, _} = Holder.attach(key, dead)

      assert [] = Holder.keys()
      assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    end

    test "an entry nobody claims expires and closes its sockets" do
      {_sup, pid, client} = echo_with_client()
      :sys.suspend(pid)
      key = {:test, 1}
      assert :ok = Handoff.extract(pid, key, 100)
      assert [^key] = Holder.keys()

      Process.sleep(250)
      assert [] = Holder.keys()
      assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    end
  end

  describe "supervision trees change without restarting the supervisor" do
    test "a new child is started" do
      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      [{:a, a, _, _}] = Supervisor.which_children(sup)

      report = deploy!(:sup2)
      assert %{added: [:b], removed: [], changed: [], errors: []} = report.supervision[sup]

      children = Enum.sort(Supervisor.which_children(sup))
      assert [{:a, ^a, _, _}, {:b, b, _, _}] = children
      assert Box.get(b) == 2
    end

    test "a removed child is stopped and forgotten" do
      deploy!(:sup2)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      assert length(Supervisor.which_children(sup)) == 2

      report = deploy!(:sup1)
      assert %{removed: [:b]} = report.supervision[sup]
      assert [{:a, _, _, _}] = Supervisor.which_children(sup)
    end

    test "rollback undoes the tree change too" do
      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      deploy!(:sup2)
      assert length(Supervisor.which_children(sup)) == 2

      assert {:ok, %{supervision: %{^sup => %{removed: [:b]}}}} = Loader.rollback()
      assert [{:a, _, _, _}] = Supervisor.which_children(sup)
    end

    test "a changed child spec restarts that child; its state is lost by default" do
      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      [{:a, a, _, _}] = Supervisor.which_children(sup)
      Box.put(a, 5)

      report = deploy!(:sup3)
      assert %{changed: [:a], errors: []} = report.supervision[sup]

      [{:a, new, _, _}] = Supervisor.which_children(sup)
      assert new != a
      assert Box.get(new) == 99
    end

    test "a child listed in retain_state keeps its state through the replacement" do
      Application.put_env(:hotcode, :retain_state, [:a])
      on_exit(fn -> Application.delete_env(:hotcode, :retain_state) end)

      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      [{:a, a, _, _}] = Supervisor.which_children(sup)
      Box.put(a, 5)

      report = deploy!(:sup3)
      assert %{changed: [:a], errors: []} = report.supervision[sup]

      [{:a, new, _, _}] = Supervisor.which_children(sup)
      assert new != a
      # new init argument (99) was overridden by the retained state
      assert Box.get(new) == 5
    end

    # Found while extending examples/pulse (v9 changes the TCP feed's child spec): the supervisor's
    # code_change re-reads init/1, and on rollback it ran while the NEW code was still
    # loaded, so the supervisor kept the new spec and the child was never put back.
    test "rollback of a changed child spec puts the old spec back and replaces the child again" do
      Application.put_env(:hotcode, :retain_state, [:a])
      on_exit(fn -> Application.delete_env(:hotcode, :retain_state) end)

      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      [{:a, a, _, _}] = Supervisor.which_children(sup)
      Box.put(a, 5)

      deploy!(:sup3)
      assert {:ok, %{start: {_, _, [99]}}} = :supervisor.get_childspec(sup, :a)
      [{:a, swapped, _, _}] = Supervisor.which_children(sup)

      assert {:ok, %{supervision: %{^sup => %{changed: [:a], errors: []}}}} = Loader.rollback()
      assert {:ok, %{start: {_, _, [1]}}} = :supervisor.get_childspec(sup, :a)
      [{:a, back, _, _}] = Supervisor.which_children(sup)
      assert back != swapped
      assert Box.get(back) == 5
    end

    test "supervision: :report only reports" do
      Application.put_env(:hotcode, :supervision, :report)
      on_exit(fn -> Application.delete_env(:hotcode, :supervision) end)

      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      report = deploy!(:sup2)

      assert %{added: [:b], applied: false} = report.supervision[sup]
      assert {:b, :undefined, _, _} = List.keyfind(Supervisor.which_children(sup), :b, 0)
    end
  end
end
