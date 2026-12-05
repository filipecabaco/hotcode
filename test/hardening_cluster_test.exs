defmodule Hotcode.HardeningClusterTest do
  @moduledoc """
  Regression tests for the roll and spread findings of the security review: the drain before
  verification, the policy and the epoch a forged row reports, and the signed promote and resume.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Envelope, Guard, Loader, Rollout, Spread}
  alias Hotcode.Spread.{Plan, Policy}

  @session "Elixir.Demo.Session"
  @policy [canary: 1, soak_ms: 60_000, success: 0.99, halt_failures: 1, require_promote: true]

  setup_all do
    bundles()
    :ok
  end

  describe "X4: the drain before a roll" do
    setup do
      reset()
      trust!()
      Code.compiler_options(ignore_module_conflict: true)

      Code.compile_string(
        "defmodule Demo.HardLinger do\n def loop, do: receive(do: (:stop -> :ok))\nend"
      )

      pid = spawn(fn -> Demo.HardLinger.loop() end)
      Code.compile_string("defmodule Demo.HardLinger do\n def loop, do: :new\nend")
      assert map_size(Hotcode.Drain.lingering([Demo.HardLinger])) == 1

      on_exit(fn ->
        send(pid, :stop)
        Code.compiler_options(ignore_module_conflict: false)
        reset()
        untrust!()
      end)

      {:ok, md5: Base.encode16(Demo.HardLinger.module_info(:md5))}
    end

    test "an envelope no trusted key signed is refused before any wait", %{md5: md5} do
      junk = signed(:v2, %{@session => nil, "Elixir.Demo.HardLinger" => md5}, signers: [:mallory])

      {us, result} =
        :timer.tc(fn -> Rollout.deploy_cluster(junk, scope: :local, wait_for_old_code: 3_000) end)

      assert {:error, %{reason: {:insufficient_signatures, _}}} = result
      assert us < 1_500_000
    end

    test "a valid envelope still waits, without holding the roll lock", %{md5: md5} do
      env = signed(:v2, %{@session => nil, "Elixir.Demo.HardLinger" => md5})
      t0 = System.monotonic_time(:millisecond)

      task =
        Task.async(fn -> Rollout.deploy_cluster(env, scope: :local, wait_for_old_code: 1_500) end)

      Process.sleep(300)

      other = signed(:plain1, %{"Elixir.Demo.Plain" => nil, "Elixir.Demo.Plain.State" => nil})
      assert {:ok, _} = Rollout.deploy_cluster(other, scope: :local)

      Task.await(task, 10_000)
      assert System.monotonic_time(:millisecond) - t0 >= 1_500
    end
  end

  # -- X7: a forged row ----------------------------------------------------------------------

  defp row(version, policy, meta \\ nil) do
    %{
      status: :up,
      version: version,
      releases: if(version == "2", do: ["2", "1"], else: ["1"]),
      head:
        if(version == "2",
          do: %{version: "2", seq: 2, rollout: policy, auto_rollback: nil, applied_at: 0},
          else: %{version: "1", seq: 1, rollout: nil}
        ),
      required: [],
      metadata: %{"region" => "r"},
      spread: meta
    }
  end

  defp passed_canary do
    %{
      rel: {"2", 2},
      release: nil,
      role: :canary,
      stage: :passed,
      halted: nil,
      promote_signed: false,
      samples: [],
      soak_from: 0,
      busy: false,
      next_at: 0,
      undo_attempts: 0
    }
  end

  describe "X7: the policy and the epoch other nodes report" do
    test "rows that disagree about the policy of a release halt it; a forged one cannot widen it" do
      signed = Policy.normalize(Policy.field(@policy))

      forged = %{
        signed
        | require_promote: false,
          halt_failures: {:count, 100_000},
          max_unavailable_pct: 100
      }

      honest =
        {:canary, row("2", signed, %{version: "2", seq: 2, role: :canary, stage: :passed})}

      rows = [{:liar, row("2", forged)}, honest, {:p, row("1", nil)}]

      assert {:halt, {:policy_conflict, nodes}} = Plan.decide(:canary, rows, passed_canary(), 0)
      assert :liar in nodes
      assert %{halted: {:policy_conflict, _}} = Plan.summary(rows, Plan.release(rows), 0)

      # the deciding node's own row is the policy it uses
      assert %{policy: ^signed} = Plan.release(rows, :canary)

      # with honest rows only nothing changes: it waits for the signed promote
      assert Plan.decide(:canary, [honest, {:p, row("1", nil)}], passed_canary(), 0) == :idle
    end

    test "an epoch above the resume a node verified does not keep the release halted" do
      signed = Policy.normalize(Policy.field(@policy))

      liar =
        {:liar,
         row("1", nil, %{
           version: "2",
           seq: 2,
           role: :pending,
           stage: :halted,
           epoch: 9_999_999_999_999_999
         })}

      rows = [{:a, row("2", signed)}, liar]
      rel = Plan.release(rows)
      resumed_at = System.os_time(:millisecond)

      assert Plan.summary(rows, rel, resumed_at).halted == nil
      # before any resume, a halt said by a node counts, as before
      assert Plan.summary(rows, rel, 0).halted != nil
    end
  end

  # -- X8: signed promote and resume ---------------------------------------------------------------

  @doc false
  def forward_audit(_event, _measurements, meta, pid), do: send(pid, {:audit, meta})

  defp audit_events(fun) do
    id = {__MODULE__, make_ref()}
    :telemetry.attach(id, [:hotcode, :audit], &__MODULE__.forward_audit/4, self())

    try do
      capture_log(fun)
    after
      :telemetry.detach(id)
    end

    collect([])
  end

  defp collect(acc) do
    receive do
      {:audit, meta} -> collect([meta | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp resume_env(signer, opts \\ []) do
    Envelope.build_resume(
      audience: "test",
      version: Keyword.get(opts, :version, "2"),
      release_seq: Keyword.get(opts, :release_seq, 2),
      now: Keyword.get(opts, :now, System.os_time(:millisecond))
    )
    |> Envelope.sign(priv(signer))
  end

  defp promote_env(signer) do
    Envelope.build_promote(audience: "test", version: "2", release_seq: 2)
    |> Envelope.sign(priv(signer))
  end

  defp restart_spread do
    :ok = Supervisor.terminate_child(Hotcode.Supervisor, Hotcode.Spread)
    {:ok, _} = Supervisor.restart_child(Hotcode.Supervisor, Hotcode.Spread)
  end

  describe "X8: signed promotes and resumes" do
    setup do
      reset()
      trust!()

      on_exit(fn ->
        if Process.whereis(Spread) == nil,
          do: Supervisor.restart_child(Hotcode.Supervisor, Hotcode.Spread)

        restart_spread()
        reset()
        untrust!()
      end)
    end

    test "a refused resume or promote is audited and counts toward the lockout" do
      events =
        audit_events(fn ->
          for _ <- 1..3, do: assert({:error, _} = Spread.resume(resume_env(:mallory)))
          for _ <- 1..2, do: assert({:error, _} = Spread.promote(promote_env(:mallory)))
        end)

      rejected = for %{event: :rejected} = e <- events, do: e
      assert length(rejected) == 5
      assert {:error, {:locked_out, _}} = Guard.check()
      # and a locked-out node takes no resume, even a genuine one
      assert {:error, {:locked_out, _}} = Spread.resume(resume_env(:alice))
    end

    test "with the spread process down, a resume or a promote is a clean refusal" do
      :ok = Supervisor.terminate_child(Hotcode.Supervisor, Hotcode.Spread)
      assert {:error, :spread_not_running} = Spread.resume(resume_env(:alice))
      assert {:error, :spread_not_running} = Spread.promote(promote_env(:alice))
    end

    test "a node's part of a resume needs the release halted, and its counter survives a restart" do
      release = %{
        version: "2",
        seq: 2,
        policy: Policy.normalize(Policy.field(@policy)),
        auto_rollback: nil
      }

      set = fn halted ->
        :sys.replace_state(Spread, &%{&1 | rel: {"2", 2}, release: release, halted: halted})
      end

      env = resume_env(:alice)

      set.(nil)
      assert {:error, :not_halted} = Spread.resume_local(env)

      set.({:failures, 1, 1})
      assert {:ok, _} = Spread.resume_local(env)

      restart_spread()
      set.({:failures, 1, 1})
      assert {:error, {:replayed_or_stale, _}} = Spread.resume_local(env)
    end

    test "the spread's undo needs a rollout policy on the entry, as the spread only undoes those" do
      Application.put_env(:hotcode, :convergence, mode: :spread)
      on_exit(fn -> Application.delete_env(:hotcode, :convergence) end)

      env = signed(:v2, %{@session => nil}, auto_rollback: [after_ms: 1_000])
      assert {:ok, _} = Loader.deploy_binary(env)
      seq = Loader.status().head.seq

      assert {:error, :no_rollout_policy} = Loader.auto_rollback("2", seq)
      assert Loader.status().version == "2"
    end
  end
end
