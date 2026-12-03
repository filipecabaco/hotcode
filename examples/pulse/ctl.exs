#!/usr/bin/env elixir
#
# Moves the pulse app between its versions with the real Hotcode mix tasks.
#
#   elixir ctl.exs start            throwaway Postgres + the node (v1) in the background, a dev
#                                   checkout, two signing keys (alice and bob)
#   elixir ctl.exs up               install the next version in the dev checkout and deploy it
#   elixir ctl.exs down             `mix hotcode.rollback`: undo the last deploy
#   elixir ctl.exs goto N           up or down until the node runs version N
#   elixir ctl.exs maintenance on   the node's before_deploy hook vetoes deploys (off: lifts it)
#   elixir ctl.exs restart          stop the node's VM and start it again (stored patches return)
#   elixir ctl.exs status           what the node runs, what `up` and `down` would do
#   elixir ctl.exs stop             stop the node and Postgres (only the processes `start` started) [--keep]
#
# The node needs TWO signatures (threshold 2) for every deploy and every rollback. `up` and
# `down` hold both keys (`--key alice.key --key bob.key`), except for v10, which goes the way
# two people would: `mix hotcode.build`, `mix hotcode.sign` by each, `mix hotcode.push`.
# Every `mix hotcode.deploy` runs with `--json`: `up` prints its exit code and what the last
# line of its output says (the contract a CI job relies on). v11 is deployed twice with
# `--requires`: first naming a release that is not live (refused), then v10's (accepted).
#
# PULSE_NODE_ERL_OPTIONS="-sname pulse -setcookie c" is passed to the node only (to attach a shell).
#
# Needs elixir/mix, cargo, and PostgreSQL's initdb/pg_ctl/createdb on PATH, network for
# `mix deps.get` and crates.io the first time, and ports 4043 (websocket), 4044 (TCP feed) and
# 4752 (deploys) free. Everything it creates lives in one directory under the system temp dir;
# the state of a run is kept in $PULSE_RUN (default: <tmp>/hotcode_pulse.run.json), so a
# second run can sit beside it.

