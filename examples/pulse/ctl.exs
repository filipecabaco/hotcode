#!/usr/bin/env elixir
#
# Moves a three-node pulse cluster between its versions with the real Hotcode mix tasks.
#
#   elixir ctl.exs start            throwaway Postgres + three nodes (v1) in the background,
#                                   connected by Erlang distribution; a dev checkout; two
#                                   signing keys (alice and bob)
#   elixir ctl.exs up               install the next version in the dev checkout and deploy it:
#                                   a rolling deploy across the three nodes, with a health gate
#     [--only a,b]                  build once, sign, and push it to these nodes only (--local);
#                                   the others are left behind
#     [--auto-rollback-after 10s]   (with --only) sign the deadman policy into the release
#   elixir ctl.exs down             `mix hotcode.rollback`: undo the last deploy on every node
#   elixir ctl.exs goto N           up or down until the cluster runs version N
#   elixir ctl.exs maintenance on|off [a,b,c]   the node's before_deploy hook vetoes deploys
#   elixir ctl.exs health NODE fail|ok          the node's health gate fails (or passes) after a deploy
#   elixir ctl.exs cluster          the version table of every node, and what each one is doing
#   elixir ctl.exs cluster mode MODE [a,b,c]    convergence mode (report, converge, auto), at runtime
#   elixir ctl.exs cluster wait [converged|gave-up]   wait for the cluster to be on one release
#                                   again (default), or for the lagging nodes to give up pulling
#                                   and the head release's deadman deadline to pass
#   elixir ctl.exs restart          stop the three VMs and start them again (stored patches return)
#   elixir ctl.exs status           what each node runs, what `up` and `down` would do
#   elixir ctl.exs stop             stop the nodes and Postgres (only what `start` started) [--keep]
#
# The nodes need TWO signatures (threshold 2) for every deploy and every rollback. `up` and
# `down` hold both keys (`--key alice.key --key bob.key`), except for v10, which goes the way
# two people would: `mix hotcode.build`, `mix hotcode.sign` by each, `mix hotcode.push`.
# Every `mix hotcode.deploy` runs with `--json`: `up` prints its exit code and what the last
# line of its output says (the contract a CI job relies on). v4 is signed with `--requires`
# naming v3's patch; v11 is deployed twice with `--requires`: first naming a release that is
# not live (refused), then v10's (accepted).
#
# The three nodes are pulse_a, pulse_b and pulse_c @127.0.0.1, one Erlang cookie (random per
# run, in the run file), one shared Postgres. Each has its own ports, its own patch store, hook
# log and flag files under WORK/nodes/X, and its own copy of one build (WORK/nodes/X/app), as three hosts
# run one release image. `mix hotcode.*` talks to pulse_a over HTTP; pulse_a rolls the patch to
# the other two over distribution. ctl.exs itself joins the cluster as a HIDDEN node (never a
# deploy target) to read the version table and to change the convergence mode.
#
# Needs elixir/mix, cargo, PostgreSQL's initdb/pg_ctl/createdb on PATH, `epmd` (it comes with
# Erlang and starts with the first node), network for `mix deps.get` and crates.io the first
# time, and these ports free:
#
#   node     websocket  TCP feed  deploys
#   pulse_a  4043       4044      4752
#   pulse_b  4053       4054      4762
#   pulse_c  4063       4064      4772
#
# Everything it creates lives in one directory under the system temp dir; the state of a run is
# kept in $PULSE_RUN (default: <tmp>/hotcode_pulse.run.json), so a second run can sit beside it.

