defmodule Hotcode.SpreadPolicyTest do
  @moduledoc """
  The signed rollout policy (`"rollout"` in a deploy statement) on one node: its shape, that it is
  under the signature, that an envelope without it is what it always was, what a co-signer is
  shown, the build flags, the stack entry that keeps it, the loader's checks for a pulled
  envelope, and the signed promote. The cluster behaviour is in `cluster_spread_test.exs` and the
  simulation in `spread_sim_test.exs`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.{CLI, Envelope, Loader, Trust}
  alias Hotcode.Spread.Policy

  @session "Elixir.Demo.Session"
  @policy [canary: 2, soak_ms: 60_000, success: 0.99, halt_failures: 3, max_unavailable_pct: 10]

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    trust!()

    for path <- Path.wildcard(Path.join(dir(:v1), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end

    on_exit(fn ->
      reset()
      untrust!()
    end)

    :ok
  end

  defp v2(opts \\ []), do: signed(:v2, %{@session => md5(:v1, Demo.Session)}, opts)

  defp statement(env) do
    {:ok, %{statement: st}} = Envelope.unpack(env)
    Hotcode.JSON.decode!(st)
  end

  defp tar(bundle, statement_bytes, sigs) do
    tmp = Path.join(System.tmp_dir!(), "sp_#{System.unique_integer([:positive])}.hcp")

    files = [
      {~c"bundle.tgz", bundle},
      {~c"statement.json", statement_bytes},
      {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
    ]

    :ok = :erl_tar.create(String.to_charlist(tmp), files, [:compressed])
    File.read!(tmp) |> tap(fn _ -> File.rm(tmp) end)
  end

  # the same signatures over another statement: what a tamperer can produce
  defp swap_statement(env, fun) do
    {:ok, %{bundle: bundle, statement: st, signatures: sigs}} = Envelope.unpack(env)
    tar(bundle, st |> Hotcode.JSON.decode!() |> fun.() |> Hotcode.JSON.encode!(), sigs)
  end

  # a statement really signed by alice, whatever it says
  defp signed_statement(map) do
    bytes = Hotcode.JSON.encode!(map)
    {pub, priv} = key(:alice)
    sig = :crypto.sign(:eddsa, :none, Envelope.signed_message(bytes), [priv, :ed25519])
    {:ok, %{bundle: bundle}} = Envelope.unpack(v2())
    tar(bundle, bytes, [%{"fp" => Trust.fingerprint(pub), "sig" => Base.encode64(sig)}])
  end

  describe "the shape" do
    test "valid policies, and their defaults" do
      assert Policy.valid?(%{"soak_ms" => 60_000, "success" => 0.99})

      assert %{
               canary: {:count, 1},
               min_canaries: 1,
               deadline_ms: 120_000,
               fanout: 4,
               max_unavailable_pct: 10,
               group_by: nil,
               order: :any,
               halt_failures: {:count, 1},
               require_promote: false
             } = Policy.normalize(%{"soak_ms" => 60_000, "success" => 0.99})

      # with group_by the groups go one after the other unless the policy says otherwise
      assert %{order: :group_by_group} =
               Policy.normalize(%{
                 "soak_ms" => 60_000,
                 "success" => 0.99,
                 "spread" => %{"group_by" => "region"}
               })

      p =
        Policy.normalize(%{
          "canary" => %{"match" => %{"region" => "eu-west-1", "tier" => ["a", "b"]}},
          "soak_ms" => 1_000,
          "success" => 1,
          "halt_failures" => "5%",
          "spread" => %{"order" => "any", "group_by" => "zone"}
        })

      assert p.canary == {:match, %{"region" => ["eu-west-1"], "tier" => ["a", "b"]}, :all}
      assert p.halt_failures == {:pct, 5}
      assert p.order == :any and p.group_by == "zone"

      p =
        Policy.normalize(%{
          "canary" => %{"match" => %{"tier" => "canary"}, "count" => 2},
          "soak_ms" => 1_000,
          "success" => 1
        })

      assert p.canary == {:match, %{"tier" => ["canary"]}, 2}
    end

    test "a metadata selector matches when every key matches one of its values" do
      m = Policy.normalize_match(%{"region" => ["eu", "us"], "tier" => "edge"})
      assert Policy.matches?(m, %{"region" => "eu", "tier" => "edge", "az" => "1"})
      assert Policy.matches?(m, %{"region" => "us", "tier" => "edge"})
      refute Policy.matches?(m, %{"region" => "ap", "tier" => "edge"})
      refute Policy.matches?(m, %{"region" => "eu"})
      refute Policy.matches?(m, nil)
    end

    test "anything else is refused" do
      base = %{"soak_ms" => 60_000, "success" => 0.99}

      for bad <- [
            Map.delete(base, "soak_ms"),
            Map.delete(base, "success"),
            Map.put(base, "soak_ms", 999),
            Map.put(base, "soak_ms", 86_400_001),
            Map.put(base, "success", 0),
            Map.put(base, "success", 1.5),
            Map.put(base, "success", "0.99"),
            Map.put(base, "deadline_ms", 59_999),
            Map.put(base, "canary", 0),
            Map.put(base, "canary", []),
            Map.put(base, "canary", ["eu-west-1"]),
            Map.put(base, "canary", "eu"),
            Map.put(base, "canary", %{"match" => %{}}),
            Map.put(base, "canary", %{"match" => %{"region" => ""}}),
            Map.put(base, "canary", %{"match" => %{"region" => []}}),
            Map.put(base, "canary", %{"match" => %{"region" => 1}}),
            Map.put(base, "canary", %{"match" => %{"region" => "eu"}, "count" => 0}),
            Map.put(base, "canary", %{"match" => %{"region" => "eu"}, "extra" => 1}),
            Map.put(base, "canary", %{"count" => 2}),
            Map.put(base, "min_canaries", 0),
            Map.put(base, "halt_failures", 0),
            Map.put(base, "halt_failures", "0%"),
            Map.put(base, "halt_failures", "101%"),
            Map.put(base, "halt_failures", "5"),
            Map.put(base, "require_promote", "yes"),
            Map.put(base, "spread", %{"fanout" => 0}),
            Map.put(base, "spread", %{"max_unavailable_pct" => 101}),
            Map.put(base, "spread", %{"order" => "random", "group_by" => "region"}),
            # an order with no group_by orders nothing: refused rather than ignored
            Map.put(base, "spread", %{"order" => "any"}),
            Map.put(base, "spread", %{"order" => "group_by_group"}),
            Map.put(base, "spread", %{"order" => "region_by_region"}),
            Map.put(base, "spread", %{"per_region" => true}),
            Map.put(base, "spread", %{"group_by" => ""}),
            Map.put(base, "spread", %{"group_by" => 1}),
            Map.put(base, "spread", %{"extra" => 1}),
            Map.put(base, "spread", []),
            Map.put(base, "anything", 1),
            "60s",
            [base]
          ] do
        refute Policy.valid?(bad), "accepted #{inspect(bad)}"
      end
    end

    test "limits" do
      p = Policy.normalize(%{"soak_ms" => 1_000, "success" => 1, "halt_failures" => "5%"})
      assert Policy.halt_limit(p, 200) == 10
      assert Policy.halt_limit(p, 3) == 1
      assert Policy.cap(p, 40) == 4
      assert Policy.cap(p, 5) == 1
    end
  end

  describe "under the signature" do
    test "absent: the statement is byte for byte what it was" do
      now = System.os_time(:millisecond)
      bundle = bundle(:v2)
      a = Envelope.build(bundle, audience: "test", now: now)
      b = Envelope.build(bundle, audience: "test", now: now, rollout: nil)
      {:ok, %{statement: sa}} = Envelope.unpack(a)
      {:ok, %{statement: sb}} = Envelope.unpack(b)
      assert sa == sb
      refute Map.has_key?(Hotcode.JSON.decode!(sa), "rollout")
      assert {:ok, _bundle, %{rollout: nil}} = Trust.verify(v2())
    end

    test "present: verified, normalized, and kept on the stack entry" do
      env = v2(rollout: @policy)
      assert %{"rollout" => %{"canary" => 2, "soak_ms" => 60_000}} = statement(env)
      assert {:ok, _bundle, %{rollout: %{canary: {:count, 2}, success: 0.99}}} = Trust.verify(env)

      assert {:ok, _} = Loader.deploy_binary(env)
      assert %{head: %{version: "2", rollout: %{halt_failures: {:count, 3}}}} = Loader.status()
    end

    test "adding, removing or changing it breaks the signatures" do
      with_policy = v2(rollout: @policy)
      without = v2()

      for env <- [
            swap_statement(
              without,
              &Map.put(&1, "rollout", %{"soak_ms" => 1_000, "success" => 0.5})
            ),
            swap_statement(with_policy, &Map.delete(&1, "rollout")),
            swap_statement(with_policy, &put_in(&1, ["rollout", "halt_failures"], 100_000)),
            swap_statement(with_policy, &put_in(&1, ["rollout", "require_promote"], false))
          ] do
        assert {:error, {:insufficient_signatures, _}} = Loader.deploy_binary(env)
      end

      assert Loader.status().version == nil
    end

    test "a signed policy of the wrong shape is a bad statement" do
      st = statement(v2()) |> Map.put("rollout", %{"soak_ms" => 10, "success" => 0.9})
      assert {:error, :bad_statement} = Loader.deploy_binary(signed_statement(st))
    end

    test "Envelope.build refuses to write an invalid policy" do
      assert_raise ArgumentError, fn -> v2(rollout: [soak_ms: 10, success: 0.9]) end
    end
  end

  describe "a pulled envelope (Hotcode.Spread)" do
    test "must carry a policy when the puller asks for one" do
      assert {:error, :no_rollout_policy} = Loader.deploy_binary(v2(), require_rollout: true)
      assert Loader.status().version == nil
      assert {:ok, _} = Loader.deploy_binary(v2(rollout: @policy), require_rollout: true)
    end

    test "must be the release the puller expects" do
      env = v2(rollout: @policy)
      seq = statement(env)["seq"]

      assert {:error, {:not_expected, %{expected: {"2", 1}, got: {"2", ^seq}}}} =
               Loader.deploy_binary(env, expect: {"2", 1}, require_rollout: true)

      assert Loader.status().version == nil
      assert {:ok, _} = Loader.deploy_binary(env, expect: {"2", seq}, require_rollout: true)
    end
  end

  describe "a retry armed by a resume" do
    test "only a statement this node rolled back itself after its health gate, once" do
      env = v2(rollout: @policy)
      seq = statement(env)["seq"]
      assert {:ok, _} = Loader.deploy_binary(env)

      # an ordinary rollback (a person, a roll, the deadman) does not make it retryable
      assert {:ok, _} = Loader.rollback(target_version: "2", target_seq: seq)
      assert {:error, :not_rolled_back_here} = Loader.allow_retry("2", seq)
      assert {:error, {:replayed_or_stale, _}} = Loader.deploy_binary(env, retry: {"2", seq})
    end

    test "after the spread's own rollback: armed once, for that statement only" do
      env = v2(rollout: @policy)
      seq = statement(env)["seq"]
      assert {:ok, _} = Loader.deploy_binary(env)
      assert {:ok, _} = Loader.rollback(target_version: "2", target_seq: seq, retryable: true)

      # not armed yet: replay protection as always
      assert {:error, {:replayed_or_stale, _}} = Loader.deploy_binary(env, retry: {"2", seq})
      # another statement cannot be armed
      assert {:error, :not_rolled_back_here} = Loader.allow_retry("2", seq + 1)

      assert :ok = Loader.allow_retry("2", seq)
      # armed for THAT statement: another one of the same version is still a replay
      other = v2(rollout: @policy, now: seq - 1_000)
      assert {:error, _} = Loader.deploy_binary(other, retry: {"2", seq})

      assert {:ok, _} = Loader.deploy_binary(env, retry: {"2", seq})
      assert Loader.status().version == "2"
      assert Loader.status().last_seq == seq

      # once: rolled back again (an ordinary rollback), it cannot come back with the same arming
      assert {:ok, _} = Loader.rollback(target_version: "2", target_seq: seq)
      assert {:error, {:replayed_or_stale, _}} = Loader.deploy_binary(env, retry: {"2", seq})
      assert {:error, :not_rolled_back_here} = Loader.allow_retry("2", seq)
    end
  end

  describe "the signed promote" do
    defp promote(opts \\ []) do
      Envelope.build_promote(
        audience: Keyword.get(opts, :audience, "test"),
        version: "2",
        release_seq: 123,
        now: Keyword.get(opts, :now, System.os_time(:millisecond))
      )
      |> then(fn env ->
        Enum.reduce(Keyword.get(opts, :signers, [:alice]), env, &Envelope.sign(&2, priv(&1)))
      end)
    end

    test "is verified like a deploy: threshold, audience, expiry" do
      assert {:ok, %{version: "2", release_seq: 123, signers: ["alice"]}} =
               Trust.verify_promote(promote())

      assert {:error, {:wrong_audience, "prod"}} = Trust.verify_promote(promote(audience: "prod"))

      assert {:error, :expired} =
               Trust.verify_promote(promote(now: System.os_time(:millisecond) - 3_600_000))

      trust!(threshold: 2)
      assert {:error, {:insufficient_signatures, _}} = Trust.verify_promote(promote())
      assert {:ok, _} = Trust.verify_promote(promote(signers: [:alice, :bob]))
    end

    test "is not a deploy and not a rollback" do
      assert {:error, :bad_statement} = Trust.verify(promote())
      assert {:error, :bad_statement} = Trust.verify_rollback(promote())

      assert_raise ArgumentError, fn ->
        Envelope.sign(tar(bundle(:v2), statement_bytes(), []), priv(:alice))
      end
    end

    test "a node that is not spreading that release refuses it" do
      assert {:error, {:not_current_release, _}} = Hotcode.Spread.promote(promote())
    end

    defp statement_bytes,
      do:
        Hotcode.JSON.encode!(%{
          "v" => 1,
          "type" => "promote",
          "audience" => "test",
          "version" => "2",
          "release_seq" => 1,
          "issued_at" => 1,
          "seq" => 1,
          "expires_at" => 2
        })
  end

  describe "the signed resume" do
    defp resume(opts \\ []) do
      Envelope.build_resume(
        audience: Keyword.get(opts, :audience, "test"),
        version: "2",
        release_seq: 123,
        now: Keyword.get(opts, :now, System.os_time(:millisecond))
      )
      |> then(fn env ->
        Enum.reduce(Keyword.get(opts, :signers, [:alice]), env, &Envelope.sign(&2, priv(&1)))
      end)
    end

    test "is verified like a deploy, and cannot be replayed" do
      env = resume()
      assert {:ok, %{version: "2", release_seq: 123, seq: seq}} = Trust.verify_resume(env)
      # each node passes the seq of the last resume it applied
      assert {:error, {:replayed_or_stale, ^seq}} = Trust.verify_resume(env, last_seq: seq)
      assert {:error, {:wrong_audience, "prod"}} = Trust.verify_resume(resume(audience: "prod"))

      assert {:error, :expired} =
               Trust.verify_resume(resume(now: System.os_time(:millisecond) - 3_600_000))

      assert {:error, {:insufficient_signatures, _}} =
               Trust.verify_resume(resume(signers: [:eve]))

      trust!(threshold: 2)
      assert {:error, {:insufficient_signatures, _}} = Trust.verify_resume(resume())
      assert {:ok, _} = Trust.verify_resume(resume(signers: [:alice, :bob]))
    end

    test "is neither a deploy, a rollback nor a promote, and is shown as a resume" do
      assert {:error, :bad_statement} = Trust.verify(resume())
      assert {:error, :bad_statement} = Trust.verify_promote(resume())
      {:ok, info} = Envelope.describe(resume())

      assert capture_io(fn -> CLI.show_info(info) end) =~
               "RESUMES:     the HALTED spread of release 2"
    end

    test "a node that is not spreading that release refuses it" do
      assert {:error, {:not_current_release, _}} = Hotcode.Spread.resume(resume())
    end
  end

  test "push_after_attempts: in the policy, signed, 1..100, default 3, and a build flag" do
    assert Policy.normalize(%{"soak_ms" => 1_000, "success" => 1}).push_after_attempts == 3

    refute Policy.valid?(%{
             "soak_ms" => 1_000,
             "success" => 1,
             "spread" => %{"push_after_attempts" => 0}
           })

    p = CLI.rollout_opt(rollout_soak: "60s", rollout_push_after: 5)
    assert Policy.field(p)["spread"] == %{"push_after_attempts" => 5}
  end

  describe "what a co-signer reads" do
    test "the ROLLOUT lines, and nothing when absent" do
      assert {:ok, info} = Envelope.describe(v2(rollout: @policy ++ [require_promote: true]))
      out = capture_io(fn -> CLI.show_info(info) end)
      assert out =~ "ROLLOUT:     the nodes spread this release among themselves"
      assert out =~ "2 canary node(s), soak 60 s, >= 99.0% healthy"
      assert out =~ "then waits for a SIGNED promote"
      assert out =~ "the whole cluster at once; <= 10% of the cluster upgrading at once"
      assert out =~ "halts at:  3 failed node(s)"

      {:ok, info} = Envelope.describe(v2())
      refute capture_io(fn -> CLI.show_info(info) end) =~ "ROLLOUT"
    end

    test "a malformed policy is shown as such, escaped" do
      st = statement(v2()) |> Map.put("rollout", %{"soak_ms" => "\e[2K", "success" => 1})
      {:ok, info} = Envelope.describe(signed_statement(st))
      out = capture_io(fn -> CLI.show_info(info) end)
      assert out =~ "(malformed)"
      refute out =~ "\e["
    end
  end

  describe "the build flags" do
    defp flags(opts, ttl \\ 900_000) do
      capture_io(:stderr, fn -> send(self(), {:r, catch_exit(CLI.rollout_opt(opts, ttl))}) end)
      receive do: ({:r, r} -> r)
    end

    test "make a policy" do
      p =
        CLI.rollout_opt(
          [
            rollout_canary: 2,
            rollout_soak: "60s",
            rollout_success: "0.99",
            rollout_max_unavailable: "10%",
            rollout_halt_failures: "5%",
            rollout_group_by: "region",
            rollout_order: "any",
            require_promote: true
          ],
          900_000
        )

      assert Policy.field(p) == %{
               "canary" => 2,
               "soak_ms" => 60_000,
               "success" => 0.99,
               "require_promote" => true,
               "spread" => %{
                 "max_unavailable_pct" => 10,
                 "group_by" => "region",
                 "order" => "any"
               },
               "halt_failures" => "5%"
             }

      p =
        CLI.rollout_opt(
          rollout_soak: "1m",
          rollout_canary: 1,
          rollout_canary_match: "region=eu-west-1",
          rollout_canary_match: "region=us-east-1",
          rollout_canary_match: "tier=canary",
          rollout_group_by: "region"
        )

      assert Policy.field(p) == %{
               "canary" => %{
                 "match" => %{"region" => ["eu-west-1", "us-east-1"], "tier" => ["canary"]},
                 "count" => 1
               },
               "soak_ms" => 60_000,
               "success" => 1.0,
               "spread" => %{"group_by" => "region"}
             }

      assert {:ok, info} = Envelope.describe(v2(rollout: p))
      out = capture_io(fn -> CLI.show_info(info) end)
      assert out =~ "1 canary node(s) with region=eu-west-1|us-east-1 and tier=canary"
      assert out =~ "one region group after the other; <= 10% of a region group upgrading"

      assert CLI.rollout_opt([]) == nil
    end

    test "refuse anything else with the usage code" do
      for opts <- [
            [rollout_canary: 2],
            [rollout_soak: "60s", rollout_canary: 0],
            [rollout_soak: "60s", rollout_canary_match: "region"],
            [rollout_soak: "60s", rollout_canary_match: "=eu"],
            [rollout_soak: "60s", rollout_group_by: ""],
            [rollout_soak: "60s", rollout_group_by: "re[gion]"],
            [rollout_soak: "60s", rollout_order: "any"],
            [rollout_soak: "60s", rollout_order: "region_by_region"],
            [rollout_soak: "5s"],
            [rollout_soak: "60s", rollout_success: "1.5"],
            [rollout_soak: "60s", rollout_max_unavailable: "0%"],
            [rollout_soak: "60s", rollout_halt_failures: "x"],
            [rollout_soak: "60s", rollout_order: "random"]
          ] do
        assert {:shutdown, 2} = flags(opts), "accepted #{inspect(opts)}"
      end
    end

    test "refuse an envelope that would expire before its canaries could promote" do
      # soak 10 m, deadline 20 m by default, the default ttl 15 m
      assert {:shutdown, 2} = flags([rollout_soak: "10m"], 900_000)
      assert [soak_ms: 600_000, success: 1.0] = CLI.rollout_opt([rollout_soak: "10m"], 3_600_000)
    end
  end
end
