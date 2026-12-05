defmodule Hotcode.SkillAuditTest do
  # The agent skill's audit script (skills/hotcode/scripts/audit.exs) on a small project built
  # in a temporary directory: every hazard it knows is found, comments, docs and strings are
  # not, deps/ and test/ are skipped, and the project is left exactly as it was.
  use ExUnit.Case, async: true

  @script Path.expand("../skills/hotcode/scripts/audit.exs", __DIR__)

  @files %{
    "mix.exs" => """
    defmodule Fix.MixProject do
      use Mix.Project

      def project do
        [app: :fix, version: "0.1.0", elixir: "~> 1.19", deps: deps(), releases: [fix: []]]
      end

      def application, do: [mod: {Fix.Application, []}]

      defp deps do
        [{:phoenix, "~> 1.8"}, {:plug_cowboy, "~> 2.7"}, {:libcluster, "~> 3.4"}, {:oban, "~> 2.19"}]
      end
    end
    """,
    "mise.toml" => """
    [tools]
    erlang = "28.5.0.5"
    elixir = "1.20.3-otp-28"
    """,
    "Dockerfile" => """
    ARG ELIXIR_VERSION=1.20.3
    ARG OTP_VERSION=28.5.0.5
    FROM hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-trixie AS build
    RUN mix release
    """,
    "fly.toml" => """
    app = "fix"
    primary_region = "lhr"

    [http_service]
      auto_stop_machines = "stop"
      min_machines_running = 0
    """,
    ".github/workflows/ci.yml" => """
    jobs:
      test:
        steps:
          - uses: actions/checkout@v7
          - uses: erlef/setup-beam@v1
            with:
              otp-version: "28"
              elixir-version: "1.20"
    """,
    "config/runtime.exs" => """
    import Config
    """,
    "lib/fix/application.ex" => """
    defmodule Fix.Application do
      @moduledoc \"\"\"
      Not code: spawn(fn -> loop() end) and :ets.new(:doc, []) in a doc are never reported.
      \"\"\"
      use Application

      def start(_type, _args) do
        # :ets.new(:commented_out, [])
        :ets.new(:boot_table, [:named_table, :public])
        children = [Fix.Sup, {Task, fn -> Fix.Worker.ping() end}]
        Supervisor.start_link(children, strategy: :one_for_one)
      end
    end
    """,
    "lib/fix/router.ex" => """
    defmodule Fix.Router do
      use Fix.Web

      ws("/live", fn :join, socket -> {:reply, "hi", socket} end)
    end
    """,
    "lib/fix/worker.ex" => """
    defmodule Fix.Worker do
      use GenServer

      def init(opts) do
        :telemetry.attach("fix", [:fix, :event], &handle_event/4, nil)
        :logger.add_primary_filter(:fix, {&filter/2, []})
        Process.put(:secret, opts[:secret])
        :persistent_term.put(:fix_config, opts)
        :ets.new(:fix_private, [:named_table, :protected])
        {:ok, %{on_done: fn r -> r end, socket: opts[:socket]}}
      end

      def ping, do: IO.puts("the string @on_load is not a hazard")

      def handle_event(_e, _m, _meta, _c), do: :ok
      def filter(event, _), do: event

      def terminate(_reason, state), do: :gen_tcp.close(state.socket)

      def code_change(_old, state, _extra), do: {:ok, state}
    end
    """,
    "lib/fix/loop.ex" => """
    defmodule Fix.Loop do
      def start, do: spawn_link(fn -> loop(0) end)

      defp loop(n) do
        receive do
          :tick -> loop(n + 1)
        end
      end

      def drain do
        receive do
          _ -> drain()
        after
          0 -> :ok
        end
      end
    end
    """,
    "lib/fix/sup.ex" => """
    defmodule Fix.Sup do
      use Supervisor

      def init(_) do
        :ets.new(:sup_table, [:named_table, :public])
        Supervisor.init([], strategy: :one_for_one)
      end
    end
    """,
    "lib/fix/native.ex" => """
    defmodule Fix.Native do
      @on_load :load
      def load, do: :erlang.load_nif(~c"fix", 0)
      def open, do: Port.open({:spawn_executable, "/bin/cat"}, [:binary])
    end
    """,
    "lib/fix/money.ex" => """
    defmodule Fix.Money do
      @derive Jason.Encoder
      defstruct [:cents]

      defimpl String.Chars, for: Fix.Money do
        def to_string(m), do: Integer.to_string(m.cents)
      end

      defimpl Fix.Own, for: Fix.Money do
        def own(_), do: :ok
      end
    end
    """,
    "lib/fix/misc.ex" => """
    defmodule Fix.Misc do
      @external_resource "data/words.txt"
      @limit Application.compile_env(:fix, :limit, 30)

      def index, do: Path.join(:code.priv_dir(:fix), "static/index.html")
      def modules, do: :application.get_key(:fix, :modules)
      def start_child(sup), do: DynamicSupervisor.start_child(sup, {Fix.Worker, []})
      def remote(node), do: :erpc.call(node, Fix.Misc, :index, [])
      def limit, do: @limit
    end
    """,
    "lib/fix/processes.ex" => """
    defmodule Fix.Settings do
      use Agent
    end

    defmodule Fix.Stage do
      use GenStage
    end

    defmodule Fix.Machine do
      @behaviour :gen_statem
    end

    defmodule FixWeb.RoomChannel do
      use Phoenix.Channel
    end

    defmodule Fix.Job do
      use Oban.Worker
    end

    defmodule Fix.Counter do
      use Hotcode.Versioned, vsn: 1
    end
    """,
    # never scanned: dependencies, build output and tests are not shipped in a patch
    "deps/other/lib/other.ex" => """
    defmodule Other do
      def go, do: spawn(fn -> :ets.new(:dep_table, [:protected]) end)
    end
    """,
    "test/fix_test.exs" => """
    defmodule FixTest do
      def go, do: :persistent_term.put(:test_only, fn -> :ok end)
    end
    """,
    "vendor_skip/lib/skipped.ex" => """
    defmodule Skipped do
      use Agent
    end
    """
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "hotcode_audit_#{System.unique_integer([:positive])}")

    for {path, content} <- @files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp audit(dir, args) do
    elixir = System.find_executable("elixir") || flunk("no elixir executable on PATH")
    {out, status} = System.cmd(elixir, [@script, dir | args], stderr_to_stdout: true)
    assert status == 0, out
    out
  end

  defp json(dir, args \\ []) do
    out = audit(dir, ["--json" | args])
    out |> String.split("\n", trim: true) |> List.last() |> Hotcode.JSON.decode!()
  end

  defp snapshot(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), into: %{} do
      stat = File.stat!(path, time: :posix)
      {path, {stat.size, stat.mtime, File.dir?(path) || File.read!(path)}}
    end
  end

  defp at(report, hazard),
    do: for(f <- report["findings"], f["hazard"] == hazard, do: {f["file"], f["line"]})

  test "the recommended root supervisor module is not an inline child list", %{dir: dir} do
    app = Path.join(dir, "lib/fix/application.ex")
    text = File.read!(app)

    File.write!(
      app,
      String.replace(text, "Supervisor.start_link(children,", "Fix.Supervisor.start_link([],")
    )

    assert at(json(dir, ["--exclude", "vendor_skip"]), "inline_root_supervisor") == []
  end

  test "finds every hazard, with file and line", %{dir: dir} do
    report = json(dir, ["--exclude", "vendor_skip"])

    expected = %{
      "application_callback" => [{"lib/fix/application.ex", 1}],
      "app_start_side_effect" => [{"lib/fix/application.ex", 9}],
      "inline_root_supervisor" => [{"lib/fix/application.ex", 11}],
      "closure_kept" => [{"lib/fix/application.ex", 10}, {"lib/fix/worker.ex", 10}],
      "handler_closure" => [{"lib/fix/router.ex", 4}],
      "telemetry_closure" => [{"lib/fix/worker.ex", 5}],
      "logger_closure" => [{"lib/fix/worker.ex", 6}],
      "local_loop" => [{"lib/fix/loop.ex", 4}],
      "plain_process" => [{"lib/fix/loop.ex", 2}],
      "supervisor_init_side_effect" => [{"lib/fix/sup.ex", 5}],
      "terminate_closes" => [{"lib/fix/worker.ex", 18}],
      "nif" => [{"lib/fix/native.ex", 2}, {"lib/fix/native.ex", 3}],
      "port_or_os_process" => [{"lib/fix/native.ex", 4}],
      "ets_restricted" => [{"lib/fix/worker.ex", 9}],
      "ets_plain" => [
        {"lib/fix/application.ex", 9},
        {"lib/fix/sup.ex", 5}
      ],
      "persistent_term" => [{"lib/fix/worker.ex", 8}],
      "protocol_impl" => [{"lib/fix/money.ex", 2}, {"lib/fix/money.ex", 5}],
      "compile_time_config" => [{"lib/fix/misc.ex", 3}],
      "external_resource" => [{"lib/fix/misc.ex", 2}],
      "priv_runtime" => [{"lib/fix/misc.ex", 5}],
      "process_dictionary" => [{"lib/fix/worker.ex", 7}],
      "agent" => [{"lib/fix/processes.ex", 2}],
      "hosted_behaviour" => [{"lib/fix/processes.ex", 6}],
      "gen_statem" => [{"lib/fix/processes.ex", 10}],
      "phoenix_process" => [{"lib/fix/processes.ex", 14}],
      "module_registry" => [{"lib/fix/misc.ex", 6}],
      "dynamic_children" => [{"lib/fix/misc.ex", 7}],
      "cross_node" => [{"lib/fix/misc.ex", 8}],
      "jobs" => [{"lib/fix/processes.ex", 18}],
      "existing_code_change" => [{"lib/fix/worker.ex", 20}],
      "hotcode_in_use" => [{"lib/fix/processes.ex", 22}]
    }

    for {hazard, places} <- expected do
      assert Enum.sort(at(report, hazard)) == Enum.sort(places),
             "#{hazard}: #{inspect(at(report, hazard))}"
    end

    # nothing else: no finding of a hazard the fixture does not contain
    assert report["findings"] |> Enum.map(& &1["hazard"]) |> Enum.uniq() |> Enum.sort() ==
             expected |> Map.keys() |> Enum.sort()

    # every finding carries its fix
    assert Enum.all?(report["findings"], &(is_binary(&1["fix"]) and &1["fix"] != ""))
    assert report["summary"]["block"] == 0
  end

  test "skips comments, docs, strings, deps/, test/ and --exclude", %{dir: dir} do
    report = json(dir, ["--exclude", "vendor_skip"])
    files = report["findings"] |> Enum.map(& &1["file"]) |> Enum.uniq()

    refute Enum.any?(files, &String.starts_with?(&1, ["deps/", "test/", "vendor_skip/"]))
    refute Enum.any?(report["findings"], &(&1["text"] =~ ~r/commented_out|:doc|the string/))

    # without --exclude the same directory is scanned
    assert {"vendor_skip/lib/skipped.ex", 2} in at(json(dir), "agent")
  end

  test "reports the deployment shape", %{dir: dir} do
    shape = json(dir)["shape"]

    assert shape["release"] == true
    assert shape["web_server"] == "cowboy"
    assert shape["clustering"] == ["libcluster"]
    assert shape["runtime_exs"] == "config/runtime.exs"
    assert shape["hotcode_configured"] == false

    assert [
             %{
               "auto_stop_machines" => ~s("stop"),
               "min_machines_running" => "0",
               "mounts" => false
             }
           ] =
             shape["fly"]

    # mise and the Dockerfile pin the exact pair, CI a looser one: flagged
    assert shape["toolchain"]["otp"]["agree"] == false
    assert shape["toolchain"]["elixir"]["agree"] == false
    assert "actions/checkout@v7" in shape["ci"]["uses"]

    assert %{"prefix" => "Fix"} = hd(json(dir)["prefixes"])
    assert shape["phoenix_web_prefix"] == ["Fix"]
  end

  test "the human report groups findings and never writes to the project", %{dir: dir} do
    before = snapshot(dir)
    out = audit(dir, ["--all"])
    assert snapshot(dir) == before

    assert out =~ "DEPLOYMENT SHAPE"
    assert out =~ "[warn] handler_closure"
    assert out =~ "lib/fix/loop.ex:4"
    assert out =~ "scale to zero without a volume"
    assert out =~ ~s("Fix" does not match FixWeb)
    assert out =~ ~r/SUMMARY: 0 block, \d+ warn, \d+ info/
  end

  test "a missing directory is a usage error" do
    elixir = System.find_executable("elixir")

    {_, status} =
      System.cmd(elixir, [@script, "/nonexistent/hotcode_audit"], stderr_to_stdout: true)

    assert status == 2
  end
end
