defmodule Hotcode.RequiresTest do
  @moduledoc """
  `requires`: a release that depends on an earlier one being live. Single node here; the
  cluster-wide behaviour (every node asked first, the gate) is in `cluster_wire_test.exs`.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Envelope, Loader, Trust}

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    trust!()
    load_release(:v1)
    # answers are cached across tests otherwise (the cache is a named ETS table)
    :ets.delete_all_objects(Hotcode.Cluster)
    on_exit(fn -> reset() && untrust!() && :ets.delete_all_objects(Hotcode.Cluster) end)
    :ok
  end

  defp load_release(key) do
    for path <- Path.wildcard(Path.join(dir(key), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end
  end

  defp tar(bundle, statement, sigs) do
    tmp = Path.join(System.tmp_dir!(), "req_#{System.unique_integer([:positive])}.tgz")

    files = [
      {~c"bundle.tgz", bundle},
      {~c"statement.json", statement},
      {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
    ]

    :ok = :erl_tar.create(String.to_charlist(tmp), files, [:compressed])
    File.read!(tmp) |> tap(fn _ -> File.rm(tmp) end)
  end

  defp v2(opts \\ []), do: signed(:v2, %{@session => md5(:v1, Demo.Session)}, opts)

  defp v3_on_v2(opts),
    do: signed(:v3, %{@session => md5(:v2, Demo.Session)}, opts)

  test "a release with no requirements is unaffected" do
    assert {:ok, _} = Loader.deploy_binary(v2())
  end

  test "a requirement that is not applied refuses the deploy, and a preflight names it" do
    env = v2(requires: ["1.0.0"])

    assert {:error, {:requires_not_applied, ["1.0.0"]}} = Loader.deploy_binary(env)
    assert {:error, {:requires_not_applied, ["1.0.0"]}} = Loader.preflight_binary(env)
    assert Loader.status().version != "2"
  end

  test "a requirement that IS applied lets the next release through" do
    assert {:ok, _} = Loader.deploy_binary(v2())
    # the fixture bundles carry versions "2" and "3"
    assert {:ok, _} = Loader.deploy_binary(v3_on_v2(requires: ["2"]))
  end

  test "a requirement that was rolled back is no longer applied" do
    assert {:ok, _} = Loader.deploy_binary(v2())
    assert {:ok, _} = Loader.rollback()

    # (built on the code the node runs NOW, which is v1 again)
    env = signed(:v3, %{@session => md5(:v1, Demo.Session)}, requires: ["2"])
    assert {:error, {:requires_not_applied, ["2"]}} = Loader.deploy_binary(env)
  end

  test "a requirement is met by a release lower in the stack, not only by the current one" do
    assert {:ok, _} = Loader.deploy_binary(v2())
    assert {:ok, _} = Loader.deploy_binary(v3_on_v2([]))

    assert Loader.status().version == "3"
    assert Hotcode.Cluster.applied?("2", fresh: true)
    assert Hotcode.Cluster.applied?("3", fresh: true)
    refute Hotcode.Cluster.applied?("9", fresh: true)
  end

  test "a dry run (plan) refuses an unmet requirement too" do
    assert {:error, {:requires_not_applied, ["1.0.0"]}} =
             Loader.plan_binary(v2(requires: ["1.0.0"]))
  end

  test "every requirement must hold, and the error lists the ones that do not" do
    assert {:ok, _} = Loader.deploy_binary(v2())

    assert {:error, {:requires_not_applied, ["9", "10"]}} =
             Loader.deploy_binary(v3_on_v2(requires: ["2", "9", "10"]))
  end

  test "the requirement is part of what the signers sign: it cannot be stripped" do
    env = v2(requires: ["9"])
    {:ok, info} = Envelope.describe(env)
    assert info.requires == ["9"]

    # rewrite the statement without the requirement but keep the signature
    {:ok, %{bundle: bundle, statement: st, signatures: sigs}} = Envelope.unpack(env)
    stripped = st |> Hotcode.JSON.decode!() |> Map.put("requires", []) |> Hotcode.JSON.encode!()
    forged = tar(bundle, stripped, sigs)

    assert {:error, {:insufficient_signatures, _}} = Trust.verify(forged)
    assert {:error, {:requires_not_applied, _}} = Loader.deploy_binary(env)
  end

  test "a malformed requirement is a bad statement" do
    env = v2()
    {:ok, %{bundle: bundle, statement: st}} = Envelope.unpack(env)
    bad = st |> Hotcode.JSON.decode!() |> Map.put("requires", [1, 2]) |> Hotcode.JSON.encode!()

    # signed by a trusted key, so only the shape check can refuse it
    forged = bundle |> tar(bad, []) |> Envelope.sign(priv(:alice))
    assert {:error, :bad_statement} = Loader.deploy_binary(forged)
  end

  describe "preflight" do
    test "accepts what a deploy would accept and changes nothing" do
      env = v2()
      assert {:ok, plan} = Loader.preflight_binary(env)
      assert plan.changed == [Demo.Session]
      assert Loader.status().version != "2"
      # nothing consumed: the real deploy still works
      assert {:ok, _} = Loader.deploy_binary(env)
    end

    test "enforces the threshold, which a plan does not" do
      trust!(threshold: 2)
      one = v2()
      assert {:ok, _} = Loader.plan_binary(one)
      assert {:error, {:insufficient_signatures, _}} = Loader.preflight_binary(one)
      assert {:ok, _} = Loader.preflight_binary(v2(signers: [:alice, :bob]))
    end

    test "refuses a replayed envelope, which a plan does not" do
      env = v2()
      assert {:ok, _} = Loader.deploy_binary(env)
      assert {:ok, _} = Loader.rollback()
      assert {:ok, _} = Loader.plan_binary(env)
      assert {:error, {:replayed_or_stale, _}} = Loader.preflight_binary(env)
    end

    test "refuses what the analyzer blocks unless the signers forced it" do
      {:ok, _} = Loader.deploy_binary(signed(:onload, %{"Elixir.Demo.WithOnLoad" => nil}))
      base = %{"Elixir.Demo.WithOnLoad" => md5(:onload, Demo.WithOnLoad)}

      assert {:error, {:blocked, [%{code: :on_load}]}} =
               Loader.preflight_binary(signed(:onload2, base))

      assert {:ok, _} = Loader.preflight_binary(signed(:onload2, base, force: true))
    end
  end

  describe "Hotcode.Cluster on one node" do
    test "applied? is true for a release that is live here, false otherwise, and never cached stale" do
      assert {:ok, _} = Loader.deploy_binary(v2())
      assert Hotcode.Cluster.applied?("2", fresh: true)
      refute Hotcode.Cluster.applied?("3", fresh: true)

      assert {:ok, _} = Loader.rollback()
      refute Hotcode.Cluster.applied?("2", fresh: true)
    end

    test "a node listed in expected_nodes that does not answer closes the gate" do
      assert {:ok, _} = Loader.deploy_binary(v2())
      assert Hotcode.Cluster.applied?("2", fresh: true)

      Application.put_env(:hotcode, :expected_nodes, [:"nobody@127.0.0.1"])
      on_exit(fn -> Application.delete_env(:hotcode, :expected_nodes) end)
      refute Hotcode.Cluster.applied?("2", fresh: true)
    end

    test "answers come from a cache for cluster_cache_ms" do
      Application.put_env(:hotcode, :cluster_cache_ms, 60_000)
      on_exit(fn -> Application.delete_env(:hotcode, :cluster_cache_ms) end)

      refute Hotcode.Cluster.applied?("2")
      assert {:ok, _} = Loader.deploy_binary(v2())
      # still the cached answer
      refute Hotcode.Cluster.applied?("2")
      assert Hotcode.Cluster.applied?("2", fresh: true)
      assert Hotcode.Cluster.applied?("2")
    end
  end

  describe "releases the image already contains (config :hotcode, releases)" do
    setup do
      on_exit(fn -> Application.delete_env(:hotcode, :releases) end)
    end

    test "a declared release satisfies requires and the gate, and status reports it" do
      env = v2(requires: ["r1"])
      assert {:error, {:requires_not_applied, ["r1"]}} = Loader.preflight_binary(env)
      refute Hotcode.Cluster.applied?("r1", fresh: true)

      Application.put_env(:hotcode, :releases, ["r1"])
      assert Loader.status().releases == ["r1"]
      assert Hotcode.Cluster.applied?("r1", fresh: true)
      assert {:ok, _} = Loader.deploy_binary(env)
    end

    test "a hot patch that was rolled back is not counted, whatever else is declared" do
      Application.put_env(:hotcode, :releases, ["r1"])
      assert {:ok, _} = Loader.deploy_binary(v2())
      assert {:ok, _} = Loader.rollback()

      refute "2" in Loader.status().history
      refute Hotcode.Cluster.applied?("2", fresh: true)
      assert Hotcode.Cluster.applied?("r1", fresh: true)

      env = signed(:v3, %{@session => md5(:v1, Demo.Session)}, requires: ["2"])
      assert {:error, {:requires_not_applied, ["2"]}} = Loader.deploy_binary(env)
    end
  end
end
