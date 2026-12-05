defmodule Hotcode.HardeningBuildTest do
  @moduledoc """
  Regression tests for the build-side findings of the security review: the manifest given to
  `Hotcode.Patch` (Y4), the installer's `allowed_prefixes` (Y5), `mix hotcode.push` targets,
  `--targets-cmd` and `--rollback-file`, `mix hotcode.gen_key` (Y6), the pre-push hook and the
  skill's audit script (Y7).
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures
  import ExUnit.CaptureIO

  alias Hotcode.{Envelope, Patch}
  alias Mix.Tasks.Hotcode.Push

  setup_all do
    bundles()
    :ok
  end

  defp tmp_dir(tag) do
    dir = Path.join(System.tmp_dir!(), "hc_y_#{tag}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp exists?(name) do
    _ = String.to_existing_atom(name)
    true
  rescue
    ArgumentError -> false
  end

  # What a node that runs the beams in `key`'s directory would report.
  defp manifest_of(key, app, extra) do
    modules =
      for path <- Path.wildcard(Path.join(dir(key), "*.beam")), into: extra do
        {:ok, {mod, md5}} = :beam_lib.md5(File.read!(path))

        {Atom.to_string(mod),
         %{
           "md5" => Base.encode16(md5),
           "app" => app,
           "hash" => Hotcode.Hash.code(File.read!(path))
         }}
      end

    %{"modules" => modules, "apps" => %{app => "1"}}
  end

  # exits from Hotcode.CLI.fail/2 as {:shutdown, code}; returns {code, stderr}
  defp cli_exit(fun) do
    parent = self()

    err =
      capture_io(:stderr, fn ->
        send(parent, {:exit, catch_exit(fun.())})
      end)

    assert_received {:exit, {:shutdown, code}}
    {code, err}
  end

  describe "Y4: a hostile manifest" do
    test "removed names outside the policy create no atoms on the build machine" do
      names =
        for i <- 1..20_000,
            into: %{},
            do: {"Elixir.Plug.HcY#{i}", %{"md5" => "00", "app" => "demo"}}

      remote = manifest_of(:v1, "demo", names) |> Map.put("allowed_prefixes", ["Demo"])

      before = :erlang.system_info(:atom_count)
      assert {:ok, _, summary} = Patch.build(remote, [{:demo, dir(:v2)}], version: "x")
      assert :erlang.system_info(:atom_count) - before < 100
      refute exists?("Elixir.Plug.HcY1")
      assert summary.removed == []
      assert length(summary.skipped) == 20_000
    end

    test "removed names inside the policy are shipped as names, without atoms" do
      remote =
        manifest_of(:v1, "demo", %{"Elixir.Demo.HcYGone" => %{"md5" => "00", "app" => "demo"}})
        |> Map.put("allowed_prefixes", ["Demo"])

      assert {:ok, bin, %{removed: ["Elixir.Demo.HcYGone"]}} =
               Patch.build(remote, [{:demo, dir(:v2)}], version: "x")

      refute exists?("Elixir.Demo.HcYGone")
      assert {:ok, b} = Hotcode.Bundle.unpack(bin)
      assert b.removed_names == ["Elixir.Demo.HcYGone"]
    end

    test "the manifest's allowed_prefixes cannot widen the local policy" do
      remote = manifest_of(:v1, "demo", %{}) |> Map.put("allowed_prefixes", ["*"])
      dirs = [{:demo, dir(:v2)}, {:demo, dir(:plain1)}]

      assert {:ok, _, summary} =
               Patch.build(remote, dirs, version: "x", allowed_prefixes: ["Demo.Session"])

      assert summary.changed == ["Elixir.Demo.Session"]
      assert summary.skipped == ["Elixir.Demo.Plain", "Elixir.Demo.Plain.State"]

      # and it can still narrow it
      narrow = Map.put(remote, "allowed_prefixes", ["Demo.Plain"])

      assert {:ok, _, summary} =
               Patch.build(narrow, dirs, version: "x", allowed_prefixes: ["Demo"])

      assert summary.skipped == ["Elixir.Demo.Session"]
      assert summary.new == ["Elixir.Demo.Plain", "Elixir.Demo.Plain.State"]
    end
  end

  if Code.ensure_loaded?(Igniter) do
    describe "Y5: the installer's allowed_prefixes" do
      import Igniter.Test

      defp runtime(igniter),
        do:
          igniter.rewrite
          |> Rewrite.source!("config/runtime.exs")
          |> Rewrite.Source.get(:content)

      test "nested modules, examples in docs and dependency namespaces are not prefixes" do
        files = %{
          "lib/my_app.ex" => """
          defmodule MyApp do
            @moduledoc \"\"\"
            Example:

                defmodule Phoenix.Example do
                end
            \"\"\"
            defmodule Plug do
              def call(conn, _), do: conn
            end
          end
          """,
          "lib/my_app/plug_ext.ex" => """
          defmodule Plug.HcYExtension do
          end
          """,
          "lib/my_app_database/repo.ex" => "defmodule MyAppDatabase.Repo do\nend\n"
        }

        igniter =
          test_project(app_name: :my_app, files: files)
          |> Igniter.compose_task("hotcode.install", [])

        text = runtime(igniter)
        assert text =~ ~s|allowed_prefixes: ["MyApp", "MyAppDatabase"]|
        refute text =~ ~s|"Plug"|
        refute text =~ ~s|"Phoenix"|
        refute text =~ ~s|""|
        refute text =~ ~s|"Elixir"|
        assert Enum.any?(igniter.notices, &(&1 =~ ~s|allowed_prefixes includes "MyAppDatabase"|))
      end
    end
  end

  describe "Y6: mix hotcode.push" do
    test "--targets-cmd does not see the signing key or the cookie" do
      System.put_env("HOTCODE_KEY", "SECRETSECRET")
      System.put_env("HC_Y_SIGNER", "SECRETSECRET")
      System.put_env("HOTCODE_COOKIE", "SECRETSECRET")

      on_exit(fn ->
        for v <- ["HOTCODE_KEY", "HC_Y_SIGNER", "HOTCODE_COOKIE"], do: System.delete_env(v)
      end)

      cmd =
        ~S|case "$HOTCODE_KEY$HC_Y_SIGNER$HOTCODE_COOKIE" in *SECRET*) echo https://leaked.example:4747;; *) echo https://clean.example:4747;; esac|

      [t] = Push.targets!(targets_cmd: cmd, key: "env:HC_Y_SIGNER")
      assert t.url == "https://clean.example:4747"
    end

    test "one --target value is one target: a newline, a space or health= is refused" do
      for value <- [
            "https://a.example:4747\nhttps://b.example:4747",
            "https://a.example:4747 health=http://169.254.169.254/x",
            "https://a.example:4747,health=http://169.254.169.254/x",
            "https://a.example:4747,region",
            "https://a.example:4747\t",
            "https://a.example:4747\r"
          ] do
        assert {2, err} = cli_exit(fn -> Push.targets!(target: value) end)
        assert err =~ "--target"
      end

      assert [%{url: "https://a.example:4747", metadata: %{"region" => "eu", "tier" => "canary"}}] =
               Push.targets!(target: "https://a.example:4747,region=eu,tier=canary")
    end

    test "--canary-match: KEY=VALUE pairs, a repeated key matching any of its values" do
      assert [scope: :canary, canary_match: %{"tier" => ["canary", "edge"], "zone" => ["b"]}] =
               Push.scope_opts(
                 canary_match: "tier=canary",
                 canary_match: "zone=b",
                 canary_match: "tier=edge",
                 canary_match: "tier=canary"
               )

      assert [scope: :canary, canary: 2, canary_match: %{"zone" => ["b"]}] =
               Push.scope_opts(canary: 2, canary_match: "zone=b")

      for bad <- ["tier", "=edge", "tier=", String.duplicate("k", 65) <> "=v"] do
        assert {2, err} = cli_exit(fn -> Push.scope_opts(canary_match: bad) end)
        assert err =~ "--canary-match"
      end

      assert {2, err} = cli_exit(fn -> Push.scope_opts(local: true, canary_match: "a=b") end)
      assert err =~ "exclude each other"
    end

    test "--group-order needs --group-by; the fleet flags need a target list" do
      assert {2, err} = cli_exit(fn -> Push.fleet("envelope", group_order: "eu,us") end)
      assert err =~ "--group-order goes with --group-by"

      assert {2, err} =
               cli_exit(fn -> Push.run(["p.hcp", "https://a:4747", "--group-by", "zone"]) end)

      assert err =~ "--group-by"
    end

    test "--rollback-file is checked before anything is deployed" do
      dir = tmp_dir("push")
      key = Path.join(dir, "alice.key")
      File.write!(key, "hotcode-ed25519-private\n" <> Base.encode64(priv(:alice)) <> "\n")
      release = signed(:v2, %{"Elixir.Demo.Session" => md5(:v1, Demo.Session)})

      bad = [
        {"not a rollback",
         Envelope.build_promote(audience: "test", version: "2", release_seq: 1)},
        {"undoes \"9\"", Envelope.build_rollback(audience: "test", target_version: "9")},
        {"for audience \"other\"",
         Envelope.build_rollback(audience: "other", target_version: "2")},
        {"expires", Envelope.build_rollback(audience: "test", target_version: "2", ttl_ms: 1_000)}
      ]

      for {why, rb} <- bad do
        path = Path.join(dir, "rb.hcp")
        File.write!(path, rb)

        opts = [
          target: "https://127.0.0.1:1",
          key: key,
          rollback_file: path,
          soak: "5m"
        ]

        assert {2, err} = cli_exit(fn -> Push.fleet(release, opts) end)
        assert err =~ "--rollback-file", why
        assert err =~ why
      end
    end
  end

  describe "Y6: mix hotcode.gen_key" do
    test "an existing NAME.pub is not overwritten unless --force is given" do
      dir = tmp_dir("genkey")
      pub = Path.join(dir, "alice.pub")
      File.write!(pub, "someone else's key\n")

      assert {2, err} =
               cli_exit(fn ->
                 capture_io(fn -> Mix.Tasks.Hotcode.GenKey.run(["alice", "--dir", dir]) end)
               end)

      assert err =~ "alice.pub exists"
      assert File.read!(pub) == "someone else's key\n"
      refute File.exists?(Path.join(dir, "alice.key"))

      capture_io(fn -> Mix.Tasks.Hotcode.GenKey.run(["alice", "--dir", dir, "--force"]) end)
      refute File.read!(pub) == "someone else's key\n"
      assert File.exists?(Path.join(dir, "alice.key"))
    end
  end

  describe "Y7: the pre-push hook and the audit script" do
    test "the pre-push hook works in a directory made by mktemp, not a predictable name" do
      hook = File.read!(Path.expand("../.githooks/pre-push", __DIR__))
      assert hook =~ ~s|System.cmd("mktemp", ["-d"|
      refute hook =~ "unique_integer"
      refute hook =~ "mkdir_p"
    end

    test "the audit script does not follow a symlinked file and caps what it reads" do
      dir = tmp_dir("audit")
      outside = tmp_dir("audit_outside")
      File.mkdir_p!(Path.join(dir, "lib/fix"))
      File.write!(Path.join(dir, "mix.exs"), "defmodule Fix.MixProject do\nend\n")

      hazard = "defmodule Fix.Loop do\n  def start, do: spawn_link(fn -> :ok end)\nend\n"
      File.write!(Path.join(outside, "secret.ex"), hazard)
      :ok = File.ln_s(Path.join(outside, "secret.ex"), Path.join(dir, "lib/fix/linked.ex"))
      :ok = File.ln_s("/dev/zero", Path.join(dir, "lib/fix/zero.ex"))

      # a hazard past the per-file cap is not read
      big = String.duplicate("# filler line of a generated file\n", 70_000) <> hazard
      File.write!(Path.join(dir, "lib/fix/big.ex"), big)
      # and one in a normal file is
      File.write!(Path.join(dir, "lib/fix/plain.ex"), hazard)

      elixir = System.find_executable("elixir")
      script = Path.expand("../skills/hotcode/scripts/audit.exs", __DIR__)

      task =
        Task.async(fn -> System.cmd(elixir, [script, dir, "--json"], stderr_to_stdout: true) end)

      assert {:ok, {out, 0}} = Task.yield(task, 60_000)
      report = out |> String.split("\n", trim: true) |> List.last() |> Hotcode.JSON.decode!()
      files = report["findings"] |> Enum.map(& &1["file"]) |> Enum.uniq()

      assert "lib/fix/plain.ex" in files
      refute "lib/fix/linked.ex" in files
      refute "lib/fix/zero.ex" in files
      refute "lib/fix/big.ex" in files
    end
  end
end
