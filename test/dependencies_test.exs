defmodule Hotcode.DependenciesTest do
  use ExUnit.Case, async: true

  alias Hotcode.{Dependencies, Patch}

  @moduletag :tmp_dir

  # one application of a build: its .app file and a module of each name
  defp app(tmp, name, vsn, modules, props \\ []) do
    dir = Path.join(tmp, "#{name}/ebin")
    File.mkdir_p!(dir)

    for mod <- modules do
      {:module, mod, bin, _} =
        Module.create(mod, quote(do: def(v, do: unquote(vsn))), Macro.Env.location(__ENV__))

      File.write!(Path.join(dir, "#{mod}.beam"), bin)
      :code.purge(mod)
      :code.delete(mod)
    end

    spec = {:application, name, [vsn: String.to_charlist(vsn)] ++ props}
    File.write!(Path.join(dir, "#{name}.app"), :io_lib.format("~p.~n", [spec]))
    {name, dir}
  end

  defp node_runs(apps, modules) do
    %{
      "apps" => apps,
      "modules" =>
        Map.new(modules, fn {mod, app} ->
          {Atom.to_string(mod), %{"md5" => "OLD", "app" => app}}
        end)
    }
  end

  test "a new application the running ones need refuses the build", %{tmp_dir: tmp} do
    dirs = [
      app(tmp, :dt_web, "1", [DtWeb.A], applications: [:kernel, :dt_new]),
      app(tmp, :dt_new, "1.0.0", [DtNew.A]),
      # lying in _build but needed by nothing: not reported
      app(tmp, :dt_tooling, "1.0.0", [DtTooling.A])
    ]

    node = node_runs(%{"dt_web" => "1", "kernel" => "10"}, [{DtWeb.A, "dt_web"}])

    assert {:error, {:dependencies, [%{app: "dt_new", status: :new, to: "1.0.0"}]}} =
             Patch.build(node, dirs, version: "x")

    assert {:ok, _, %{changed: ["Elixir.DtWeb.A"], dependencies: [%{status: :kept}]}} =
             Patch.build(node, dirs, version: "x", keep: ["dt_new"])
  end

  test "against a manifest of a build, an application outside the build is not judged", %{
    tmp_dir: tmp
  } do
    dirs = [app(tmp, :dt_otp, "1", [DtOtp.A], applications: [:kernel])]
    node = node_runs(%{"dt_otp" => "1"}, [{DtOtp.A, "dt_otp"}])

    assert {:ok, _, %{dependencies: []}} =
             Patch.build(Map.put(node, "source", "build"), dirs, version: "x")

    assert {:error, {:dependencies, [%{app: "kernel", status: :new, to: nil}]}} =
             Patch.build(node, dirs, version: "x")
  end

  test "an optional application is not required", %{tmp_dir: tmp} do
    props = [applications: [:dt_opt], optional_applications: [:dt_opt]]
    dirs = [app(tmp, :dt_host, "1", [DtHost.A], props)]
    node = node_runs(%{"dt_host" => "1"}, [{DtHost.A, "dt_host"}])

    assert {:ok, _, %{dependencies: []}} = Patch.build(node, dirs, version: "x")
  end

  test "a version change that cannot ship whole refuses the build", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_dep, "1.1.0", [DtDep.A, DtDepExtra])]
    node = node_runs(%{"dt_dep" => "1.0.0"}, [{DtDep.A, "dt_dep"}, {DtDepExtra, "dt_dep"}])
    opts = [version: "x", allowed_prefixes: ["DtDep"]]

    assert {:error, {:dependencies, [%{status: :partial, skipped: ["Elixir.DtDepExtra"]}]}} =
             Patch.build(node, dirs, opts)

    # kept: nothing of it ships, not the allowed module either
    assert :no_changes = Patch.build(node, dirs, opts ++ [keep: ["dt_dep"]])

    # the project's own application reports what it leaves out, as before
    assert {:ok, _, %{skipped: ["Elixir.DtDepExtra"], dependencies: [%{status: :ships}]}} =
             Patch.build(node, dirs, opts ++ [own: ["dt_dep"]])

    assert {:ok, _, %{dependencies: [%{status: :ships, shipped: 2, from: "1.0.0"}]}} =
             Patch.build(node, dirs, version: "x")
  end

  test "a Mix task left out does not make an update partial", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_lib, "1.1.0", [DtLib.A, Mix.Tasks.DtLib])]
    node = node_runs(%{"dt_lib" => "1.0.0"}, [{DtLib.A, "dt_lib"}, {Mix.Tasks.DtLib, "dt_lib"}])

    assert {:ok, _, %{skipped: ["Elixir.Mix.Tasks.DtLib"], dependencies: [%{status: :ships}]}} =
             Patch.build(node, dirs, version: "x", allowed_prefixes: ["DtLib"])
  end

  test "modules that differ without a version change stay informational", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_same, "1.0.0", [DtSame.A, DtSameExtra])]
    node = node_runs(%{"dt_same" => "1.0.0"}, [{DtSame.A, "dt_same"}, {DtSameExtra, "dt_same"}])

    assert {:ok, _, %{skipped: ["Elixir.DtSameExtra"], dependencies: []}} =
             Patch.build(node, dirs, version: "x", allowed_prefixes: ["DtSame"])
  end

  test "the same version refuses too when digests prove that only half of the change ships", %{
    tmp_dir: tmp
  } do
    dirs = [app(tmp, :dt_git, "1.0.0", [DtGit.A, DtGitExtra])]

    node =
      %{"dt_git" => "1.0.0"}
      |> node_runs([{DtGit.A, "dt_git"}, {DtGitExtra, "dt_git"}])
      |> update_in(["modules"], fn mods ->
        Map.new(mods, fn {name, entry} -> {name, Map.put(entry, "hash", "OLD")} end)
      end)

    opts = [version: "x", allowed_prefixes: ["DtGit"]]

    assert {:error, {:dependencies, [%{status: :partial, from: "1.0.0", to: "1.0.0"} = entry]}} =
             Patch.build(node, dirs, opts)

    assert Dependencies.describe(entry) =~ "1.0.0 (same version): BLOCKED"
    assert :no_changes = Patch.build(node, dirs, opts ++ [keep: ["dt_git"]])

    # nothing of it may ship: the node keeps the old version whole
    assert {:no_changes, [_, _]} =
             Patch.build(node, dirs, version: "x", allowed_prefixes: ["DtOther"])
  end

  test "adding an application that is not in the build is refused, not claimed", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_inets, "1", [DtInets.A], applications: [:kernel, :inets])]
    node = node_runs(%{"dt_inets" => "1", "kernel" => "10"}, [{DtInets.A, "dt_inets"}])

    assert {:error, {:dependencies, [%{app: "inets", status: :new} = entry]}} =
             Patch.build(node, dirs, version: "x", add: ["inets"])

    assert Dependencies.describe(entry) =~ "not in your build"

    # a misspelled name is refused as well
    assert {:error, {:dependencies, [%{app: "becon"}, %{app: "inets", status: :new}]}} =
             Patch.build(node, dirs, version: "x", add: ["becon"])
  end

  test "an added application no .app file asks for ships as an application", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_main, "1", [DtMain.A]), app(tmp, :dt_side, "1.0.0", [DtSide.A])]
    node = node_runs(%{"dt_main" => "1"}, [{DtMain.A, "dt_main"}])

    assert {:ok, _, %{new_apps: ["dt_side"], dependencies: [%{status: :adds, shipped: 1}]}} =
             Patch.build(node, dirs, version: "x", add: ["dt_side"])
  end

  test "a removed dependency is reported, and nothing of it is unloaded", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_app, "2", [DtApp.A]), app(tmp, :dt_gone, "1.0.0", [])]
    apps = %{"dt_app" => "2", "dt_gone" => "1.0.0", "kernel" => "10", "mix" => "1"}
    node = node_runs(apps, [{DtApp.A, "dt_app"}])

    # still in _build, no longer in mix.exs
    assert {:ok, _, %{removed: [], dependencies: [%{app: "dt_gone", status: :gone} = entry]}} =
             Patch.build(node, dirs, version: "x", project: ["dt_app"])

    assert Dependencies.describe(entry) =~ "NOT removed"

    # a clean _build, and no list of the project's applications
    assert {:ok, _, %{removed: [], dependencies: [%{app: "dt_gone", status: :gone}]}} =
             Patch.build(node, [hd(dirs)], version: "x")
  end

  test "a removed dependency takes along what only it needed", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_top, "2", [DtTop.A], applications: [:dt_shared])]
    dirs = [app(tmp, :dt_shared, "1.0.0", []) | dirs]
    apps = %{"dt_top" => "2", "dt_old" => "1.0.0", "dt_sub" => "1.0.0", "dt_shared" => "1.0.0"}

    node =
      apps
      |> node_runs([{DtTop.A, "dt_top"}])
      |> Map.put("requires", %{
        "dt_top" => ["kernel", "dt_old"],
        "dt_old" => ["dt_sub", "dt_shared"]
      })

    opts = [version: "x", own: ["dt_top"], project: ["dt_top", "dt_shared"]]

    assert {:ok, _, %{dependencies: [old, sub]}} = Patch.build(node, dirs, opts)
    assert %{app: "dt_old", status: :gone, by: []} = old
    assert %{app: "dt_sub", status: :gone, by: ["dt_old"]} = sub
    assert Dependencies.describe(sub) =~ "(only dt_old needed it)"

    # mix.exs still has it, for another environment: a wrong MIX_ENV, not a removal
    assert {:ok, _, %{dependencies: [%{status: :other_env} = old, %{status: :other_env}]}} =
             Patch.build(node, dirs, opts ++ [elsewhere: ["dt_top", "dt_old"]])

    assert Dependencies.describe(old) =~ "MIX_ENV"
  end

  test "a dependency that stays does not vouch for what it no longer needs", %{tmp_dir: tmp} do
    dirs = [app(tmp, :dt_stay, "2", [DtStay.A])]

    node =
      %{"dt_stay" => "2", "dt_dropped" => "1.0.0"}
      |> node_runs([{DtStay.A, "dt_stay"}])
      |> Map.put("requires", %{"dt_stay" => ["dt_dropped"]})

    assert {:ok, _, %{dependencies: [%{app: "dt_dropped", status: :gone, by: []}]}} =
             Patch.build(node, dirs, version: "x", project: ["dt_stay"], elsewhere: ["dt_stay"])
  end

  test "only a new application of the build can be added", %{tmp_dir: tmp} do
    dirs = [
      app(tmp, :dt_ask, "1", [DtAsk.A], applications: [:dt_fresh, :dt_native, :inets]),
      app(tmp, :dt_fresh, "1.0.0", [DtFresh.A]),
      app(tmp, :dt_native, "1.0.0", [DtNative.A])
    ]

    File.mkdir_p!(Path.join(tmp, "dt_native/priv/x"))
    node = node_runs(%{"dt_ask" => "1"}, [{DtAsk.A, "dt_ask"}])

    assert {:error, {:dependencies, [_, _, _] = blocked}} = Patch.build(node, dirs, version: "x")
    assert Dependencies.addable(blocked) == ["dt_fresh"]
  end

  test "what is gone is removed when the node allows it, and kept with what it needs on request",
       %{
         tmp_dir: tmp
       } do
    dirs = [app(tmp, :dt_app, "1", [DtApp.A])]

    node =
      %{"dt_app" => "1", "dt_old" => "2", "dt_deep" => "3", "dt_other" => "4"}
      |> node_runs([{DtApp.A, "dt_app"}])
      |> Map.merge(%{"sync_deps" => true, "requires" => %{"dt_old" => ["dt_deep"]}})

    same = File.read!(Path.join(dirs[:dt_app], "Elixir.DtApp.A.beam"))
    node = put_in(node, ["modules", "Elixir.DtApp.A", "hash"], Hotcode.Hash.code(same))

    # nothing else changed: the removal is a patch of its own
    assert {:ok, _, %{changed: [], remove_apps: remove, dependencies: entries}} =
             Patch.build(node, dirs, version: "x", remove: true)

    assert remove == %{"dt_old" => "2", "dt_deep" => "3", "dt_other" => "4"}
    assert Enum.find(entries, &(&1.app == "dt_deep")).by == ["dt_old"]

    assert Enum.map_join(entries, &Dependencies.describe/1) =~
             "dt_old 2: no longer a dependency: REMOVED"

    assert {:ok, _, %{remove_apps: %{"dt_other" => "4"} = only}} =
             Patch.build(node, dirs, version: "x", remove: true, keep: ["dt_old"])

    assert map_size(only) == 1

    # not asked for, or not allowed by the node
    assert :no_changes = Patch.build(node, dirs, version: "x")

    assert :no_changes =
             Patch.build(%{node | "sync_deps" => false}, dirs, version: "x", remove: true)
  end
end
