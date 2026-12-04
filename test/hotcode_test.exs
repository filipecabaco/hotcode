defmodule HotcodeTest do
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Bundle, Loader}
  alias Hotcode.Demo.Listener

  @moduletag timeout: 120_000

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    on_exit(&reset/0)
    :ok
  end

  defp deploy!(key) do
    {:ok, report} = Loader.deploy(unpack!(bundles()[key]))
    report
  end

  defp listener do
    {:ok, l} = Listener.start_link(handler: Demo.Session)
    {l, Listener.port(l)}
  end

  # v1 running, two live sessions (count 1 and count 2)
  defp two_sessions do
    deploy!(:v1)
    {l, port} = listener()
    a = connect(port)
    ask(a, "inc")
    b = connect(port)
    ask(b, "inc")
    ask(b, "inc")
    {l, {a, b}, Listener.connections(l)}
  end

  # a refused deploy leaves the same processes, on v1, with their state, and no history
  defp assert_untouched(l, {a, b}, conns) do
    assert Enum.sort(Listener.connections(l)) == Enum.sort(conns)
    assert ask(a, "get") == "count=1"
    assert ask(b, "get") == "count=2"
    assert ask(a, "version") == "v1"
    assert %{version: "1", history: ["1"]} = Loader.status()
  end

  describe "holding connections while deploying" do
    test "same socket, same process, new code, migrated state" do
      deploy!(:v1)
      {l, port} = listener()
      sock = connect(port)

      assert ask(sock, "inc") == "count=1"
      [conn] = Listener.connections(l)
      assert ask(sock, "inc") == "count=2"
      assert ask(sock, "version") == "v1"

      report = deploy!(:v2)
      assert report.processes == 1 and report.migrated == 1

      # same TCP connection, same pid, nothing reconnected
      assert Listener.connections(l) == [conn]
      assert ask(sock, "version") == "v2"
      # state survived and was reshaped (count kept, history added)
      assert ask(sock, "get") == "ok count=2 v2"
      assert ask(sock, "inc") == "ok count=3 v2"
      assert ask(sock, "history") == "history=inc"
    end

    test "bytes sent during the deploy are not lost" do
      deploy!(:v1)
      {_l, port} = listener()
      sock = connect(port)
      assert ask(sock, "inc") == "count=1"

      # hammer the connection from another process while we deploy
      parent = self()

      spawn_link(fn ->
        replies = for _ <- 1..200, do: ask(sock, "inc")
        send(parent, {:replies, replies})
      end)

      deploy!(:v2)
      assert_receive {:replies, replies}, 10_000

      counts =
        Enum.map(replies, fn r ->
          [_, n] = Regex.run(~r/count=(\d+)/, r)
          String.to_integer(n)
        end)

      # every inc was applied exactly once, in order, across the version switch
      assert counts == Enum.to_list(2..201)
    end
  end

  describe "state transitions" do
    test "v1 -> v3 runs the whole migration chain" do
      deploy!(:v1)
      {_l, port} = listener()
      sock = connect(port)
      ask(sock, "inc")

      deploy!(:v3)
      assert ask(sock, "trail") == "trail=1,2"
      assert ask(sock, "get") == "ok count=1 v3"
    end

    test "explicit rollback downgrades state and restores the old code" do
      deploy!(:v1)
      {l, port} = listener()
      sock = connect(port)
      ask(sock, "inc")
      [conn] = Listener.connections(l)

      deploy!(:v2)
      assert ask(sock, "inc") == "ok count=2 v2"

      assert {:ok, %{rolled_back: "2", to: "1", killed: []}} = Loader.rollback()
      assert ask(sock, "get") == "count=2"
      assert Listener.connections(l) == [conn]
      assert %{history: ["1"], version: "1"} = Loader.status()
    end

    test "a failing migration reverts the processes already migrated" do
      deploy!(:v1)
      {l, port} = listener()
      a = connect(port)
      ask(a, "inc")
      Process.sleep(50)
      b = connect(port)
      ask(b, "inc")
      ask(b, "inc")
      conns = Listener.connections(l)

      assert {:error, {:migration_failed, info}} = Loader.deploy(unpack!(bundles().v2_bad))
      assert info.killed == [] and info.code_restored

      # both connections alive, still on v1, state intact
      assert Enum.sort(Listener.connections(l)) == Enum.sort(conns)
      assert ask(a, "get") == "count=1"
      assert ask(b, "get") == "count=2"
      # the failed deploy left no trace: still on the first deploy
      assert %{version: "1", history: ["1"]} = Loader.status()
    end

    # The node must find out at DEPLOY time that a release cannot be rolled back, not when the
    # rollback is needed: by then the process holding the state would have to be killed.
    test "a release with no downgrade clause at all is refused, nothing changes" do
      {l, a, conns} = two_sessions()

      assert {:error, {:migration_failed, info}} = Loader.deploy(unpack!(bundles().v2_nodown))
      assert info.reason == {:cannot_roll_back, {:no_step, :downgrade, 2}}

      assert info.message ==
               "refused, it could not be rolled back: Demo.Session has no downgrade(2, _) clause: add one so this deploy can be rolled back"

      assert info.killed == [] and info.code_restored
      assert_untouched(l, a, conns)
    end

    test "a release missing ONE downgrade clause of its chain is refused (v1 -> v3)" do
      {l, a, conns} = two_sessions()

      assert {:error, {:migration_failed, info}} = Loader.deploy(unpack!(bundles().v3_nodown))
      assert info.reason == {:cannot_roll_back, {:no_step, :downgrade, 3}}
      assert info.message =~ "Demo.Session has no downgrade(3, _) clause"
      assert info.killed == [] and info.code_restored
      assert_untouched(l, a, conns)
    end

    test "a release with no upgrade clause for the running version is refused" do
      {l, a, conns} = two_sessions()

      assert {:error, {:migration_failed, info}} = Loader.deploy(unpack!(bundles().v2_noupgrade))
      assert info.reason == {:no_step, :upgrade, 1}
      assert info.message == "Demo.Session has no upgrade(1, _) clause matching the live state"
      assert info.killed == [] and info.code_restored
      assert_untouched(l, a, conns)
    end

    test "a FunctionClauseError raised INSIDE an upgrade clause is a failed step, not a missing one" do
      {l, a, conns} = two_sessions()

      assert {:error, {:migration_failed, info}} = Loader.deploy(unpack!(bundles().v2_inner))
      assert {:step_failed, :upgrade, 1, message} = info.reason
      assert message =~ "no function clause matching in Demo.Session.history/1"
      assert info.message =~ "Demo.Session.upgrade(1, state) raised"
      assert info.killed == [] and info.code_restored
      assert_untouched(l, a, conns)
    end

    test "deploying the same bundle twice is a no-op" do
      deploy!(:v1)
      assert %{changed: [], processes: 0} = deploy!(:v1)
      assert %{history: ["1"]} = Loader.status()
    end
  end

  describe "pitfalls" do
    test "a process in a local loop lingers on old code; the loader refuses to kill it" do
      deploy!(:stuck1)
      pid = apply(Demo.Stuck, :start, [])
      send(pid, {:ping, self()})
      assert_receive :pong_v1

      report = deploy!(:stuck2)
      assert %{Demo.Stuck => [^pid]} = report.lingering

      # one more reload would force-purge and kill it, so the loader aborts instead
      assert {:error, {:lingering_old_code, %{Demo.Stuck => [^pid]}}} =
               Loader.deploy(unpack!(bundles().stuck1))

      assert Process.alive?(pid)
    end
  end

  describe "bundles and upload" do
    test "tampering is detected" do
      {:ok, files} = :erl_tar.extract({:binary, bundles().v1}, [:memory, :compressed])

      tampered =
        Enum.map(files, fn
          {~c"ebin/Elixir.Demo.Session.beam", bin} ->
            {~c"ebin/Elixir.Demo.Session.beam", bin <> "x"}

          other ->
            other
        end)

      path = Path.join(System.tmp_dir!(), "tampered.tgz")
      :ok = :erl_tar.create(String.to_charlist(path), tampered, [:compressed])
      assert {:error, _} = Bundle.unpack(File.read!(path))
      assert {:error, _} = Bundle.unpack("not a tarball")
    end
  end
end
