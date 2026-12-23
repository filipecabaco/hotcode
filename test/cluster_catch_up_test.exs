defmodule Hotcode.ClusterCatchUpTest do
  @moduledoc """
  A node that joins, restarts or was away gets to the cluster's code, or is seen not to have:
  after the patch expired, from an image that contains it, when the roll was interrupted, and when
  a roll fails while it joins.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  alias Hotcode.Cluster.Members

  @moduletag :cluster
  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @key "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  defp v2(opts \\ []), do: signed(:v2, %{@key => md5(:v1, Demo.Session)}, opts)

  # a patch to other modules than v2's: it fits with or without v2
  defp plain(opts \\ []) do
    base = for {m, _} <- unpack!(bundle(:plain1)).modules, into: %{}, do: {Atom.to_string(m), nil}
    signed(:plain1, base, opts)
  end

  defp conf(opts),
    do: Keyword.merge([mode: :converge, after_ms: 500, interval_ms: 150, backoff_ms: 200], opts)

  defp env(names, opts \\ []) do
    for n <- names, into: %{}, do: {n, [convergence: conf(opts), readiness: [settle_ms: 0]]}
  end

  defp converge(node, opts),
    do: call(node, Application, :put_env, [:hotcode, :convergence, conf(opts)])

  defp vsn(node), do: call(node, Hotcode.Loader, :status, []).version
  defp history(node), do: call(node, Hotcode.Loader, :status, []).history
  defp report(node), do: call(node, Members, :report, [])
  defp lineage(node), do: call(node, Members, :lineage, [])
  defp ready?(node), do: call(node, Hotcode, :ready?, [])

  defp runs_v2?(node),
    do:
      call(node, Demo.Session, :module_info, [:md5]) |> Base.encode16() == md5(:v2, Demo.Session)

  defp events(dir, node, event) do
    case File.read(Path.join([dir, "#{node.name}", "audit.log"])) do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.map(&Hotcode.JSON.decode!/1)
        |> Enum.filter(&(&1["event"] == event))

      _ ->
        []
    end
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  defp meshed(nodes),
    do:
      wait_until(fn ->
        Enum.all?(nodes, &(length(call(&1, Members, :members, [])) == length(nodes)))
      end)

  # the node as an image built with v2's code boots it: that code, without the patch
  defp bake_v2(node) do
    %{binary: bin} = unpack!(bundle(:v2)).modules[Demo.Session]
    call(node, :code, :purge, [Demo.Session])
    {:module, _} = call(node, :code, :load_binary, [Demo.Session, ~c"image/session.beam", bin])
  end

  describe "a patch that has expired" do
    test "is still pulled from a peer it is live on", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], after_ms: 2_500))
      meshed([a, b])

      assert {:ok, _} = roll(a, v2(ttl_ms: 1_500), [a])
      Process.sleep(1_600)
      refute ready?(b)

      wait_until(fn -> vsn(b) == "2" end)
      assert runs_v2?(b)
      wait_until(fn -> ready?(b) end)
      assert events(dir, b, "rejected") == []
    end

    test "is not pulled once it was rolled back there", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], mode: :report))
      meshed([a, b])
      envelope = v2(ttl_ms: 500)
      assert {:ok, _} = roll(a, envelope, [a])
      row = [{a.node, ["2", "1"]}]
      assert {:ok, _} = call(a, Hotcode.Loader, :rollback, [])
      Process.sleep(600)

      # b still believes a runs it, and a's store still has the file
      File.write!(Path.join([dir, "a", "000009.hcp"]), envelope)
      File.rm(Path.join([dir, "a", "revoked"]))
      assert {:skip, {:undone, "2"}} = call(b, Members, :pull, [row, "2"])
      assert vsn(b) == "1"
    end

    test "is refused to everyone else: a deploy, and a name that is not the live statement" do
      [a] = start([:a])
      envelope = v2(ttl_ms: 1)
      Process.sleep(20)
      assert {:error, :expired} = call(a, Hotcode.Loader, :deploy_binary, [envelope])

      assert {:error, {:not_expected, _}} =
               call(a, Hotcode.Loader, :deploy_binary, [envelope, [live: {"2", 1}]])

      assert vsn(a) == "1"
    end
  end

  describe "an image that contains the patch" do
    test "counts as up to date without declaring it, and takes the next patch", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b]))
      meshed([a, b])
      converge(b, mode: :off)
      bake_v2(b)
      assert {:ok, _} = roll(a, v2(), [a])
      converge(b, after_ms: 60_000)

      wait_until(fn -> ready?(b) end)
      assert call(b, Hotcode.Cluster, :contained_releases, []) == ["2"]
      assert events(dir, b, "cluster_converge_attempt") == []

      # and a roll over both is a roll over the same code
      assert {:ok, _} = deploy(a, plain())
      assert vsn(a) == vsn(b)

      wait_until(fn ->
        lineage(a) |> Map.take([:state, :partial]) == %{state: :converged, partial: []}
      end)
    end

    test "does not count for a patch whose code it lacks", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], mode: :report))
      meshed([a, b])
      bake_v2(b)
      assert {:ok, _} = roll(a, v2(), [a])
      wait_until(fn -> call(b, Hotcode.Cluster, :contained_releases, []) == ["2"] end)

      # the same module, other code
      assert {:ok, _} = call(a, Hotcode.Loader, :rollback, [])
      assert {:ok, _} = roll(a, signed(:v2_inner, %{@key => md5(:v1, Demo.Session)}), [a])
      wait_until(fn -> length(events(dir, b, "cluster_code_contained")) == 1 end)
      Process.sleep(500)
      refute "2-inner" in call(b, Hotcode.Cluster, :contained_releases, [])
    end
  end

  describe "nodes on different code" do
    test "a roll is refused before anything is touched, unless told otherwise", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], mode: :report))
      meshed([a, b])
      assert {:ok, _} = roll(a, v2(), [a])

      assert {:error, %{stage: :plan, reason: {:nodes_differ, info}, rolled_back: []}} =
               deploy(a, plain())

      assert info.versions == %{a.node => "2", b.node => "1"}
      assert info.modules[b.node] == [@key]
      assert {vsn(a), vsn(b)} == {"2", "1"}

      assert {:ok, _} = deploy(a, plain(), allow_uneven: true)
    end

    test "a node on the latest release without an earlier one is seen, and is not ready", %{
      tmp_dir: dir
    } do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], mode: :report))
      meshed([a, b])
      assert {:ok, _} = roll(a, v2(), [a])
      assert {:ok, _} = deploy(a, plain(), allow_uneven: true)
      assert vsn(a) == vsn(b)
      assert "2" in history(a) and "2" not in history(b)

      for n <- [a, b], do: converge(n, [])
      wait_until(fn -> lineage(b).partial == [b.node] end)
      refute ready?(b)
      assert ready?(a)
      wait_until(fn -> events(dir, b, "cluster_release_missing") != [] end)
      assert [%{"missing" => missing}] = events(dir, b, "cluster_release_missing")
      assert missing =~ "#{b.node}"
      assert missing =~ ~s(["2"])
    end
  end

  describe "a roll that does not end well" do
    test "its coordinating node dies: the others notice and converge", %{tmp_dir: dir} do
      [a, b, c] = start([:a, :b, :c], store: dir, env: env([:a, :b, :c]))
      meshed([a, b, c])
      health = {Hotcode.Fixtures, :health_after, [4_000, :ok]}
      call(b, Application, :put_env, [:hotcode, :health_check, health])

      spawn(fn -> roll(a, v2(), [b, c]) end)
      wait_until(fn -> vsn(b) == "2" end)
      assert vsn(c) == "1"
      wait_until(fn -> report(c).rolling? end)

      Process.unlink(a.peer)
      stop(a)

      wait_until(fn -> vsn(c) == "2" end)
      assert [%{"coordinator" => who}] = events(dir, c, "cluster_roll_interrupted")
      assert who == "#{a.node}"
    end

    test "its coordinating process dies: the same, with the node still up", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b]))
      meshed([a, b])

      pid = call(a, Hotcode.Fixtures, :roll_hanging, [v2(), [a.node, b.node]])
      wait_until(fn -> report(b).rolling? end)
      call(a, Process, :exit, [pid, :kill])

      wait_until(fn -> not report(b).rolling? end)
      assert [_] = events(dir, b, "cluster_roll_interrupted")
    end

    test "a node that joins meanwhile does not take the release", %{tmp_dir: dir} do
      [a, b, c] = start([:a, :b, :c], store: dir, env: env([:a, :b, :c], after_ms: 300))
      meshed([a, b, c])
      health = {Hotcode.Fixtures, :health_after, [4_000, {:error, :bad}]}
      call(b, Application, :put_env, [:hotcode, :health_check, health])

      # c is not told about this roll, as a pod that has just started is not
      assert {:error, %{stage: :health}} = roll(a, v2(), [a, b])
      assert events(dir, c, "deployed") |> Enum.filter(&(&1["version"] == "2")) == []

      Process.sleep(1_500)
      assert Enum.map([a, b, c], &vsn/1) == ["1", "1", "1"]
    end

    test "a node that got the release during the roll is undone with the others", %{tmp_dir: dir} do
      [a, b, c] = start([:a, :b, :c], store: dir, env: env([:a, :b, :c], mode: :report))
      meshed([a, b, c])
      envelope = v2()

      health = {Hotcode.Fixtures, :deploy_elsewhere_then_fail, [c.node, envelope]}
      call(b, Application, :put_env, [:hotcode, :health_check, health])

      assert {:error, %{stage: :health, rolled_back: undone}} = roll(a, envelope, [a, b])

      assert undone |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               Enum.sort([a.node, b.node, c.node])

      assert Enum.map([a, b, c], &vsn/1) == ["1", "1", "1"]
    end

    test "a node that had the release before the roll keeps it", %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], mode: :report))
      meshed([a, b])
      envelope = v2()
      assert {:ok, _} = roll(a, envelope, [a])

      call(b, Application, :put_env, [
        :hotcode,
        :health_check,
        {Hotcode.Fixtures, :health, [{:error, :bad}]}
      ])

      assert {:error, %{stage: :health}} = roll(a, envelope, [b])
      assert {vsn(a), vsn(b)} == {"2", "1"}
    end
  end
end
