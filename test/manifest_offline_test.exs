defmodule Hotcode.ManifestOfflineTest do
  @moduledoc """
  Building a patch without reaching a node: a manifest saved when the release was built
  (`mix hotcode.manifest`), a patch built against it (`mix hotcode.build --manifest`). The node
  still checks the patch against what it really runs.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.{Manifest, Patch, TestCluster}

  setup_all do
    bundles()
    :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "hc_manifest_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, tmp: dir}
  end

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

  defp last_json(out),
    do: out |> String.split("\n", trim: true) |> List.last() |> Hotcode.JSON.decode!()

  test "from_build/2 reports what a node running those beams reports" do
    m = Manifest.from_build([{:demo, dir(:v1)}], audience: "test", allowed_prefixes: ["Demo"])

    assert %{"source" => "build", "audience" => "test", "allowed_prefixes" => ["Demo"]} = m
    assert m["otp"] == System.otp_release()
    assert m["modules"]["Elixir.Demo.Session"]["md5"] == md5(:v1, Demo.Session)
    assert m["modules"]["Elixir.Demo.Session"]["app"] == "demo"

    assert m["modules"]["Elixir.Demo.Session"]["hash"] ==
             Hotcode.Hash.code(File.read!(Path.join(dir(:v1), "Elixir.Demo.Session.beam")))
  end

  test "a patch built against a saved manifest has the base the node runs" do
    m = Manifest.from_build([{:demo, dir(:v1)}], audience: "test")
    assert {:ok, _bin, summary} = Patch.build(m, [{:demo, dir(:v2)}], version: "2")
    assert summary.changed == ["Elixir.Demo.Session"]
    assert summary.base == %{"Elixir.Demo.Session" => md5(:v1, Demo.Session)}
  end

  describe "against a real node" do
    @describetag :cluster

    test "a node running the release accepts it; a node running something else refuses it" do
      [n] = TestCluster.start([:offline])
      m = Manifest.from_build([{:demo, dir(:v1)}], audience: "test")

      # the same compare, made by the node itself, agrees with the saved manifest
      live = TestCluster.call(n, Manifest, :local, [])

      assert live["modules"]["Elixir.Demo.Session"]["md5"] ==
               m["modules"]["Elixir.Demo.Session"]["md5"]

      build = fn manifest, key, version ->
        {:ok, bin, summary} = Patch.build(manifest, [{:demo, dir(key)}], version: version)

        Hotcode.Envelope.build(bin, audience: manifest["audience"], base: summary.base)
        |> Hotcode.Envelope.sign(priv(:alice))
      end

      # a stale manifest (it says v2 runs; the node runs v1): refused, nothing loaded
      stale = Manifest.from_build([{:demo, dir(:v2)}], audience: "test")

      assert {:error, {:base_mismatch, _}} =
               TestCluster.call(n, Hotcode.Loader, :deploy_binary, [build.(stale, :v3, "3")])

      assert TestCluster.call(n, Hotcode.Loader, :status, []).version == "1"

      # the right one
      assert {:ok, _} =
               TestCluster.call(n, Hotcode.Loader, :deploy_binary, [build.(m, :v2, "2")])

      assert TestCluster.call(n, Hotcode.Loader, :status, []).version == "2"
    end
  end

  describe "the commands" do
    test "mix hotcode.manifest, describe it, then build against it: nothing to deploy",
         %{tmp: tmp} do
      file = Path.join(tmp, "manifest.json")

      {code, out, _} =
        cli(fn ->
          Mix.Tasks.Hotcode.Manifest.run([
            "--out",
            file,
            "--audience",
            "staging",
            "--allowed-prefix",
            "Hotcode",
            "--json"
          ])
        end)

      assert code == :normal

      assert %{"status" => "written", "manifest" => %{"audience" => "staging", "modules" => n}} =
               last_json(out)

      assert n > 50
      {:ok, m} = Manifest.read(file)
      assert m["mix_env"] == "test"
      assert m["modules"]["Elixir.Hotcode.Loader"]["app"] == "hotcode"
      assert m["apps"]["hotcode"] == Mix.Project.config()[:version]

      {code, out, _} = cli(fn -> Mix.Tasks.Hotcode.Describe.run([file]) end)
      assert code == :normal
      assert out =~ "audience:    staging"
      assert out =~ "OTP #{System.otp_release()}"

      # this very build, against its own manifest: nothing differs
      {code, out, _} =
        cli(fn ->
          Mix.Tasks.Hotcode.Build.run([
            "--manifest",
            file,
            "--out",
            Path.join(tmp, "p.hcp"),
            "--json"
          ])
        end)

      assert code == :normal
      assert %{"ok" => true, "status" => "no_changes"} = last_json(out)
    end

    test "--release reads an assembled release, its version and its consolidated protocols",
         %{tmp: tmp} do
      rel = Path.join(tmp, "my_rel")
      ebin = Path.join(rel, "lib/demo-0.3.1/ebin")
      File.mkdir_p!(ebin)
      File.mkdir_p!(Path.join(rel, "releases/0.3.1/consolidated"))
      File.write!(Path.join(rel, "releases/start_erl.data"), "16.0 0.3.1\n")
      File.cp_r!(dir(:v1), ebin)

      File.write!(
        Path.join(ebin, "demo.app"),
        ~s|{application,demo,[{vsn,"0.3.1"},{modules,['Elixir.Demo.Session']}]}.\n|
      )

      file = Path.join(tmp, "m.json")

      {code, _, _} =
        cli(fn ->
          Mix.Tasks.Hotcode.Manifest.run([
            "--out",
            file,
            "--release",
            rel,
            "--audience",
            "prod"
          ])
        end)

      assert code == :normal
      {:ok, m} = Manifest.read(file)
      assert m["release"] == %{"name" => "my_rel", "version" => "0.3.1"}
      assert m["apps"] == %{"demo" => "0.3.1"}
      assert m["modules"]["Elixir.Demo.Session"]["md5"] == md5(:v1, Demo.Session)
    end

    test "usage errors: TARGET with --manifest, not a manifest, neither", %{tmp: tmp} do
      bad = Path.join(tmp, "bad.json")
      File.write!(bad, ~s({"hello": 1}))

      {code, _, err} =
        cli(fn ->
          Mix.Tasks.Hotcode.Build.run(["https://x:4747", "--manifest", bad, "--out", "p"])
        end)

      assert code == {:shutdown, 2}
      assert err =~ "not both"

      {code, _, err} =
        cli(fn ->
          Mix.Tasks.Hotcode.Build.run(["--manifest", bad, "--out", Path.join(tmp, "p")])
        end)

      assert code == {:shutdown, 2}
      assert err =~ "not a Hotcode manifest"

      {code, _, err} = cli(fn -> Mix.Tasks.Hotcode.Build.run(["--out", "p"]) end)
      assert code == {:shutdown, 2}
      assert err =~ "TARGET or --manifest"
    end
  end
end
