defmodule Hotcode.E2E.ClusterTest do
  @moduledoc """
  The whole stack across OS processes: two real nodes (`mix run`, distributed, joined into one
  cluster), the real `mix hotcode.*` tasks talking HTTP to ONE of them, and real TCP clients
  connected to each. One deploy request must reach both nodes, and each node must verify the
  signed patch itself.
  """
  use ExUnit.Case, async: false

  import Hotcode.E2E

  @moduletag :e2e
  @moduletag timeout: 600_000

  @fx Path.join(__DIR__, "fixtures/depbump")

  setup_all do
    work = workdir("cluster")

    for side <- ["node", "dev"] do
      copy(Path.join(@fx, "app"), Path.join([work, side, "app"]))
      copy(Path.join(@fx, "dep_v1"), Path.join([work, side, "dep"]))
      mix!(["deps.get"], Path.join([work, side, "app"]))
      mix!(["compile"], Path.join([work, side, "app"]))
    end

    dev = Path.join([work, "dev", "app"])
    key = gen_key(work, dev, "alice")
    on_exit(fn -> File.rm_rf(work) end)
    {:ok, work: work, key: key, dev: dev}
  end

  # `@tag node_env: %{"b" => [{"HEALTH_FAIL", "1"}]}`: extra environment for one node of one test
  # (the failures the fixture app can switch on are listed in its config/runtime.exs)
  setup %{work: work, key: key, dev: dev} = ctx do
    node_env = Map.get(ctx, :node_env, %{})
    File.rm_rf!(Path.join([work, "dev", "dep"]))
    copy(Path.join(@fx, "dep_v1"), Path.join([work, "dev", "dep"]))
    mix!(["compile"], dev)

    id = System.unique_integer([:positive])
    cookie = "hc_e2e_#{id}"
    {:ok, handles} = Agent.start(fn -> [] end)

    on_exit(fn ->
      if Process.alive?(handles) do
        for h <- Agent.get(handles, & &1), do: stop_node(h)
        Agent.stop(handles)
      end
    end)

    boot = fn tag, peer ->
      tcp = free_port()
      http = free_port()

      env =
        [
          {"DEMO_PUBKEY", key.public},
          {"THRESHOLD", "1"},
          {"DEMO_STORE", Path.join(work, "store_#{id}_#{tag}")},
          {"TCP_PORT", "#{tcp}"},
          {"DEPLOY_PORT", "#{http}"},
          {"ALLOWED", "DepApp,Fxdep"},
          {"ELIXIR_ERL_OPTIONS", "-name hc#{tag}#{id}@127.0.0.1 -setcookie #{cookie}"}
        ] ++
          if(peer, do: [{"CLUSTER_PEER", peer}], else: []) ++ Map.get(node_env, tag, [])

      handle = start_node(Path.join([work, "node", "app"]), env, [tcp, http])
      Agent.update(handles, &[handle | &1])

      %{
        tcp: tcp,
        http: "http://127.0.0.1:#{http}",
        name: "hc#{tag}#{id}@127.0.0.1",
        handle: handle
      }
    end

    a = boot.("a", nil)
    b = boot.("b", a.name)

    # wait until the two VMs see each other: the second one joins a moment after it boots
    wait_for_cluster(a, key, dev, 2)

    {:ok, a: a, b: b, key: key, dev: dev, work: work, cookie: cookie}
  end

  defp wait_for_cluster(a, key, dev, nodes, tries \\ 60) do
    {out, _} = cmd("mix", ["hotcode.status", a.http, "--key", key.private], dev)

    cond do
      length(Regex.scan(~r/hc[ab]\d+@127\.0\.0\.1/, out) |> Enum.uniq()) >= nodes -> :ok
      tries == 0 -> flunk("the nodes never formed a cluster:\n#{out}")
      true -> Process.sleep(500) && wait_for_cluster(a, key, dev, nodes, tries - 1)
    end
  end

  defp bump(ctx, v) do
    dep = Path.join([ctx.work, "dev", "dep"])
    File.rm_rf!(dep)
    copy(Path.join(@fx, "dep_v#{v}"), dep)
    mix!(["compile"], ctx.dev)
  end

  defp wait_until(fun, tries \\ 60) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(250) && wait_until(fun, tries - 1)
    end
  end

  defp deploy(ctx, target, extra \\ []),
    do: cmd("mix", ["hotcode.deploy", target.http, "--key", ctx.key.private] ++ extra, ctx.dev)

  test "one deploy request to node A updates A and B; clients on both keep their connections",
       ctx do
    sa = connect(ctx.a.tcp)
    sb = connect(ctx.b.tcp)
    assert ask(sa) =~ "n=1 greet=v1"
    assert ask(sb) =~ "n=1 greet=v1"

    bump(ctx, 2)
    {out, 0} = deploy(ctx, ctx.a)
    assert out =~ "(minor)"

    assert alive?(sa) and alive?(sb)
    assert ask(sa) =~ "n=2 greet=v2 int=int 5"
    assert ask(sb) =~ "n=2 greet=v2 int=int 5"

    # a connection opened after the deploy, on either node, runs the new code too
    assert ask(connect(ctx.b.tcp)) =~ "n=1 greet=v2"
  end

  test "the request can enter through either node", ctx do
    sa = connect(ctx.a.tcp)
    sb = connect(ctx.b.tcp)
    bump(ctx, 2)

    {_, 0} = deploy(ctx, ctx.b)
    assert ask(sa) =~ "greet=v2"
    assert ask(sb) =~ "greet=v2"
  end

  test "a signed rollback sent to one node undoes the deploy on both", ctx do
    sa = connect(ctx.a.tcp)
    sb = connect(ctx.b.tcp)
    bump(ctx, 2)
    {_, 0} = deploy(ctx, ctx.a)
    assert ask(sa) =~ "greet=v2"

    {out, 0} = cmd("mix", ["hotcode.rollback", ctx.a.http, "--key", ctx.key.private], ctx.dev)
    assert out =~ "rolled_back"

    assert ask(sa) =~ "greet=v1"
    assert ask(sb) =~ "greet=v1"
    assert alive?(sa) and alive?(sb)
  end

  test "a refused release (major bump) changes neither node; accepted, it reaches both", ctx do
    sa = connect(ctx.a.tcp)
    sb = connect(ctx.b.tcp)
    bump(ctx, 3)

    {out, status} = deploy(ctx, ctx.a)
    assert status == 4
    assert out =~ "major_bump"
    assert ask(sa) =~ "greet=v1"
    assert ask(sb) =~ "greet=v1"

    {_, 0} = deploy(ctx, ctx.a, ["--accept-major", "fxdep"])
    assert ask(sa) =~ "greet=v3"
    assert ask(sb) =~ "greet=v3"
  end

  test "status shows both nodes on the same version after a deploy", ctx do
    # before: neither node runs a hot-deployed version
    assert versions(ctx, ctx.b) == %{ctx.a.name => nil, ctx.b.name => nil}

    bump(ctx, 2)
    version = "e2e-#{System.unique_integer([:positive])}"
    {_, 0} = deploy(ctx, ctx.a, ["--version", version])

    # asked through the OTHER node: both report the new version, by name
    assert versions(ctx, ctx.b) == %{ctx.a.name => version, ctx.b.name => version}
  end

  # node name => version, from `mix hotcode.status --json` (the result is the last line)
  defp versions(ctx, target) do
    {out, 0} =
      cmd_stdout(
        "mix",
        ["hotcode.status", target.http, "--key", ctx.key.private, "--json"],
        ctx.dev
      )

    %{"ok" => true, "status" => %{"nodes" => nodes}} =
      out |> String.split("\n", trim: true) |> List.last() |> Hotcode.JSON.decode!()

    Map.new(nodes, fn {name, st} -> {name, st["version"]} end)
  end

  test "when one node is killed, the survivor still takes deploys", ctx do
    sa = connect(ctx.a.tcp)
    stop_node(ctx.b.handle)
    Process.sleep(1_500)

    bump(ctx, 2)
    {_, 0} = deploy(ctx, ctx.a)
    assert ask(sa) =~ "greet=v2"
  end

  describe "the same operations over Erlang distribution (the cookie is the transport)" do
    # An envelope is authorized by its signatures whichever way it travels; distribution only
    # replaces the HTTP request signature with the cluster cookie.
    test "status, deploy and rollback by node name reach both nodes", ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)
      node = ctx.a.name

      {out, 0} = cmd("mix", ["hotcode.status", node, "--cookie", ctx.cookie], ctx.dev)
      assert length(Regex.scan(~r/hc[ab]\d+@127\.0\.0\.1/, out) |> Enum.uniq()) == 2

      {out, 0} =
        cmd(
          "mix",
          ["hotcode.deploy", node, "--cookie", ctx.cookie, "--key", ctx.key.private],
          ctx.dev
        )

      assert out =~ "(minor)"
      assert ask(sa) =~ "greet=v2"
      assert ask(sb) =~ "greet=v2"

      {out, 0} =
        cmd(
          "mix",
          ["hotcode.rollback", node, "--cookie", ctx.cookie, "--key", ctx.key.private],
          ctx.dev
        )

      assert out =~ "rolled_back"
      assert ask(sa) =~ "greet=v1"
      assert ask(sb) =~ "greet=v1"
    end

    test "a wrong cookie cannot even connect", ctx do
      {out, status} =
        cmd("mix", ["hotcode.status", ctx.a.name, "--cookie", "not_the_cookie"], ctx.dev)

      assert status == 3
      assert out =~ "cannot connect"
    end

    test "the cookie from the environment: --cookie env:NAME and HOTCODE_COOKIE", ctx do
      names = fn out ->
        %{"ok" => true, "status" => nodes} = json!(out)
        nodes |> Map.keys() |> Enum.sort()
      end

      both = Enum.sort([ctx.a.name, ctx.b.name])

      # --cookie env:NAME: the cookie never appears on the command line
      {out, 0} =
        cmd_stdout(
          "mix",
          ["hotcode.status", ctx.a.name, "--cookie", "env:HC_E2E_COOKIE", "--json"],
          ctx.dev,
          [{"HC_E2E_COOKIE", ctx.cookie}]
        )

      assert names.(out) == both

      # HOTCODE_COOKIE, no flag at all
      {out, 0} =
        cmd_stdout("mix", ["hotcode.status", ctx.a.name, "--json"], ctx.dev, [
          {"HOTCODE_COOKIE", ctx.cookie}
        ])

      assert names.(out) == both

      # a wrong cookie from the environment is unreachable (3), whichever way it is given
      {out, 3} =
        cmd_stdout("mix", ["hotcode.status", ctx.a.name, "--json"], ctx.dev, [
          {"HOTCODE_COOKIE", "not_the_cookie"}
        ])

      assert %{"ok" => false, "error" => %{"kind" => "unreachable", "exit_code" => 3}} =
               json!(out)

      {_, 3} =
        cmd(
          "mix",
          ["hotcode.status", ctx.a.name, "--cookie", "env:HC_E2E_COOKIE"],
          ctx.dev,
          [{"HC_E2E_COOKIE", "not_the_cookie"}, {"HOTCODE_COOKIE", ctx.cookie}]
        )

      # a variable that is not set is a usage error (2), not a silent fallback
      {out, 2} =
        cmd("mix", ["hotcode.status", ctx.a.name, "--cookie", "env:HC_E2E_NOT_SET"], ctx.dev, [
          {"HOTCODE_COOKIE", ctx.cookie}
        ])

      assert out =~ "variable is not set"
    end
  end

  describe "operator conveniences" do
    test "--dry-run prints the plan and changes nothing, on either node", ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)

      {out, 0} = deploy(ctx, ctx.a, ["--dry-run"])
      assert out =~ "process(es) will be suspended and migrated"
      assert ask(sa) =~ "greet=v1"
      assert ask(sb) =~ "greet=v1"
    end

    test "--local is a canary: only the node that answers takes the deploy", ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)

      {_, 0} = deploy(ctx, ctx.a, ["--local"])
      assert ask(sa) =~ "greet=v2"
      assert ask(sb) =~ "greet=v1"

      # then the rest of the fleet, with the very same build
      {_, 0} = deploy(ctx, ctx.b, ["--local"])
      assert ask(sb) =~ "greet=v2"
    end

    test "a node that already runs the build says so instead of deploying", ctx do
      bump(ctx, 2)
      {_, 0} = deploy(ctx, ctx.a)
      {out, 0} = deploy(ctx, ctx.a)
      assert out =~ "nothing to deploy"
    end
  end

  describe "from a pipeline: exit codes, --json and the stand-alone command" do
    # What a CI job relies on. The exit code says what happened without parsing text:
    # 0 ok, 2 usage, 3 unreachable, 4 refused (nothing changed), 5 a roll that failed.

    # the stand-alone command, built before each test (a no-op once built; tests run in any order)
    setup do
      {_, 0} = cmd("mix", ["escript.build"], Hotcode.E2E.root(), [{"MIX_ENV", "prod"}])
      :ok
    end

    # the result is the LAST line: Mix may print "==> dep" lines first when a dependency is
    # recompiled before the task runs, and that output is Mix's, not ours
    defp json!(out) do
      lines = String.split(out, "\n", trim: true)
      # one object, and it is the last line; anything before it is Mix's own output
      assert length(Enum.filter(lines, &String.starts_with?(&1, "{"))) == 1
      lines |> List.last() |> Hotcode.JSON.decode!()
    end

    defp jdeploy(ctx, target, extra \\ []),
      do:
        cmd_stdout(
          "mix",
          ["hotcode.deploy", target.http, "--key", ctx.key.private, "--json"] ++ extra,
          ctx.dev
        )

    test "a usage error, an unreachable node and a refusal each have their own exit code", ctx do
      {_, status} = cmd("mix", ["hotcode.build", ctx.a.http, "--key", ctx.key.private], ctx.dev)
      assert status == 2

      {_, status} =
        cmd("mix", ["hotcode.status", "http://127.0.0.1:1", "--key", ctx.key.private], ctx.dev)

      assert status == 3

      bump(ctx, 3)

      {out, status} =
        cmd("mix", ["hotcode.deploy", ctx.a.http, "--key", ctx.key.private], ctx.dev)

      assert status == 4
      assert out =~ "major_bump"
    end

    test "--json prints exactly one object on stdout, for a deploy and for a refusal", ctx do
      sa = connect(ctx.a.tcp)
      bump(ctx, 3)

      {out, 4} = jdeploy(ctx, ctx.a)

      assert %{"ok" => false, "error" => %{"kind" => "refused", "exit_code" => 4, "message" => m}} =
               json!(out)

      assert m =~ "major_bump"
      assert ask(sa) =~ "greet=v1"

      {out, 0} = jdeploy(ctx, ctx.a, ["--accept-major", "fxdep"])
      assert %{"ok" => true, "status" => "deployed"} = json!(out)
      assert ask(sa) =~ "greet=v3"

      {out, 0} = jdeploy(ctx, ctx.a)
      assert %{"ok" => true, "status" => "no_changes"} = json!(out)
    end

    test "the stand-alone command takes a patch built in the project, signed with a CI secret",
         ctx do
      hotcode = Path.join(Hotcode.E2E.root(), "_build/escript/hotcode")
      secret = [{"HC_CI_KEY", File.read!(ctx.key.private)}]

      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)
      patch = Path.join(ctx.work, "ci_#{System.unique_integer([:positive])}.hcp")

      # job 1, in the project: build
      {out, 0} =
        cmd_stdout(
          "mix",
          ["hotcode.build", ctx.a.http, "--out", patch, "--key", ctx.key.private, "--json"],
          ctx.dev
        )

      assert %{"ok" => true, "status" => "built", "patch" => %{"changed" => changed}} = json!(out)
      assert changed != []

      # job 2, no project: look at it, sign with the secret, dry-run, push
      {out, 0} = cmd_stdout(hotcode, ["describe", patch, "--json"], ctx.work)
      assert %{"envelope" => %{"type" => "deploy", "signatures" => 0}} = json!(out)

      {out, 0} =
        cmd_stdout(
          hotcode,
          ["sign", patch, "--key", "env:HC_CI_KEY", "--yes", "--json"],
          ctx.work,
          secret
        )

      assert %{"ok" => true, "signatures" => 1} = json!(out)

      {out, 0} =
        cmd_stdout(
          hotcode,
          ["push", patch, ctx.b.http, "--key", "env:HC_CI_KEY", "--dry-run", "--json"],
          ctx.work,
          secret
        )

      assert %{"status" => "planned"} = json!(out)
      assert ask(sa) =~ "greet=v1"

      {out, 0} =
        cmd_stdout(
          hotcode,
          ["push", patch, ctx.b.http, "--key", "env:HC_CI_KEY", "--json"],
          ctx.work,
          secret
        )

      assert %{"ok" => true, "status" => "deployed"} = json!(out)
      assert ask(sa) =~ "greet=v2"
      assert ask(sb) =~ "greet=v2"

      # a second run of the same pipeline cannot apply it twice
      {out, 4} =
        cmd_stdout(
          hotcode,
          ["push", patch, ctx.a.http, "--key", "env:HC_CI_KEY", "--json"],
          ctx.work,
          secret
        )

      assert %{"ok" => false, "error" => %{"kind" => "refused"}} = json!(out)

      # and the same command rolls it back, by distribution this time
      {_, 0} =
        cmd_stdout(
          hotcode,
          ["rollback", ctx.a.name, "--cookie", ctx.cookie, "--key", "env:HC_CI_KEY", "--json"],
          ctx.work,
          secret
        )

      assert ask(sa) =~ "greet=v1"
      assert ask(sb) =~ "greet=v1"
    end

    test "the stand-alone command refuses what only a project can do, and a missing secret",
         ctx do
      hotcode = Path.join(Hotcode.E2E.root(), "_build/escript/hotcode")
      {out, 2} = cmd(hotcode, ["deploy", ctx.a.http], ctx.work)
      assert out =~ "mix hotcode.deploy"

      {out, 2} = cmd(hotcode, ["status", ctx.a.http, "--key", "env:NOT_SET_ANYWHERE"], ctx.work)
      assert out =~ "variable is not set"
    end

    # A roll that STARTED and failed (5) is not a refusal (4): code ran, and a pipeline has to
    # know whether the fleet is back where it was. The failing node is chosen per test with the
    # fixture app's switches (config/runtime.exs).
    @tag node_env: %{"b" => [{"HEALTH_FAIL", "1"}]}
    test "a health check that fails after the deploy on one node: exit 5, both nodes undone",
         ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)

      # A takes the patch first (it coordinates), then B takes it and fails its health check
      {out, 5} = jdeploy(ctx, ctx.a)

      assert %{
               "ok" => false,
               "error" => %{"kind" => "failed", "exit_code" => 5, "detail" => [409, body]}
             } = json!(out)

      assert %{
               "ok" => false,
               "failure" => %{
                 "node" => node,
                 "stage" => "health",
                 "reason" => "nope",
                 "rolled_back" => rolled
               }
             } = body

      assert node == ctx.b.name
      # every node that took the patch is undone, the failing one included
      assert length(rolled) == 2
      for n <- [ctx.a.name, ctx.b.name], do: assert(inspect(rolled) =~ n)

      # both run the old code again, and nobody was disconnected
      assert alive?(sa) and alive?(sb)
      assert ask(sa) =~ "greet=v1"
      assert ask(sb) =~ "greet=v1"
      assert ask(connect(ctx.b.tcp)) =~ "n=1 greet=v1"
    end

    # A coordinates with a 3 s per-node timeout; B needs 8 s to finish its deploy
    @tag node_env: %{
           "a" => [{"NODE_TIMEOUT", "3000"}],
           "b" => [{"SLOW_DEPLOY_MS", "8000"}]
         }
    test "a node that is too slow: exit 5, reported in needs_attention, not rolled back blindly",
         ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)

      {out, 5} = jdeploy(ctx, ctx.a)

      assert %{
               "ok" => false,
               "error" => %{"kind" => "failed", "exit_code" => 5, "detail" => [409, body]}
             } = json!(out)

      assert %{
               "failure" => %{
                 "node" => node,
                 "stage" => "timeout",
                 "needs_attention" => [attention],
                 "rolled_back" => rolled
               }
             } = body

      assert node == ctx.b.name and attention == ctx.b.name
      # only A, which definitely finished, is undone
      assert length(rolled) == 1
      assert inspect(rolled) =~ ctx.a.name
      refute inspect(rolled) =~ ctx.b.name
      assert ask(sa) =~ "greet=v1"

      # ... and B, left alone as the report warns, finishes and runs the new code
      assert wait_until(fn -> ask(sb) =~ "greet=v2" end)
      assert alive?(sa) and alive?(sb)
    end

    test "a rollback every node refuses (a stranger's signature, sent with --file) is exit 4",
         ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)
      {_, 0} = deploy(ctx, ctx.a)

      # a well-formed rollback statement for the live version, signed by a key no node trusts
      stranger = gen_key(ctx.work, ctx.dev, "stranger#{System.unique_integer([:positive])}")
      file = Path.join(ctx.work, "rb_#{System.unique_integer([:positive])}.hcp")

      {_, 0} =
        cmd(
          "mix",
          ["hotcode.rollback", ctx.a.name, "--cookie", ctx.cookie] ++
            ["--key", stranger.private, "--out", file],
          ctx.dev
        )

      # over distribution, the answer is one result per node
      {out, 4} =
        cmd_stdout(
          "mix",
          ["hotcode.rollback", ctx.a.name, "--cookie", ctx.cookie, "--file", file, "--json"],
          ctx.dev
        )

      assert %{
               "ok" => false,
               "error" => %{
                 "kind" => "refused",
                 "exit_code" => 4,
                 "message" => message,
                 "detail" => detail
               }
             } = json!(out)

      assert message =~ "rollback refused by"
      assert Enum.sort(Map.keys(detail)) == Enum.sort([ctx.a.name, ctx.b.name])
      for {_node, res} <- detail, do: assert(["error", _reason] = res)

      assert ask(sa) =~ "greet=v2"
      assert ask(sb) =~ "greet=v2"
    end

    # KNOWN BUG: Hotcode.Server encodes each node's {:error, reason} with inspect/1 (a string), so
    # Mix.Tasks.Hotcode.Rollback.refused_nodes/1 finds no refusal: exit 0, "status": "rolled_back"
    test "a rollback every node refuses, sent over HTTP, is exit 4 too", ctx do
      sa = connect(ctx.a.tcp)
      sb = connect(ctx.b.tcp)
      bump(ctx, 2)
      {_, 0} = deploy(ctx, ctx.a)

      stranger = gen_key(ctx.work, ctx.dev, "stranger#{System.unique_integer([:positive])}")
      file = Path.join(ctx.work, "rb_#{System.unique_integer([:positive])}.hcp")

      {_, 0} =
        cmd(
          "mix",
          ["hotcode.rollback", ctx.a.name, "--cookie", ctx.cookie] ++
            ["--key", stranger.private, "--out", file],
          ctx.dev
        )

      # the REQUEST is signed by a trusted key; the statement inside it is not
      {out, status} =
        cmd_stdout(
          "mix",
          ["hotcode.rollback", ctx.a.http, "--key", ctx.key.private, "--file", file, "--json"],
          ctx.dev
        )

      assert ask(sa) =~ "greet=v2"
      assert ask(sb) =~ "greet=v2"
      assert status == 4, "exit #{status}: #{out}"

      assert %{"ok" => false, "error" => %{"kind" => "refused", "detail" => detail}} =
               json!(out)

      for n <- [ctx.a.name, ctx.b.name], do: assert(inspect(detail) =~ n)
    end

    test "the stand-alone sign asks when --yes is missing: y signs, n and EOF refuse (4)",
         ctx do
      hotcode = Path.join(Hotcode.E2E.root(), "_build/escript/hotcode")
      bump(ctx, 2)
      patch = Path.join(ctx.work, "ask_#{System.unique_integer([:positive])}.hcp")

      {_, 0} =
        cmd(
          "mix",
          ["hotcode.build", ctx.a.http, "--out", patch, "--key", ctx.key.private],
          ctx.dev
        )

      # stdin is what `sh` feeds it: a real pipe, as in a CI job
      sign = fn stdin, extra ->
        System.cmd(
          "sh",
          ["-c", ~s(#{stdin} | "$0" "$@"), hotcode, "sign", patch, "--key", ctx.key.private] ++
            extra,
          cd: ctx.work,
          stderr_to_stdout: true
        )
      end

      signatures = fn ->
        {out, 0} = cmd_stdout(hotcode, ["describe", patch, "--json"], ctx.work)
        json!(out)["envelope"]["signatures"]
      end

      {out, 4} = sign.("printf 'n\\n'", [])
      assert out =~ "Sign this?" and out =~ "not signed"
      assert signatures.() == 0

      {out, 4} = sign.("true", [])
      assert out =~ "not signed"
      assert signatures.() == 0

      {out, 4} = sign.("printf 'y\\n'", ["--json"])
      refute out =~ "Sign this?"
      assert signatures.() == 0

      {out, 0} = sign.("printf 'y\\n'", [])
      assert out =~ "1 signature(s)"
      assert signatures.() == 1
    end
  end
end
