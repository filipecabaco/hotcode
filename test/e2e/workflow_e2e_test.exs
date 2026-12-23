defmodule Hotcode.E2E.WorkflowTest do
  @moduledoc """
  End to end, with nothing mocked: a real Mix project, a real node started with `mix run`, the
  real `mix hotcode.*` tasks over real HTTP, and a real TCP client that stays connected.
  The change deployed is a bump of a real path dependency (`fixtures/depbump`).
  """
  use ExUnit.Case, async: false

  import Hotcode.E2E

  @moduletag :e2e
  @moduletag timeout: 600_000

  @fx Path.join(__DIR__, "fixtures/depbump")

  setup_all do
    work = workdir("depbump")

    for side <- ["node", "dev"] do
      copy(Path.join(@fx, "app"), Path.join([work, side, "app"]))
      copy(Path.join(@fx, "dep_v1"), Path.join([work, side, "dep"]))
      mix!(["deps.get"], Path.join([work, side, "app"]))
      mix!(["compile"], Path.join([work, side, "app"]))
    end

    dev = Path.join([work, "dev", "app"])
    key = gen_key(work, dev, "alice")
    bob = gen_key(work, dev, "bob")
    stranger = gen_key(work, dev, "stranger")
    on_exit(fn -> File.rm_rf(work) end)
    {:ok, work: work, key: key, bob: bob, stranger: stranger}
  end

  # every test starts from v1 of the dependency on the dev side and a fresh node
  setup %{work: work, key: key} = ctx do
    dev = Path.join([work, "dev", "app"])
    File.rm_rf!(Path.join([work, "dev", "dep"]))
    copy(Path.join(@fx, "dep_v1"), Path.join([work, "dev", "dep"]))
    mix!(["compile"], dev)

    tcp = free_port()
    http = free_port()
    allowed = Map.get(ctx, :allowed, "DepApp,Fxdep")

    store = Path.join(work, "store_#{tcp}")

    node_env = [
      {"DEMO_PUBKEY", key.public},
      {"DEMO_PUBKEY2", ctx.bob.public},
      {"THRESHOLD", "#{Map.get(ctx, :threshold, 1)}"},
      {"DEMO_STORE", store},
      {"TCP_PORT", "#{tcp}"},
      {"DEPLOY_PORT", "#{http}"},
      {"ALLOWED", allowed}
    ]

    node_dir = Path.join([work, "node", "app"])
    node = start_node(node_dir, node_env, [tcp, http])
    # a restartable handle: the persistence test stops this node and starts it again
    {:ok, handle} = Agent.start(fn -> node end)

    on_exit(fn ->
      if Process.alive?(handle) do
        stop_node(Agent.get(handle, & &1))
        Agent.stop(handle)
      end
    end)

    {:ok,
     tcp: tcp,
     http: "http://127.0.0.1:#{http}",
     dev: dev,
     node_handle: handle,
     node_dir: node_dir,
     node_env: node_env}
  end

  defp bump_dep(ctx, v) do
    dep = Path.join([ctx.work, "dev", "dep"])
    File.rm_rf!(dep)
    copy(Path.join(@fx, "dep_v#{v}"), dep)
    mix!(["compile"], ctx.dev)
  end

  defp deploy(ctx, extra \\ []) do
    cmd("mix", ["hotcode.deploy", ctx.http, "--key", ctx.key.private] ++ extra, ctx.dev)
  end

  test "a minor bump of a dependency: new code, new struct field, new protocol impl, same connection",
       ctx do
    sock = connect(ctx.tcp)
    assert ask(sock) =~ "n=1 greet=v1 int=none shape=%{w: 1}"

    bump_dep(ctx, 2)
    {out, 0} = deploy(ctx)

    assert out =~ "dependency fxdep 1.4.2 -> 1.5.0 (minor)"
    assert out =~ "Elixir.Fxdep"

    # the connection survived, kept its count, runs the new dependency code, the struct held
    # in ITS state gained the new field, and the new protocol implementation dispatches
    assert alive?(sock)
    assert ask(sock) =~ "n=2 greet=v2 int=int 5 shape=%{h: 2, w: 1}"

    {out, 0} = cmd("mix", ["hotcode.rollback", ctx.http, "--key", ctx.key.private], ctx.dev)
    assert out =~ "rolled_back"

    assert ask(sock) =~ "n=3 greet=v1 int=none shape=%{w: 1}"
  end

  test "a major bump is refused until the signers accept it", ctx do
    sock = connect(ctx.tcp)
    assert ask(sock) =~ "greet=v1"

    bump_dep(ctx, 3)
    {out, status} = deploy(ctx)
    assert status != 0
    assert out =~ "major_bump"
    assert out =~ "--accept-major fxdep"
    assert ask(sock) =~ "greet=v1"

    {out, 0} = deploy(ctx, ["--accept-major", "fxdep"])
    assert out =~ "(major)"
    assert ask(sock) =~ "greet=v3"
  end

  @tag allowed: "DepApp"
  test "a dependency outside allowed_prefixes is never shipped, and leaving it is explicit",
       ctx do
    sock = connect(ctx.tcp)
    bump_dep(ctx, 2)

    {out, status} = deploy(ctx)
    assert status != 0
    assert out =~ "cannot ship whole"
    assert out =~ "--keep-dep"
    assert ask(sock) =~ "greet=v1"

    {out, 0} = deploy(ctx, ["--keep-dep", "fxdep"])
    assert out =~ "nothing to deploy" or out =~ "kept as the node has it"
    assert ask(sock) =~ "greet=v1"
  end

  test "a stranger's key learns nothing; the trusted key reads the status", ctx do
    {out, status} =
      cmd("mix", ["hotcode.status", ctx.http, "--key", ctx.stranger.private], ctx.dev)

    # 4: the node refused (401); an unreachable node would be 3, and must not pass for this
    assert status == 4
    assert out =~ "401" or out =~ "unauthorized"

    {out, 0} = cmd("mix", ["hotcode.status", ctx.http, "--key", ctx.key.private], ctx.dev)
    assert out =~ "accepting"
  end

  test "a deploy signed by a stranger is refused and nothing changes", ctx do
    sock = connect(ctx.tcp)
    bump_dep(ctx, 2)

    {out, status} =
      cmd("mix", ["hotcode.deploy", ctx.http, "--key", ctx.stranger.private], ctx.dev)

    # 4: the node refused (401); an unreachable node would be 3, and must not pass for this
    assert status == 4
    assert out =~ "401" or out =~ "unauthorized"
    assert ask(sock) =~ "greet=v1"
  end

  @tag threshold: 2
  test "with threshold 2 one signature is refused and two are accepted", ctx do
    sock = connect(ctx.tcp)
    bump_dep(ctx, 2)
    patch = Path.join(ctx.work, "patch_#{ctx.tcp}.hcp")

    {_, 0} =
      cmd("mix", ["hotcode.build", ctx.http, "--out", patch, "--key", ctx.key.private], ctx.dev)

    {out, 0} = cmd("mix", ["hotcode.sign", patch, "--key", ctx.key.private, "--yes"], ctx.dev)
    assert out =~ "1 signature"

    # alice alone is not enough
    {out, status} =
      cmd("mix", ["hotcode.push", patch, ctx.http, "--key", ctx.key.private], ctx.dev)

    assert status != 0
    assert out =~ "insufficient_signatures"
    assert ask(sock) =~ "greet=v1"

    # the second person reads what they are signing, then signs
    {out, 0} = cmd("mix", ["hotcode.sign", patch, "--key", ctx.bob.private, "--yes"], ctx.dev)
    assert out =~ "app version: fxdep 1.5.0"
    assert out =~ "2 signature"

    {_, 0} = cmd("mix", ["hotcode.push", patch, ctx.http, "--key", ctx.key.private], ctx.dev)
    assert ask(sock) =~ "greet=v2"
  end

  test "a patch survives a node restart: re-verified and re-applied at boot", ctx do
    bump_dep(ctx, 2)
    {_, 0} = deploy(ctx)
    assert ask(connect(ctx.tcp)) =~ "greet=v2"

    # kill the node, start it again on the same ports and store
    stop_node(Agent.get(ctx.node_handle, & &1))
    node = start_node(ctx.node_dir, ctx.node_env, [ctx.tcp, free_http(ctx)])
    Agent.update(ctx.node_handle, fn _ -> node end)

    # a brand new connection, to a brand new VM, runs the deployed code
    assert ask(connect(ctx.tcp)) =~ "greet=v2"
  end

  defp free_http(ctx),
    do: ctx.node_env |> List.keyfind("DEPLOY_PORT", 0) |> elem(1) |> String.to_integer()

  @tag allowed: "DepApp,Fxdep,Lamp,Bulb"
  test "a dependency added to mix.exs, and the one it brings, are found; so is their removal",
       ctx do
    mix_exs = Path.join(ctx.dev, "mix.exs")
    source = Path.join(ctx.dev, "lib/dep_app.ex")
    before = for file <- [mix_exs, source], do: {file, File.read!(file)}
    on_exit(fn -> for {file, text} <- before, do: File.write!(file, text) end)

    dev = Path.join(ctx.work, "dev")
    library(dev, "bulb", "[]")
    library(dev, "lamp", ~s|[{:bulb, path: "../bulb"}]|)

    File.write!(
      mix_exs,
      String.replace(
        File.read!(mix_exs),
        "{:fxdep,",
        ~s|{:lamp, path: "../lamp"},\n      {:fxdep,|
      )
    )

    File.write!(
      source,
      File.read!(source) <> "\ndefmodule DepApp.Lit, do: def(v, do: Lamp.v())\n"
    )

    # nobody to ask: refused, with the way out
    {out, status} = deploy(ctx)
    assert status == 4
    assert out =~ "lamp (new) 1.0.0"
    assert out =~ "--sync-deps"

    # a dry run shows what would be added, and adds nothing
    {out, 0} = deploy(ctx, ["--dry-run"])
    assert out =~ "lamp (new) 1.0.0: ADDED"

    {out, 0} = deploy(ctx, ["--sync-deps"])
    assert out =~ "bulb (new) 1.0.0: ADDED"
    assert out =~ "lamp (new) 1.0.0: ADDED"

    for {file, text} <- before, do: File.write!(file, text)
    File.write!(source, File.read!(source) <> "\ndefmodule DepApp.Dark, do: def(v, do: 1)\n")

    {out, 0} = deploy(ctx)
    assert out =~ "lamp 1.0.0: no longer a dependency, but NOT removed"
    assert out =~ "bulb 1.0.0: no longer a dependency (only lamp needed it)"
  end
end