defmodule Ctl do
  @root Path.expand(__DIR__)
  @hotcode Path.expand("../..", __DIR__)
  @nodes %{
    "a" => %{"web" => 4043, "feed" => 4044, "deploy" => 4752},
    "b" => %{"web" => 4053, "feed" => 4054, "deploy" => 4762},
    "c" => %{"web" => 4063, "feed" => 4064, "deploy" => 4772}
  }
  @tags ["a", "b", "c"]
  # `mix hotcode.*` talks to this node; it coordinates every roll
  @entry "a"
  @last 12
  # releases the nodes are expected to refuse: `up` tries each once, later moves go around them
  @bad [4, 5, 12]
  # a release that is deployed, seen, and rolled back: later versions are built without it
  @regression [7]
  # the release that goes through build / sign / sign / push instead of `mix hotcode.deploy`
  @two_person 10
  # the release deployed with `--requires`: once naming a release that is not live, once v10
  @requires 11
  # releases signed with `--requires` naming an earlier release's patch
  @requires_of %{4 => 3}
  # separates two attempts in the output
  @attempt "-- next attempt --"
  @changes %{
    1 => "baseline: replies {n, ck}",
    2 =>
      "the Counter struct in every channel gains a field (migrated in place); replies {v, count, ck, prev}",
    3 =>
      "a NEW Rust NIF module beside the old one + a Postgres column added first; replies nest the checksum",
    4 =>
      "REFUSED on purpose: the Ticker's state migration raises on the live state (signed with --requires v3)",
    5 =>
      "REFUSED on purpose: the Ticker's migration is fixed but its downgrade clause is missing",
    6 => "a dependency bump: phoenix 1.8.16 -> 1.8.17, jason 1.4.4 -> 1.4.5",
    7 =>
      "a REGRESSION: wrong checksums and skipped tick numbers (and a Ticker state change done right)",
    8 => "a NEW supervisor child (Pulse.Census), started by the deploy; nothing uses it yet",
    9 =>
      "the Ticker uses the census; the TCP feed's child spec changes, so its process is REPLACED (sockets kept)",
    10 =>
      "a new Application.start/2 in the stats app: restarted IN PLACE; two signers, build/sign/sign/push",
    11 =>
      "the feed's ETS table gains a byte count: its rows are rewritten (Hotcode.Table); signed with --requires v10",
    12 =>
      "REFUSED on purpose: the feed's table changes again but has no downgrade clause (no way back)"
  }
  # the files a version is made of (in the project and in each versions/vN overlay)
  @managed ["mix.exs", "mix.lock", "config", "lib", "priv", "native/crates", "stats"]

  def main(["start" | _]), do: start()
  def main(["up" | rest]), do: with_run(&up(&1, up_opts(rest)))
  def main(["down" | _]), do: with_run(&down/1)
  def main(["goto", n | _]), do: with_run(&goto(&1, String.to_integer(n)))

  def main(["maintenance", on_off | rest]) when on_off in ["on", "off"],
    do: with_run(&maintenance(&1, on_off == "on", tags(rest)))

  def main(["health", tag, ok_fail]) when tag in @tags and ok_fail in ["ok", "fail"],
    do: with_run(&health(&1, tag, ok_fail == "fail"))

  def main(["cluster"]), do: with_run(&cluster_show/1)

  def main(["cluster", "mode", mode | rest]) when mode in ["off", "report", "converge", "auto"],
    do: with_run(&cluster_mode(&1, String.to_atom(mode), tags(rest)))

  def main(["cluster", "wait" | rest]) when rest in [[], ["converged"]],
    do: with_run(&wait_converged/1)

  def main(["cluster", "wait", "gave-up"]), do: with_run(&wait_gave_up/1)
  def main(["restart" | _]), do: with_run(&restart/1)
  def main(["status" | _]), do: with_run(&status/1)
  def main(["stop" | rest]), do: with_run(&stop(&1, "--keep" in rest))

  def main(_) do
    IO.puts("""
    usage: elixir ctl.exs start | up [--only a,b] [--auto-rollback-after 10s] | down | goto N
                          | maintenance on|off [a,b,c] | health a|b|c fail|ok
                          | cluster [mode report|converge|auto [a,b,c] | wait [converged|gave-up]]
                          | restart | status | stop [--keep]\
    """)

    System.halt(2)
  end

  defp tags([]), do: @tags
  defp tags([list | _]), do: String.split(list, ",", trim: true) |> Enum.filter(&(&1 in @tags))

  defp up_opts(argv) do
    {o, _} =
      OptionParser.parse!(argv, strict: [only: :string, auto_rollback_after: :string])

    %{only: o[:only] && tags([o[:only]]), auto_rollback: o[:auto_rollback_after]}
  end

  # -- start ----------------------------------------------------------------------------

  defp start do
    if File.exists?(run_file()) do
      run = read_run()

      if Enum.any?(@tags, &alive?(pid(run, &1))),
        do: fail("already running; `elixir ctl.exs stop` first")

      File.rm!(run_file())
    end

    for {_, n} <- @nodes, {_, p} <- n, not free?(p), do: fail("port #{p} is in use")
    for t <- ~w(mix cargo initdb pg_ctl createdb epmd), do: need(t)

    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    work = Path.join(System.tmp_dir!(), "hotcode_pulse_#{suffix}")
    pg_port = free_port()

    run = %{
      "work" => work,
      "pg_port" => pg_port,
      "pg_dir" => Path.join(work, "pg"),
      "cookie" => "pulse_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)),
      "nodes" =>
        Map.new(@nodes, fn {t, ports} -> {t, Map.put(ports, "name", "pulse_#{t}@127.0.0.1")} end),
      "current" => 1,
      "stack" => [],
      "refused" => [],
      "skipped" => [],
      "behind" => %{}
    }

    File.mkdir_p!(work)
    for t <- @tags, do: File.mkdir_p!(node_work(run, t))
    write_run(run)

    step(
      "Postgres: a throwaway cluster on port #{pg_port} (#{run["pg_dir"]}), shared by the nodes"
    )

    start_postgres(run)

    step(
      "two checkouts of v1: #{work}/node (what the three nodes run) and #{work}/dev (what you deploy from)"
    )

    for dir <- [node_dir(run), dev_dir(run)] do
      sync_tree(dir, files_for(1))
      build_nifs(dir)
    end

    # Both checkouts carry the same mix.lock (it is part of every version) and share ONE
    # dependency directory. Some dependencies compile their own source path into their beams
    # (Phoenix.Endpoint does), so the same dependency compiled from two directories differs
    # byte for byte and would be shipped in every patch. In production you get the same effect
    # by building in the same path every time.
    mix!(["deps.get"], node_dir(run), run)
    for dir <- [node_dir(run), dev_dir(run)], do: mix!(["compile"], dir, run)

    mix!(["ecto.migrate"], node_dir(run), run)

    # one build, copied to each node's own directory, as three hosts get one release image
    # (the copies are byte for byte the same, so a patch built against one fits all three)
    for t <- @tags, do: {_, 0} = System.cmd("cp", ["-R", node_dir(run), app_dir(run, t)])

    step("two signing keys, alice and bob: the nodes are told only their public halves")

    for who <- ["alice", "bob"],
        do: mix!(["hotcode.gen_key", who, "--dir", keys(run)], dev_dir(run), run)

    run = launch_nodes(run)

    lines =
      for t <- @tags do
        n = run["nodes"][t]

        "  #{n["name"]}  os pid #{n["pid"]}  ws://127.0.0.1:#{n["web"]}/socket/websocket  " <>
          "feed 127.0.0.1:#{n["feed"]}  deploys http://127.0.0.1:#{n["deploy"]}"
      end

    IO.puts("""

    three nodes up, v1, each needs 2 signatures (alice and bob) per deploy:
    #{Enum.join(lines, "\n")}
      postgres   psql -h 127.0.0.1 -p #{pg_port} -U postgres pulse
      a shell    iex --name you@127.0.0.1 --cookie #{run["cookie"]} --remsh pulse_a@127.0.0.1

    next: `elixir check.exs` in another terminal, then `elixir ctl.exs up`
    """)
  end

  # the nodes: `mix run --no-halt` in the shared node checkout, detached, one per node
  defp launch_nodes(run, flags \\ ["--no-compile", "--no-deps-check"]) do
    step("the nodes: mix run --no-halt (logs: #{run["work"]}/nodes/*/node.log)")
    run = Enum.reduce(@tags, run, &launch_node(&2, &1, flags))

    for t <- @tags,
        {k, p} <- run["nodes"][t],
        k in ["web", "feed", "deploy"],
        do: wait_port(p, pid(run, t), node_log(run, t))

    mesh!(run)
    run
  end

  defp launch_node(run, t, flags) do
    pub = fn who -> run |> keys() |> Path.join("#{who}.pub") |> File.read!() |> String.trim() end
    n = run["nodes"][t]
    peers = Enum.map_join(@tags, ",", &run["nodes"][&1]["name"])

    node_env = [
      {"ELIXIR_ERL_OPTIONS", "-name #{n["name"]} -setcookie #{run["cookie"]}"},
      {"PULSE_ALICE_PUB", pub.("alice")},
      {"PULSE_BOB_PUB", pub.("bob")},
      {"PULSE_STORE", Path.join(node_work(run, t), "store")},
      {"PULSE_MAINTENANCE", flag(run, t, "MAINTENANCE")},
      {"PULSE_UNHEALTHY", flag(run, t, "UNHEALTHY")},
      {"PULSE_HOOK_LOG", hook_log(run, t)},
      {"PULSE_PEERS", peers},
      {"WEB_PORT", "#{n["web"]}"},
      {"FEED_PORT", "#{n["feed"]}"},
      {"DEPLOY_PORT", "#{n["deploy"]}"}
    ]

    # detached, so it outlives this command; `exec` all the way down (mix, elixir, erl), so the
    # pid printed by `$!` is the VM itself, and `stop` kills exactly that pid
    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          "nohup mix run --no-halt #{Enum.join(flags, " ")} >> '#{node_log(run, t)}' 2>&1 < /dev/null & echo $!"
        ],
        cd: app_dir(run, t),
        env: env(run) ++ node_env
      )

    run = put_in(run, ["nodes", t, "pid"], String.trim(out))
    write_run(run)
    run
  end

  # every node sees the other two, and its version table knows all three
  defp mesh!(run) do
    connect!(run)
    deadline = now() + 30_000

    wait_until(deadline, "the three nodes did not connect to each other", fn ->
      Enum.all?(@tags, fn t ->
        others = for o <- @tags, o != t, do: String.to_atom(name(run, o))

        with peers when is_list(peers) <- rpc(run, t, Node, :list, []),
             true <- Enum.all?(others, &(&1 in peers)),
             rows when is_list(rows) <- rpc(run, t, Hotcode.Cluster, :members, []) do
          Enum.count(rows, &(&1.status == :up)) == 3
        else
          _ -> false
        end
      end)
    end)

    IO.puts("  connected: every node sees the other two, and its version table lists all three")
  end

  # -- moving between versions ----------------------------------------------------------

  defp up(run, opts) do
    case next_up(run) do
      nil -> fail("already at the last version (v#{@last})")
      v -> deploy(run, v, opts)
    end
  end

  defp down(%{"stack" => []}), do: fail("nothing to roll back: the nodes run v1 as they booted")

  defp down(%{"stack" => [from | rest]} = run) do
    to = List.first(rest, 1)

    step(
      "down: v#{from} -> v#{to}  (mix hotcode.rollback, signed by alice and bob, on every node)"
    )

    t0 = System.monotonic_time(:millisecond)
    hooks = hook_mark(run)

    {out, status} =
      mix(["hotcode.rollback", deploy_url(run)] ++ both_keys(run), dev_dir(run), run)

    log(run, "rollback-v#{from}", out)
    if status != 0, do: fail("rollback failed (exit #{status}):\n#{out}")

    killed =
      Regex.run(~r/"?killed"?(?::| =>) \[([^\]]*)\]/, out, capture: :all_but_first) || ["?"]

    IO.puts(
      "  signed rollback accepted; processes killed: #{if killed == [""], do: "none", else: hd(killed)}"
    )

    print_hooks(run, hooks)

    skipped = if from in @regression, do: Enum.uniq([from | run["skipped"]]), else: run["skipped"]
    run = %{run | "current" => to, "stack" => rest, "skipped" => skipped}
    write_run(run)
    version_table(run, to)
    IO.puts("cluster now on v#{to} (#{System.monotonic_time(:millisecond) - t0} ms)")
  end

  defp goto(_run, n) when n < 1 or n > @last, do: fail("versions are 1..#{@last}")

  defp goto(run, n) do
    v = next_up(run)

    cond do
      run["current"] == n ->
        IO.puts("the cluster runs v#{n}")

      n < run["current"] ->
        down(run)
        goto(read_run(), n)

      # `up` skips a release the nodes have already refused, so it may overshoot: stop here
      v == nil or v > n ->
        IO.puts("the cluster runs v#{run["current"]}; v#{n} was refused or rolled back")

      true ->
        deploy(run, v, %{only: nil, auto_rollback: nil})
        if read_run()["current"] == run["current"], do: fail("v#{v} was not deployed")
        goto(read_run(), n)
    end
  end

  # the next version above the current one that the nodes have not refused (or seen rolled
  # back as a regression) yet
  defp next_up(%{"current" => c} = run),
    do: Enum.find((c + 1)..@last//1, &(&1 not in run["refused"] and &1 not in run["skipped"]))

  defp deploy(run, v, opts) do
    where =
      if opts.only,
        do: "pushed to #{Enum.join(opts.only, ", ")} only",
        else: "rolled across a, b, c"

    step("up: v#{run["current"]} -> v#{v}  #{@changes[v]}  (#{where})")
    dev = dev_dir(run)
    changed = sync_tree(dev, files_for(v))
    build_nifs(dev)

    if Enum.any?(["mix.exs", "mix.lock"], &(&1 in changed)) do
      IO.puts("  mix.exs and mix.lock changed: mix deps.get")
      mix!(["deps.get"], dev, run)
    end

    if Enum.any?(changed, &String.starts_with?(&1, "priv/repo/migrations")) do
      # EXPAND: the schema change goes in BEFORE the code that uses it. A deploy ships
      # beams, never migrations, and a rollback leaves the (nullable) column in place.
      IO.puts("  new migration: mix ecto.migrate, BEFORE the deploy (one database for all nodes)")
      mix!(["ecto.migrate"], dev, run)
    end

    # the build runs at low priority: on a real deploy it would not share the nodes' machine
    mix!(["compile"], dev, run)
    hooks = hook_mark(run)
    t0 = System.monotonic_time(:millisecond)
    requires = requires_flags(run, v)

    {out, status} =
      cond do
        opts.only ->
          push_only(run, v, opts, requires)

        v == @two_person ->
          two_person(run, v)

        v == @requires ->
          with_requires(run)

        true ->
          mix(
            ["hotcode.deploy", deploy_url(run), "--json"] ++ requires ++ both_keys(run),
            dev,
            run
          )
      end

    ms = System.monotonic_time(:millisecond) - t0
    log(run, "deploy-v#{v}", out)

    if v != @two_person and opts.only == nil do
      print_deploy(last_attempt(out))
      IO.puts("  --json: " <> cli_result(last_attempt(out), status))
    end

    failure = out |> last_attempt() |> json_line() |> find_key("failure")

    cond do
      status == 0 ->
        print_hooks(run, hooks)
        patches = Map.put(Map.get(run, "patches", %{}), "#{v}", patch_version(out))
        behind = if opts.only, do: Map.new(@tags -- opts.only, &{&1, run["current"]}), else: %{}

        run =
          Map.merge(run, %{
            "current" => v,
            "stack" => [v | run["stack"]],
            "patches" => patches,
            "behind" => behind
          })

        write_run(run)
        if opts.only, do: show_table(run), else: version_table(run, v)
        IO.puts("cluster head now v#{v} (#{ms} ms: build the patch, sign, send, apply)")

        if v in @bad,
          do: fail("v#{v} was supposed to be REFUSED by the nodes, and it was deployed")

      v in @bad and out =~ "migration_failed" ->
        run = %{run | "refused" => Enum.uniq([v | run["refused"]])}
        write_run(run)

        IO.puts(
          "\e[33mREFUSED by #{failure_node(failure)}, as intended\e[0m (#{ms} ms): everything was " <>
            "put back, the cluster still runs v#{run["current"]}. " <>
            if(n = next_up(run), do: "`up` now goes to v#{n}.", else: "`up` has nothing left.")
        )

      out =~ "requires_not_applied" ->
        IO.puts(
          "\e[33mREFUSED at :plan by #{failure_node(failure)}\e[0m (#{ms} ms): " <>
            "#{find_key(failure || %{}, "reason")}: the release it names is not live there " <>
            "(live elsewhere: #{live_elsewhere(run, failure)}). No node ran v#{v}: the roll " <>
            "stops before it touches any. `up` will try v#{v} again."
        )

      out =~ "vetoed_by_hook" ->
        IO.puts(
          "\e[33mVETOED by #{failure_node(failure)}'s before_deploy hook (Pulse.Hooks: :maintenance_window)\e[0m " <>
            "(#{ms} ms): the roll stopped at :plan, nothing was loaded on any node, the cluster " <>
            "still runs v#{run["current"]}."
        )

      failure && failure["stage"] == "health" ->
        undone = Enum.map(failure["rolled_back"] || [], &undo_result/1)

        IO.puts(
          "\e[33mUNDONE: the health gate failed on #{failure_node(failure)}\e[0m " <>
            "(#{failure["reason"]}); the nodes it had reached were rolled back: " <>
            "#{Enum.join(undone, ", ")} (#{ms} ms). The cluster still runs v#{run["current"]}."
        )

        print_hooks(run, hooks)
        version_table(run, run["current"])

      true ->
        fail("deploy of v#{v} failed (exit #{status}); full output in #{run["work"]}/logs")
    end
  end

  defp requires_flags(run, v) do
    with r when is_integer(r) <- @requires_of[v],
         p when is_binary(p) <- get_in(run, ["patches", "#{r}"]) do
      IO.puts("  signed with --requires #{p} (v#{r}'s patch)")
      ["--requires", p]
    else
      _ -> []
    end
  end

  defp failure_node(nil), do: "a node"
  defp failure_node(f), do: short_node(f["node"])
  defp short_node(n), do: n |> to_string() |> String.replace("@127.0.0.1", "")

  # one entry per node the failed roll had reached, `{node, result}` (inspected by the server)
  defp undo_result([n, %{"ok" => true}]), do: "#{short_node(n)} undone"

  defp undo_result(entry) do
    text = if is_binary(entry), do: entry, else: inspect(entry)
    node = Regex.run(~r/pulse_\w+/, text) |> List.wrap() |> List.first()
    if text =~ ~r/\{:ok,/, do: "#{node} undone", else: "#{node} NOT undone: #{text}"
  end

  # Build once against pulse_a, both sign, push the same envelope to each node in `only` with
  # `--local` (that node alone: no roll to its peers). The nodes left out are behind.
  defp push_only(run, v, opts, requires) do
    dev = dev_dir(run)
    patch = Path.join(run["work"], "v#{v}-only.hcp")
    alice = ["--key", key(run, "alice")]
    deadman = if opts.auto_rollback, do: ["--auto-rollback-after", opts.auto_rollback], else: []
    build = ["hotcode.build", deploy_url(run), "--out", patch] ++ alice ++ requires ++ deadman
    sign = fn who -> ["hotcode.sign", patch, "--yes", "--key", key(run, who)] end

    steps =
      [
        {"alice builds the patch#{if deadman != [], do: " with the deadman policy"}", build},
        {"alice signs it", sign.("alice")},
        {"bob signs it", sign.("bob")}
      ] ++
        for t <- opts.only do
          {"pushed to #{name(run, t)} only",
           ["hotcode.push", patch, deploy_url(run, t), "--local", "--json"] ++ alice}
        end

    Enum.reduce_while(steps, {"", 0}, fn {what, args}, {acc, _} ->
      IO.puts("  \e[1m#{what}\e[0m: mix #{Enum.join(Enum.map(args, &short/1), " ")}")
      {out, status} = mix(args, dev, run)
      acc = acc <> "\n$ mix #{Enum.join(args, " ")}\n" <> out

      for l <- String.split(out, "\n"),
          l =~ ~r/^(patch |\s*AUTO-ROLLBACK|.*: \d signature)/,
          do:
            IO.puts(
              "    " <>
                (l
                 |> String.replace(run_prefix(), "WORK/")
                 |> String.trim()
                 |> String.slice(0, 160))
            )

      if "--json" in args, do: IO.puts("    --json: " <> cli_result(out, status))
      if status == 0, do: {:cont, {acc, 0}}, else: {:halt, {acc, status}}
    end)
  end

  # Two people, two keys, one patch file: alice builds and signs, a push with ONE signature is
  # refused, bob signs; the push is still refused because the patch changes an Application
  # callback and nobody asked for a restart; the patch is built again with --restart-app,
  # both sign it (bob sees "RESTARTS: pulse_stats (in place)"), and the push goes through.
  defp two_person(run, v) do
    dev = dev_dir(run)
    patch = Path.join(run["work"], "v#{v}.hcp")
    alice = ["--key", key(run, "alice")]
    build = ["hotcode.build", deploy_url(run), "--out", patch] ++ alice
    sign = fn who -> ["hotcode.sign", patch, "--yes", "--key", key(run, who)] end
    push = ["hotcode.push", patch, deploy_url(run)] ++ alice

    steps = [
      {"alice builds the patch", build, :ok},
      {"alice signs it", sign.("alice"), :ok},
      {"pushed with ONE signature", push, "insufficient_signatures"},
      {"bob signs it too", sign.("bob"), :ok},
      {"pushed with both, but nobody asked to restart pulse_stats", push, "application_callback"},
      {"alice builds it again, asking for the restart", build ++ ["--restart-app", "pulse_stats"],
       :ok},
      {"alice signs", sign.("alice"), :ok},
      {"bob signs (and sees RESTARTS: pulse_stats)", sign.("bob"), :ok},
      {"pushed", push, :deployed}
    ]

    Enum.reduce_while(steps, {"", 0}, fn {what, args, expect}, {acc, _} ->
      IO.puts("  \e[1m#{what}\e[0m: mix #{Enum.join(Enum.map(args, &short/1), " ")}")
      {out, status} = mix(args, dev, run)
      acc = acc <> "\n$ mix #{Enum.join(args, " ")}\n" <> out
      for l <- interesting(out, expect), do: IO.puts("    " <> l)

      case {expect, status} do
        {:ok, 0} ->
          {:cont, {acc, 0}}

        {:deployed, 0} ->
          {:halt, {acc, 0}}

        {reason, st} when is_binary(reason) and st != 0 ->
          if out =~ reason do
            IO.puts("    \e[33mrefused, as intended (#{reason})\e[0m")
            {:cont, {acc, 0}}
          else
            {:halt, {acc, st}}
          end

        {_, st} ->
          {:halt, {acc, if(st == 0, do: 1, else: st)}}
      end
    end)
  end

  # v11 is signed with `--requires`, which names releases that must be live on every node.
  # First it names v7's patch, which was rolled back (or a release that never existed): the
  # nodes refuse it before anything is loaded (exit 4). Then it names v10's patch, which is live.
  defp with_requires(run) do
    patches = Map.get(run, "patches", %{})
    gone = if 7 in run["skipped"], do: patches["7"], else: nil
    gone = gone || "never-deployed"
    live = patches["10"] || fail("v10's patch version is not known: deploy v10 with `up` first")

    deploy = fn req ->
      ["hotcode.deploy", deploy_url(run), "--json", "--requires", req] ++ both_keys(run)
    end

    IO.puts("  \e[1mrequires #{gone}\e[0m (v7's patch, rolled back: not live)")
    {out1, st1} = mix(deploy.(gone), dev_dir(run), run)
    IO.puts("    --json: " <> cli_result(out1, st1))

    if st1 == 4 and out1 =~ "requires_not_applied" do
      IO.puts("    \e[33mrefused, as intended (requires_not_applied)\e[0m")
      IO.puts("  \e[1mrequires #{live}\e[0m (v10's patch, live)")
      {out2, st2} = mix(deploy.(live), dev_dir(run), run)
      {out1 <> "\n#{@attempt}\n" <> out2, st2}
    else
      {out1, if(st1 == 0, do: 1, else: st1)}
    end
  end

  defp last_attempt(out), do: out |> String.split(@attempt) |> List.last()

  # the patch version `mix hotcode.deploy` / `build` printed last ("patch 1796259310: ...")
  defp patch_version(out) do
    case Regex.scan(~r/^patch (\S+):/m, out) do
      [] -> nil
      found -> found |> List.last() |> Enum.at(1)
    end
  end

  # what `--json` put on the last line, with the exit code: the CI contract
  defp cli_result(out, status) do
    case json_line(out) do
      %{"ok" => true} = j ->
        nodes = j |> find_key("nodes") |> then(&if is_map(&1), do: map_size(&1), else: "?")
        "exit #{status}, ok true, status #{j["status"]}, #{nodes} node(s)"

      %{"ok" => false, "error" => e} ->
        "exit #{status}, ok false, error.kind #{e["kind"]} (exit_code #{e["exit_code"]})"

      _ ->
        "exit #{status}, no JSON line"
    end
  end

  defp json_line(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(fn l ->
      with "{" <> _ <- l, {:ok, %{"ok" => _} = j} <- JSON.decode(l), do: j, else: (_ -> nil)
    end)
  rescue
    _ -> nil
  end

  defp find_key(%{} = m, k) do
    Map.get(m, k) || Enum.find_value(Map.values(m), &find_key(&1, k))
  end

  defp find_key(l, k) when is_list(l), do: Enum.find_value(l, &find_key(&1, k))
  defp find_key(_, _), do: nil

  defp short(arg), do: String.replace(arg, run_prefix(), "WORK/")
  defp run_prefix, do: read_run()["work"] <> "/"

  # the lines of a two-person step worth showing
  defp interesting(out, expect) do
    lines = String.split(out, "\n")

    cond do
      expect == :ok ->
        for l <- lines,
            l =~ ~r/^(patch |  RESTARTS|.*: \d signature)/,
            do: l |> String.replace(run_prefix(), "WORK/") |> String.trim()

      is_binary(expect) ->
        case Regex.run(~r/"reason" => "(.*?)",? *\n?\s*"rolled_back"/s, out) do
          [_, why] ->
            [
              "node: " <>
                (why
                 |> String.replace(~r/\s+/, " ")
                 |> String.replace("\\\"", "\"")
                 |> String.slice(0, 200))
            ]

          _ ->
            Enum.take(Enum.reject(lines, &(&1 == "")), -3)
        end

      true ->
        Enum.filter(lines, &(&1 =~ ~r/process\(es\) will be|^\s+\[(warn|block)\]/))
        |> Enum.map(&String.trim/1)
    end
  end

  defp maintenance(run, on?, tags) do
    for t <- tags do
      if on?,
        do:
          File.write!(flag(run, t, "MAINTENANCE"), "deploys are vetoed while this file exists\n"),
        else: File.rm(flag(run, t, "MAINTENANCE"))
    end

    names = Enum.map_join(tags, ", ", &name(run, &1))

    IO.puts(
      if on?,
        do:
          "maintenance window ON on #{names}: the before_deploy hook (Pulse.Hooks) vetoes every deploy there",
        else: "maintenance window OFF on #{names}: deploys are accepted again"
    )
  end

  defp health(run, t, fail?) do
    if fail?,
      do: File.write!(flag(run, t, "UNHEALTHY"), "disk full (simulated by ctl.exs health)\n"),
      else: File.rm(flag(run, t, "UNHEALTHY"))

    IO.puts(
      if fail?,
        do:
          "#{name(run, t)}: its health gate (Pulse.Health) FAILS from now on: a roll that reaches it is undone",
        else: "#{name(run, t)}: its health gate passes again"
    )
  end

  # -- the cluster: the version table, the convergence mode -----------------------------

  defp cluster_show(run) do
    connect!(run)
    show_table(run)
    for t <- @tags, do: IO.puts("  " <> converge_line(run, t))
  end

  defp cluster_mode(run, mode, tags) do
    connect!(run)

    for t <- tags do
      conf = rpc(run, t, Application, :get_env, [:hotcode, :convergence, []])

      :ok =
        rpc(run, t, Application, :put_env, [
          :hotcode,
          :convergence,
          Keyword.put(conf, :mode, mode)
        ])
    end

    IO.puts(
      "convergence mode #{inspect(mode)} on #{Enum.map_join(tags, ", ", &name(run, &1))} " <>
        "(#{mode_text(mode)})"
    )
  end

  defp mode_text(:report), do: "watches and reports, never pulls"
  defp mode_text(:converge), do: "a node that is behind pulls the signed releases it lacks"

  defp mode_text(:auto),
    do: "converge, plus the deadman rollback of a release signed with a policy"

  defp mode_text(:off), do: "nothing"

  # every node runs one release again: the table, every node's converge report, and the state
  # of this run brought in line with it
  defp wait_converged(run) do
    connect!(run)
    step("waiting for the cluster to be on one release")
    t0 = now()

    versions =
      wait_until(now() + 60_000, "the cluster did not converge within 60 s", fn ->
        vs = for t <- @tags, do: rpc(run, t, Pulse, :version, [])
        lin = for t <- @tags, do: rpc(run, t, Hotcode.Cluster.Members, :lineage, [])

        if match?([v, v, v] when is_integer(v), vs) and
             Enum.all?(lin, &match?(%{state: :converged}, &1)),
           do: vs
      end)

    v = hd(versions)
    IO.puts("  converged on v#{v} after #{now() - t0} ms")
    for t <- @tags, do: IO.puts("  " <> converge_line(run, t))
    # the head of the stack is what the cluster runs now (a release the deadman undid is gone)
    stack = Enum.drop_while(run["stack"], &(&1 != v))
    run = %{run | "current" => v, "stack" => stack, "behind" => %{}}
    write_run(run)
    print_audit(run)
    show_table(read_run())
  end

  # Every lagging node gave up pulling (its converge state is :failed), and the head release's
  # deadman deadline has passed. In :converge mode that is all: nothing is undone.
  defp wait_gave_up(run) do
    connect!(run)
    lagging = Map.keys(run["behind"])
    if lagging == [], do: fail("no node is behind")
    ahead = @tags -- lagging

    step(
      "waiting for #{Enum.join(lagging, ", ")} to give up pulling, and for the deadman deadline"
    )

    wait_until(now() + 60_000, "the lagging nodes did not give up within 60 s", fn ->
      Enum.all?(lagging, &match?(%{converge: %{state: :failed}}, report(run, &1)))
    end)

    for t <- lagging, do: IO.puts("  " <> converge_line(run, t))
    head = rpc(run, hd(ahead), Hotcode.Loader, :status, []).head
    policy = head[:auto_rollback] || fail("the head release carries no auto_rollback policy")
    deadline = head.applied_at_wall + policy.after_ms

    IO.puts(
      "  head #{head.version} on #{Enum.join(ahead, ", ")}: undo after #{policy.after_ms} ms (#{max(deadline - System.os_time(:millisecond), 0)} ms from now)"
    )

    Process.sleep(max(deadline - System.os_time(:millisecond), 0) + 2_000)

    for t <- ahead do
      mode = rpc(run, t, Application, :get_env, [:hotcode, :convergence, []])[:mode]
      top = rpc(run, t, Hotcode.Loader, :status, []).head

      IO.puts(
        "  #{name(run, t)}: mode #{inspect(mode)}, deadline passed, still runs #{top && top.version}: " <>
          if(top && top.version == head.version, do: "NOT undone", else: "undone")
      )
    end

    print_audit(run)
  end

  defp report(run, t), do: rpc(run, t, Hotcode.Cluster.Members, :report, [])

  defp live_elsewhere(run, _failure) do
    case @tags -- Map.keys(run["behind"]) do
      [] -> "nowhere"
      ts -> Enum.map_join(ts, ", ", &short_node(name(run, &1)))
    end
  end

  # What each node's audit trail (WORK/nodes/X/store/audit.log, written by Hotcode.Audit) says
  # about the cluster since the last time this was printed.
  @cluster_events ~w(cluster_converge_attempt cluster_converge_failed cluster_auto_rollback
                     cluster_auto_rollback_failed cluster_diverged cluster_converged)
  defp print_audit(run) do
    marks = Map.get(run, "audit_marks", %{})

    marks =
      Map.new(@tags, fn t ->
        file = Path.join([node_work(run, t), "store", "audit.log"])
        from = Map.get(marks, t, 0)

        case File.read(file) do
          {:ok, body} when byte_size(body) >= from ->
            body
            |> binary_part(from, byte_size(body) - from)
            |> String.split("\n", trim: true)
            |> Enum.map(&JSON.decode!/1)
            |> Enum.filter(&(&1["event"] in @cluster_events))
            |> Enum.each(&IO.puts("  #{t} audit: #{audit_text(&1)}"))

            {t, byte_size(body)}

          _ ->
            {t, from}
        end
      end)

    write_run(Map.put(run, "audit_marks", marks))
  end

  defp audit_text(%{"event" => "cluster_converge_attempt"} = e),
    do:
      "cluster_converge_attempt #{e["attempt"]}: #{e["result"]}, source #{short_node(e["source"])}" <>
        if(e["reason"], do: ", reason #{String.slice(e["reason"], 0, 90)}", else: "") <>
        if(e["versions"], do: ", versions #{Enum.join(List.wrap(e["versions"]), ",")}", else: "")

  defp audit_text(%{"event" => "cluster_converge_failed"} = e),
    do:
      "cluster_converge_failed after #{e["attempts"]} attempt(s): #{String.slice(to_string(e["reason"]), 0, 90)}"

  defp audit_text(%{"event" => "cluster_auto_rollback" <> _} = e) do
    why = e["why"] || ""

    "#{e["event"]}: coordinator #{short_node(e["coordinator"])}, release #{e["version"]}, " <>
      "undone on #{Enum.map_join(List.wrap(e["nodes"]), ",", &short_node/1)}, laggards " <>
      "#{Enum.map_join(List.wrap(e["laggards"]), ",", &short_node/1)}, why #{String.slice(to_string(why), 0, 160)}"
  end

  defp audit_text(e), do: "#{e["event"]} #{e["version"] || e["majority"] || ""}"

  defp converge_line(run, t) do
    case report(run, t) do
      %{converge: cv, mode: mode} ->
        base =
          "#{name(run, t)}: mode #{inspect(mode)}, converge state #{inspect(cv.state)}, attempts #{cv.attempts}" <>
            if(cv.last_error, do: ", last error #{inspect(cv.last_error, limit: 6)}", else: "")

        case cv[:auto_rollback] do
          %{} = ar ->
            why = ar[:why] || %{}

            base <>
              "; deadman: coordinator #{short_node(ar[:coordinator])} undid #{ar[:version]} " <>
              "on #{Enum.map_join(ar[:nodes] || [], ",", &short_node/1)}, laggards " <>
              "#{Enum.map_join(ar[:laggards] || [], ",", &short_node/1)}, result #{ar[:result]}, " <>
              "after_ms #{why[:after_ms]}, elapsed_ms #{why[:elapsed_ms]}, up #{why[:up]} of known #{why[:known]}"

          _ ->
            base
        end

      other ->
        "#{name(run, t)}: no report (#{inspect(other)})"
    end
  end

  # the version table as pulse_a sees it, and how the releases relate
  defp show_table(run) do
    connect!(run)
    rows = rpc(run, @entry, Hotcode.Cluster, :members, [])
    lin = rpc(run, @entry, Hotcode.Cluster.Members, :lineage, [])
    vs = Map.new(@tags, &{name(run, &1), rpc(run, &1, Pulse, :version, [])})

    IO.puts("  version table on #{name(run, @entry)}: #{lin.state}, #{lin.up} of #{lin.known} up")

    for r <- List.wrap(rows), is_map(r) do
      IO.puts(
        "    #{r.node}  #{r.status}  pulse v#{vs[to_string(r.node)]}  patch #{r.version || "none"}  " <>
          "on it #{r.on_version_ms} ms"
      )
    end
  end

  # after a roll: wait (a few seconds at most) for pulse_a's table to show every node on the
  # new release, and say so; demo.exs checks this line
  defp version_table(run, v) do
    connect!(run)

    result =
      try do
        wait_until(now() + 8_000, "", fn ->
          vs = for t <- @tags, do: rpc(run, t, Pulse, :version, [])
          lin = rpc(run, @entry, Hotcode.Cluster.Members, :lineage, [])
          rows = rpc(run, @entry, Hotcode.Cluster, :members, [])

          if vs == [v, v, v] and match?(%{state: :converged, up: 3}, lin) and
               is_list(rows) and Enum.all?(rows, &(&1.status == :up)),
             do: {lin, rows}
        end)
      catch
        :timeout -> nil
      end

    case result do
      {_lin, rows} ->
        patches = rows |> Enum.map(& &1.version) |> Enum.uniq()

        IO.puts(
          "  version table on #{name(run, @entry)}: converged, 3 of 3 up, every node on pulse v#{v} (patch #{Enum.join(patches, ",")})"
        )

      nil ->
        IO.puts("  version table on #{name(run, @entry)}: NOT converged on v#{v}")
        show_table(run)
    end
  end

  # -- restart --------------------------------------------------------------------------

  # Persistence: the nodes are stopped and started again from the SAME checkout, which still
  # holds v1 on disk. What they run afterwards comes from their stores: every patch a node had
  # applied (and not rolled back) is verified again and re-applied before the application starts.
  defp restart(run) do
    step(
      "restart: the three VMs are stopped and started again (the checkout on disk is still v1)"
    )

    t0 = System.monotonic_time(:millisecond)
    hooks = hook_mark(run)
    # a feed connection open across the stop: a real shutdown, so Pulse.Feed says bye
    probe = feed_open(run)

    for t <- @tags,
        alive?(pid(run, t)),
        do: System.cmd("kill", [pid(run, t)], stderr_to_stdout: true)

    for t <- @tags, do: wait_dead(pid(run, t), 100)

    IO.puts("  feed: a connection open across the stop #{feed_after_stop(probe)}")

    for t <- @tags,
        {k, p} <- run["nodes"][t],
        k in ["web", "feed", "deploy"],
        do: wait_free(p, 100)

    IO.puts("  stopped os pids #{Enum.map_join(@tags, ", ", &pid(run, &1))}")

    for t <- @tags do
      stored = Path.wildcard(Path.join([node_work(run, t), "store", "*.hcp"]))

      IO.puts(
        "  #{name(run, t)} store: #{length(stored)} signed patch(es) on disk, re-verified at boot"
      )
    end

    # the same build as before: nothing is compiled, and the dependencies are not re-checked
    # (the dev checkout shares the deps directory and has moved it on)
    run = launch_nodes(run)

    print_hooks(run, hooks)

    {out, st} =
      mix(
        ["hotcode.status", deploy_url(run), "--json", "--key", key(run, "alice")],
        dev_dir(run),
        run
      )

    history = out |> json_line() |> find_key("history")
    IO.puts("  hotcode.status --json (exit #{st}): history #{JSON.encode!(history)}")
    version_table(run, run["current"])

    IO.puts(
      "nodes restarted (os pids #{Enum.map_join(@tags, ", ", &pid(run, &1))}, " <>
        "#{System.monotonic_time(:millisecond) - t0} ms); they should answer as v#{run["current"]} without any deploy"
    )
  end

  defp status(run) do
    IO.puts("cluster head v#{run["current"]}: #{@changes[run["current"]]}")
    IO.puts("deployed on top of v1: #{inspect(Enum.reverse(run["stack"]))}")
    for {t, v} <- run["behind"], do: IO.puts("behind: #{name(run, t)} was left on v#{v}")

    if run["refused"] != [],
      do: IO.puts("refused by the nodes: #{Enum.join(run["refused"], ", ")}")

    if run["skipped"] != [],
      do: IO.puts("rolled back for good: #{Enum.join(run["skipped"], ", ")}")

    for t <- @tags do
      flags = for f <- ["MAINTENANCE", "UNHEALTHY"], File.exists?(flag(run, t, f)), do: f

      IO.puts(
        "#{name(run, t)}: os pid #{pid(run, t)} #{if alive?(pid(run, t)), do: "alive", else: "NOT RUNNING"}" <>
          if(flags == [], do: "", else: ", " <> Enum.join(flags, ", "))
      )
    end

    case next_up(run) do
      nil -> IO.puts("up:   nothing, v#{@last} is the last")
      v -> IO.puts("up:   v#{v}, #{@changes[v]}")
    end

    case run["stack"] do
      [] -> IO.puts("down: nothing, v1 is what the nodes booted")
      [_ | rest] -> IO.puts("down: back to v#{List.first(rest, 1)}")
    end

    IO.puts("work dir #{run["work"]}")
  end

  # -- stop -----------------------------------------------------------------------------

  defp stop(run, keep?) do
    for t <- @tags,
        alive?(pid(run, t)),
        do: System.cmd("kill", [pid(run, t)], stderr_to_stdout: true)

    for t <- @tags, do: wait_dead(pid(run, t), 50)

    if File.exists?(Path.join(run["pg_dir"], "postmaster.pid")),
      do: pg(["pg_ctl", "-D", run["pg_dir"], "-m", "fast", "-w", "stop"])

    File.rm(run_file())

    if keep?,
      do: IO.puts("stopped; kept #{run["work"]}"),
      else: File.rm_rf!(run["work"]) && IO.puts("stopped and removed #{run["work"]}")
  end

  # -- the files of a version -----------------------------------------------------------

  # version N = the project, then every overlay up to N in order, skipping the releases that
  # are refused or rolled back for good (v5 is built on v3, not on the bad v4; v8 on v6)
  defp files_for(v) do
    chain =
      for o <- 2..v//1,
          o == v or o not in (@bad ++ @regression),
          do: Path.join(@root, "versions/v#{o}")

    Enum.reduce(chain, tree(@root), fn dir, acc -> Map.merge(acc, tree(dir)) end)
  end

  defp tree(dir), do: Map.new(files_in(dir), &{&1, File.read!(Path.join(dir, &1))})

  defp files_in(dir) do
    for m <- @managed,
        path = Path.join(dir, m),
        file <- if(File.dir?(path), do: Path.wildcard(Path.join(path, "**/*")), else: [path]),
        File.regular?(file),
        not String.contains?(file, ["/target/", "/_build/", "/deps/"]),
        do: Path.relative_to(file, dir)
  end

  # writes only what differs (so mix recompiles only that) and removes what the version lacks
  defp sync_tree(dir, files) do
    removed =
      for f <- files_in(dir),
          not Map.has_key?(files, f),
          do: tap(f, &File.rm!(Path.join(dir, &1)))

    written =
      for {f, content} <- files, File.read(Path.join(dir, f)) != {:ok, content} do
        File.mkdir_p!(Path.dirname(Path.join(dir, f)))
        File.write!(Path.join(dir, f), content)
        f
      end

    removed ++ written
  end

  # Each crate is compiled by cargo ONCE (cached by a hash of its source) and the same library
  # is copied wherever it is needed. Linking is not reproducible: two builds of one crate differ
  # byte for byte, and the beam embeds those bytes, so separate builds for the node and the dev
  # checkout would make every deploy look like a NIF change.
  defp build_nifs(dir) do
    cache = Path.join(System.tmp_dir!(), "hotcode_pulse_nif_cache")
    File.mkdir_p!(cache)

    for toml <- Path.wildcard(Path.join(dir, "native/crates/v*/Cargo.toml")),
        crate = Path.dirname(toml) do
      name = Path.basename(crate)

      src =
        File.read!(Path.join(crate, "Cargo.toml")) <> File.read!(Path.join(crate, "src/lib.rs"))

      hash = :crypto.hash(:sha256, src) |> Base.encode16(case: :lower) |> binary_part(0, 16)
      cached = Path.join(cache, "nif_#{name}_#{hash}.so")
      unless File.exists?(cached), do: cargo(crate, name, cache, cached)
      target = Path.join(dir, "native/priv/nif_#{name}.so")
      File.mkdir_p!(Path.dirname(target))
      if File.read(target) != File.read(cached), do: File.cp!(cached, target)
    end
  end

  defp cargo(crate, name, cache, out) do
    IO.puts("  cargo build --release (crate #{name}, once; cached in #{cache})")
    target_dir = Path.join(cache, "target")

    {output, st} =
      System.cmd(
        "cargo",
        ~w(build --release --manifest-path #{Path.join(crate, "Cargo.toml")} --target-dir #{target_dir}),
        stderr_to_stdout: true
      )

    if st != 0, do: fail("cargo failed for #{name}:\n#{output}")
    built = Path.join(target_dir, "release/libpulse_nif_#{name}")

    lib =
      Enum.find([built <> ".dylib", built <> ".so"], &File.exists?/1) ||
        fail("cargo built no library for #{name}")

    File.cp!(lib, out)
  end

  # -- postgres -------------------------------------------------------------------------

  defp start_postgres(run) do
    dir = run["pg_dir"]
    pg(["initdb", "-D", dir, "-U", "postgres", "--auth=trust", "-E", "UTF8", "--locale=C"])

    pg([
      "pg_ctl",
      "-D",
      dir,
      "-w",
      "-l",
      Path.join(run["work"], "pg.log"),
      "-o",
      "-p #{run["pg_port"]} -k #{dir} -c listen_addresses=127.0.0.1 -c fsync=off",
      "start"
    ])

    pg(["createdb", "-h", "127.0.0.1", "-p", "#{run["pg_port"]}", "-U", "postgres", "pulse"])
  end

  # LC_ALL=C: initdb and friends refuse to run under some locales
  defp pg([cmd | args]) do
    case System.cmd(cmd, args, stderr_to_stdout: true, env: [{"LC_ALL", "C"}]) do
      {_, 0} -> :ok
      {out, st} -> fail("#{cmd} failed (exit #{st}):\n#{out}")
    end
  end

  # -- distribution: ctl.exs as a hidden node ---------------------------------------------

  defp connect!(run) do
    unless Node.alive?() do
      {:ok, _} =
        :net_kernel.start(:"pulse_ctl_#{System.pid()}@127.0.0.1", %{
          name_domain: :longnames,
          hidden: true
        })

      Node.set_cookie(String.to_atom(run["cookie"]))
    end
  end

  defp rpc(run, t, m, f, a) do
    :erpc.call(String.to_atom(name(run, t)), m, f, a, 5_000)
  catch
    kind, reason -> {:rpc_failed, kind, reason}
  end

  defp wait_until(deadline, message, fun) do
    cond do
      result = fun.() ->
        result

      now() > deadline ->
        if message == "", do: throw(:timeout), else: fail(message)

      true ->
        Process.sleep(250)
        wait_until(deadline, message, fun)
    end
  end

  # -- plumbing -------------------------------------------------------------------------

  def run_file,
    do: System.get_env("PULSE_RUN") || Path.join(System.tmp_dir!(), "hotcode_pulse.run.json")

  defp with_run(fun) do
    if File.exists?(run_file()),
      do: fun.(read_run()),
      else: fail("not started: run `elixir ctl.exs start`")
  end

  defp read_run, do: run_file() |> File.read!() |> JSON.decode!()
  defp write_run(run), do: File.write!(run_file(), JSON.encode!(run))

  defp node_dir(run), do: Path.join(run["work"], "node")
  defp dev_dir(run), do: Path.join(run["work"], "dev")
  defp node_work(run, t), do: Path.join([run["work"], "nodes", t])
  defp app_dir(run, t), do: Path.join(node_work(run, t), "app")
  defp node_log(run, t), do: Path.join(node_work(run, t), "node.log")
  defp keys(run), do: Path.join(run["work"], "keys")
  defp key(run, who), do: Path.join(keys(run), "#{who}.key")
  defp both_keys(run), do: ["--key", key(run, "alice"), "--key", key(run, "bob")]
  defp flag(run, t, what), do: Path.join(node_work(run, t), what)
  defp hook_log(run, t), do: Path.join(node_work(run, t), "hooks.log")
  defp name(run, t), do: run["nodes"][t]["name"]
  defp pid(run, t), do: run["nodes"][t]["pid"]
  defp deploy_url(run, t \\ @entry), do: "http://127.0.0.1:#{run["nodes"][t]["deploy"]}"
  defp now, do: System.monotonic_time(:millisecond)

  defp env(run),
    do: [
      {"HOTCODE_PATH", @hotcode},
      {"MIX_DEPS_PATH", Path.join(run["work"], "deps")},
      {"DATABASE_URL", "ecto://postgres@127.0.0.1:#{run["pg_port"]}/pulse"}
    ]

  # nice: the compiler shares this machine with the nodes; it must not steal their CPU
  defp mix(args, dir, run),
    do:
      System.cmd("nice", ["-n", "15", "mix" | args],
        cd: dir,
        env: env(run),
        stderr_to_stdout: true
      )

  defp mix!(args, dir, run) do
    case mix(args, dir, run) do
      {out, 0} -> out
      {out, st} -> fail("mix #{Enum.join(args, " ")} failed (exit #{st}) in #{dir}:\n#{out}")
    end
  end

  # what `mix hotcode.deploy` said, without the compiler's chatter; a long module list is cut
  # short (the whole output is in WORK/logs)
  defp print_deploy(out) do
    # the --json line and the raw refusal are summed up below (in full in WORK/logs)
    lines =
      out
      |> String.split("\n")
      |> Enum.reject(&String.starts_with?(&1, ["{\"", "deploy refused: ", "plan refused: "]))

    from = Enum.find_index(lines, &(&1 =~ ~r/^(patch |nothing to deploy)/)) || length(lines)
    upto = Enum.find_index(lines, &(&1 =~ ~r/^(deployed|\*\* \(Mix\))/)) || length(lines)
    {mods, other} = lines |> Enum.slice(from, upto - from) |> Enum.split_with(&(&1 =~ ~r/^  ~ /))

    {head, tail} = Enum.split_while(other, &(not (&1 =~ "process(es)")))
    for l <- head ++ Enum.take(mods, 6), l != "", do: IO.puts("  " <> l)
    if length(mods) > 6, do: IO.puts("    ... and #{length(mods) - 6} more modules")
    for l <- tail, l != "", do: IO.puts("  " <> l)

    # why the node refused, in its own words (the `message` of the migration failure)
    # (it arrives inside an inspected term: `message: \"...\", reason: ...`)
    if m = Regex.run(~r/message: \\"(.*?)\\", /, out),
      do: IO.puts("  \e[33mnode: #{Enum.at(m, 1)}\e[0m")

    # one answer per node: the roll went through each of them
    case json_line(out) |> find_key("nodes") do
      %{} = nodes when map_size(nodes) > 0 ->
        IO.puts(
          "  rolled across #{map_size(nodes)} node(s): #{nodes |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &short_node/1)}"
        )

      _ ->
        :ok
    end
  end

  # Pulse.Hooks writes a line for every deploy and rollback it is told about, one log per node
  defp hook_mark(run) do
    Map.new(@tags, fn t ->
      case File.stat(hook_log(run, t)) do
        {:ok, %{size: size}} -> {t, size}
        _ -> {t, 0}
      end
    end)
  end

  defp print_hooks(run, marks) do
    for t <- @tags, {:ok, body} <- [File.read(hook_log(run, t))] do
      from = Map.get(marks, t, 0)

      body
      |> binary_part(from, byte_size(body) - from)
      |> String.split("\n", trim: true)
      |> Enum.each(fn l ->
        text = l |> String.split(" ", parts: 2) |> List.last()
        # Pulse.Feed.terminate/2 writes to the same log
        IO.puts(
          "  #{t} " <> if(String.starts_with?(text, "feed: "), do: text, else: "hook: " <> text)
        )
      end)
    end
  end

  defp log(run, name, out) do
    dir = Path.join(run["work"], "logs")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "#{System.os_time(:millisecond)}-#{name}.log"), out)
  end

  defp feed_open(run) do
    opts = [:binary, packet: :line, active: false]

    with {:ok, s} <- :gen_tcp.connect(~c"127.0.0.1", run["nodes"][@entry]["feed"], opts, 2_000),
         :ok <- :gen_tcp.send(s, "ctl:1\n"),
         {:ok, "1 ctl:1 " <> _} <- :gen_tcp.recv(s, 0, 2_000) do
      s
    else
      other -> {:not_open, other}
    end
  end

  defp feed_after_stop({:not_open, why}), do: "could not be opened (#{inspect(why)})"

  defp feed_after_stop(s) do
    case {:gen_tcp.recv(s, 0, 5_000), :gen_tcp.recv(s, 0, 5_000)} do
      {{:ok, "bye\n"}, {:error, :closed}} -> ~s(got "bye" and was closed by the node)
      other -> "did not get a bye: #{inspect(other)}"
    end
  end

  defp step(text), do: IO.puts("\n\e[1m#{text}\e[0m")

  defp fail(text) do
    IO.puts(:stderr, "\e[31m#{text}\e[0m")
    System.halt(1)
  end

  defp need(tool), do: System.find_executable(tool) || fail("`#{tool}` must be on PATH")

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, p} = :inet.port(s)
    :gen_tcp.close(s)
    p
  end

  defp free?(p) do
    case :gen_tcp.connect(~c"127.0.0.1", p, [], 300) do
      {:ok, s} -> :gen_tcp.close(s) && false
      _ -> true
    end
  end

  defp alive?(nil), do: false

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))

  defp wait_dead(pid, 0), do: if(alive?(pid), do: System.cmd("kill", ["-9", "#{pid}"]))

  defp wait_dead(pid, n) do
    if alive?(pid), do: Process.sleep(200) && wait_dead(pid, n - 1)
  end

  defp wait_free(port, 0), do: fail("port #{port} is still in use")

  defp wait_free(port, n) do
    unless free?(port), do: Process.sleep(100) && wait_free(port, n - 1)
  end

  defp wait_port(port, pid, log, tries \\ 600) do
    cond do
      not free?(port) ->
        :ok

      not alive?(pid) ->
        fail("a node exited while starting; its log (#{log}):\n#{File.read!(log)}")

      tries == 0 ->
        fail("a node did not open port #{port}; see #{log}")

      true ->
        Process.sleep(200)
        wait_port(port, pid, log, tries - 1)
    end
  end
end

Ctl.main(System.argv())