defmodule Ctl do
  @root Path.expand(__DIR__)
  @hotcode Path.expand("../..", __DIR__)
  @web 4043
  @feed 4044
  @deploy 4752
  @last 12
  # releases the node is expected to refuse: `up` tries each once, later moves go around them
  @bad [4, 5, 12]
  # a release that is deployed, seen, and rolled back: later versions are built without it
  @regression [7]
  # the release that goes through build / sign / sign / push instead of `mix hotcode.deploy`
  @two_person 10
  # the release deployed with `--requires`: once naming a release that is not live, once v10
  @requires 11
  # separates its two attempts in the output
  @attempt "-- next attempt --"
  @changes %{
    1 => "baseline: replies {n, ck}",
    2 =>
      "the Counter struct in every channel gains a field (migrated in place); replies {v, count, ck, prev}",
    3 =>
      "a NEW Rust NIF module beside the old one + a Postgres column added first; replies nest the checksum",
    4 => "REFUSED on purpose: the Ticker's state migration raises on the live state",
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
  def main(["up" | _]), do: with_run(&up/1)
  def main(["down" | _]), do: with_run(&down/1)
  def main(["goto", n | _]), do: with_run(&goto(&1, String.to_integer(n)))

  def main(["maintenance", on_off | _]) when on_off in ["on", "off"],
    do: with_run(&maintenance(&1, on_off == "on"))

  def main(["restart" | _]), do: with_run(&restart/1)
  def main(["status" | _]), do: with_run(&status/1)
  def main(["stop" | rest]), do: with_run(&stop(&1, "--keep" in rest))

  def main(_) do
    IO.puts(
      "usage: elixir ctl.exs start | up | down | goto N | maintenance on|off | restart | status | stop [--keep]"
    )

    System.halt(2)
  end

  # -- start ----------------------------------------------------------------------------

  defp start do
    if File.exists?(run_file()) do
      run = read_run()

      if alive?(run["node_pid"]),
        do: fail("already running (node pid #{run["node_pid"]}); `elixir ctl.exs stop` first")

      File.rm!(run_file())
    end

    for p <- [@web, @feed, @deploy], not free?(p), do: fail("port #{p} is in use")
    for t <- ~w(mix cargo initdb pg_ctl createdb), do: need(t)

    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    work = Path.join(System.tmp_dir!(), "hotcode_pulse_#{suffix}")
    pg_port = free_port()

    run = %{
      "work" => work,
      "pg_port" => pg_port,
      "pg_dir" => Path.join(work, "pg"),
      "web" => @web,
      "feed" => @feed,
      "deploy" => @deploy,
      "current" => 1,
      "stack" => [],
      "refused" => [],
      "skipped" => []
    }

    File.mkdir_p!(work)
    write_run(run)

    step("Postgres: a throwaway cluster on port #{pg_port} (#{run["pg_dir"]})")
    start_postgres(run)

    step("two checkouts of v1: #{work}/node (what runs) and #{work}/dev (what you deploy from)")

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

    step("two signing keys, alice and bob: the node is told only their public halves")

    for who <- ["alice", "bob"],
        do: mix!(["hotcode.gen_key", who, "--dir", keys(run)], dev_dir(run), run)

    run = launch_node(run)

    IO.puts("""

    node up (os pid #{run["node_pid"]}): v1, needs 2 signatures (alice and bob) per deploy
      websocket  ws://127.0.0.1:#{@web}/socket/websocket?vsn=2.0.0   (topic room:lobby)
      tcp feed   127.0.0.1:#{@feed}   (send a line, get "<n> <line> <pid>")
      deploys    http://127.0.0.1:#{@deploy}
      postgres   psql -h 127.0.0.1 -p #{pg_port} -U postgres pulse

    next: `elixir check.exs` in another terminal, then `elixir ctl.exs up`
    """)
  end

  # the node: `mix run --no-halt` in the node checkout, detached
  defp launch_node(run, flags \\ []) do
    step("the node: mix run --no-halt (log: #{run["work"]}/node.log)")
    log = Path.join(run["work"], "node.log")
    pub = fn who -> run |> keys() |> Path.join("#{who}.pub") |> File.read!() |> String.trim() end

    node_env =
      [
        {"PULSE_ALICE_PUB", pub.("alice")},
        {"PULSE_BOB_PUB", pub.("bob")},
        {"PULSE_STORE", Path.join(run["work"], "store")},
        {"PULSE_MAINTENANCE", maintenance_flag(run)},
        {"PULSE_HOOK_LOG", hook_log(run)},
        {"WEB_PORT", "#{@web}"},
        {"FEED_PORT", "#{@feed}"},
        {"DEPLOY_PORT", "#{@deploy}"}
      ] ++
        if(opts = System.get_env("PULSE_NODE_ERL_OPTIONS"),
          do: [{"ELIXIR_ERL_OPTIONS", opts}],
          else: []
        )

    # detached, so it outlives this command; `exec` all the way down (mix, elixir, erl), so the
    # pid printed by `$!` is the VM itself, and `stop` kills exactly that pid
    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          "nohup mix run --no-halt #{Enum.join(flags, " ")} >> '#{log}' 2>&1 < /dev/null & echo $!"
        ],
        cd: node_dir(run),
        env: env(run) ++ node_env
      )

    pid = String.trim(out)
    run = Map.put(run, "node_pid", pid)
    write_run(run)
    for p <- [@web, @feed, @deploy], do: wait_port(p, pid, log)
    run
  end

  # -- moving between versions ----------------------------------------------------------

  defp up(run) do
    case next_up(run) do
      nil -> fail("already at the last version (v#{@last})")
      v -> deploy(run, v)
    end
  end

  defp down(%{"stack" => []}), do: fail("nothing to roll back: the node runs v1 as it booted")

  defp down(%{"stack" => [from | rest]} = run) do
    to = List.first(rest, 1)
    step("down: v#{from} -> v#{to}  (mix hotcode.rollback, signed by alice and bob)")
    t0 = System.monotonic_time(:millisecond)
    hooks = hook_mark(run)

    {out, status} =
      mix(["hotcode.rollback", deploy_url()] ++ both_keys(run), dev_dir(run), run)

    log(run, "rollback-v#{from}", out)
    if status != 0, do: fail("rollback failed (exit #{status}):\n#{out}")

    killed =
      Regex.run(~r/"?killed"?(?::| =>) \[([^\]]*)\]/, out, capture: :all_but_first) || ["?"]

    IO.puts(
      "  signed rollback accepted; processes killed: #{if killed == [""], do: "none", else: hd(killed)}"
    )

    print_hooks(run, hooks)

    skipped = if from in @regression, do: Enum.uniq([from | run["skipped"]]), else: run["skipped"]
    write_run(%{run | "current" => to, "stack" => rest, "skipped" => skipped})
    IO.puts("node now on v#{to} (#{System.monotonic_time(:millisecond) - t0} ms)")
  end

  defp goto(_run, n) when n < 1 or n > @last, do: fail("versions are 1..#{@last}")

  defp goto(run, n) do
    v = next_up(run)

    cond do
      run["current"] == n ->
        IO.puts("the node runs v#{n}")

      n < run["current"] ->
        down(run)
        goto(read_run(), n)

      # `up` skips a release the node has already refused, so it may overshoot: stop here
      v == nil or v > n ->
        IO.puts("the node runs v#{run["current"]}; v#{n} was refused or rolled back")

      true ->
        deploy(run, v)
        if read_run()["current"] == run["current"], do: fail("v#{v} was not deployed")
        goto(read_run(), n)
    end
  end

  # the next version above the current one that the node has not refused (or seen rolled
  # back as a regression) yet
  defp next_up(%{"current" => c} = run),
    do: Enum.find((c + 1)..@last//1, &(&1 not in run["refused"] and &1 not in run["skipped"]))

  defp deploy(run, v) do
    step("up: v#{run["current"]} -> v#{v}  #{@changes[v]}")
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
      IO.puts("  new migration: mix ecto.migrate, BEFORE the deploy")
      mix!(["ecto.migrate"], dev, run)
    end

    # the build runs at low priority: on a real deploy it would not share the node's machine
    mix!(["compile"], dev, run)
    hooks = hook_mark(run)
    t0 = System.monotonic_time(:millisecond)

    {out, status} =
      cond do
        v == @two_person -> two_person(run, v)
        v == @requires -> with_requires(run)
        true -> mix(["hotcode.deploy", deploy_url(), "--json"] ++ both_keys(run), dev, run)
      end

    ms = System.monotonic_time(:millisecond) - t0
    log(run, "deploy-v#{v}", out)

    if v != @two_person do
      print_deploy(last_attempt(out))
      IO.puts("  --json: " <> cli_result(last_attempt(out), status))
    end

    cond do
      status == 0 ->
        print_hooks(run, hooks)
        patches = Map.put(Map.get(run, "patches", %{}), "#{v}", patch_version(out))

        write_run(
          Map.merge(run, %{"current" => v, "stack" => [v | run["stack"]], "patches" => patches})
        )

        IO.puts("node now on v#{v} (#{ms} ms: build the patch, sign, send, apply)")

        if v in @bad,
          do: fail("v#{v} was supposed to be REFUSED by the node, and it was deployed")

      v in @bad and out =~ "migration_failed" ->
        run = %{run | "refused" => Enum.uniq([v | run["refused"]])}
        write_run(run)

        IO.puts(
          "\e[33mREFUSED by the node, as intended\e[0m (#{ms} ms): everything was put back, it " <>
            "still runs v#{run["current"]}. " <>
            if(n = next_up(run), do: "`up` now goes to v#{n}.", else: "`up` has nothing left.")
        )

      out =~ "vetoed_by_hook" ->
        IO.puts(
          "\e[33mVETOED by the node's before_deploy hook (Pulse.Hooks: :maintenance_window)\e[0m " <>
            "(#{ms} ms): nothing was loaded, it still runs v#{run["current"]}. " <>
            "`elixir ctl.exs maintenance off`, then `up` again."
        )

      true ->
        fail("deploy of v#{v} failed (exit #{status}); full output in #{run["work"]}/logs")
    end
  end

  # Two people, two keys, one patch file: alice builds and signs, a push with ONE signature is
  # refused, bob signs; the push is still refused because the patch changes an Application
  # callback and nobody asked for a restart; the patch is built again with --restart-app,
  # both sign it (bob sees "RESTARTS: pulse_stats (in place)"), and the push goes through.
  defp two_person(run, v) do
    dev = dev_dir(run)
    patch = Path.join(run["work"], "v#{v}.hcp")
    alice = ["--key", key(run, "alice")]
    build = ["hotcode.build", deploy_url(), "--out", patch] ++ alice
    sign = fn who -> ["hotcode.sign", patch, "--yes", "--key", key(run, who)] end
    push = ["hotcode.push", patch, deploy_url()] ++ alice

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

  # v11 is signed with `--requires`, which names releases that must be live on the node. First
  # it names v7's patch, which was rolled back (or a release that never existed): the node
  # refuses it before anything is loaded (exit 4). Then it names v10's patch, which is live.
  defp with_requires(run) do
    patches = Map.get(run, "patches", %{})
    gone = if 7 in run["skipped"], do: patches["7"], else: nil
    gone = gone || "never-deployed"
    live = patches["10"] || fail("v10's patch version is not known: deploy v10 with `up` first")

    deploy = fn req ->
      ["hotcode.deploy", deploy_url(), "--json", "--requires", req] ++ both_keys(run)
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
        "exit #{status}, ok true, status #{j["status"]}"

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

  defp maintenance(run, on?) do
    flag = maintenance_flag(run)

    if on? do
      File.write!(flag, "deploys are vetoed while this file exists\n")

      IO.puts(
        "maintenance window ON: the node's before_deploy hook (Pulse.Hooks) vetoes every deploy while #{flag} exists"
      )
    else
      File.rm(flag)
      IO.puts("maintenance window OFF: deploys are accepted again")
    end
  end

  # Persistence: the node is stopped and started again from the SAME checkout, which still
  # holds v1 on disk. What it runs afterwards comes from its store: every patch it had applied
  # (and not rolled back) is verified again and re-applied before the application starts.
  defp restart(run) do
    step("restart: the node's VM is stopped and started again (its checkout on disk is still v1)")
    t0 = System.monotonic_time(:millisecond)
    hooks = hook_mark(run)
    # a feed connection open across the stop: a real shutdown, so Pulse.Feed says bye
    probe = feed_open()

    if alive?(run["node_pid"]) do
      System.cmd("kill", [run["node_pid"]], stderr_to_stdout: true)
      wait_dead(run["node_pid"], 100)
    end

    IO.puts("  feed: a connection open across the stop #{feed_after_stop(probe)}")

    for p <- [@web, @feed, @deploy], do: wait_free(p, 100)
    IO.puts("  stopped os pid #{run["node_pid"]}")
    stored = Path.wildcard(Path.join([run["work"], "store", "*.hcp"]))
    IO.puts("  store: #{length(stored)} signed patch(es) on disk, re-verified at boot")
    # the same build as before: nothing is compiled, and the dependencies are not re-checked
    # (the dev checkout shares the deps directory and has moved it on)
    run = launch_node(run, ["--no-compile", "--no-deps-check"])

    print_hooks(run, hooks)

    {out, st} =
      mix(
        ["hotcode.status", deploy_url(), "--json", "--key", key(run, "alice")],
        dev_dir(run),
        run
      )

    history = out |> json_line() |> find_key("history")
    IO.puts("  hotcode.status --json (exit #{st}): history #{JSON.encode!(history)}")

    IO.puts(
      "node restarted (os pid #{run["node_pid"]}, #{System.monotonic_time(:millisecond) - t0} ms); " <>
        "it should answer as v#{run["current"]} without any deploy"
    )
  end

  defp status(run) do
    IO.puts("node runs v#{run["current"]}: #{@changes[run["current"]]}")
    IO.puts("deployed on top of v1: #{inspect(Enum.reverse(run["stack"]))}")

    if run["refused"] != [],
      do: IO.puts("refused by the node: #{Enum.join(run["refused"], ", ")}")

    if run["skipped"] != [],
      do: IO.puts("rolled back for good: #{Enum.join(run["skipped"], ", ")}")

    if File.exists?(maintenance_flag(run)), do: IO.puts("maintenance window ON")

    case next_up(run) do
      nil -> IO.puts("up:   nothing, v#{@last} is the last")
      v -> IO.puts("up:   v#{v}, #{@changes[v]}")
    end

    case run["stack"] do
      [] -> IO.puts("down: nothing, v1 is what the node booted")
      [_ | rest] -> IO.puts("down: back to v#{List.first(rest, 1)}")
    end

    IO.puts(
      "node pid #{run["node_pid"]} #{if alive?(run["node_pid"]), do: "alive", else: "NOT RUNNING"}"
    )

    IO.puts("work dir #{run["work"]}")
  end

  # -- stop -----------------------------------------------------------------------------

  defp stop(run, keep?) do
    for pid <- [run["node_pid"]], alive?(pid) do
      System.cmd("kill", [pid], stderr_to_stdout: true)
    end

    wait_dead(run["node_pid"], 50)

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
  defp keys(run), do: Path.join(run["work"], "keys")
  defp key(run, who), do: Path.join(keys(run), "#{who}.key")
  defp both_keys(run), do: ["--key", key(run, "alice"), "--key", key(run, "bob")]
  defp maintenance_flag(run), do: Path.join(run["work"], "MAINTENANCE")
  defp hook_log(run), do: Path.join(run["work"], "hooks.log")
  defp deploy_url, do: "http://127.0.0.1:#{@deploy}"

  defp env(run),
    do: [
      {"HOTCODE_PATH", @hotcode},
      {"MIX_DEPS_PATH", Path.join(run["work"], "deps")},
      {"DATABASE_URL", "ecto://postgres@127.0.0.1:#{run["pg_port"]}/pulse"}
    ]

  # nice: the compiler shares this machine with the node; it must not steal the node's CPU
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

    if m = Regex.run(~r/"migrated" => (\d+)/, out),
      do: IO.puts("  deployed: #{Enum.at(m, 1)} process(es) migrated")
  end

  # Pulse.Hooks writes a line for every deploy and rollback it is told about
  defp hook_mark(run) do
    case File.stat(hook_log(run)) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  defp print_hooks(run, from) do
    with {:ok, body} <- File.read(hook_log(run)) do
      body
      |> binary_part(from, byte_size(body) - from)
      |> String.split("\n", trim: true)
      |> Enum.each(fn l ->
        text = l |> String.split(" ", parts: 2) |> List.last()
        # Pulse.Feed.terminate/2 writes to the same log
        IO.puts("  " <> if(String.starts_with?(text, "feed: "), do: text, else: "hook: " <> text))
      end)
    end
  end

  defp log(run, name, out) do
    dir = Path.join(run["work"], "logs")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "#{System.os_time(:millisecond)}-#{name}.log"), out)
  end

  defp feed_open do
    opts = [:binary, packet: :line, active: false]

    with {:ok, s} <- :gen_tcp.connect(~c"127.0.0.1", @feed, opts, 2_000),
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
        fail("the node exited while starting; its log (#{log}):\n#{File.read!(log)}")

      tries == 0 ->
        fail("the node did not open port #{port}; see #{log}")

      true ->
        Process.sleep(200)
        wait_port(port, pid, log, tries - 1)
    end
  end
end

Ctl.main(System.argv())
