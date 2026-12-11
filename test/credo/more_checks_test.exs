defmodule Hotcode.Credo.MoreChecksTest do
  @moduledoc """
  HC0012 to HC0017, on source text: what each one flags, and the near misses it must leave alone.
  """
  use Credo.Test.Case

  alias Hotcode.Credo.Check.{
    ApplicationStartSideEffects,
    ClosureInOptions,
    DeriveOutsidePrefix,
    LocalAcceptLoop,
    LoggerLocalFilter,
    ProcessDictionaryState
  }

  describe "ClosureInOptions" do
    test "flags closures in child specs and in long-kept options" do
      """
      defmodule A do
        def children do
          [
            {Task, fn -> warm() end},
            {Agent, &init/0},
            %{id: :x, start: {Task, :start_link, [fn -> warm() end]}},
            {Postgrex, configure: fn opts -> opts end},
            {DBConnection, after_connect: &setup/1},
            {:ssl, sni_fun: fn _ -> [] end, verify_fun: {fn _, _, s -> {:valid, s} end, nil}}
          ]
        end

        def metrics do
          [
            summary("a", tag_values: &tags/1),
            counter("b", keep: &(&1.ok)),
            last_value("c", measurement: fn m -> m.total end)
          ]
        end
      end
      """
      |> to_source_file()
      |> run_check(ClosureInOptions)
      |> assert_issues(10)
    end

    test "leaves external captures, MFAs, other options and short-lived tasks" do
      """
      defmodule A do
        def children do
          [
            {Task, &MyApp.Cache.warm/0},
            {Task, {MyApp.Cache, :warm, []}},
            %{id: :x, start: {MyApp.Worker, :start_link, [[]]}},
            {Postgrex, configure: {MyApp.Repo, :configure, []}},
            {Postgrex, after_connect: &MyApp.Repo.after_connect(&1)}
          ]
        end

        def metrics, do: [summary("a", tag_values: &MyApp.Telemetry.tags/1, measurement: :total)]
        def run, do: Task.start(fn -> :ok end)
        def sort(xs), do: Enum.sort_by(xs, fn x -> x end, desc: true)
        def opts, do: [on_done: fn -> :ok end]
      end
      """
      |> to_source_file()
      |> run_check(ClosureInOptions)
      |> refute_issues()
    end
  end

  describe "field-access captures" do
    test "`&(&1.field)` is an anonymous function for the older rules too" do
      """
      defmodule A do
        def a, do: :telemetry.attach("a", [:x], &(&1.handler), nil)
        def init(_), do: {:ok, %{pick: &(&1.id)}}
      end
      """
      |> to_source_file()
      |> run_check(Hotcode.Credo.Check.TelemetryLocalHandler)
      |> assert_issue()

      """
      defmodule A do
        def init(_), do: {:ok, %{pick: &(&1.id)}}
      end
      """
      |> to_source_file()
      |> run_check(Hotcode.Credo.Check.ClosureInState)
      |> assert_issue()
    end
  end

  describe "LoggerLocalFilter" do
    test "flags local filters and handler configs with closures" do
      """
      defmodule A do
        def a, do: :logger.add_primary_filter(:health, {&drop/2, []})
        def b, do: :logger.add_handler_filter(:default, :health, {fn e, _ -> e end, []})
        def c, do: :logger.add_handler(:h, :logger_std_h, %{filters: [x: {&drop/2, :stop}]})
        defp drop(e, _), do: e
      end
      """
      |> to_source_file()
      |> run_check(LoggerLocalFilter)
      |> assert_issues(3)
    end

    test "leaves external captures and other logger calls" do
      """
      defmodule A do
        def a, do: :logger.add_primary_filter(:health, {&MyApp.LogFilters.drop/2, []})
        def b, do: :logger.add_handler(:h, :logger_std_h, %{level: :info})
        def c, do: :logger.remove_primary_filter(:health)
        def d, do: Logger.info(fn -> "lazy" end)
      end
      """
      |> to_source_file()
      |> run_check(LoggerLocalFilter)
      |> refute_issues()
    end
  end

  describe "LocalAcceptLoop" do
    test "flags accept and recv loops that call themselves locally" do
      """
      defmodule A do
        defp accept_loop(listen) do
          {:ok, s} = :gen_tcp.accept(listen)
          serve(s)
          accept_loop(listen)
        end

        defp tls_loop(listen) do
          case :ssl.transport_accept(listen) do
            {:ok, s} -> tls_loop(listen)
            {:error, :closed} -> :ok
          end
        end

        defp recv_loop(s) do
          case :gen_tcp.recv(s, 0) do
            {:ok, _} -> recv_loop(s)
            {:error, _} -> :ok
          end
        end

        defp serve(_), do: :ok
      end
      """
      |> to_source_file()
      |> run_check(LocalAcceptLoop)
      |> assert_issues(3)
    end

    test "flags a loop that reads datagrams" do
      """
      defmodule A do
        defp loop(s) do
          {:ok, {ip, port, data}} = :gen_udp.recv(s, 0)
          :gen_udp.send(s, ip, port, data)
          loop(s)
        end
      end
      """
      |> to_source_file()
      |> run_check(LocalAcceptLoop)
      |> assert_issue()
    end

    test "leaves a qualified loop, a single accept and other recursion" do
      """
      defmodule A do
        def accept_loop(listen) do
          {:ok, s} = :gen_tcp.accept(listen)
          __MODULE__.accept_loop(listen)
        end

        def once(listen), do: :gen_tcp.accept(listen)

        def count([]), do: 0
        def count([_ | t]), do: 1 + count(t)

        def spawn_acceptor(listen) do
          {:ok, s} = :gen_tcp.accept(listen)
          Task.start(fn -> spawn_acceptor(listen) end)
        end
      end
      """
      |> to_source_file()
      |> run_check(LocalAcceptLoop)
      |> refute_issues()
    end
  end

  describe "DeriveOutsidePrefix" do
    test "flags @derive of standard-library protocols, alone, with options or in a list" do
      """
      defmodule A do
        @derive Inspect
        @derive {Inspect, except: [:secret]}
        @derive [Enumerable, {String.Chars, []}]
        defstruct [:a, :secret]
      end
      """
      |> to_source_file()
      |> run_check(DeriveOutsidePrefix)
      |> assert_issues(4)
    end

    test "leaves other protocols, and takes the protocols param" do
      source = """
      defmodule A do
        @derive {Jason.Encoder, only: [:a]}
        @derive MyApp.Proto
        defstruct [:a]
      end
      """

      source |> to_source_file() |> run_check(DeriveOutsidePrefix) |> refute_issues()

      source
      |> to_source_file()
      |> run_check(DeriveOutsidePrefix, protocols: [Jason.Encoder])
      |> assert_issue()
    end
  end

  describe "ProcessDictionaryState" do
    test "flags Process.put in a GenServer's callbacks" do
      """
      defmodule A do
        use GenServer

        def init(_) do
          Process.put(:config, %{})
          {:ok, %{}}
        end

        def handle_continue(:load, s) do
          Process.put(:credentials, load())
          {:noreply, s}
        end
      end
      """
      |> to_source_file()
      |> run_check(ProcessDictionaryState)
      |> assert_issues(2)
    end

    test "leaves OTP keys, helpers outside callbacks and modules that are not servers" do
      """
      defmodule A do
        use GenServer

        def init(_) do
          Process.put(:"$callers", [])
          {:ok, %{}}
        end

        def helper, do: Process.put(:x, 1)
      end

      defmodule B do
        def init(_), do: Process.put(:x, 1)
      end
      """
      |> to_source_file()
      |> run_check(ProcessDictionaryState)
      |> refute_issues()
    end
  end

  describe "ApplicationStartSideEffects" do
    test "flags tables, terms and handlers set up in Application.start/2" do
      """
      defmodule A.Application do
        use Application

        def start(_type, _args) do
          :ets.new(:rates, [:named_table, :public])
          :persistent_term.put(:limits, %{})
          :telemetry.attach("x", [:a], &A.H.handle/4, nil)
          :logger.add_primary_filter(:f, {&A.F.f/2, []})
          Supervisor.start_link([], strategy: :one_for_one)
        end
      end
      """
      |> to_source_file()
      |> run_check(ApplicationStartSideEffects)
      |> assert_issues(4)
    end

    test "leaves other functions and modules that are not applications" do
      """
      defmodule A.Application do
        use Application

        def start(_type, _args), do: Supervisor.start_link([], strategy: :one_for_one)
        def setup, do: :ets.new(:rates, [:named_table])
      end

      defmodule B do
        def start(_, _), do: :ets.new(:x, [])
      end
      """
      |> to_source_file()
      |> run_check(ApplicationStartSideEffects)
      |> refute_issues()
    end
  end
end
