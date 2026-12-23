defmodule Hotcode.E2E.SyncDepsTest do
  @moduledoc """
  A dependency taken out of `mix.exs`, and put back, on an assembled release that boots with it: its
  boot script starts the dependency by name, whatever patches did to it before the restart.
  """
  use ExUnit.Case, async: false

  import Hotcode.E2E

  @moduletag :e2e
  @moduletag timeout: 600_000

  @fx Path.join(__DIR__, "fixtures/depbump")
  @prod [{"MIX_ENV", "prod"}]

  setup do
    work = workdir("syncdeps")
    on_exit(fn -> File.rm_rf(work) end)
    app = Path.join(work, "app")
    copy(Path.join(@fx, "app"), app)
    copy(Path.join(@fx, "dep_v1"), Path.join(work, "dep"))
    library(work, "bulb", "[]")
    library(work, "lamp", ~s|[{:bulb, path: "../bulb"}]|)

    without = File.read!(Path.join(app, "mix.exs"))
    with_lamp = String.replace(without, "{:fxdep,", ~s|{:lamp, path: "../lamp"},\n      {:fxdep,|)

    project = fn mix_exs, lit ->
      File.write!(Path.join(app, "mix.exs"), mix_exs)
      File.write!(Path.join(app, "lib/lit.ex"), "defmodule DepApp.Lit, do: def(v, do: #{lit})\n")
    end

    project.(with_lamp, "{:lamp, Lamp.v()}")
    mix!(["deps.get"], app, @prod)
    mix!(["release", "--path", Path.join(work, "rel")], app, @prod)
    key = gen_key(work, app, "alice")

    {tcp, http} = {free_port(), free_port()}

    env = [
      {"DEMO_PUBKEY", key.public},
      {"DEMO_STORE", Path.join(work, "store")},
      {"TCP_PORT", "#{tcp}"},
      {"DEPLOY_PORT", "#{http}"},
      # the libraries are not in it
      {"ALLOWED", "DepApp"},
      {"SYNC_DEPS", "1"},
      {"RELEASE_DISTRIBUTION", "name"},
      {"RELEASE_NODE", "syncdeps#{tcp}@127.0.0.1"}
    ]

    ctx = %{
      app: app,
      bin: Path.join(work, "rel/bin/dep_app"),
      env: env,
      ports: [tcp, http],
      target: ["http://127.0.0.1:#{http}", "--key", key.private]
    }

    started = start(ctx)
    {:ok, node} = Agent.start(fn -> started end)
    on_exit(fn -> stop_node(Agent.get(node, & &1)) end)
    {:ok, Map.merge(ctx, %{node: node, project: project, with: with_lamp, without: without})}
  end

  defp start(ctx), do: start_node(ctx.app, ctx.env, ctx.ports, {ctx.bin, ["start"]})

  defp restart(ctx) do
    stop_node(Agent.get(ctx.node, & &1))
    node = start(ctx)
    Agent.update(ctx.node, fn _ -> node end)
  end

  defp task(ctx, name, extra \\ []),
    do: cmd("mix", ["hotcode.#{name}" | ctx.target] ++ extra, ctx.app, @prod)

  # {what the application answers, is the library's supervisor code loaded, its version}
  defp state(ctx) do
    code =
      "IO.inspect({DepApp.Lit.v(), :code.is_loaded(Lamp) != false, " <>
        "Hotcode.Manifest.app_versions()[\"lamp\"], Hotcode.Manifest.app_versions()[\"bulb\"]})"

    {out, 0} = cmd(ctx.bin, ["rpc", code], ctx.app, ctx.env)
    out |> String.trim() |> String.split("\n") |> List.last()
  end

  @on ~s|{{:lamp, 1}, true, "1.0.0", "1.0.0"}|
  @idle ~s|{:dark, true, "1.0.0", "1.0.0"}|
  @off "{:dark, false, nil, nil}"

  test "removed, restarted, rolled back, removed, added again, restarted", ctx do
    assert state(ctx) == @on

    ctx.project.(ctx.without, ":dark")
    {out, 0} = task(ctx, "deploy", ["--dry-run"])
    assert out =~ "lamp 1.0.0: no longer a dependency: REMOVED"
    assert state(ctx) == @on

    # nobody to ask, no flag: the deploy goes on and the library stays
    {out, 0} = task(ctx, "deploy")
    assert out =~ "lamp 1.0.0: no longer a dependency, but NOT removed"
    assert state(ctx) == @idle

    {out, 0} = task(ctx, "deploy", ["--sync-deps"])
    assert out =~ "bulb 1.0.0: no longer a dependency (only lamp needed it): REMOVED"
    assert state(ctx) == @off

    {out, 0} = task(ctx, "deploy", ["--sync-deps"])
    assert out =~ "nothing to deploy"
    {out, 0} = task(ctx, "status")
    assert out =~ ~r|"removed" => \["bulb", "lamp"\]|

    # the boot script starts :lamp and :bulb, and the application lists :lamp
    restart(ctx)
    assert state(ctx) == @off

    {_, 0} = task(ctx, "rollback")
    assert state(ctx) == @idle

    {_, 0} = task(ctx, "deploy", ["--sync-deps"])
    assert state(ctx) == @off

    ctx.project.(ctx.with, "{:lamp, Lamp.v()}")
    mix!(["deps.get"], ctx.app, @prod)
    {out, 0} = task(ctx, "deploy", ["--sync-deps"])
    assert out =~ "lamp (new) 1.0.0: ADDED"
    assert state(ctx) == @on

    restart(ctx)
    assert state(ctx) == @on
    {out, 0} = task(ctx, "status")
    refute out =~ "rejected"
  end
end
