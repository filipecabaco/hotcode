defmodule Hotcode.SpreadMetadataTest do
  @moduledoc """
  A node's free-form metadata (`config :hotcode, metadata:`): how it is read and bounded, and
  how the spread's status counts nodes per group of a `group_by` key. Hotcode gives no key a
  meaning: "region", "tier" and "zone" below are labels like any other.
  """
  use ExUnit.Case, async: false

  alias Hotcode.Spread
  alias Hotcode.Spread.{Plan, Policy}

  setup do
    on_exit(fn ->
      Application.delete_env(:hotcode, :metadata)
      Application.delete_env(:hotcode, :metadata_cache)
    end)
  end

  defp metadata(value) do
    Application.put_env(:hotcode, :metadata, value)
    Spread.metadata()
  end

  def labels(extra), do: Map.merge(%{"from" => "mfa"}, extra)
  def crash, do: raise("boom")

  describe "Spread.metadata/0" do
    test "none: an empty map" do
      Application.delete_env(:hotcode, :metadata)
      assert Spread.metadata() == %{}
    end

    test "a map or a keyword list, keys and values turned into strings" do
      assert metadata(%{"region" => "eu-west-1", tier: :edge, az: 3, canary: true}) ==
               %{"region" => "eu-west-1", "tier" => "edge", "az" => "3", "canary" => "true"}

      assert metadata(region: "eu", zone: "b") == %{"region" => "eu", "zone" => "b"}
    end

    test "an MFA's answer is normalized and kept until it expires" do
      mfa = {__MODULE__, :ping, [self(), %{"zone" => "a", "bad]" => "x"}]}

      assert metadata(mfa) == %{"from" => "mfa", "zone" => "a"}
      assert_received :called
      assert Spread.metadata() == %{"from" => "mfa", "zone" => "a"}
      refute_received :called

      Hotcode.Spread.Metadata.expire()
      assert Spread.metadata() == %{"from" => "mfa", "zone" => "a"}
      assert_received :called
    end

    def ping(pid, extra) do
      send(pid, :called)
      labels(extra)
    end

    def flaky(agent) do
      Agent.get(agent, & &1) || raise "boom"
      %{"zone" => "a"}
    end

    test "an MFA that fails after answering keeps its last answer: the node does not change group" do
      {:ok, agent} = Agent.start_link(fn -> true end)
      mfa = {__MODULE__, :flaky, [agent]}

      assert metadata(mfa) == %{"zone" => "a"}

      Agent.update(agent, fn _ -> nil end)
      Hotcode.Spread.Metadata.expire()
      assert Spread.metadata() == %{"zone" => "a"}
    end

    test "pairs outside 1 to 64 bytes, or of other types, are dropped" do
      long = String.duplicate("v", 65)

      assert metadata(%{
               "" => "x",
               "k" => long,
               "ok" => "yes",
               "nil" => nil,
               "list" => ["a"],
               {:tuple} => "x"
             }) == %{"ok" => "yes"}

      assert metadata(%{String.duplicate("k", 64) => "v"}) == %{String.duplicate("k", 64) => "v"}
    end

    test "at most 32 pairs are kept" do
      many = for i <- 1..40, into: %{}, do: {"k#{String.pad_leading("#{i}", 2, "0")}", "v"}
      assert map_size(metadata(many)) == 32
    end

    test "anything else, or an MFA that raises, is no metadata rather than a crash" do
      assert metadata("eu-west-1") == %{}
      assert metadata(42) == %{}
      assert metadata({__MODULE__, :crash, []}) == %{}
    end

    def hang, do: Process.sleep(:infinity)

    test "an MFA that never answers does not block the caller" do
      {us, meta} = :timer.tc(fn -> metadata({__MODULE__, :hang, []}) end)
      assert meta == %{}
      assert us < 2_000_000
      refute_received _late
    end

    test "keys with a bracket are dropped: they would break the canary_match query" do
      assert metadata(%{"a]b" => "x", "[c" => "x", "ok" => "x[y]"}) == %{"ok" => "x[y]"}
    end
  end

  describe "metadata keys in policies and target lists" do
    test "a selector or group_by key with a bracket is not a valid policy" do
      refute Policy.selector?(%{"a]b" => "x"})
      assert Policy.selector?(%{"ab" => "x[y]"})

      base = %{"soak_ms" => 10_000, "success" => 1}
      refute Policy.valid?(Map.put(base, "spread", %{"group_by" => "re[gion"}))
      assert Policy.valid?(Map.put(base, "spread", %{"group_by" => "region"}))
    end

    test "a target's metadata key with a bracket is refused" do
      assert {:ok, "tier", "edge"} = Hotcode.Fleet.parse_pair("tier=edge")
      assert :error = Hotcode.Fleet.parse_pair("ti]er=edge")
      assert {:error, _} = Hotcode.Fleet.parse_target("https://h:4747 ti[er=edge")
    end

    test "a key or a health URL given twice in a target is refused" do
      assert {:error, msg} = Hotcode.Fleet.parse_target("https://h:4747 region=a region=b")
      assert msg =~ "twice"

      assert {:error, msg} =
               Hotcode.Fleet.parse_target("https://h:4747 health=https://h/a health=https://h/b")

      assert msg =~ "twice"
    end
  end

  describe "the status view, per group" do
    defp policy(spread) do
      Policy.normalize(%{"canary" => 1, "soak_ms" => 10_000, "success" => 1, "spread" => spread})
    end

    defp row(version, meta, policy, spread \\ nil) do
      head =
        if version == "2",
          do: %{version: "2", seq: 2, rollout: policy, auto_rollback: nil, applied_at: 0},
          else: %{version: "1", seq: 1, rollout: nil}

      %{
        status: :up,
        version: version,
        releases: if(version == "2", do: ["2", "1"], else: ["1"]),
        head: head,
        required: [],
        metadata: meta,
        spread: spread
      }
    end

    defp rows(p) do
      spreader = %{version: "2", seq: 2, role: :spreader, stage: :live}

      [
        {:a, row("2", %{"zone" => "a"}, p, spreader)},
        {:b, row("1", %{"zone" => "a"}, p)},
        {:c, row("1", %{"zone" => "b", "tier" => "edge"}, p)},
        {:d, row("1", %{}, p)}
      ]
    end

    test "with group_by, the roles counted per key=value, nodes without the key apart" do
      p = policy(%{"group_by" => "zone"})
      view = Spread.view(rows(p), %{})

      assert view.groups == %{
               "zone=a" => %{spreader: 1, pending: 1},
               "zone=b" => %{pending: 1},
               "zone unset" => %{pending: 1}
             }

      assert view.counts == %{spreader: 1, pending: 3}
    end

    test "without group_by there are no groups to show" do
      assert Spread.view(rows(policy(%{})), %{}).groups == %{}
    end

    test "the group of a row is its value for the key, :cluster without one" do
      grouped = policy(%{"group_by" => "tier"})
      edge = row("1", %{"tier" => "edge"}, grouped)
      bare = row("1", %{}, grouped)

      assert Plan.group_of(edge, grouped) == "edge"
      assert Plan.group_of(bare, grouped) == nil
      assert Plan.group_of(edge, policy(%{})) == :cluster
      assert Plan.metadata_of(%{}) == %{}
    end
  end
end
