defmodule Hotcode.ReadinessTest do
  @moduledoc """
  `Hotcode.ready?/0` (and `plug Hotcode.Probes`): a node behind its cluster is not ready until
  convergence has caught it up; once ready, it stays ready.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  @moduletag :cluster
  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @key "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  defp v2, do: signed(:v2, %{@key => md5(:v1, Demo.Session)})

  # every node converges; `after_ms` decides how long a lagging node waits before it pulls
  defp env(names, after_ms, settle_ms \\ 0, mode \\ :converge) do
    for n <- names,
        into: %{},
        do:
          {n,
           [
             convergence: [mode: mode, after_ms: after_ms, interval_ms: 150, backoff_ms: 200],
             readiness: [settle_ms: settle_ms]
           ]}
  end

  defp vsn(node), do: call(node, Hotcode.Loader, :status, []).version
  defp ready?(node), do: call(node, Hotcode, :ready?, [])
  defp reason(node), do: call(node, Hotcode.Readiness, :reason, [])

  defp probe(node) do
    conn = Plug.Test.conn(:get, "/readyz")

    %{status: status, resp_body: body} =
      call(node, Hotcode.Probes, :call, [conn, %{live: "/healthz", ready: "/readyz"}])

    {status, body}
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  defp meshed(nodes),
    do:
      wait_until(fn ->
        length(call(hd(nodes), Hotcode.Cluster.Members, :members, [])) == length(nodes)
      end)

  test "a node behind its cluster is not ready until it has pulled what it lacks", %{tmp_dir: dir} do
    [a, b] = start([:a, :b], store: dir, env: env([:a, :b], 3_000))
    meshed([a, b])

    # b has not been asked yet: no latch. a moves ahead, b does not take part in the roll
    assert {:ok, _} = roll(a, v2(), [a])
    wait_until(fn -> reason(b) == :behind end)

    refute ready?(b)
    assert probe(b) == {503, "not ready: behind"}

    # convergence pulls v2 after `after_ms`; then b is ready, and the probe says so
    wait_until(fn -> vsn(b) == "2" end)
    wait_until(fn -> ready?(b) end)
    assert probe(b) == {200, "ready"}
    assert ready?(a)
  end

  test "an image that declares the head release is not behind it: ready, and nothing pulled",
       %{tmp_dir: dir} do
    # b's image was baked from a tree that contains release 2 (config :hotcode, releases: ["2"]):
    # it runs that code cold, with no hot patch, and its replay counter would refuse the envelope
    env = env([:a, :b], 300)
    env = Map.update!(env, :b, &(&1 ++ [releases: ["2"]]))
    [a, b] = start([:a, :b], store: dir, env: env)
    meshed([a, b])
    # a baked pod runs its image with no hot patch on top (the test cluster boots one: undo it)
    assert {:ok, _} = call(b, Hotcode.Loader, :rollback, [])
    assert vsn(b) == nil

    assert {:ok, _} = roll(a, v2(), [a])
    wait_until(fn -> call(b, Hotcode.Cluster.Members, :lineage, []).head == "2" end)

    # well past after_ms: a lagging node would have pulled by now
    Process.sleep(1_500)
    assert ready?(b)
    assert call(b, Hotcode.Cluster.Members, :report, []).converge.state == :idle
    assert vsn(b) == nil
  end

  test "once ready, a node stays ready while its peers move on", %{tmp_dir: dir} do
    # no pull for a long while: b stays behind for the whole test
    [a, b] = start([:a, :b], store: dir, env: env([:a, :b], 600_000))
    meshed([a, b])
    assert ready?(b)

    assert {:ok, _} = roll(a, v2(), [a])
    wait_until(fn -> call(b, Hotcode.Cluster.Members, :lineage, []).behind == [b.node] end)

    # serving nodes are never taken out of their Service by what a peer does
    assert ready?(b)
    assert reason(b) == :ready
  end

  test "not ready while settling, then ready when level with its peers", %{tmp_dir: dir} do
    [a] = start([:a], store: dir, env: env([:a], 600_000, 600_000))
    refute ready?(a)
    assert reason(a) == :settling
    assert probe(a) == {503, "not ready: settling"}

    call(a, Application, :put_env, [:hotcode, :readiness, [settle_ms: 0]])
    assert ready?(a)
  end

  test "without convergence that catches up, a node is always ready", %{tmp_dir: dir} do
    [a, b] = start([:a, :b], store: dir, env: env([:a, :b], 600_000, 600_000, :report))
    meshed([a, b])
    assert {:ok, _} = roll(a, v2(), [a])

    # b is behind and nothing would ever catch it up: waiting would be waiting forever
    assert ready?(b)
    assert reason(b) == :not_catching_up
  end
end
