defmodule Hotcode.ClusterConvergeTest do
  @moduledoc """
  `convergence: [mode: :converge]`: a node that is reachable but behind pulls the signed envelope
  of what it lacks from a peer's store and deploys it through its own loader, with its own
  verification; bounded, reported, and never across a fork, a roll or a partition.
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

  defp conf(opts),
    do:
      [mode: :converge, after_ms: 600, interval_ms: 150, attempts: 3, backoff_ms: 200]
      |> Keyword.merge(opts)

  # every node gets the same convergence settings, plus its own extra env
  defp env(names, opts, extra \\ %{}) do
    for n <- names,
        into: %{},
        do: {n, [convergence: conf(opts)] ++ Map.get(extra, n, [])}
  end

  defp vsn(node), do: call(node, Hotcode.Loader, :status, []).version
  defp report(node), do: call(node, Members, :report, [])

  defp seen(node),
    do: for(m <- call(node, Members, :members, []), into: %{}, do: {m.node, m.version})

  # the node's audit.log in its store directory, as maps
  defp audit(dir, node) do
    case File.read(Path.join([dir, "#{node.name}", "audit.log"])) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.map(&Hotcode.JSON.decode!/1)

      _ ->
        []
    end
  end

  defp events(dir, node, event), do: Enum.filter(audit(dir, node), &(&1["event"] == event))

  defp deployed(dir, node, version),
    do: Enum.filter(events(dir, node, "deployed"), &(&1["version"] == version))

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  defp meshed(nodes), do: wait_until(fn -> map_size(seen(hd(nodes))) == length(nodes) end)

  # the envelope with the same signed statement and another patch inside: what a peer could serve
  defp swap_patch(envelope, other_bundle) do
    {:ok, files} = Hotcode.Archive.extract(envelope)
    tmp = Path.join(System.tmp_dir!(), "hc_tampered_#{System.unique_integer([:positive])}.hcp")

    entries =
      for {name, bytes} <- files,
          do: {String.to_charlist(name), if(name == "bundle.tgz", do: other_bundle, else: bytes)}

    :ok = :erl_tar.create(String.to_charlist(tmp), entries, [:compressed])
    bytes = File.read!(tmp)
    File.rm!(tmp)
    bytes
  end

  describe "a node that missed a roll" do
    test "pulls the signed envelope from a peer's store and ends on the same release", %{
      tmp_dir: dir
    } do
      [a, b, c] = start([:a, :b, :c], store: dir, env: env([:a, :b, :c], []))
      meshed([a, b, c])

      # b and c are not targets: they never see this roll
      assert {:ok, _} = roll(a, v2(), [a])
      assert vsn(b) == "1"

      wait_until(fn -> vsn(b) == "2" and vsn(c) == "2" end)

      wait_until(fn ->
        not report(b).diverged? and seen(b) |> Map.values() |> Enum.uniq() == ["2"]
      end)

      for n <- [b, c] do
        assert %{state: :done, last_error: nil} = report(n).converge

        assert [%{"result" => "ok", "versions" => ["2"]} | _] =
                 events(dir, n, "cluster_converge_attempt")

        # verified and deployed by its own loader, and now in its own store
        assert [%{"version" => "2"}] = deployed(dir, n, "2")
        assert {:ok, [%{version: "2"}]} = call(n, Hotcode.Store, :stored, [])
      end

      # the node ahead never pulled anything
      assert events(dir, a, "cluster_converge_attempt") == []
      assert report(a).converge.state == :idle

      # it is the real v2 code that runs on b
      sock = connect_to(b)
      assert ask(sock, "inc") == "ok count=1 v2"
    end

    test "the pulled bytes are verified by the lagging node: a tampered envelope is refused", %{
      tmp_dir: dir
    } do
      [a, b] = start([:a, :b], store: dir, env: env([:a, :b], after_ms: 1_500))
      meshed([a, b])

      assert {:ok, _} = roll(a, v2(), [a])
      # what a's store now serves for "2": alice's signed statement, another patch inside
      [file] = Path.wildcard(Path.join([dir, "a", "*.hcp"]))
      File.write!(file, swap_patch(File.read!(file), bundle(:v2_nodown)))

      wait_until(fn -> report(b).converge.state == :failed end)
      assert %{attempts: 3, last_error: :bundle_hash_mismatch} = report(b).converge
      assert vsn(b) == "1"
      assert deployed(dir, b, "2") == []
    end

    test "a node that needs two signatures refuses a one-signature envelope; attempts are bounded",
         %{tmp_dir: dir} do
      [a, b] =
        start([:a, :b],
          store: dir,
          env: env([:a, :b], [], %{b: [threshold: 2]})
        )

      meshed([a, b])
      assert {:ok, _} = roll(a, v2(signers: [:alice]), [a])

      wait_until(fn -> report(b).converge.state == :failed end)

      assert %{attempts: 3, last_error: {:insufficient_signatures, %{valid: 1, required: 2}}} =
               report(b).converge

      # bounded: three attempts, then one alert, then nothing more
      Process.sleep(1_500)
      assert length(events(dir, b, "cluster_converge_attempt")) == 3
      assert [failed] = events(dir, b, "cluster_converge_failed")
      assert failed["reason"] =~ "insufficient_signatures"
      assert failed["attempts"] == 3
      assert vsn(b) == "1"
    end
  end

  test "expired: :refuse holds a catch-up to the deadline: refused at once, not retried", %{
    tmp_dir: dir
  } do
    [a, b] = start([:a, :b], store: dir, env: env([:a, :b], after_ms: 2_500, expired: :refuse))
    meshed([a, b])

    # the signers' deadline passes before b's grace does
    assert {:ok, _} = roll(a, v2(ttl_ms: 1_500), [a])

    wait_until(fn -> report(b).converge.state == :failed end)
    assert %{attempts: 1, last_error: :expired} = report(b).converge

    Process.sleep(1_000)

    assert [%{"reason" => ":expired", "attempts" => 1}] =
             events(dir, b, "cluster_converge_failed")

    assert length(events(dir, b, "cluster_converge_attempt")) == 1
    assert vsn(b) == "1"
  end

  test "report mode never pulls", %{tmp_dir: dir} do
    [a, b] = start([:a, :b], store: dir, env: env([:a, :b], mode: :report))
    meshed([a, b])

    assert {:ok, _} = roll(a, v2(), [a])
    wait_until(fn -> report(b).diverged? end)
    Process.sleep(1_500)

    assert vsn(b) == "1"
    assert %{state: :idle, attempts: 0} = report(b).converge
    assert events(dir, b, "cluster_converge_attempt") == []
  end

  test "forked histories: nothing is pulled, and it is reported", %{tmp_dir: dir} do
    [a, b, c] = start([:a, :b, :c], store: dir, env: env([:a, :b, :c], after_ms: 2_000))
    meshed([a, b, c])

    # two releases built on 1, neither in the other's history
    assert {:ok, _} = roll(a, v2(), [a])
    assert {:ok, _} = roll(b, signed(:v2_inner, %{@key => md5(:v1, Demo.Session)}), [b])

    wait_until(fn -> events(dir, c, "cluster_cannot_converge") != [] end)
    Process.sleep(1_500)

    assert {vsn(a), vsn(b), vsn(c)} == {"2", "2-inner", "1"}

    for n <- [a, b, c] do
      assert events(dir, n, "cluster_converge_attempt") == []
      assert report(n).converge.attempts == 0
    end

    assert [%{"heads" => heads}] = events(dir, c, "cluster_cannot_converge")
    assert Enum.sort(heads) == ["2", "2-inner"]
    assert %{state: :forked} = call(c, Members, :lineage, [])
  end

  test "not while a roll is in progress; it catches up once the roll has ended", %{tmp_dir: dir} do
    [a, b] = start([:a, :b], store: dir, env: env([:a, :b], []))
    meshed([a, b])
    nodes = [a.node, b.node]

    :ok = call(a, Members, :rolling, [nodes, true])
    assert {:ok, _} = roll(a, v2(), [a])

    # much longer than the grace and the backoff: b is behind, and waits
    Process.sleep(2_500)
    assert report(b).rolling?
    assert vsn(b) == "1"
    assert events(dir, b, "cluster_converge_attempt") == []

    :ok = call(a, Members, :rolling, [nodes, false])
    wait_until(fn -> vsn(b) == "2" end)
  end

  test "a node that cannot be reached is never a source, and never pulled for", %{tmp_dir: dir} do
    [a, b, c] = start([:a, :b, :c], store: dir, env: env([:a, :b, :c], after_ms: 1_500))
    meshed([a, b, c])

    assert {:ok, _} = roll(a, v2(), [a])
    wait_until(fn -> seen(b)[a.node] == "2" and seen(c)[a.node] == "2" end)

    # the only node ahead is cut off from both before their grace ends
    for x <- [b, c], do: call(x, Node, :disconnect, [a.node])
    call(a, Node, :disconnect, [b.node])
    call(a, Node, :disconnect, [c.node])

    wait_until(fn -> a.node in report(b).down and a.node in report(c).down end)
    Process.sleep(2_500)

    assert {vsn(b), vsn(c)} == {"1", "1"}

    for n <- [a, b, c] do
      assert events(dir, n, "cluster_converge_attempt") == []
    end

    # a sees two nodes it cannot reach: it is ahead of them and pushes nothing
    assert vsn(a) == "2"
    assert %{state: :idle, attempts: 0} = report(a).converge

    # healed: the same nodes catch up, so it was reachability that held them
    mesh([a, b, c])
    wait_until(fn -> vsn(b) == "2" and vsn(c) == "2" end)
  end
end
