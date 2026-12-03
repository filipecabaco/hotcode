defmodule Hotcode.TestingHelpersTest do
  @moduledoc """
  The public testing helpers (`Hotcode.Test`): each assertion passes on a correct hot deploy and
  fails, with a sentence about the mistake, on a broken one; and `use Hotcode.Test` leaves the VM
  as it found it, even after a test that raised.
  """
  use Hotcode.Test

  alias Hotcode.{Loader, Table}
  alias Hotcode.Test.{Load, Release}
  alias TestSupport.Swappable

  @moduletag timeout: 120_000
  @moduletag :capture_log

  # -- releases used below (compiled by an external elixirc, never loaded until deployed) -----

  @counter_v1 """
  defmodule HcT.Counter do
    use Hotcode.Versioned, vsn: 1
    def start_link(n), do: GenServer.start_link(__MODULE__, n, name: __MODULE__)
    @impl true
    def init(n), do: {:ok, %{count: n}}
    @impl true
    def handle_call(:inc, _from, s), do: {:reply, s.count + 1, %{s | count: s.count + 1}}
    def handle_call(:get, _from, s), do: {:reply, s, s}
  end
  """

  @counter_v2 """
  defmodule HcT.Counter do
    use Hotcode.Versioned, vsn: 2
    def start_link(n), do: GenServer.start_link(__MODULE__, n, name: __MODULE__)
    @impl true
    def init(n), do: {:ok, %{count: n, history: []}}
    @impl true
    def handle_call(:inc, _from, s), do: {:reply, s.count + 1, %{s | count: s.count + 1}}
    def handle_call(:get, _from, s), do: {:reply, s, s}
    def migrate(1, s), do: Map.put(s, :history, [])
    def downgrade(2, s), do: Map.delete(s, :history)
  end
  """

  # bumps vsn but forgets to reshape the state
  @counter_v2_same """
  defmodule HcT.Counter do
    use Hotcode.Versioned, vsn: 2
    def start_link(n), do: GenServer.start_link(__MODULE__, n, name: __MODULE__)
    @impl true
    def init(n), do: {:ok, %{count: n}}
    @impl true
    def handle_call(:get, _from, s), do: {:reply, s, s}
    def migrate(1, s), do: s
    def downgrade(2, s), do: s
  end
  """

  # a downgrade that loses data: a rollback hands the old code another state
  @counter_v2_lossy """
  defmodule HcT.Counter do
    use Hotcode.Versioned, vsn: 2
    def start_link(n), do: GenServer.start_link(__MODULE__, n, name: __MODULE__)
    @impl true
    def init(n), do: {:ok, %{count: n, history: []}}
    @impl true
    def handle_call(:get, _from, s), do: {:reply, s, s}
    def migrate(1, s), do: Map.put(s, :history, [])
    def downgrade(2, _s), do: %{count: 0}
  end
  """

  @loop_v1 """
  defmodule HcT.Loop do
    def start, do: spawn(fn -> loop() end)
    defp loop do
      receive do
        {:ping, from} ->
          send(from, :pong)
          loop()
      end
    end
  end
  """

  @loop_v2 String.replace(@loop_v1, ":pong", ":pong2")

  @fun_v1 """
  defmodule HcT.Fun do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    @impl true
    def init(nil), do: {:ok, %{callback: fn x -> x + 1 end}}
    @impl true
    def handle_call(:run, _from, s), do: {:reply, s.callback.(1), s}
  end
  """

  @fun_v2 String.replace(@fun_v1, "x + 1", "x + 2")

  @tab_v1 """
  defmodule HcT.Tab do
    use Hotcode.Table, vsn: 1, name: :hct_tab
    def put(k, v), do: :ets.insert(:hct_tab, {k, v})
  end
  """

  @tab_v2 """
  defmodule HcT.Tab do
    use Hotcode.Table, vsn: 2, name: :hct_tab
    def put(k, v), do: :ets.insert(:hct_tab, {k, v, 0})
    def migrate(1, {k, v}), do: {k, v, 0}
    def downgrade(2, {k, v, _}), do: {k, v}
  end
  """

  @swappable_v2 """
  defmodule TestSupport.Swappable do
    def version, do: 2
  end
  """

  defp src(source), do: %{"src.ex" => source}

  defp start_counter(n) do
    deploy!(build(src(@counter_v1)))
    {:ok, pid} = apply(HcT.Counter, :start_link, [n])
    pid
  end

  defp failure(fun) do
    error = assert_raise ExUnit.AssertionError, fun
    error.message
  end

  # -- pure Versioned and Table modules (compiled here, loaded normally) -----------------------

  defmodule Pure do
    use Hotcode.Versioned, vsn: 3
    @impl GenServer
    def init(s), do: {:ok, s}
    @impl Hotcode.Versioned
    def migrate(1, s), do: Map.put(s, :history, [])
    def migrate(2, s), do: Map.put(s, :seen, 0)
    @impl Hotcode.Versioned
    def downgrade(3, s), do: Map.delete(s, :seen)
    def downgrade(2, s), do: Map.delete(s, :history)
  end

  defmodule NoDown do
    use Hotcode.Versioned, vsn: 2
    @impl GenServer
    def init(s), do: {:ok, s}
    @impl Hotcode.Versioned
    def migrate(1, s), do: Map.put(s, :history, [])
  end

  defmodule Clamp do
    use Hotcode.Versioned, vsn: 2
    @impl GenServer
    def init(s), do: {:ok, s}
    @impl Hotcode.Versioned
    def migrate(1, s), do: s
    # loses negative counts on the way back
    @impl Hotcode.Versioned
    def downgrade(2, s), do: %{s | count: max(s.count, 0)}
  end

  defmodule PureTab do
    use Hotcode.Table, vsn: 2, name: :hct_pure_tab
    @impl Hotcode.Table
    def migrate(1, {k, v}), do: {k, v, 0}
    @impl Hotcode.Table
    def downgrade(2, {k, v, _}), do: {k, v}
  end

  defmodule LossyTab do
    use Hotcode.Table, vsn: 2, name: :hct_lossy_tab
    @impl Hotcode.Table
    def migrate(1, {k, v}), do: {k, v, 0}
    @impl Hotcode.Table
    def downgrade(2, {k, _v, _}), do: {k, nil}
  end

  # -- build / deploy! / rollback! ------------------------------------------------------------

  describe "build/2" do
    test "compiles outside the test VM: nothing is loaded until the deploy" do
      release = build(src(@counter_v1))
      assert %Release{modules: [HcT.Counter], version: "test-" <> _} = release
      assert File.exists?(Path.join(release.dir, "Elixir.HcT.Counter.beam"))
      assert :code.is_loaded(HcT.Counter) == false

      # cached by the hash of the sources
      assert build(src(@counter_v1)).dir == release.dir
      assert build(src(@counter_v1), version: "named").version == "named"
    end

    test "a compile error carries elixirc's output" do
      error =
        assert_raise CompileError, fn ->
          build(%{"broken.ex" => "defmodule HcT.Broken do\n  def x( do\nend\n"})
        end

      assert error.description =~ "elixirc exited"
      assert error.description =~ "broken.ex"
    end

    test "deploy! returns the report; a refused deploy fails in words" do
      pid = start_counter(1)
      assert %{changed: [HcT.Counter]} = deploy!(build(src(@counter_v2)))
      assert %{count: 1, history: []} = :sys.get_state(pid)
      assert %{rolled_back: "test-" <> _} = rollback!()

      message =
        failure(fn ->
          deploy!(
            build(src(String.replace(@counter_v2, "def migrate(1, s)", "def migrate(7, s)")))
          )
        end)

      assert message =~ "the deploy of"
      assert message =~ "HcT.Counter has no migrate(1, _) clause"
    end

    test "rollback! with nothing to roll back fails in words" do
      assert failure(fn -> rollback!() end) =~
               "the rollback failed: there is nothing to roll back"
    end
  end

  # -- Versioned ------------------------------------------------------------------------------

  describe "assert_migrates/3 and assert_roundtrip/3" do
    test "pass on a complete chain and return the migrated state" do
      assert assert_migrates(Pure, %{count: 1}, from: 1) == %{count: 1, history: [], seen: 0}
      assert assert_migrates(Pure, %{count: 1}, from: 1, to: 2) == %{count: 1, history: []}
      assert assert_roundtrip(Pure, %{count: 1}, from: 1) == %{count: 1, history: [], seen: 0}
    end

    test "fail on a missing migrate clause" do
      message = failure(fn -> assert_migrates(Pure, %{count: 1}, from: 0) end)
      assert message =~ "Hotcode.TestingHelpersTest.Pure cannot migrate a v0 state to v3"
      assert message =~ "no migrate(0, _) clause"
    end

    test "fail when there is no way back" do
      message = failure(fn -> assert_roundtrip(NoDown, %{count: 1}, from: 1) end)
      assert message =~ "cannot be rolled back from v2 to v1"
      assert message =~ "has no downgrade(2, _) clause"
    end

    test "fail when the way back loses data" do
      message = failure(fn -> assert_roundtrip(Clamp, %{count: -5}, from: 1) end)
      assert message =~ "does not give back the state it started from"
      assert message =~ "count: -5"
    end

    test "a module without a vsn is named" do
      message = failure(fn -> assert_migrates(Enum, %{}, from: 1) end)
      assert message =~ "Enum has no integer vsn"
    end

    test "the property form checks generated states and shrinks the failure" do
      gen = StreamData.fixed_map(%{count: StreamData.integer()})
      assert assert_roundtrip(Pure, gen, from: 1) == :ok

      message = failure(fn -> assert_roundtrip(Clamp, gen, from: 1) end)
      assert message =~ "does not give back the state it started from"
      assert message =~ "smallest failing state"
      assert message =~ "%{count: -1}"
    end
  end

  # -- live processes ---------------------------------------------------------------------------

  describe "assert_survives_deploy/3" do
    test "passes when the same process gets the new code and a migrated state" do
      pid = start_counter(3)

      result =
        assert_survives_deploy(HcT.Counter, build(src(@counter_v2)),
          state: &match?(%{count: 3, history: []}, &1),
          rollback: true
        )

      assert result.pid == pid
      assert result.before == %{count: 3}
      assert result.after == %{count: 3, history: []}
      assert :sys.get_state(pid) == %{count: 3}
    end

    test "a vsn bump that leaves the state as it was is reported" do
      start_counter(3)

      message =
        failure(fn -> assert_survives_deploy(HcT.Counter, build(src(@counter_v2_same))) end)

      assert message =~ "state of HcT.Counter"
      assert message =~ "was not migrated: the v1 shape was found after the deploy to v2"
    end

    test "state: rejecting the new state is reported" do
      start_counter(3)

      message =
        failure(fn ->
          assert_survives_deploy(HcT.Counter, build(src(@counter_v2)),
            state: &match?(%{count: 3, history: [_ | _]}, &1)
          )
        end)

      assert message =~ "is not what state: expects"
    end

    test "a rollback that does not give the state back is reported" do
      start_counter(3)

      message =
        failure(fn ->
          assert_survives_deploy(HcT.Counter, build(src(@counter_v2_lossy)), rollback: true)
        end)

      assert message =~ "rolling back did not give HcT.Counter"
      assert message =~ "its state back"
    end

    test "a process the deploy leaves on the old code is reported" do
      deploy!(build(src(@loop_v1)))
      pid = apply(HcT.Loop, :start, [])
      message = failure(fn -> assert_survives_deploy(pid, build(src(@loop_v2))) end)
      assert message =~ "is still running the old code after the deploy"
    end
  end

  describe "assert_survives_redeploy/3" do
    test "passes for a GenServer: it follows every deploy" do
      pid = start_counter(1)

      reports =
        assert_survives_redeploy(pid, build(src(@counter_v2)),
          times: 3,
          probe: &GenServer.call(&1, :inc)
        )

      assert length(reports) == 3
      assert %{count: 4, history: []} = :sys.get_state(pid)
    end

    test "a process in a local loop: the second deploy is refused and the pid is named" do
      deploy!(build(src(@loop_v1)))
      pid = apply(HcT.Loop, :start, [])

      message = failure(fn -> assert_survives_redeploy(pid, build(src(@loop_v2))) end)
      assert message =~ "deploy 2 of 2 was refused"
      assert message =~ "#{inspect(pid)} (the process under test)"
      assert message =~ "loops through a local call"
      assert Process.alive?(pid)
    end

    test "a fun of the old code kept in the state: :badfun once that code is purged" do
      deploy!(build(src(@fun_v1)))
      {:ok, pid} = apply(HcT.Fun, :start_link, [nil])
      # the crash must reach the helper, not take the test process down with it
      Process.unlink(pid)

      message =
        failure(fn ->
          assert_survives_redeploy(pid, build(src(@fun_v2)), probe: &GenServer.call(&1, :run))
        end)

      assert message =~ "HcT.Fun (#{inspect(pid)}) died after deploy"
      assert message =~ ":badfun"
      assert message =~ "not a closure"
    end

    test "releases that are not built here are given with then:" do
      pid = start_counter(1)
      v2 = build(src(@counter_v2))

      v2b =
        build(
          src(
            String.replace(@counter_v2, "  def migrate(1", "  def extra, do: :x\n  def migrate(1")
          )
        )

      assert v2b.dir != v2.dir

      assert_raise ArgumentError, ~r/then:/, fn ->
        assert_survives_redeploy(pid, v2.bundle)
      end

      assert [_, _] = assert_survives_redeploy(pid, v2.bundle, then: [v2b.bundle])
    end
  end

  # -- tables ---------------------------------------------------------------------------------

  describe "table helpers" do
    test "assert_table_migration/3 runs the chain over rows, and back" do
      assert assert_table_migration(PureTab, [{:a, 1}, {:b, 2}], from: 1) ==
               [{:a, 1, 0}, {:b, 2, 0}]
    end

    test "assert_table_migration/3 reports a missing clause and a lossy way back" do
      message = failure(fn -> assert_table_migration(PureTab, [{:a, 1, 2, 3}], from: 1) end)
      assert message =~ "cannot migrate rows from v1 to v2"
      assert message =~ "no migrate(1, _) clause matches the row {:a, 1, 2, 3}"

      message = failure(fn -> assert_table_migration(LossyTab, [{:a, 1}], from: 1) end)
      assert message =~ "rolling table :hct_lossy_tab back from v2 to v1 does not give back"

      assert assert_table_migration(LossyTab, [{:a, 1}], from: 1, roundtrip: false) ==
               [{:a, 1, 0}]
    end

    test "assert_table_deploy/3 checks the live table across a deploy and a rollback" do
      deploy!(build(src(@tab_v1)))
      parent = self()

      owner =
        spawn_link(fn ->
          {:ok, _} = apply(HcT.Tab, :create, [])
          apply(HcT.Tab, :put, [:a, 1])
          apply(HcT.Tab, :put, [:b, 2])
          send(parent, :ready)
          receive do: (:stop -> :ok)
        end)

      assert_receive :ready

      result = assert_table_deploy(HcT.Tab, build(src(@tab_v2)), rollback: true)
      assert result.before == [a: 1, b: 2]
      assert result.after == [{:a, 1, 0}, {:b, 2, 0}]
      assert Table.versions()[:hct_tab].vsn == 1
      send(owner, :stop)
    end

    test "assert_table_deploy/3 names a table that is not registered" do
      message = failure(fn -> assert_table_deploy(PureTab, build(src(@tab_v2))) end)
      assert message =~ "table :hct_pure_tab is not registered with Hotcode.Table"
    end
  end

  # -- load -----------------------------------------------------------------------------------

  describe "with_load/3 and assert_no_lost_messages/2" do
    test "a deploy in the middle of live calls loses nothing" do
      pid = start_counter(0)

      load =
        with_load(fn _ -> GenServer.call(pid, :inc) end, [concurrency: 4], fn ->
          deploy!(build(src(@counter_v2)))
        end)

      assert %Load{failed: 0, result: %{changed: [HcT.Counter]}} = load
      assert load.ok >= 40
      %{count: count, history: []} = :sys.get_state(pid)
      assert assert_no_lost_messages(load, received: count) == load
    end

    test "a process that dies during the action is reported with counts" do
      pid = start_counter(0)
      Process.unlink(pid)

      load = with_load(fn _ -> GenServer.call(pid, :inc) end, fn -> Process.exit(pid, :kill) end)
      assert load.failed > 0

      message = failure(fn -> assert_no_lost_messages(load) end)
      assert message =~ "#{load.failed} of #{load.sent} messages sent around the deploy failed"
      assert message =~ "first failures"
    end

    test "fewer messages received than answered are reported as lost" do
      load = %Load{sent: 100, ok: 100, during: 7}
      message = failure(fn -> assert_no_lost_messages(load, received: 90) end)
      assert message =~ "10 of 100 messages were lost"
      assert message =~ "7 while it ran"
    end
  end

  # -- use Hotcode.Test: the VM is left as it was ---------------------------------------------

  describe "use Hotcode.Test" do
    test "refuses async: true, at compile time and at setup" do
      assert_raise ArgumentError, ~r/cannot be async/, fn ->
        Code.compile_string("""
        defmodule HcT.AsyncCase do
          use Hotcode.Test, async: true
        end
        """)
      end

      assert_raise ArgumentError, ~r/runs async: true/, fn ->
        Hotcode.Test.__setup__(%{async: true, module: HcT.AsyncCase}, [])
      end
    end

    test "deploys are unsigned and start from an empty loader" do
      assert Application.get_env(:hotcode, :unsafe_allow_unsigned) == true
      assert %{history: []} = Loader.status()
    end

    test "a hot-swapped project module gets its compiled binary back" do
      original = original_md5()
      Code.ensure_loaded!(Swappable)

      lifecycle(fn ->
        deploy!(build(src(@swappable_v2)))
        assert Swappable.version() == 2
      end)

      assert :code.is_loaded(Swappable) != false
      assert Swappable.module_info(:md5) == original
      assert Swappable.version() == 1
      refute :erlang.check_old_code(Swappable)
    end

    test "... also when the test raised in the middle, and everything else is put back" do
      original = original_md5()
      Code.ensure_loaded!(Swappable)
      parent = self()

      lifecycle(
        fn ->
          Application.put_env(:hotcode, :hct_extra, :leftover)
          Application.put_env(:hotcode, :unsafe_allow_unsigned, true)
          deploy!(build(src(@swappable_v2)))
          deploy!(build(src(@tab_v1)))
          {:ok, _} = apply(HcT.Tab, :create, [])
          stray = apply(HcT.Loop, :start, [])
          send(parent, {:stray, stray})
          raise "boom in the middle of a test"
        end,
        deploy_first: build(src(@loop_v1))
      )

      assert_receive {:stray, stray}
      assert Swappable.module_info(:md5) == original
      assert :code.is_loaded(HcT.Tab) == false
      assert :code.is_loaded(HcT.Loop) == false
      refute Process.alive?(stray)
      refute Map.has_key?(Table.versions(), :hct_tab)
      assert Application.get_env(:hotcode, :hct_extra) == nil
      assert %{history: []} = Loader.status()
    end

    test "the project module runs the code the project compiled (whatever ran before)" do
      assert Swappable.module_info(:md5) == original_md5()
      assert Swappable.version() == 1
    end
  end

  defp original_md5 do
    {:ok, {_, md5}} = :beam_lib.md5(:code.which(Swappable))
    md5
  end

  # One test's lifecycle, as ExUnit runs it: setup, the body in a process of its own (which may
  # crash), then the cleanup from another process.
  defp lifecycle(body, opts \\ []) do
    snapshot = Hotcode.Test.__setup__(%{async: false}, [])

    {pid, ref} =
      spawn_monitor(fn ->
        if release = opts[:deploy_first], do: deploy!(release)
        body.()
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    task = Task.async(fn -> Hotcode.Test.__cleanup__(snapshot) end)
    Task.await(task, 30_000)
    # the outer test's own setup is gone with the inner one: deploys stay unsigned
    Application.put_env(:hotcode, :unsafe_allow_unsigned, true)
  end
end
