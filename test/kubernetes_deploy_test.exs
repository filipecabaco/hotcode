defmodule Hotcode.KubernetesDeployTest do
  @moduledoc """
  What the commands do around a deploy to Kubernetes: wait for no rollout, leave a record that needs
  no write access to the workload, keep commits in order, and say when only part of a cluster changed.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Hotcode.Target.Kube

  @moduletag :tmp_dir

  # a kubectl that knows one ConfigMap (a file) and one workload (a file), and logs its arguments
  setup %{tmp_dir: dir} do
    fake = Path.join(dir, "kubectl")

    File.write!(fake, """
    #!/bin/sh
    echo "$*" >> "#{dir}/log"
    case "$3 $4" in
      "patch configmap")
        if [ -f "#{dir}/configmap" ]; then echo "$9" > "#{dir}/configmap"; echo patched
        else echo 'Error from server (NotFound): configmaps "web-hotcode-release" not found' >&2; exit 1; fi ;;
      "create configmap") echo "$*" > "#{dir}/configmap" ;;
      "get statefulset/web")
        if [ -f "#{dir}/workload" ]; then echo "Warning: an old API"; cat "#{dir}/workload"
        else echo "Error from server (Forbidden): no" >&2; exit 1; fi ;;
      *) echo "unexpected: $*" >&2; exit 1 ;;
    esac
    """)

    File.chmod!(fake, 0o755)
    System.put_env("HOTCODE_KUBECTL", fake)
    on_exit(fn -> System.delete_env("HOTCODE_KUBECTL") end)

    {:ok, target} = Kube.parse("k8s://shop/statefulset/web")
    {:ok, target: target, log: Path.join(dir, "log")}
  end

  defp workload(dir, status, opts \\ []) do
    File.write!(
      Path.join(dir, "workload"),
      Hotcode.JSON.encode!(%{
        metadata: %{generation: opts[:generation] || 1},
        spec: %{replicas: 3},
        status: Map.merge(%{observedGeneration: 1, replicas: 3}, status)
      })
    )
  end

  defp exit_of(fun) do
    me = self()
    err = capture_io(:stderr, fn -> send(me, {:exit, catch_exit(fun.())}) end)
    assert_received {:exit, {:shutdown, code}}
    {code, err}
  end

  describe "the record" do
    test "is a ConfigMap: created the first time, patched after", %{
      target: t,
      tmp_dir: dir,
      log: log
    } do
      assert Kube.record(t, "abc123") == :recorded
      assert File.read!(Path.join(dir, "configmap")) =~ "--from-literal=version=abc123"

      assert Kube.record(t, nil) == :recorded

      assert {:ok, %{"data" => %{"version" => "release", "workload" => "statefulset/web"}}} =
               dir |> Path.join("configmap") |> File.read!() |> Hotcode.JSON.decode()

      # nothing it runs could change the workload
      for line <- log |> File.read!() |> String.split("\n", trim: true),
          do: assert(line =~ ~r/^-n shop (patch|create) configmap web-hotcode-release /)
    end

    test "nothing for a single pod" do
      {:ok, pod} = Kube.parse("k8s://shop/pod/web-0")
      assert Kube.record(pod, "abc123") == :ok
      assert Kube.ready(pod) == :ok
    end
  end

  describe "an image rollout" do
    test "is over when every replica runs the latest template", %{target: t, tmp_dir: dir} do
      workload(dir, %{updatedReplicas: 3})
      assert Kube.ready(t) == :ok

      workload(dir, %{updatedReplicas: 1})
      assert {:error, "1 pods run the latest" <> _} = Kube.ready(t)

      # a Deployment that still has an old pod beside the new ones
      workload(dir, %{updatedReplicas: 3, replicas: 4})
      assert {:error, _} = Kube.ready(t)

      # absent: 0
      workload(dir, %{})
      assert {:error, _} = Kube.ready(t)

      # changed a moment ago: the controller has not looked yet
      workload(dir, %{updatedReplicas: 3}, generation: 2)
      assert {:error, "a new pod template was just applied"} = Kube.ready(t)
    end

    test "refuses a deploy (exit 4), unless --during-rollout", %{tmp_dir: dir} do
      workload(dir, %{updatedReplicas: 1})
      ready = fn opts -> Hotcode.CLI.platform_ready!("k8s://shop/statefulset/web", opts) end

      assert {4, err} = exit_of(fn -> ready.([]) end)
      assert err =~ "is rolling out another image"
      assert ready.(during_rollout: true) == :ok
    end

    test "that cannot be read only warns: the Role may not allow it" do
      err =
        capture_io(:stderr, fn ->
          assert Hotcode.CLI.platform_ready!("k8s://shop/statefulset/web", []) == :ok
        end)

      assert err =~ "Forbidden"
    end
  end

  describe "--forward-only" do
    setup %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(repo)
      git = &git(repo, &1)
      git.(["init", "-q", "-b", "main"])
      commit = fn -> git.(["commit", "-q", "--allow-empty", "-m", "x"]) && head(repo) end
      {:ok, repo: repo, old: commit.(), new: commit.()}
    end

    defp git(repo, args) do
      id = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
      {out, 0} = System.cmd("git", id ++ args, cd: repo, stderr_to_stdout: true)
      String.trim(out)
    end

    defp head(repo), do: git(repo, ["rev-parse", "--short=12", "HEAD"])

    defp forward(repo, remote),
      do: File.cd!(repo, fn -> Mix.Tasks.Hotcode.Build.forward_only!(remote) end)

    test "lets a newer commit follow an older one", %{repo: repo, old: old, new: new} do
      assert forward(repo, %{"commit" => old, "running" => nil}) == :ok
      assert forward(repo, %{"commit" => old, "running" => new}) == :ok
      assert forward(repo, %{"commit" => old, "running" => "a-name"}) == :ok
    end

    test "refuses a late job for an older commit", %{repo: repo, old: old, new: new} do
      git(repo, ["checkout", "-q", old])
      # the image is old enough; the hot patch on it is not
      remote = %{"commit" => old, "running" => new}
      assert {4, err} = exit_of(fn -> forward(repo, remote) end)
      assert err =~ "not an ancestor of HEAD"
    end

    test "refuses when nothing can be said about the order", %{repo: repo} do
      assert {4, err} = exit_of(fn -> forward(repo, %{"running" => "1"}) end)
      assert err =~ "names no commit"

      assert {4, err} = exit_of(fn -> forward(repo, %{"running" => "abcdef123456"}) end)
      assert err =~ "not in this clone"
    end
  end

  describe "part of a cluster" do
    alias Mix.Tasks.Hotcode.Rollback

    test "a rollback that some nodes refused has failed; one that all refused changed nothing" do
      kind = fn result -> Rollback.kind(result, Rollback.refused_nodes(result)) end

      assert kind.(%{a: {:ok, %{}}, b: {:error, :wrong_audience}}) == :failed
      assert kind.(%{a: {:error, :expired}, b: {:error, :expired}}) == :refused
      # no answer is not a no
      assert kind.(%{a: {:error, {:erpc, :timeout}}}) == :failed

      assert kind.(%{"nodes" => %{"a" => %{"ok" => false, "error" => "{:erpc, :timeout}"}}}) ==
               :failed

      assert kind.(%{"nodes" => %{"a" => %{"ok" => false, "error" => "expired"}}}) == :refused
    end

    test "the nodes that lack a patch another one runs" do
      node = fn history, releases -> %{"history" => history, "releases" => releases} end

      assert Hotcode.CLI.behind(%{
               "nodes" => %{
                 "a" => node.(["2", "1"], []),
                 "b" => node.(["1"], []),
                 # its image contains them
                 "c" => node.([], ["1", "2"]),
                 "d" => %{"ok" => false, "error" => "{:erpc, :timeout}"}
               }
             }) == [{"b", ["2"]}, {"d", :no_answer}]

      assert Hotcode.CLI.behind(%{a: %{history: ["1"], releases: []}}) == []
    end
  end
end
