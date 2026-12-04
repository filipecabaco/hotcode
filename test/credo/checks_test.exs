defmodule Hotcode.Credo.ChecksTest do
  @moduledoc """
  The Credo rules, on source text: what each one flags, and the near misses it must leave alone.
  """
  use Credo.Test.Case

  alias Hotcode.Credo.Check.{
    ClosureInState,
    NoNif,
    CompileTimeEnv,
    HostedBehaviour,
    LocalReceiveLoop,
    OnLoad,
    ProtocolImplOutsidePrefix,
    SupervisorInitSideEffects,
    TelemetryLocalHandler,
    TerminateClosesSockets,
    VersionedChain
  }

  describe "the list" do
    test "every check is offered, and each one is a Credo check" do
      mods = Enum.map(Hotcode.Credo.checks(), &elem(&1, 0))

      assert mods == [
               OnLoad,
               NoNif,
               ClosureInState,
               TelemetryLocalHandler,
               LocalReceiveLoop,
               SupervisorInitSideEffects,
               CompileTimeEnv,
               ProtocolImplOutsidePrefix,
               HostedBehaviour,
               VersionedChain,
               TerminateClosesSockets,
               Hotcode.Credo.Check.ClosureInOptions,
               Hotcode.Credo.Check.LoggerLocalFilter,
               Hotcode.Credo.Check.LocalAcceptLoop,
               Hotcode.Credo.Check.DeriveOutsidePrefix,
               Hotcode.Credo.Check.ProcessDictionaryState,
               Hotcode.Credo.Check.ApplicationStartSideEffects
             ]

      for m <- mods, do: assert(m.__info__(:attributes)[:behaviour] |> Enum.member?(Credo.Check))
    end
  end

  describe "OnLoad" do
    test "flags @on_load" do
      """
      defmodule A do
        @on_load :setup
        def setup, do: :ok
      end
      """
      |> to_source_file()
      |> run_check(OnLoad)
      |> assert_issue(fn issue -> assert issue.line_no == 2 end)
    end

    test "leaves other attributes alone" do
      """
      defmodule A do
        @moduledoc "x"
        @vsn 2
        def setup, do: :ok
      end
      """
      |> to_source_file()
      |> run_check(OnLoad)
      |> refute_issues()
    end
  end

  describe "NoNif" do
    test "flags :erlang.load_nif/2" do
      """
      defmodule A do
        def init, do: :erlang.load_nif(~c"priv/a", 0)
      end
      """
      |> to_source_file()
      |> run_check(NoNif)
      |> assert_issue()
      |> assert_trigger("load_nif")
    end

    test "flags load_nif at the end of a pipe" do
      """
      defmodule A do
        def init, do: ~c"priv/a" |> :erlang.load_nif(0)
      end
      """
      |> to_source_file()
      |> run_check(NoNif)
      |> assert_issue()
    end

    test "does not flag other :erlang calls" do
      """
      defmodule A do
        def now, do: :erlang.system_time()
      end
      """
      |> to_source_file()
      |> run_check(NoNif)
      |> refute_issues()
    end
  end

  describe "ClosureInState" do
    test "flags an fn kept in the state a callback returns" do
      """
      defmodule A do
        use GenServer
        def init(_), do: {:ok, %{on_done: fn r -> r end}}
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> assert_issue()
    end

    test "flags a local capture, in a 3-tuple reply too" do
      """
      defmodule A do
        use GenServer
        def handle_call(:x, _from, state), do: {:reply, :ok, Map.put(state, :f, &helper/1)}
        def handle_cast(:y, state), do: {:noreply, %{state | cb: &helper/1}}
        defp helper(x), do: x
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> assert_issues(2)
    end

    test "flags a capture expression, a keyword value and a struct field" do
      """
      defmodule A do
        use GenServer
        def init(_), do: {:ok, %A{f: &(&1 + 1)}}
        def handle_info(:t, s), do: {:noreply, [cb: fn -> :ok end]}
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> assert_issues(2)
    end

    test "flags a closure written to ETS, persistent_term, the process dictionary or a cast" do
      """
      defmodule A do
        def a, do: :ets.insert(:t, {:k, fn -> :ok end})
        def b, do: :persistent_term.put(:k, %{f: &local/0})
        def c, do: Process.put(:k, fn -> :ok end)
        def d(pid), do: GenServer.cast(pid, {:run, fn -> :ok end})
        defp local, do: :ok
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> assert_issues(4)
    end

    test "flags a callback that has a guard" do
      """
      defmodule A do
        use GenServer
        def handle_call(:set, _from, s) when is_map(s), do: {:reply, :ok, %{s | cb: fn -> :x end}}
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> assert_issue()
    end

    test "flags a closure sent with Kernel.send/2 or Process.send_after/3" do
      """
      defmodule A do
        def a(pid), do: send(pid, {:cb, fn -> :ok end})
        def b(pid), do: Process.send_after(pid, {:cb, &local/0}, 10)
        defp local, do: :ok
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> assert_issues(2)
    end

    test "leaves Agent functions (they run at once) and captures that compile to external funs" do
      """
      defmodule A do
        def a, do: Agent.start_link(fn -> %{} end)
        def b(agent), do: Agent.update(agent, fn s -> Map.put(s, :k, 1) end)
        def c, do: :ets.insert(:t, {:up, &String.upcase(&1)})
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> refute_issues()
    end

    test "leaves external captures, MFA tuples and closures that are only used alone" do
      """
      defmodule A do
        use GenServer
        def init(_), do: {:ok, %{on_done: &Notifier.notify/1, mfa: {Notifier, :notify}}}

        def handle_call(:sum, _from, state) do
          total = Enum.map(state.items, fn i -> i * 2 end) |> Enum.sum()
          {:reply, total, state}
        end

        def handle_cast(:go, state) do
          Task.start(fn -> work() end)
          {:noreply, state}
        end

        defp work, do: :ok
      end
      """
      |> to_source_file()
      |> run_check(ClosureInState)
      |> refute_issues()
    end
  end

  describe "TelemetryLocalHandler" do
    test "flags an anonymous function, a local capture and a capture expression" do
      """
      defmodule A do
        def a, do: :telemetry.attach("a", [:x], fn _, _, _, _ -> :ok end, nil)
        def b, do: :telemetry.attach("b", [:x], &handle/4, nil)
        def c, do: :telemetry.attach_many("c", [[:x]], &handle(&1, &2, &3, &4), nil)
        defp handle(_, _, _, _), do: :ok
      end
      """
      |> to_source_file()
      |> run_check(TelemetryLocalHandler)
      |> assert_issues(3)
    end

    test "leaves an exported function, an MFA-style external capture and other calls" do
      """
      defmodule A do
        def a, do: :telemetry.attach("a", [:x], &MyApp.Alerts.handle/4, nil)
        def b, do: :telemetry.attach("b", [:x], &MyApp.Alerts.handle(&1, &2, &3, &4), nil)
        def c, do: :telemetry.execute([:x], %{}, %{})
        def d, do: :telemetry.detach("a")
      end
      """
      |> to_source_file()
      |> run_check(TelemetryLocalHandler)
      |> refute_issues()
    end
  end

  describe "LocalReceiveLoop" do
    test "flags a receive loop that calls itself without the module" do
      """
      defmodule A do
        def loop(state) do
          receive do
            :stop -> :ok
            msg -> loop(handle(msg, state))
          end
        end

        defp handle(_, s), do: s
      end
      """
      |> to_source_file()
      |> run_check(LocalReceiveLoop)
      |> assert_issue()
    end

    test "leaves a qualified loop, a receive that does not loop and other calls" do
      """
      defmodule A do
        def loop(state) do
          receive do
            :stop -> :ok
            msg -> __MODULE__.loop(handle(msg, state))
          end
        end

        def once(state) do
          receive do
            msg -> handle(msg, state)
          end
        end

        def other(state), do: loop(state)
        defp handle(_, s), do: s
      end
      """
      |> to_source_file()
      |> run_check(LocalReceiveLoop)
      |> refute_issues()
    end
  end

  describe "SupervisorInitSideEffects" do
    test "flags side effects in a supervisor's init/1" do
      """
      defmodule A do
        use Supervisor
        def init(_) do
          :ets.new(:t, [:named_table])
          :persistent_term.put(:k, 1)
          Supervisor.init([], strategy: :one_for_one)
        end
      end
      """
      |> to_source_file()
      |> run_check(SupervisorInitSideEffects)
      |> assert_issues(2)
    end

    test "leaves a GenServer's init/1 and a supervisor that only returns children" do
      """
      defmodule A do
        use GenServer
        def init(_), do: (:ets.new(:t, [:named_table]); {:ok, nil})
      end

      defmodule B do
        use Supervisor
        def init(_), do: Supervisor.init([], strategy: :one_for_one)
      end
      """
      |> to_source_file()
      |> run_check(SupervisorInitSideEffects)
      |> refute_issues()
    end
  end

  describe "TerminateClosesSockets" do
    test "flags a terminate/2 or terminate/3 that closes a socket or port, or stops a listener" do
      """
      defmodule A do
        use GenServer
        def terminate(_reason, %{socket: s}), do: :gen_tcp.close(s)
      end

      defmodule B do
        @behaviour :gen_statem
        def terminate(_reason, _state, data) do
          :ssl.close(data.socket)
          Port.close(data.port)
        end
      end

      defmodule C do
        use Hotcode.Versioned, vsn: 2
        def terminate(_reason, st), do: :ranch.stop_listener(st.ref)
      end
      """
      |> to_source_file()
      |> run_check(TerminateClosesSockets)
      |> assert_issues(4)
    end

    test "leaves a terminate that consults swapping?/0, other cleanup, and non-OTP modules" do
      """
      defmodule A do
        use GenServer
        def terminate(_reason, st) do
          unless Hotcode.Swap.swapping?(), do: :gen_tcp.close(st.socket)
          flush(st)
        end
        defp flush(_), do: :ok
      end

      defmodule B do
        use GenServer
        alias Hotcode.Swap
        def terminate(_reason, st) do
          if Swap.swapping?(), do: :ok, else: :gen_tcp.close(st.socket)
        end
      end

      defmodule C do
        use GenServer
        def terminate(_reason, st), do: :ets.delete(st.table)
      end

      defmodule D do
        def terminate(sock), do: :gen_tcp.close(sock)
        def handle_info(:stop, st), do: (:gen_tcp.close(st.socket); {:stop, :normal, st})
      end
      """
      |> to_source_file()
      |> run_check(TerminateClosesSockets)
      |> refute_issues()
    end
  end

  describe "CompileTimeEnv" do
    test "flags configuration read into a module attribute" do
      """
      defmodule A do
        @url Application.get_env(:my_app, :url)
        @token System.get_env("TOKEN")
        @mode Application.compile_env(:my_app, :mode, :dev)
      end
      """
      |> to_source_file()
      |> run_check(CompileTimeEnv)
      |> assert_issues(3)
    end

    test "leaves runtime reads and ordinary attributes" do
      """
      defmodule A do
        @moduledoc "x"
        @timeout 5_000
        def url, do: Application.get_env(:my_app, :url)
      end
      """
      |> to_source_file()
      |> run_check(CompileTimeEnv)
      |> refute_issues()
    end
  end

  describe "ProtocolImplOutsidePrefix" do
    test "flags an implementation of a standard-library protocol" do
      """
      defimpl String.Chars, for: MyApp.Money do
        def to_string(m), do: "\#{m.amount}"
      end
      """
      |> to_source_file()
      |> run_check(ProtocolImplOutsidePrefix)
      |> assert_issue(fn issue ->
        assert issue.line_no == 1
        assert issue.message =~ "String.Chars"
        assert issue.message =~ "consolidated"
        assert issue.message =~ "release"
      end)
    end

    test "flags JSON.Encoder, and a dependency's protocol when listed" do
      """
      defimpl JSON.Encoder, for: MyApp.Money do
        def encode(m, e), do: e.(m.amount, e)
      end
      """
      |> to_source_file()
      |> run_check(ProtocolImplOutsidePrefix)
      |> assert_issue()

      source = """
      defimpl Phoenix.HTML.Safe, for: MyApp.Money do
        def to_iodata(m), do: m.amount
      end
      """

      source |> to_source_file() |> run_check(ProtocolImplOutsidePrefix) |> refute_issues()

      source
      |> to_source_file()
      |> run_check(ProtocolImplOutsidePrefix, protocols: [Phoenix.HTML.Safe])
      |> assert_issue()
    end

    test "leaves a protocol of your own" do
      """
      defimpl MyApp.Printable, for: MyApp.Money do
        def print(m), do: m
      end
      """
      |> to_source_file()
      |> run_check(ProtocolImplOutsidePrefix)
      |> refute_issues()
    end
  end

  describe "HostedBehaviour" do
    test "flags GenStage, Broadway and gen_event" do
      """
      defmodule A do
        use GenStage
      end

      defmodule B do
        use Broadway
      end

      defmodule C do
        @behaviour :gen_event
      end
      """
      |> to_source_file()
      |> run_check(HostedBehaviour)
      |> assert_issues(3)
    end

    test "leaves a GenServer" do
      """
      defmodule A do
        use GenServer
      end
      """
      |> to_source_file()
      |> run_check(HostedBehaviour)
      |> refute_issues()
    end
  end

  describe "VersionedChain" do
    test "flags every missing upgrade and downgrade step" do
      """
      defmodule Counter do
        use Hotcode.Versioned, vsn: 4

        def upgrade(1, s), do: s
        def upgrade(3, s), do: s

        def downgrade(4, s), do: s
      end
      """
      |> to_source_file()
      |> run_check(VersionedChain)
      |> assert_issues(fn issues ->
        triggers = issues |> Enum.map(& &1.trigger) |> Enum.sort()
        assert triggers == ["downgrade(2, state)", "downgrade(3, state)", "upgrade(2, state)"]
      end)
    end

    test "is quiet when the chain is complete, with guards too" do
      """
      defmodule Counter do
        use Hotcode.Versioned, vsn: 3

        def upgrade(1, s), do: s
        def upgrade(n, s) when n == 2, do: s
        def downgrade(3, s), do: s
        def downgrade(2, s), do: s
      end
      """
      |> to_source_file()
      |> run_check(VersionedChain)
      |> refute_issues()
    end

    test "a catch-all clause counts as covering every step" do
      """
      defmodule Counter do
        use Hotcode.Versioned, vsn: 5
        def upgrade(_from, s), do: s
        def downgrade(_from, s), do: s
      end
      """
      |> to_source_file()
      |> run_check(VersionedChain)
      |> refute_issues()
    end

    test "each module is judged on its own clauses, not the file's" do
      """
      defmodule A.V2 do
        use Hotcode.Versioned, vsn: 2
        def upgrade(1, s), do: s
        def downgrade(2, s), do: s
      end

      defmodule A.V3 do
        use Hotcode.Versioned, vsn: 3
      end
      """
      |> to_source_file()
      |> run_check(VersionedChain)
      |> assert_issues(4)
    end

    test "vsn 1 needs nothing, and other modules are ignored" do
      """
      defmodule One do
        use Hotcode.Versioned, vsn: 1
      end

      defmodule Plain do
        use GenServer
        def upgrade(1, s), do: s
      end
      """
      |> to_source_file()
      |> run_check(VersionedChain)
      |> refute_issues()
    end
  end
end
