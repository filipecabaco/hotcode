defmodule Hotcode.Test do
  @moduledoc """
  ExUnit helpers to test your hot deploys before production does: build the next version of a
  module, deploy it into the test VM while your processes run, and assert that the deploy did
  what a hot deploy must do (same process, migrated state, a way back, nothing lost).

      defmodule MyApp.CounterUpgradeTest do
        use Hotcode.Test

        test "v2 keeps the counter process and migrates its state" do
          {:ok, pid} = MyApp.Counter.start_link(count: 3)
          v2 = build("test/releases/counter_v2")

          assert_survives_deploy(pid, v2,
            state: &match?(%{count: 3, history: []}, &1),
            rollback: true
          )
        end
      end

  See the [testing guide](testing.md) for the whole tour.

  ## `use Hotcode.Test`

  Use it **instead of** `use ExUnit.Case` (other `ExUnit.Case` options pass through). A hot
  deploy changes the code of the whole VM, so:

    * the module runs **synchronously**: `use Hotcode.Test, async: true` raises at compile
      time, and so does a test of an `async: true` case reaching its setup;
    * before each test, `Hotcode.Loader.reset/0` and `config :hotcode, unsafe_allow_unsigned:
      true` (tests deploy unsigned bundles, which a real node refuses; `unsigned: false` keeps the
      flag as configured), plus `allowed_prefixes:` and any `env:` given;
    * after each test, **even one that raised**: every module the test replaced gets its original
      binary back (not merely deleted, so the next test runs the code your project compiled),
      modules the test hot-loaded are unloaded, processes still running the test's code go with
      it, versioned tables (`Hotcode.Table`) the test created are dropped, the loader's history
      is reset and the `:hotcode` environment (and that of `env_apps:`) is put back.

  Options: `:unsigned` (default `true`), `:allowed_prefixes`, `:env` (more `:hotcode` env for
  the test), `:env_apps` (other applications whose environment is restored after each test).

  ## The helpers

    * releases: `build/2`, `deploy!/2`, `rollback!/1`
    * state of a `Hotcode.Versioned` process: `assert_upgrades/3`, `assert_roundtrip/3`
    * a live process: `assert_survives_deploy/3`, `assert_survives_redeploy/3`
    * versioned ETS tables: `assert_table_upgrade/3`, `assert_table_deploy/3`
    * traffic during a deploy: `with_load/3`, `assert_no_lost_messages/2`
    * nodes on mixed versions: `Hotcode.Test.Cluster`

  Failures raise `ExUnit.AssertionError` with a sentence about the hot-deploy mistake, for
  example `state of MyApp.Counter was not migrated: the v1 shape was found after the deploy`.

  The module compiles without ExUnit (it is part of the library, in every environment); the
  helpers are only meant to run in tests. The property form of `assert_roundtrip/3` needs
  `{:stream_data, "~> 1.1", only: :test}` in your deps.
  """

  alias Hotcode.{Loader, Table, Versioned}
  alias Hotcode.Test.{Load, Release, VM}

  @doc false
  defmacro __using__(opts) do
    if Keyword.get(opts, :async, false) do
      raise ArgumentError,
            "use Hotcode.Test cannot be async: a hot deploy replaces code for the whole VM, so " <>
              "two tests deploying at once would run each other's code. Remove `async: true`."
    end

    {hygiene, case_opts} = Keyword.split(opts, [:unsigned, :allowed_prefixes, :env, :env_apps])
    case_opts = Keyword.put(case_opts, :async, false)

    quote do
      use ExUnit.Case, unquote(case_opts)
      import Hotcode.Test

      setup context do
        snapshot = Hotcode.Test.__setup__(context, unquote(hygiene))
        on_exit(fn -> Hotcode.Test.__cleanup__(snapshot) end)
        :ok
      end
    end
  end

  @doc false
  def __setup__(context, opts) do
    if context[:async] do
      raise ArgumentError,
            "#{inspect(context[:module])} runs async: true, but it deploys code (Hotcode.Test). " <>
              "A hot deploy replaces code for the whole VM: make the case `async: false`."
    end

    snapshot = VM.snapshot(opts)

    if Keyword.get(opts, :unsigned, true),
      do: Application.put_env(:hotcode, :unsafe_allow_unsigned, true)

    if prefixes = opts[:allowed_prefixes],
      do: Application.put_env(:hotcode, :allowed_prefixes, prefixes)

    for {k, v} <- Keyword.get(opts, :env, []), do: Application.put_env(:hotcode, k, v)
    if Process.whereis(Hotcode.Guard), do: Hotcode.Guard.reset()
    snapshot
  end

  @doc false
  def __cleanup__(snapshot), do: VM.restore(snapshot)

  # -- releases -------------------------------------------------------------------------------

  @doc """
  Compiles the next version of some modules into a `Hotcode.Test.Release`, **without loading
  it** into the test VM.

  `sources` is a directory (every `**/*.ex` in it), a single `.ex` file, or a map of
  `%{"path.ex" => source}`. They are compiled by an external `elixirc` with the test VM's code
  paths, so they can use your application and Hotcode. A compile error raises a `CompileError`
  carrying elixirc's output. The same sources are compiled once per VM.

      v2 = build("test/releases/v2")

      v2 = build(%{"counter.ex" => \"""
        defmodule MyApp.Counter do
          use Hotcode.Versioned, vsn: 2
          ...
        end
        \"""})

  Options: `:version`, the bundle version (default `"test-"` and a hash of the sources).
  """
  @spec build(Path.t() | %{optional(Path.t()) => String.t()}, keyword()) :: Release.t()
  def build(sources, opts \\ []), do: Release.build(sources, opts)

  @doc """
  Hot-deploys `release` into the test VM (`Hotcode.Loader.deploy/2`, unsigned, not persisted)
  and returns the loader's report. A refused or failed deploy fails the test, with the
  loader's reason in words.

  `release` is a `Hotcode.Test.Release`, a `Hotcode.Bundle` or a packed bundle binary. Options
  go to `Hotcode.Loader.deploy/2` (`force:`, `suspend_timeout:`, ...).
  """
  @spec deploy!(Release.t() | Hotcode.Bundle.t() | binary(), keyword()) :: map()
  def deploy!(release, opts \\ []) do
    case deploy(release, opts) do
      {:ok, report} ->
        report

      {:error, reason} ->
        flunk!("the deploy of #{version(release)} failed: #{describe(reason)}")
    end
  end

  defp deploy(release, opts) do
    bundle = bundle!(release)
    VM.remember(Map.keys(bundle.modules) ++ bundle.removed)
    Loader.deploy(bundle, Keyword.put_new(opts, :store, false))
  end

  defp bundle!(%Release{bundle: bundle}), do: bundle
  defp bundle!(%Hotcode.Bundle{} = bundle), do: bundle

  defp bundle!(binary) when is_binary(binary) do
    case Hotcode.Bundle.unpack(binary) do
      {:ok, bundle} -> bundle
      {:error, reason} -> raise ArgumentError, "not a bundle: #{inspect(reason)}"
    end
  end

  defp version(%{version: v}), do: inspect(v)
  defp version(_), do: "the bundle"

  @doc """
  Rolls back the last deploy (`Hotcode.Loader.rollback/1`) and returns the report. A refused
  rollback fails the test with the reason in words.
  """
  @spec rollback!(keyword()) :: map()
  def rollback!(opts \\ []) do
    case Loader.rollback(opts) do
      {:ok, report} -> report
      {:error, reason} -> flunk!("the rollback failed: #{describe(reason)}")
    end
  end

  # -- Hotcode.Versioned ----------------------------------------------------------------------

  @doc """
  Runs the `upgrade/2` chain of a `Hotcode.Versioned` module on `state`, a state of version
  `from:`, up to `to:` (default: the module's `vsn`), and returns the upgraded state. Fails when
  a step is missing or raises. Nothing runs in a process: it is the same function a deploy
  calls, on a copy.

      new = assert_upgrades(MyApp.Counter, %{count: 3}, from: 1)
      assert new == %{count: 3, history: []}
  """
  @spec assert_upgrades(module(), term(), keyword()) :: term()
  def assert_upgrades(module, state, opts) do
    {from, to} = vsns!(module, opts)

    case Versioned.code_change(module, to, from, state, []) do
      {:ok, new} ->
        new

      {:error, reason} ->
        flunk!(
          "#{inspect(module)} cannot upgrade a v#{from} state to v#{to}: " <>
            Versioned.describe(module, reason) <> "\n\nstate: #{inspect(state, pretty: true)}"
        )
    end
  end

  @doc """
  Upgrades `state` from `from:` to the module's `vsn` and downgrades it back (what a deploy
  followed by a rollback does), and fails unless that gives back exactly `state`. Returns the
  migrated state.

      assert_roundtrip(MyApp.Counter, %{count: 3}, from: 1)

  Given a [StreamData](https://hexdocs.pm/stream_data) generator instead of a state, checks
  every generated state (`max_runs:`, default 100), reports the smallest failing one, and
  returns `:ok`:

      assert_roundtrip(MyApp.Counter, StreamData.fixed_map(%{count: StreamData.integer()}), from: 1)

  Options: `:from` (required), `:to`, `:max_runs`, `:seed` (default: ExUnit's).
  """
  @spec assert_roundtrip(module(), term(), keyword()) :: term()
  def assert_roundtrip(module, %{__struct__: StreamData} = generator, opts) do
    {from, to} = vsns!(module, opts)

    generator
    |> check_all(opts, &property_roundtrip(module, &1, from, to))
    |> property_result!()
  end

  def assert_roundtrip(module, state, opts) do
    {from, to} = vsns!(module, opts)

    case roundtrip(module, state, from, to) do
      {:ok, migrated} -> migrated
      {:error, message} -> flunk!(message)
    end
  end

  # one run of the property form: the failing state travels with the message, to be shrunk
  defp property_roundtrip(module, state, from, to) do
    case roundtrip(module, state, from, to) do
      {:ok, _} -> {:ok, nil}
      {:error, message} -> {:error, {state, message}}
    end
  end

  defp property_result!({:ok, _}), do: :ok

  defp property_result!(:stream_data_missing) do
    raise ArgumentError,
          "the property form of assert_roundtrip/3 needs StreamData: add " <>
            "{:stream_data, \"~> 1.1\", only: :test} to your deps"
  end

  defp property_result!({:error, %{shrunk_failure: {state, message}, successful_runs: runs}}) do
    flunk!(
      message <>
        "\n\nsmallest failing state (after #{runs} successful runs): " <>
        inspect(state, pretty: true)
    )
  end

  defp roundtrip(module, state, from, to) do
    with {:up, {:ok, migrated}} <- {:up, Versioned.code_change(module, to, from, state, [])},
         {:down, {:ok, back}} <-
           {:down, Versioned.code_change(module, to, {:down, from}, migrated, [])} do
      roundtrip_result(module, state, migrated, back, from, to)
    else
      {:up, {:error, reason}} ->
        {:error,
         "#{inspect(module)} cannot upgrade a v#{from} state to v#{to}: " <>
           Versioned.describe(module, reason)}

      {:down, {:error, reason}} ->
        {:error,
         "#{inspect(module)} cannot be rolled back from v#{to} to v#{from}: " <>
           Versioned.describe(module, reason)}
    end
  end

  defp roundtrip_result(_module, state, migrated, back, _from, _to) when back == state,
    do: {:ok, migrated}

  defp roundtrip_result(module, state, _migrated, back, from, to) do
    {:error,
     "rolling #{inspect(module)} back from v#{to} to v#{from} does not give back the state " <>
       "it started from: a rollback would hand the old code a different state.\n\n" <>
       "before the deploy: #{inspect(state, pretty: true)}\n" <>
       "after deploy + rollback: #{inspect(back, pretty: true)}"}
  end

  if Code.ensure_loaded?(StreamData) do
    defp check_all(generator, opts, fun) do
      seed = Keyword.get_lazy(opts, :seed, &exunit_seed/0)

      StreamData.check_all(
        generator,
        [initial_seed: {0, 0, seed}, max_runs: Keyword.get(opts, :max_runs, 100)],
        fun
      )
    end

    # ExUnit's seed when ExUnit is there, without a compile-time dependency on it
    defp exunit_seed do
      exunit = Module.concat([ExUnit])

      if Code.ensure_loaded?(exunit),
        do: exunit.configuration()[:seed] || 0,
        else: 0
    end
  else
    # returns (not raises) so the compiler's type checker sees a value flowing into
    # `property_result!/1`: a function that never returns made Elixir 1.20 warn at every build
    defp check_all(_generator, _opts, _fun), do: :stream_data_missing
  end

  defp vsns!(module, opts) do
    from = Keyword.get(opts, :from) || raise ArgumentError, "missing from: (the old vsn)"
    to = Keyword.get_lazy(opts, :to, fn -> vsn!(module) end)
    {from, to}
  end

  defp vsn!(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         vsn when is_integer(vsn) <- declared_vsn(module) do
      vsn
    else
      _ ->
        flunk!(
          "#{inspect(module)} has no integer vsn: is it `use Hotcode.Versioned, vsn: N` " <>
            "(or `use Hotcode.Table`)? Pass to: explicitly otherwise."
        )
    end
  end

  # the vsn of a `use Hotcode.Versioned` module (every module has a `vsn` attribute: one that
  # does not declare it gets a checksum)
  defp declared_vsn(module) do
    attributes = module.module_info(:attributes)

    with true <-
           Hotcode.Versioned in List.flatten(Keyword.get_values(attributes, :behaviour)),
         [vsn] when is_integer(vsn) <- attributes[:vsn] do
      vsn
    else
      _ -> nil
    end
  end

  # -- live processes -------------------------------------------------------------------------

  @doc """
  Deploys `release` while `server` (a pid or a registered name) runs, and fails unless the
  deploy kept the process and migrated its state:

    * the **same pid** is alive after the deploy (and the name still points to it);
    * the process is **not left on the old code** (it would make the next deploy fail);
    * its state changed, when the release bumps the module's `vsn` (the state of a
      `Hotcode.Versioned` process whose `vsn` changes is expected to change shape), unless
      `allow_same_state: true`;
    * `state:` (a function of the new state returning true) accepts the new state;
    * with `rollback: true`, a rollback keeps the same pid again and gives back exactly the
      state it had before the deploy.

  `allow_lingering: true` skips the second check. Returns
  `%{pid:, before:, after:, report:}`. Other options go to `deploy!/2`.

      assert_survives_deploy(MyApp.Counter, v2, state: &match?(%{history: []}, &1), rollback: true)
  """
  @spec assert_survives_deploy(GenServer.server(), Release.t() | Hotcode.Bundle.t(), keyword()) ::
          map()
  def assert_survives_deploy(server, release, opts \\ []) do
    pid = pid!(server)
    label = label(pid)
    before = state_of(pid)
    old_vsn = callback_vsn(pid)
    ref = Process.monitor(pid)

    {own, deploy_opts} =
      Keyword.split(opts, [:state, :rollback, :allow_same_state, :allow_lingering])

    report = deploy!(release, deploy_opts)
    alive!(pid, ref, label, "during the deploy")
    same_name!(server, pid, label)
    not_lingering!(pid, report, label, own[:allow_lingering])

    new_state = state_of(pid)
    new_vsn = callback_vsn(pid)
    check_state(label, before, new_state, old_vsn, new_vsn, own)

    if own[:rollback], do: state_rolled_back!(pid, ref, label, before)

    Process.demonitor(ref, [:flush])
    %{pid: pid, before: unwrap(before), after: unwrap(new_state), report: report}
  end

  defp not_lingering!(pid, report, label, allow_lingering) do
    if pid in Enum.flat_map(report.lingering, &elem(&1, 1)) and !allow_lingering do
      flunk!(
        "#{label} is still running the old code after the deploy: it loops through a local " <>
          "call (or sits in a long call) of the old module, so it never moved to the new code, " <>
          "and the next deploy of that module would be refused (:lingering_old_code). Make the " <>
          "loop call `__MODULE__.loop(...)` (a remote call), or use a GenServer."
      )
    end
  end

  defp state_rolled_back!(pid, ref, label, before) do
    rollback!()
    alive!(pid, ref, label, "during the rollback")
    back = state_of(pid)

    if back != before do
      flunk!(
        "rolling back did not give #{label} its state back: the old code now runs with a " <>
          "state it did not write. Check the downgrade/2 clauses.\n\n" <>
          "before the deploy: #{inspect(unwrap(before), pretty: true)}\n" <>
          "after the rollback: #{inspect(unwrap(back), pretty: true)}"
      )
    end
  end

  # a process that is not an OTP process (a plain spawn) has no state to look at
  defp state_of(pid), do: pid |> Process.info(:dictionary) |> otp_state(pid)

  defp otp_state({:dictionary, dict}, pid) do
    if Keyword.has_key?(dict, :"$initial_call"),
      do: {:ok, :sys.get_state(pid, 5_000)},
      else: :none
  end

  defp otp_state(nil, _pid), do: :none

  defp unwrap({:ok, state}), do: state
  defp unwrap(:none), do: nil

  defp check_state(_label, :none, _new, _old_vsn, _new_vsn, _own), do: :ok
  defp check_state(_label, _before, :none, _old_vsn, _new_vsn, _own), do: :ok

  defp check_state(label, {:ok, before}, {:ok, new_state}, old_vsn, new_vsn, own) do
    if unmigrated?(new_state == before, old_vsn, new_vsn, own[:allow_same_state]) do
      flunk!(
        "state of #{label} was not migrated: the v#{old_vsn} shape was found after the deploy " <>
          "to v#{new_vsn}. Add an upgrade(#{old_vsn}, state) clause (use Hotcode.Versioned), or " <>
          "pass allow_same_state: true if this vsn bump keeps the shape.\n\n" <>
          "state: #{inspect(new_state, pretty: true)}"
      )
    end

    state_accepted!(own[:state], label, before, new_state, old_vsn)
    :ok
  end

  # the state is unchanged although the vsn was bumped
  defp unmigrated?(true, old_vsn, new_vsn, allow_same_state)
       when is_integer(old_vsn) and is_integer(new_vsn) and old_vsn != new_vsn,
       do: !allow_same_state

  defp unmigrated?(_same, _old_vsn, _new_vsn, _allow_same_state), do: false

  defp state_accepted!(check, _label, _before, _new_state, _old_vsn) when check in [nil, false],
    do: :ok

  defp state_accepted!(check, label, before, new_state, old_vsn) do
    unless check.(new_state) do
      flunk!(state_rejected(new_state == before, label, before, new_state, old_vsn))
    end
  end

  defp state_rejected(true = _same, label, _before, new_state, old_vsn) do
    "state of #{label} was not migrated: the state after the deploy is the one it had " <>
      "before#{vsn_shape(old_vsn)}, and state: rejects it. " <>
      "Does the new code bump its vsn and migrate the old state?\n\n" <>
      "state: #{inspect(new_state, pretty: true)}"
  end

  defp state_rejected(false = _same, label, before, new_state, _old_vsn) do
    "state of #{label} after the deploy is not what state: expects: the migration " <>
      "produced another shape.\n\nbefore: #{inspect(before, pretty: true)}\n" <>
      "after:  #{inspect(new_state, pretty: true)}"
  end

  defp vsn_shape(vsn) when vsn in [nil, false], do: ""
  defp vsn_shape(vsn), do: " (v#{vsn} shape)"

  @doc """
  Deploys new code under `server` several times in a row (`times:`, default 2) and fails when
  the process does not survive it. One deploy is not enough to find these:

    * a process that runs the old code in a local loop: the first deploy leaves it on the old
      code, the second must purge that code, and `Hotcode.Loader` refuses
      (`:lingering_old_code`) rather than kill it. The failure names the pids it found;
    * a fun created by the old code and kept in the state: it still works after one deploy,
      and raises `:badfun` once its code is purged by the second. Pass `probe:` (a function of
      the pid, run after every deploy, for example `&GenServer.call(&1, :run_callback)`) so the
      stored fun is actually called.

  When `release` is a `Hotcode.Test.Release`, the later deploys are rebuilt variants of the same
  sources (each one a different binary of the same code). Otherwise give them with `then:`,
  a list of releases deployed after `release`.

  Returns the list of deploy reports.

      assert_survives_redeploy(pid, v2, times: 2, probe: &GenServer.call(&1, :ping))
  """
  @spec assert_survives_redeploy(GenServer.server(), Release.t() | Hotcode.Bundle.t(), keyword()) ::
          [map()]
  def assert_survives_redeploy(server, release, opts \\ []) do
    pid = pid!(server)
    label = label(pid)
    times = Keyword.get(opts, :times, 2)
    probe = Keyword.get(opts, :probe)
    {_, deploy_opts} = Keyword.split(opts, [:times, :probe, :then])
    releases = redeploys(release, times, opts[:then])
    ref = Process.monitor(pid)
    run = %{pid: pid, ref: ref, label: label, probe: probe, count: length(releases)}

    reports =
      releases
      |> Enum.with_index(1)
      |> Enum.map(fn {rel, i} -> redeploy(rel, i, deploy_opts, run) end)

    Process.demonitor(ref, [:flush])
    reports
  end

  # one deploy of assert_survives_redeploy/3: deploy, probe, and the process must still be there
  defp redeploy(rel, i, deploy_opts, run) do
    report = rel |> deploy(deploy_opts) |> redeployed!(i, run)
    probe!(run.probe, i, run)
    alive!(run.pid, run.ref, run.label, "after deploy #{i}")
    report
  end

  defp redeployed!({:ok, report}, _i, _run), do: report

  defp redeployed!({:error, {:lingering_old_code, lingering}}, i, run) do
    flunk!(
      "deploy #{i} of #{run.count} was refused: " <>
        describe_lingering(lingering, run.pid) <>
        "\n\nHotcode refuses the deploy instead of letting the VM kill those processes."
    )
  end

  defp redeployed!({:error, reason}, i, run),
    do: flunk!("deploy #{i} of #{run.count} failed: #{describe(reason)}")

  defp probe!(probe, _i, _run) when probe in [nil, false], do: nil

  defp probe!(probe, i, %{pid: pid, ref: ref, label: label}) do
    probe.(pid)
  catch
    kind, reason ->
      alive!(pid, ref, label, "after deploy #{i}")

      flunk!(
        "probe: failed on #{label} after deploy #{i}: " <>
          Exception.format_banner(kind, reason)
      )
  end

  defp redeploys(%Release{} = release, times, nil),
    do: [release | Enum.map(1..(times - 1)//1, &Release.variant(release, &1))]

  defp redeploys(release, _times, more) when is_list(more), do: [release | more]

  defp redeploys(_release, _times, nil) do
    raise ArgumentError,
          "assert_survives_redeploy/3 can only rebuild a Hotcode.Test.Release: " <>
            "pass the later releases with then: [...]"
  end

  defp describe_lingering(lingering, under_test) do
    Enum.map_join(lingering, "; ", fn {mod, pids} ->
      who = Enum.map_join(pids, ", ", &lingering_pid(&1, under_test))

      "#{who} still run#{if length(pids) == 1, do: "s", else: ""} the code of #{inspect(mod)} " <>
        "from two deploys ago: a process that loops through a local call (or holds a fun of the " <>
        "old code) never moves to new code"
    end)
  end

  defp lingering_pid(p, p), do: "#{inspect(p)} (the process under test)"
  defp lingering_pid(p, _under_test), do: inspect(p)

  defp pid!(pid) when is_pid(pid), do: pid

  defp pid!(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) -> pid
      _ -> flunk!("#{inspect(server)} is not running")
    end
  end

  defp label(pid) do
    with {:dictionary, dict} <- Process.info(pid, :dictionary),
         {mod, _, _} <- Keyword.get(dict, :"$initial_call") do
      "#{inspect(mod)} (#{inspect(pid)})"
    else
      _ -> inspect(pid)
    end
  end

  defp callback_vsn(pid) do
    with {:dictionary, dict} <- Process.info(pid, :dictionary),
         {mod, _, _} <- Keyword.get(dict, :"$initial_call"),
         vsn when is_integer(vsn) <- declared_vsn(mod) do
      vsn
    else
      _ -> nil
    end
  end

  defp alive!(pid, ref, label, moment) do
    receive do
      {:DOWN, ^ref, :process, ^pid, reason} ->
        flunk!("#{label} died #{moment}: #{died(reason)}")
    after
      0 ->
        if Process.alive?(pid), do: :ok, else: flunk!("#{label} died #{moment}")
    end
  end

  defp died({:badfun, _} = reason), do: badfun(reason)
  defp died({{:badfun, _}, _} = reason), do: badfun(reason)
  defp died(:killed), do: "killed (a hard purge of its old code, or a supervisor)"
  defp died(reason), do: inspect(reason, limit: 20)

  defp badfun(reason) do
    "a fun created by code that has since been purged was called (:badfun). The state holds an " <>
      "anonymous fun of the old code, which works for one deploy and breaks at the next. " <>
      "Keep data in state, or a {Module, :function, args} tuple, not a closure.\n\n" <>
      inspect(reason, limit: 20)
  end

  defp same_name!(pid, pid, _label), do: :ok

  defp same_name!(name, pid, label) do
    case GenServer.whereis(name) do
      ^pid ->
        :ok

      other ->
        flunk!(
          "#{inspect(name)} no longer points to #{label} after the deploy (#{inspect(other)}): " <>
            "the process was replaced, its state and mailbox are gone"
        )
    end
  end

  # -- Hotcode.Table --------------------------------------------------------------------------

  @doc """
  Runs `rows` (rows of version `from:`) through the `upgrade/2` chain of a `Hotcode.Table`
  module up to `to:` (default: the module's `vsn`) and returns the upgraded rows. Unless
  `roundtrip: false` (an upgrade that deletes rows cannot give them back), the upgraded rows
  must downgrade back to exactly `rows`, as a rollback would need.

  Nothing touches a table: it is the same chain a deploy runs, on a list.

      assert_table_upgrade(MyApp.Sessions, [{"id", "ann"}], from: 1) == [{"id", "ann", %{}}]
  """
  @spec assert_table_upgrade(module(), [tuple()], keyword()) :: [tuple()]
  def assert_table_upgrade(module, rows, opts) do
    {from, to} = table_vsns!(module, opts)
    name = module.__hotcode_table__().name

    migrated =
      module
      |> chain(:upgrade, Enum.to_list(from..(to - 1)//1), rows)
      |> rows_upgraded!(module, name, from, to)

    if Keyword.get(opts, :roundtrip, true) do
      module
      |> chain(:downgrade, Enum.to_list(to..(from + 1)//-1), migrated)
      |> rows_downgraded!(rows, name, from, to)
    end

    migrated
  end

  defp rows_upgraded!({:ok, migrated}, _module, _name, _from, _to), do: migrated

  defp rows_upgraded!({:error, reason}, module, name, from, to) do
    flunk!(
      "#{inspect(module)} cannot upgrade rows from v#{from} to v#{to}: " <>
        Table.describe_failure(name, reason)
    )
  end

  defp rows_downgraded!({:ok, back}, rows, name, from, to) do
    if Enum.sort(back) != Enum.sort(rows) do
      flunk!(
        "rolling table #{inspect(name)} back from v#{to} to v#{from} does not give back " <>
          "its rows: a rollback would hand the old code rows it did not write.\n\n" <>
          "before: #{inspect(rows, pretty: true)}\n" <>
          "after upgrade + downgrade: #{inspect(back, pretty: true)}"
      )
    end
  end

  defp rows_downgraded!({:error, reason}, _rows, name, from, to) do
    flunk!(
      "table #{inspect(name)} could not be rolled back from v#{to} to v#{from}: " <>
        Table.describe_failure(name, reason) <>
        ". A deploy refuses a release it cannot roll back"
    )
  end

  @doc """
  Deploys `release` and fails unless the live table of `module` (a `Hotcode.Table`) was
  migrated: its registered version is the new module's `vsn`, and its rows are exactly the rows
  it held, run through the new `upgrade/2` chain. With `rollback: true`, a rollback must give
  back the rows and the version it had.

  Returns `%{before:, after:, report:}` (sorted rows). Other options go to `deploy!/2`.
  """
  @spec assert_table_deploy(module(), Release.t() | Hotcode.Bundle.t(), keyword()) :: map()
  def assert_table_deploy(module, release, opts \\ []) do
    name = module.__hotcode_table__().name
    {own, deploy_opts} = Keyword.split(opts, [:rollback])
    old_vsn = registered_vsn!(module, name)
    before = rows(name)
    report = deploy!(release, deploy_opts)
    new_vsn = module.__hotcode_table__().vsn
    after_vsn = Table.versions()[name][:vsn]

    if after_vsn != new_vsn do
      flunk!(
        "table #{inspect(name)} was not migrated: its rows are still in the v#{inspect(after_vsn)} " <>
          "shape, while the new code reads v#{new_vsn}"
      )
    end

    expected = expected_rows!(module, name, old_vsn, new_vsn, before)
    now = rows(name)

    if now != expected do
      flunk!(
        "the rows of table #{inspect(name)} after the deploy are not its old rows migrated " <>
          "(a writer the deploy did not suspend, or a migration that depends on more than the row?)" <>
          "\n\nexpected: #{inspect(expected, pretty: true)}\ngot:      #{inspect(now, pretty: true)}"
      )
    end

    if own[:rollback], do: table_rolled_back!(name, before, old_vsn)

    %{before: before, after: now, report: report}
  end

  defp registered_vsn!(module, name) do
    case Table.versions() do
      %{^name => %{vsn: vsn}} ->
        vsn

      _ ->
        flunk!(
          "table #{inspect(name)} is not registered with Hotcode.Table: create it with " <>
            "#{inspect(module)}.create() (not :ets.new/2), or Hotcode.Table.adopt/3 it, so a " <>
            "deploy migrates it"
        )
    end
  end

  # the rows the table held before the deploy, run through the new upgrade/2 chain
  defp expected_rows!(module, name, old_vsn, new_vsn, before) do
    case chain(module, :upgrade, Enum.to_list(old_vsn..(new_vsn - 1)//1), before) do
      {:ok, rows} -> Enum.sort(rows)
      {:error, reason} -> flunk!(Table.describe_failure(name, reason))
    end
  end

  defp table_rolled_back!(name, before, old_vsn) do
    rollback!()
    back = rows(name)
    back_vsn = Table.versions()[name][:vsn]

    if back != before or back_vsn != old_vsn do
      flunk!(
        "rolling back did not give table #{inspect(name)} its rows back (v#{inspect(back_vsn)}, " <>
          "expected v#{old_vsn}): the old code would read rows it did not write.\n\n" <>
          "before the deploy: #{inspect(before, pretty: true)}\n" <>
          "after the rollback: #{inspect(back, pretty: true)}"
      )
    end
  end

  defp rows(name), do: name |> :ets.tab2list() |> Enum.sort()

  defp table_vsns!(module, opts) do
    from = Keyword.get(opts, :from) || raise ArgumentError, "missing from: (the old vsn)"
    {:module, ^module} = Code.ensure_loaded(module)
    {from, Keyword.get_lazy(opts, :to, fn -> module.__hotcode_table__().vsn end)}
  end

  # the chain a deploy runs over the rows (`Hotcode.Table`), on a list
  defp chain(module, fun, steps, rows) do
    Enum.reduce_while(steps, {:ok, rows}, fn step, {:ok, acc} ->
      case step(module, fun, step, acc) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp step(module, fun, step, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      if function_exported?(module, fun, 2),
        do: step_row(module, fun, step, row, acc),
        else: {:halt, {:error, {:no_step, fun, step, row}}}
    end)
  end

  defp step_row(module, fun, step, row, acc) do
    module |> apply(fun, [step, row]) |> add_rows(acc)
  rescue
    e -> {:halt, step_error(e, module, fun, step, row)}
  end

  defp add_rows(:delete, acc), do: {:cont, {:ok, acc}}
  defp add_rows(list, acc) when is_list(list), do: {:cont, {:ok, acc ++ list}}
  defp add_rows(new, acc), do: {:cont, {:ok, acc ++ [new]}}

  # no clause of the step itself: the chain has no step for this row
  defp step_error(
         %FunctionClauseError{module: module, function: fun, arity: 2},
         module,
         fun,
         step,
         row
       ),
       do: {:error, {:no_step, fun, step, row}}

  defp step_error(e, _module, fun, step, _row),
    do: {:error, {:step_failed, fun, step, Exception.message(e)}}

  # -- load -----------------------------------------------------------------------------------

  @doc """
  Keeps traffic going while `action` runs (typically a deploy), and returns a
  `Hotcode.Test.Load` with what happened to it.

  `load` is called over and over with a counter (`n`) by `concurrency:` processes (default 1).
  The action only starts once `before:` calls (default 20) have completed, and the traffic only
  stops once `after:` more have completed after it, so the deploy really happens in the middle
  of live traffic. A call that raises, exits or throws is a failure.

      load =
        with_load(fn _n -> MyApp.Counter.inc(pid) end, fn -> deploy!(v2) end)

      assert_no_lost_messages(load, received: MyApp.Counter.count(pid))

  Options: `:concurrency`, `:before`, `:after`, `:timeout` (ms each phase may take, default
  10_000).
  """
  @spec with_load((pos_integer() -> term()), keyword(), (-> term())) :: Load.t()
  def with_load(load, opts \\ [], action), do: Load.run(load, opts, action)

  @doc """
  Fails when traffic was lost around a deploy: any call of `with_load/3` failed (a call that
  timed out on a suspended process, or found it dead), or, with `received:` (what the receiving
  side counted, for casts and plain messages), fewer messages were handled than calls returned.

  The message reports the counts; the test asserts none were lost, not how many were sent.
  Returns the load.
  """
  @spec assert_no_lost_messages(Load.t(), keyword()) :: Load.t()
  def assert_no_lost_messages(%Load{} = load, opts \\ []) do
    if load.failed > 0 do
      flunk!(
        "#{load.failed} of #{load.sent} messages sent around the deploy failed " <>
          "(#{load.during} were sent while it ran). A message sent to a process that a deploy " <>
          "suspends must wait in its mailbox, not fail: did the process die or get replaced, " <>
          "or did a call time out while it was suspended?\n\nfirst failures:\n" <>
          Enum.map_join(load.failures, "\n", fn {n, kind, reason} ->
            "  ##{n}: " <> Exception.format_banner(kind, reason)
          end)
      )
    end

    case Keyword.fetch(opts, :received) do
      {:ok, received} when received < load.ok ->
        flunk!(
          "#{load.ok - received} of #{load.ok} messages were lost: they were sent around the " <>
            "deploy (#{load.during} while it ran) but the receiving side counted only " <>
            "#{received}. Messages are lost when a process is replaced instead of upgraded, or " <>
            "when its new code drops messages its old code queued."
        )

      _ ->
        load
    end
  end

  # -- describing failures --------------------------------------------------------------------

  @doc false
  def describe({:migration_failed, %{message: message}}), do: message
  def describe({:table_migration_failed, %{message: message}}), do: message

  def describe({:blocked, findings}) do
    "the analyzer blocked it:\n" <>
      Enum.map_join(findings, "\n", fn f -> "  * #{inspect(f.module)}: #{f.message}" end)
  end

  def describe({:lingering_old_code, lingering}), do: describe_lingering(lingering, nil)

  def describe({:rollback_unavailable, mods}),
    do: "no binary of the code before the deploy is known for #{inspect(mods)}"

  def describe(:nothing_to_roll_back), do: "there is nothing to roll back"

  def describe(:unsigned_patch_rejected),
    do: "unsigned bundles are refused here (use Hotcode.Test, unsigned: false?)"

  def describe(other), do: inspect(other, limit: 20)

  @doc false
  # ExUnit's assertion error when ExUnit is there (it is, in a test), without a compile-time
  # dependency on it: the library compiles in :prod, where ExUnit is not loaded.
  def flunk!(message) do
    error = Module.concat([ExUnit, AssertionError])

    if Code.ensure_loaded?(error),
      do: raise(error, message: message),
      else: raise(RuntimeError, message)
  end
end
