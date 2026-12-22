defmodule Hotcode.DependenciesTest do
  use ExUnit.Case, async: true

  alias Hotcode.Patch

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
end
