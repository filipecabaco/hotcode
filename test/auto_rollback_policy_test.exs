defmodule Hotcode.AutoRollbackPolicyTest do
  @moduledoc """
  The signed deadman policy (`"auto_rollback"` in a deploy statement) on one node: its shape,
  that it is under the signature, that an envelope without it is what it always was, what a
  co-signer is shown, the build flags, the stack entry that keeps it, and the loader's own checks
  before an automatic undo. The cluster behaviour is in `cluster_autorollback_test.exs`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.{CLI, Envelope, Loader, Trust}
  alias Hotcode.Cluster.Members

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    trust!()
    load_release(:v1)

    on_exit(fn ->
      Application.delete_env(:hotcode, :convergence)
      reset()
      untrust!()
    end)

    :ok
  end

  defp load_release(key) do
    for path <- Path.wildcard(Path.join(dir(key), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end
  end

  defp v2(opts \\ []), do: signed(:v2, %{@session => md5(:v1, Demo.Session)}, opts)
  defp v3(opts), do: signed(:v3, %{@session => md5(:v2, Demo.Session)}, opts)

  defp statement(env) do
    {:ok, %{statement: st}} = Envelope.unpack(env)
    Hotcode.JSON.decode!(st)
  end

  defp tar(bundle, statement_bytes, sigs) do
    tmp = Path.join(System.tmp_dir!(), "ar_#{System.unique_integer([:positive])}.hcp")

    files = [
      {~c"bundle.tgz", bundle},
      {~c"statement.json", statement_bytes},
      {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
    ]

    :ok = :erl_tar.create(String.to_charlist(tmp), files, [:compressed])
    File.read!(tmp) |> tap(fn _ -> File.rm(tmp) end)
  end

  # the same signatures, another statement: what a tamperer can produce
  defp swap_statement(env, fun) do
    {:ok, %{bundle: bundle, statement: st, signatures: sigs}} = Envelope.unpack(env)
    tar(bundle, st |> Hotcode.JSON.decode!() |> fun.() |> Hotcode.JSON.encode!(), sigs)
  end

  # a statement signed for real by alice, whatever it says
  defp signed_statement(map) do
    bytes = Hotcode.JSON.encode!(map)
    {pub, priv} = key(:alice)
    sig = :crypto.sign(:eddsa, :none, Envelope.signed_message(bytes), [priv, :ed25519])
    {:ok, %{bundle: bundle}} = Envelope.unpack(v2())
    tar(bundle, bytes, [%{"fp" => Trust.fingerprint(pub), "sig" => Base.encode64(sig)}])
  end

  defp auto!, do: Application.put_env(:hotcode, :convergence, mode: :auto)

  describe "the statement" do
    test "without the policy it is exactly what it was: no new field, and it verifies" do
      st = statement(v2())

      assert Map.keys(st) |> Enum.sort() ==
               ~w(accept_major audience base bundle_sha256 expires_at force issued_at requires
                  restart_apps seq type v version)

      # an envelope signed before this field existed
      assert {:ok, _, ctx} = Trust.verify(signed_statement(st))
      assert ctx.auto_rollback == nil
      assert {:ok, _} = Loader.deploy_binary(v2())
      assert Loader.status().head.auto_rollback == nil
    end

    test "with it, it is signed, verified and normalized" do
      env = v2(auto_rollback: [after_ms: 120_000, attempts: 2])
      assert statement(env)["auto_rollback"] == %{"after_ms" => 120_000, "attempts" => 2}
      assert {:ok, _, ctx} = Trust.verify(env)
      assert ctx.auto_rollback == %{after_ms: 120_000, attempts: 2}

      assert {:ok, _, %{auto_rollback: %{after_ms: 5_000, attempts: nil}}} =
               Trust.verify(v2(auto_rollback: [after_ms: 5_000]))
    end

    test "it is under the signature: changed, added or removed, the envelope no longer verifies" do
      with_policy = v2(auto_rollback: [after_ms: 120_000])

      for tampered <- [
            swap_statement(with_policy, &put_in(&1, ["auto_rollback", "after_ms"], 1_000)),
            swap_statement(with_policy, &Map.delete(&1, "auto_rollback")),
            swap_statement(v2(), &Map.put(&1, "auto_rollback", %{"after_ms" => 1_000}))
          ] do
        assert {:error, {:insufficient_signatures, %{valid: 0, required: 1}}} =
                 Trust.verify(tampered)
      end
    end

    test "a malformed policy is :bad_statement, even signed" do
      base = statement(v2())

      for bad <- [
            0,
            120_000,
            "120s",
            true,
            [120_000],
            %{},
            %{"after_ms" => 0},
            %{"after_ms" => 999},
            %{"after_ms" => -5_000},
            %{"after_ms" => 86_400_001},
            %{"after_ms" => "120000"},
            %{"after_ms" => 1.5e4},
            %{"after_ms" => 5_000, "attempts" => 0},
            %{"after_ms" => 5_000, "attempts" => 101},
            %{"after_ms" => 5_000, "attempts" => "2"},
            %{"after_ms" => 5_000, "scope" => "everything"}
          ] do
        env = signed_statement(Map.put(base, "auto_rollback", bad))
        assert {:error, :bad_statement} = Trust.verify(env), "accepted #{inspect(bad)}"
      end
    end
  end

  describe "what a co-signer sees" do
    defp shown(env) do
      {:ok, info} = Envelope.describe(env)

      capture_io(fn ->
        CLI.init([])
        CLI.show_info(info)
      end)
    end

    test "a highlighted line, only when the policy is there" do
      assert {:ok, %{auto_rollback: %{after_ms: 120_000, attempts: nil}}} =
               Envelope.describe(v2(auto_rollback: [after_ms: 120_000]))

      assert shown(v2(auto_rollback: [after_ms: 120_000])) =~
               "AUTO-ROLLBACK: undone cluster-wide if a reachable node has not progressed after 120 s"

      assert shown(v2(auto_rollback: [after_ms: 90_000, attempts: 3])) =~
               "after 90 s (or after 3 failed catch-up attempts)"

      assert {:ok, %{auto_rollback: nil}} = Envelope.describe(v2())
      refute shown(v2()) =~ "AUTO-ROLLBACK"
    end

    test "whatever an unverified envelope holds is shown as inert text" do
      evil =
        signed_statement(Map.put(statement(v2()), "auto_rollback", %{"after_ms" => "1\e[2K"}))

      out = shown(evil)
      assert out =~ "AUTO-ROLLBACK"
      refute out =~ "\e"
    end
  end

  describe "build flags" do
    defp run(fun) do
      me = self()

      err =
        capture_io(:stderr, fn ->
          send(me, {:result, catch_exit(fun.())})
        end)

      assert_received {:result, result}
      {result, err}
    end

    test "durations in seconds or minutes, with a floor and a ceiling" do
      assert CLI.parse_duration("120s") == {:ok, 120_000}
      assert CLI.parse_duration("5m") == {:ok, 300_000}
      assert CLI.parse_duration("10s") == {:ok, 10_000}
      assert CLI.parse_duration("1440m") == {:ok, 86_400_000}

      for bad <- ~w(0s 9s 1441m 86401s 120 2h -5s 1.5m s m 120S) ++ ["", " "] do
        assert {:error, _} = CLI.parse_duration(bad), "accepted #{inspect(bad)}"
      end
    end

    test "the options, and usage errors (exit 2) for anything else" do
      assert CLI.auto_rollback_opt([]) == nil

      assert CLI.auto_rollback_opt(auto_rollback_after: "2m") == [
               after_ms: 120_000,
               attempts: nil
             ]

      assert CLI.auto_rollback_opt(auto_rollback_after: "2m", auto_rollback_attempts: 3) == [
               after_ms: 120_000,
               attempts: 3
             ]

      CLI.init([])

      for bad <- [
            [auto_rollback_attempts: 3],
            [auto_rollback_after: "0s"],
            [auto_rollback_after: "forever"],
            [auto_rollback_after: "2m", auto_rollback_attempts: 0]
          ] do
        assert {{:shutdown, 2}, err} = run(fn -> CLI.auto_rollback_opt(bad) end)
        assert err =~ "auto-rollback"
      end
    end

    test "build and deploy take the flags, and refuse a bad policy before compiling or connecting" do
      for {task, extra} <- [
            {Mix.Tasks.Hotcode.Build, ~w(--out /nonexistent/patch.hcp)},
            {Mix.Tasks.Hotcode.Deploy, ~w(--key /nonexistent.key)}
          ] do
        argv = ~w(nobody@nowhere --auto-rollback-after 5s --auto-rollback-attempts 2) ++ extra
        assert {{:shutdown, 2}, err} = run(fn -> task.run(argv) end)
        # a known flag with a bad value, not an unknown flag
        assert err =~ "--auto-rollback-after: at least 10s"
      end
    end
  end

  describe "the stack entry and the loader's undo" do
    test "the entry keeps the policy, the signed seq and when it was applied here" do
      env = v2(auto_rollback: [after_ms: 60_000])
      {:ok, _, %{seq: seq}} = Trust.verify(env)
      before = System.monotonic_time(:millisecond)
      assert {:ok, _} = Loader.deploy_binary(env)

      assert %{
               version: "2",
               seq: ^seq,
               requires: [],
               auto_rollback: %{after_ms: 60_000, attempts: nil},
               applied_at: at,
               applied_at_wall: wall
             } = Loader.status().head

      assert at >= before
      assert abs(wall - System.os_time(:millisecond)) < 5_000
      assert Loader.status().required == []
    end

    test "an unsigned in-VM deploy cannot carry a policy" do
      Application.put_env(:hotcode, :unsafe_allow_unsigned, true)
      bundle = unpack!(bundle(:v2))
      assert {:ok, _} = Loader.deploy(bundle, store: false, auto_rollback: %{after_ms: 1_000})
      assert Loader.status().head.auto_rollback == nil
      auto!()
      assert {:error, :no_auto_rollback_policy} = Loader.auto_rollback("2", nil)
    end

    test "only in :auto mode, only with the policy, only the top, idempotent" do
      env = v2(auto_rollback: [after_ms: 60_000])
      assert {:ok, _} = Loader.deploy_binary(env)
      seq = Loader.status().head.seq

      # the default mode (:report) and :converge refuse
      assert {:error, :auto_rollback_disabled} = Loader.auto_rollback("2", seq)
      Application.put_env(:hotcode, :convergence, mode: :converge)
      assert {:error, :auto_rollback_disabled} = Loader.auto_rollback("2", seq)

      auto!()
      # another deploy of the same version (another statement) is not this one
      assert {:ok, :not_applied} = Loader.auto_rollback("2", seq - 1)
      assert Loader.status().version == "2"

      # (the release "1" here was loaded outside the loader, so the stack goes back to empty)
      assert {:ok, %{rolled_back: "2"}} = Loader.auto_rollback("2", seq)
      assert Loader.status().version == nil
      # already back: skipped, not an error
      assert {:ok, :not_applied} = Loader.auto_rollback("2", seq)
    end

    test "never without the policy, never while locked" do
      auto!()
      assert {:ok, _} = Loader.deploy_binary(v2())

      assert {:error, :no_auto_rollback_policy} =
               Loader.auto_rollback("2", Loader.status().head.seq)

      reset()
      load_release(:v1)
      assert {:ok, _} = Loader.deploy_binary(v2(auto_rollback: [after_ms: 60_000]))
      :ok = Hotcode.lock()
      assert {:error, :locked} = Loader.auto_rollback("2", Loader.status().head.seq)
      :ok = Hotcode.unlock()
      assert Loader.status().version == "2"
    end

    test "never a release that a newer applied release requires" do
      auto!()
      assert {:ok, _} = Loader.deploy_binary(v2(auto_rollback: [after_ms: 60_000]))
      seq = Loader.status().head.seq
      assert {:ok, _} = Loader.deploy_binary(v3(requires: ["2"]))
      assert Loader.status().required == ["2"]

      assert {:error, {:required_by, ["3"]}} = Loader.auto_rollback("2", seq)
      assert Loader.status().version == "3"
    end
  end

  describe "the deadman's decision, from a node's table" do
    # rows as the member table holds them; this node is ahead, `laggard` behind it
    defp row(version, opts) do
      %{
        status: Keyword.get(opts, :status, :up),
        version: version,
        releases: Keyword.get(opts, :releases, []),
        seen: 0,
        since: Keyword.get(opts, :since, -100_000),
        diverged_since: nil,
        head: Keyword.get(opts, :head),
        required: Keyword.get(opts, :required, [])
      }
    end

    @policy %{after_ms: 5_000, attempts: nil}
    @dm %{ref: nil, plan: nil, next_at: nil, done: MapSet.new(), disarmed_at: nil}

    defp me(opts \\ []) do
      head = %{
        version: "2",
        seq: 7,
        requires: [],
        auto_rollback: Keyword.get(opts, :policy, @policy),
        applied_at: Keyword.get(opts, :applied_at, -10_000),
        applied_at_wall: 0
      }

      {node(), row("2", releases: ["2", "1"], head: head)}
    end

    defp laggard, do: {:zz_laggard@host, row("1", releases: ["1"])}

    test "acts with everything in place" do
      assert {:act, %{version: "2", seq: 7, behind: [:zz_laggard@host], up: 2, known: 2}} =
               Members.deadman_plan([me(), laggard()], @dm, 0)
    end

    test "and not otherwise, saying why" do
      plan = &Members.deadman_plan(&1, Map.merge(@dm, &2), 0)
      down = fn n -> {n, row("1", status: :down)} end

      assert plan.([me(policy: nil), laggard()], %{}) == {:no, :policy}
      assert plan.([me(applied_at: -1_000), laggard()], %{}) == {:no, :deadline}
      assert plan.([me(), laggard(), down.(:x1@h), down.(:x2@h)], %{}) == {:no, :quorum}
      assert plan.([me()], %{}) == {:no, :lineage}
      assert plan.([me(), {:aa_first@host, elem(me(), 1)}, laggard()], %{}) == {:no, :coordinator}
      assert plan.([me(), laggard()], %{done: MapSet.new([{"2", 7}])}) == {:no, :done}
      assert plan.([me(), laggard()], %{disarmed_at: 0}) == {:no, :disarmed}

      assert plan.([me(), laggard(), {:y@h, row("3", status: :down, required: ["2"])}], %{}) ==
               {:no, :required_by}

      assert plan.([me(), laggard(), {:y@h, row("2", status: :down)}], %{}) ==
               {:no, :holder_unreachable}

      # a laggard whose release changed a moment ago is still moving
      moving = {:zz_laggard@host, row("1", releases: ["1"], since: -1_000)}
      assert plan.([me(), moving], %{}) == {:no, :progressing}

      # a fork: two releases, neither in the other's history
      fork = {:zz_fork@host, row("2-inner", releases: ["2-inner", "1"])}
      assert plan.([me(), fork, laggard()], %{}) == {:no, :lineage}
    end
  end
end
