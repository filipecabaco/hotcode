defmodule Hotcode.FleetHTTPTest do
  @moduledoc """
  A fleet push against real, independent nodes: each a separate BEAM (not connected to the others)
  serving Hotcode's signed HTTP endpoint on its own port, as N releases behind a load balancer
  would. Through `Hotcode.Fleet` and through the real `push --targets` command.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.{Fleet, TestCluster}
  alias Hotcode.Fleet.Target

  @moduletag :cluster
  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  # n independent nodes, each serving HTTP on loopback; `env` per index as in TestCluster
  defp fleet(n, env \\ %{}) do
    for i <- 1..n do
      node = TestCluster.start_one(:"f#{i}", env: %{:"f#{i}" => Map.get(env, i, [])})
      port = Hotcode.E2E.free_port()
      {:ok, _} = TestCluster.call(node, Hotcode, :serve, [[port: port]])
      %{node: node, url: "http://127.0.0.1:#{port}"}
    end
  end

  defp version(%{node: n}), do: TestCluster.call(n, Hotcode.Loader, :status, []).version

  defp v2, do: signed(:v2, %{@session => md5(:v1, Demo.Session)})

  defp targets(nodes, regions \\ [nil]) do
    nodes
    |> Enum.with_index()
    |> Enum.map(fn {n, i} ->
      region = Enum.at(regions, rem(i, length(regions)))
      %Target{url: n.url, metadata: if(region, do: %{"region" => region}, else: %{})}
    end)
  end

  defp run(env, targets, opts \\ []) do
    Fleet.run(
      env,
      targets,
      Keyword.merge(
        [ctx: [key: priv(:alice)], rollback: {:keys, [priv(:alice)]}, max_parallel: 2],
        opts
      )
    )
  end

  test "four nodes with two regions in their metadata: canary, then the rest; a second run skips them all" do
    nodes = fleet(4)
    env = v2()

    assert {:ok, report} = run(env, targets(nodes, ["eu", "us"]), canary: 1, group_by: "region")
    assert report.counts == %{deployed: 4}
    assert Enum.map(nodes, &version/1) == ["2", "2", "2", "2"]

    # the canary is the first target of the first group
    assert [%{phase: :canary, metadata: %{"region" => "eu"}} | _] =
             Enum.sort_by(report.targets, &(&1.phase != :canary))

    assert {:ok, again} = run(env, targets(nodes, ["eu", "us"]))
    assert again.status == :no_changes
    assert again.counts == %{skipped: 4}
  end

  test "a node whose own health check fails: the push halts and undoes the nodes it changed" do
    # node 3 checks itself after the deploy and fails; it undoes its own deploy
    nodes = fleet(4, %{3 => [health_check: {Hotcode.Fixtures, :health, [{:error, :sick}]}]})

    assert {:error, :failed, report} = run(v2(), targets(nodes), canary: 1, max_parallel: 1)

    status = Map.new(report.targets, &{&1.target, &1.status})
    assert status[Enum.at(nodes, 0).url] == :rolled_back
    assert status[Enum.at(nodes, 1).url] == :rolled_back
    assert status[Enum.at(nodes, 2).url] == :failed
    assert status[Enum.at(nodes, 3).url] == :not_started
    assert report.halted == {:max_failures, 0}

    # every node is back on (or never left) the release it booted
    assert Enum.map(nodes, &version/1) == ["1", "1", "1", "1"]
  end

  test "an unreachable target fails the survey: nothing is deployed anywhere" do
    nodes = fleet(3)
    dead = %Target{url: "http://127.0.0.1:#{Hotcode.E2E.free_port()}"}

    assert {:error, :unreachable, report} = run(v2(), targets(nodes) ++ [dead])
    assert report.halted == {:survey, 1}
    assert Enum.map(nodes, &version/1) == ["1", "1", "1"]

    # tolerated: the others are deployed, and the push still reports the failure
    assert {:error, :failed, report} = run(v2(), targets(nodes) ++ [dead], max_failures: 1)
    assert report.counts == %{deployed: 3, failed: 1}
    assert Enum.map(nodes, &version/1) == ["2", "2", "2"]
  end

  describe "the command" do
    # runs `fun`, returns {exit, stdout, stderr}
    defp cli(fun) do
      me = self()

      err =
        capture_io(:stderr, fn ->
          out =
            capture_io(fn ->
              send(
                me,
                {:exit,
                 try(
                   do:
                     (
                       fun.()
                       :normal
                     ),
                   catch: (:exit, c -> c)
                 )}
              )
            end)

          send(me, {:out, out})
        end)

      assert_received {:exit, code}
      assert_received {:out, out}
      {code, out, err}
    end

    setup do
      dir = Path.join(System.tmp_dir!(), "hc_fleet_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      System.put_env("HC_FLEET_KEY", "hotcode-ed25519-private\n" <> Base.encode64(priv(:alice)))

      on_exit(fn ->
        File.rm_rf(dir)
        System.delete_env("HC_FLEET_KEY")
      end)

      {:ok, dir: dir}
    end

    test "push --targets FILE --json: exit 0, then a halt exits 5 with every target in the JSON",
         %{dir: dir} do
      nodes = fleet(3, %{2 => [health_check: {Hotcode.Fixtures, :health, [{:error, :sick}]}]})
      patch = Path.join(dir, "p.hcp")
      File.write!(patch, v2())
      list = Path.join(dir, "targets.txt")
      File.write!(list, "# fleet\n" <> Enum.map_join(nodes, "\n", &"#{&1.url} region=r1") <> "\n")

      {code, out, err} =
        cli(fn ->
          Mix.Tasks.Hotcode.Push.run([
            patch,
            "--targets",
            list,
            "--key",
            "env:HC_FLEET_KEY",
            "--json"
          ])
        end)

      assert {:shutdown, 5} = code
      assert err =~ "halted"

      assert %{"ok" => false, "error" => %{"kind" => "failed", "exit_code" => 5, "detail" => d}} =
               Hotcode.JSON.decode!(out)

      assert Enum.map(d["targets"], & &1["status"]) == ["rolled_back", "failed", "not_started"]
      assert Enum.map(nodes, &version/1) == ["1", "1", "1"]

      # the same envelope again is refused where it was applied and undone (each node keeps its
      # replay counter): exit 4, nothing changed
      [a, _, c] = nodes

      {code, _, _} =
        cli(fn ->
          Mix.Tasks.Hotcode.Push.run([patch, "--target", a.url, "--key", "env:HC_FLEET_KEY"])
        end)

      assert code == {:shutdown, 4}

      # a new build, without the sick node: deployed, exit 0 (`--target` and a command's output
      # combine)
      File.write!(patch, v2())

      {code, out, _} =
        cli(fn ->
          Mix.Tasks.Hotcode.Push.run([
            patch,
            "--target",
            a.url,
            "--targets-cmd",
            "echo #{c.url}",
            "--key",
            "env:HC_FLEET_KEY",
            "--max-parallel",
            "2",
            "--json"
          ])
        end)

      assert code == :normal

      assert %{"ok" => true, "status" => "deployed", "counts" => %{"deployed" => 2}} =
               Hotcode.JSON.decode!(out)

      assert version(a) == "2" and version(c) == "2"
    end

    test "status --targets: one line per node; exit 3 when one does not answer", %{dir: dir} do
      [a, b] = fleet(2)
      list = Path.join(dir, "t.txt")
      File.write!(list, "#{a.url} region=eu\n#{b.url} region=us\n")

      {code, out, _} =
        cli(fn ->
          Mix.Tasks.Hotcode.Status.run(["--targets", list, "--key", "env:HC_FLEET_KEY", "--json"])
        end)

      assert code == :normal

      assert %{
               "targets" => [
                 %{"metadata" => %{"region" => "eu"}, "version" => "1"},
                 %{"metadata" => %{"region" => "us"}}
               ]
             } =
               Hotcode.JSON.decode!(out)

      dead = "http://127.0.0.1:#{Hotcode.E2E.free_port()}"

      {code, _, err} =
        cli(fn ->
          Mix.Tasks.Hotcode.Status.run([
            "--target",
            a.url,
            "--target",
            dead,
            "--key",
            "env:HC_FLEET_KEY"
          ])
        end)

      assert code == {:shutdown, 3}
      assert err =~ dead
    end

    test "fleet flags without a fleet, and a fleet without a key, are usage errors", %{dir: dir} do
      patch = Path.join(dir, "p.hcp")
      File.write!(patch, v2())

      {code, _, err} =
        cli(fn ->
          Mix.Tasks.Hotcode.Push.run([patch, "http://127.0.0.1:1", "--max-parallel", "3"])
        end)

      assert code == {:shutdown, 2}
      assert err =~ "--targets"

      {code, _, err} =
        cli(fn -> Mix.Tasks.Hotcode.Push.run([patch, "--target", "http://127.0.0.1:1"]) end)

      assert code == {:shutdown, 2}
      assert err =~ "--key"

      {code, _, err} =
        cli(fn ->
          Mix.Tasks.Hotcode.Push.run([patch, "--target", "app@host", "--key", "env:HC_FLEET_KEY"])
        end)

      assert code == {:shutdown, 2}
      assert err =~ "http"
    end
  end
end
