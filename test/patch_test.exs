defmodule Hotcode.PatchTest do
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.Patch

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    on_exit(&reset/0)
    :ok
  end

  # What a node that runs the beams in `key`'s directory would report.
  defp manifest_of(key, app, extra \\ %{}) do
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

    %{
      "otp" => System.otp_release(),
      "elixir" => System.version(),
      "apps" => %{app => "1"},
      "modules" => modules
    }
  end

  describe "hashing" do
    test "the code digest is the same in another directory; the file digest is not" do
      src = File.read!("test/fixtures/plain/v1/plain.ex")

      beams =
        for name <- ["a", "deeper/b"] do
          dir = Path.join(System.tmp_dir!(), "hash_#{System.unique_integer([:positive])}/#{name}")
          File.mkdir_p!(dir)
          File.write!(Path.join(dir, "plain.ex"), src)
          out = Path.join(dir, "out")
          File.mkdir_p!(out)

          {_, 0} =
            System.cmd("elixirc", ["-o", out, Path.join(dir, "plain.ex")], stderr_to_stdout: true)

          File.read!(Path.join(out, "Elixir.Demo.Plain.beam"))
        end

      [a, b] = beams
      assert Hotcode.Hash.code(a) == Hotcode.Hash.code(b)
      # the whole file embeds its build path, which is exactly why it is not used for diffing
      assert Hotcode.Hash.file(a) != Hotcode.Hash.file(b)
      assert String.length(Hotcode.Hash.code(a)) == 64
    end

    test "@external_resource paths (absolute, per build directory) do not change the digest" do
      build = fn name ->
        dir = Path.join(System.tmp_dir!(), "ext_#{System.unique_integer([:positive])}_#{name}")
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "data.txt"), "x")

        File.write!(Path.join(dir, "m.ex"), """
        defmodule HashExt do
          @external_resource Path.join(__DIR__, "data.txt")
          def f, do: 1
        end
        """)

        {_, 0} =
          System.cmd("elixirc", ["-o", dir, Path.join(dir, "m.ex")], stderr_to_stdout: true)

        File.read!(Path.join(dir, "Elixir.HashExt.beam"))
      end

      a = build.("a")
      b = build.("bb")
      {:ok, {_, [attributes: attrs]}} = :beam_lib.chunks(a, [:attributes])
      assert Keyword.has_key?(attrs, :external_resource)
      assert Hotcode.Hash.code(a) == Hotcode.Hash.code(b)
    end

    test "a patch is diffed by code digest when the node reports one" do
      remote = manifest_of(:v1, "demo")
      # the node's digests came from a different build directory: md5 would also agree,
      # but a wrong digest must win over an equal md5
      key = "Elixir.Demo.Session"
      remote = put_in(remote, ["modules", key, "hash"], String.duplicate("0", 64))
      assert {:ok, _, %{changed: [^key]}} = Patch.build(remote, [{:demo, dir(:v1)}])
    end
  end

  describe "modules added by an earlier patch" do
    test "are attributed to their application, so a LATER patch can remove them" do
      # the node runs nothing of :demo yet; a first patch ADDS Demo.Session
      first = Map.put(Hotcode.Manifest.local(), "apps", %{"demo" => "1"})
      {:ok, bin, %{new: ["Elixir.Demo.Session"]}} = Patch.build(first, [{:demo, dir(:v1)}])
      {:ok, bundle} = Hotcode.Bundle.unpack(bin)
      assert bundle.apps == %{Demo.Session => "demo"}
      {:ok, _} = Hotcode.Loader.deploy(bundle)

      # it is not in any .app file, but the node remembers who owns it
      assert Hotcode.Loader.owners() == %{Demo.Session => "demo"}
      remote = Hotcode.Manifest.local()
      assert remote["modules"]["Elixir.Demo.Session"]["app"] == "demo"

      # a second build no longer has Demo.Session: that is a removal, not "unknown"
      remote = Map.update!(remote, "apps", &Map.put(&1, "demo", "1"))
      assert {:ok, bin2, %{removed: removed}} = Patch.build(remote, [{:demo, dir(:plain1)}])
      assert "Elixir.Demo.Session" in removed
      {:ok, _} = Hotcode.Loader.deploy(elem(Hotcode.Bundle.unpack(bin2), 1))
      assert Hotcode.Loader.owners()[Demo.Session] == nil

      # rolling that back restores both the code and who owns it
      {:ok, _} = Hotcode.Loader.rollback()
      assert Hotcode.Loader.owners()[Demo.Session] == "demo"
      assert :code.is_loaded(Demo.Session) != false
    end
  end

  describe "Patch.build/3" do
    test "ships only the modules whose beam changed" do
      assert {:ok, bin, summary} =
               Patch.build(manifest_of(:v1, "demo"), [{:demo, dir(:v2)}], version: "x")

      assert %{changed: ["Elixir.Demo.Session"], new: [], removed: [], version: "x"} = summary
      assert {:ok, %{modules: %{Demo.Session => _}}} = Hotcode.Bundle.unpack(bin)
    end

    test "an identical build is a no-op" do
      assert :no_changes = Patch.build(manifest_of(:v2, "demo"), [{:demo, dir(:v2)}])
    end

    test "new modules ship only for apps the node runs; vanished modules are removed" do
      remote =
        manifest_of(:v1, "demo", %{"Elixir.Demo.Gone" => %{"md5" => "00", "app" => "demo"}})

      dirs = [{:demo, dir(:v2)}, {:dev_tooling, dir(:plain1)}]

      assert {:ok, _, %{new: [], removed: ["Elixir.Demo.Gone"]}} = Patch.build(remote, dirs)

      running = put_in(remote, ["apps", "dev_tooling"], "1")

      assert {:ok, _, %{new: ["Elixir.Demo.Plain", "Elixir.Demo.Plain.State"]}} =
               Patch.build(running, dirs)
    end

    test "modules the node's policy would refuse are left out, and reported" do
      remote = manifest_of(:v1, "demo") |> Map.put("allowed_prefixes", ["Demo.Session"])
      dirs = [{:demo, dir(:v2)}, {:demo, dir(:plain1)}]
      assert {:ok, _, summary} = Patch.build(remote, dirs)
      assert summary.changed == ["Elixir.Demo.Session"]
      assert summary.skipped == ["Elixir.Demo.Plain", "Elixir.Demo.Plain.State"]
    end

    test "when only disallowed modules differ there is nothing to ship" do
      remote = manifest_of(:v1, "demo") |> Map.put("allowed_prefixes", ["Other"])
      assert {:no_changes, ["Elixir.Demo.Session"]} = Patch.build(remote, [{:demo, dir(:v2)}])
    end

    test "hotcode itself is never shipped" do
      assert :no_changes = Patch.build(manifest_of(:v1, "hotcode"), [{:hotcode, dir(:v2)}])
    end
  end

  describe "the build directories the mix tasks read" do
    # Found by examples/pulse: reading a consolidation path that no longer exists made every
    # patch ship the UNconsolidated protocols of allowed dependencies (Jason.Encoder,
    # Phoenix.Param), replacing the consolidated ones the node runs.
    test "include the consolidated protocols that `mix compile` really wrote" do
      # `mix test` compiled this project, protocols consolidated (the default)
      {:consolidated, dir} = List.keyfind(Hotcode.CLI.compile_dirs(), :consolidated, 0)
      assert File.exists?(Path.join(dir, "Elixir.Enumerable.beam"))
    end
  end
end
