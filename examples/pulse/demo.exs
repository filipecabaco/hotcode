#!/usr/bin/env elixir
#
# The whole walkthrough, automated: exactly the commands of README.md, with the checker running
# in parallel, then a verdict.
#
#   elixir examples/pulse/demo.exs [--keep]
#
# Needs what ctl.exs needs (elixir/mix, cargo, initdb/pg_ctl/createdb, psql, epmd) and the ports
# of the three nodes free (4043/4044/4752, 4053/4054/4762, 4063/4064/4772). It runs
# `ctl.exs start` (its own throwaway Postgres on a free port, three nodes pulse_a, pulse_b and
# pulse_c connected by Erlang distribution, a dev checkout, two signing keys), starts
# `check.exs` (6 websockets and 2 TCP connections per node), and moves the cluster:
#
#   up v2 (a rolling deploy across the three nodes, then the version table);
#   c set to :report; v3 pushed to a and b only (two releases live at once); v4, signed with
#   --requires v3, refused at :plan by c, which lacks v3; c set to :converge, and c pulls v3
#   from a peer's store by itself; v4 (refused: its migration raises), v5 (refused: no
#   downgrade clause); c's health gate made to fail, v6 rolled and UNDONE on every node it had
#   reached; c healthy, v6 (dependency bump), v7 (the regression), down;
#   maintenance on c, up v8 (vetoed at :plan by c's hook); v8 pushed to a and b only, signed
#   with a 10 s deadman policy; c gives up pulling (its hook vetoes), nothing is undone in
#   :converge; mode :auto: the deadman undoes v8 on a and b; back to :converge, maintenance off;
#   up v8 (a supervisor child added), v9 (the child used; the TCP feed's process replaced), v10
#   (an application restarted in place, signed by two people), v11 (the feed's ETS table rows
#   rewritten; signed with --requires), v12 (refused: its table could not be rolled back), then
#   down x5: v11 -> v10 -> v9 -> v8 -> v6 -> v3
#
# with the real mix tasks, stops the checker, RESTARTS the three nodes (they must come back on v3
# from their stores, with no deploy), runs the checker again while the cluster goes down x2 to
# v1, and checks what both checkers recorded against when each move really happened. Then
# `ctl.exs stop` removes all of it (the nodes and Postgres are stopped by pid and data
# directory, nothing else is touched). Exit status 0 only if the verdict is green.

defmodule Demo do
  @root Path.expand(__DIR__)
  @settle_ms 3_000
  @tags ["a", "b", "c"]

  # {name, ctl.exs arguments, ms to stay on it afterwards, what it shows}. The checker runs
  # from the first move; `:restart` stops it, restarts the nodes and starts a second one.
  @plan [
    {:v2, ["up"], @settle_ms, "v2  rolled across a, b, c: struct gains a field"},
    {:c_report, ["cluster", "mode", "report", "c"], 0, "c only watches (:report)"},
    {:v3_ab, ["up", "--only", "a,b"], 2_000, "v3  on a and b only: two releases live"},
    {:v4_req, ["up"], 1_000, "v4  REFUSED at :plan by c: --requires v3"},
    {:c_converge, ["cluster", "mode", "converge", "c"], 0, "c may pull now (:converge)"},
    {:c_caught_up, ["cluster", "wait"], @settle_ms, "c pulls v3 from a peer's store"},
    {:v4, ["up"], @settle_ms, "v4  REFUSED: its migration raises"},
    {:v5, ["up"], @settle_ms, "v5  REFUSED: no downgrade clause"},
    {:sick, ["health", "c", "fail"], 0, "c's health gate fails from now on"},
    {:v6_undone, ["up"], @settle_ms, "v6  UNDONE: c's health gate failed"},
    {:well, ["health", "c", "ok"], 0, "c's health gate passes again"},
    {:v6, ["up"], @settle_ms, "v6  dependency bump: phoenix, jason"},
    # the regression stays live this long, so the checker sees plenty of it
    {:v7, ["up"], 5_000, "v7  REGRESSION: wrong answers"},
    {:down7, ["down"], @settle_ms, "back to v6"},
    {:maint_on, ["maintenance", "on", "c"], 0, "c's hook vetoes deploys from now"},
    {:vetoed, ["up"], 2_000, "v8  VETOED at :plan by c's hook"},
    {:v8_ab, ["up", "--only", "a,b", "--auto-rollback-after", "10s"], 0,
     "v8  on a and b, signed with a 10 s deadman"},
    {:gave_up, ["cluster", "wait", "gave-up"], 0, "c gives up; :converge undoes nothing"},
    {:auto, ["cluster", "mode", "auto"], 0, "mode :auto on every node"},
    {:deadman, ["cluster", "wait"], @settle_ms, "the deadman undoes v8 on a and b"},
    {:converge, ["cluster", "mode", "converge"], 0, "back to :converge"},
    {:maint_off, ["maintenance", "off", "c"], 0, "deploys allowed on c again"},
    {:v8, ["up"], @settle_ms, "v8  supervisor child added, unused"},
    {:v9, ["up"], @settle_ms, "v9  child used; feed process swapped"},
    {:v10, ["up"], @settle_ms, "v10 app restarted in place, 2 signers"},
    {:v11, ["up"], @settle_ms, "v11 table rows migrated; --requires"},
    {:v12, ["up"], @settle_ms, "v12 REFUSED: the table has no way back"},
    {:down11, ["down"], @settle_ms, "back to v10 (table rows downgraded)"},
    {:down10, ["down"], @settle_ms, "back to v9 (app restarted again)"},
    {:down9, ["down"], @settle_ms, "back to v8 (feed swapped back)"},
    {:down8, ["down"], @settle_ms, "back to v6 (child removed)"},
    {:down6, ["down"], @settle_ms, "back to v3 (bump undone)"},
    {:restart, ["restart"], 0, "nodes RESTARTED, patches re-applied"},
    {:down3, ["down"], @settle_ms, "back to v2"},
    {:down2, ["down"], @settle_ms, "back to v1"}
  ]

  # what Pulse.Hooks logs when the stats application was restarted with its counter's state
  @stats_restored "pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0"

  def plan, do: @plan
  def settle_ms, do: @settle_ms

  def run(keep?) do
    tag = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    scratch = Path.join(System.tmp_dir!(), "hotcode_pulse_demo_#{tag}")
    File.mkdir_p!(scratch)
    run_file = Path.join(scratch, "run.json")
    System.put_env("PULSE_RUN", run_file)
    a = checker_files(scratch, "a")
    b = checker_files(scratch, "b")
    started = System.monotonic_time(:second)

    try do
      say("elixir ctl.exs start")
      ctl!(["start"])
      pg_port = (run_file |> File.read!() |> JSON.decode!())["pg_port"]

      say("elixir check.exs   (in parallel, until the nodes are restarted)")
      checker = start_checker(a)
      Process.sleep(@settle_ms)
      healthy!(a)

      {moves, {status_a, nif_rows, checker}} =
        Enum.map_reduce(@plan, {nil, nil, checker}, fn
          {:restart, _, _, _} = step, {nil, nil, checker} ->
            # Postgres facts only the database knows, read before ctl.exs stop removes it
            nif_rows = psql(pg_port, "select count(*) from hits where nif is not null")
            status_a = stop_checker(checker, a)
            restart = move(step)
            say("elixir check.exs   (again, against the restarted nodes)")
            checker = start_checker(b)
            Process.sleep(@settle_ms)
            healthy!(b)
            {restart, {status_a, nif_rows, checker}}

          step, acc ->
            {move(step), acc}
        end)

      status_b = stop_checker(checker, b)
      ok? = verdict(checks(a.events, b.events, Map.new(moves), status_a, status_b, nif_rows))
      IO.puts("(the moves and both checkers took #{System.monotonic_time(:second) - started} s)")
      ok?
    after
      kill_checker()
      if File.exists?(run_file), do: ctl(["stop" | if(keep?, do: ["--keep"], else: [])])
      if keep?, do: IO.puts("kept: #{scratch}"), else: File.rm_rf(scratch)
    end
  end

  defp move({name, args, pause, _label}) do
    say("elixir ctl.exs #{Enum.join(args, " ")}")
    t0 = wall()
    out = ctl!(args)
    t1 = wall()
    Process.sleep(pause)
    {name, %{args: args, t0: t0, t1: t1, out: out}}
  end

  defp verdict(checks) do
    say("Demo checks (the checkers' recordings against when each move happened)")

    for {text, ok?} <- checks,
        do: IO.puts("  #{if ok?, do: "\e[32m[ok]\e[0m  ", else: "\e[31m[FAIL]\e[0m"} #{text}")

    ok? = Enum.all?(checks, &elem(&1, 1))

    say(
      if ok?,
        do: "\e[32mDEMO: GREEN\e[0m",
        else: "\e[31mDEMO: RED\e[0m (the nodes' logs and every mix output are kept with --keep)"
    )

    ok?
  end

  # -- what the checkers recorded, against when each move happened ------------------------

  @doc "Every check, `{text, ok?}`: both checkers' recordings against the moves (also used by tui.exs)."
  def checks(events_a, events_b, m, status_a, status_b, nif_rows) do
    {sa, fa} = recording(events_a)
    {sb, _fb} = recording(events_b)
    nodes = sa["nodes"]
    windows = for t <- @tags, w <- nodes[t]["windows"], do: Map.put(w, "node", t)

    # every failure must sit between the v7 deploy and the end of its rollback
    in_regression = fn f -> f["t"] >= m.v7.t0 and f["t"] <= m.down7.t1 + 500 end
    {inside, outside} = Enum.split_with(fa, in_regression)
    # only format 3 says which Rust library answered
    nifs = for w <- windows, String.ends_with?(w["key"], "f3"), uniq: true, do: w["nif"]
    moves_seen = for t <- @tags, mv <- nodes[t]["moves"], do: mv
    # when a node first answered as `key`, and when it moved there (its move's start)
    first_on = fn t, key ->
      Enum.find_value(nodes[t]["windows"], &(&1["key"] == key && &1["from"]))
    end

    feed = sa["feed"]
    per_node = feed["per_node"]
    swaps = feed["replacements"]
    during = fn r, mv -> r["at"] >= m[mv].t0 and r["at"] <= m[mv].t1 + 500 end

    # the nodes the failed roll of v6 had reached, which it undid (pulse_a first, c failed)
    undone = Regex.scan(~r/pulse_(\w) undone/, m.v6_undone.out) |> Enum.map(&Enum.at(&1, 1))
    lagged = ["a", "b"]

    # where each node's long-lived clients went, and the notices each node's hooks sent
    f = fn v -> if v in [1, 2], do: "v#{v}/f#{v}", else: "v#{v}/f3" end

    expected_path = fn t ->
      Enum.map(
        [1, 2, 3] ++
          if(t in undone, do: [6, 3], else: []) ++
          [6, 7, 6] ++
          if(t in lagged, do: [8, 6], else: []) ++ [8, 9, 10, 11, 10, 9, 8, 6, 3],
        f
      )
    end

    expected_notices = fn t ->
      [{"deployed", 2}, {"deployed", 3}] ++
        if(t in undone, do: [{"deployed", 6}, {"rolled_back", 3}], else: []) ++
        [{"deployed", 6}, {"deployed", 7}, {"rolled_back", 6}] ++
        if(t in lagged, do: [{"deployed", 8}, {"rolled_back", 6}], else: []) ++
        [{"deployed", 8}, {"deployed", 9}, {"deployed", 10}, {"deployed", 11}] ++
        [{"rolled_back", 10}, {"rolled_back", 9}, {"rolled_back", 8}, {"rolled_back", 6}] ++
        [{"rolled_back", 3}]
    end

    notices = Enum.group_by(sa["notices"], & &1["from"], &{&1["event"], &1["v"]})
    paths = Map.new(@tags, &{&1, nodes[&1]["path"]})

    # what ctl.exs printed from each `mix hotcode.deploy --json`: the exit code and the last line
    # (the last one: v11's first attempt is refused on purpose, see REQUIRES)
    json = fn mv ->
      ~r/--json: (exit \d+, [^\n]*)/
      |> Regex.scan(m[mv].out, capture: :all_but_first)
      |> List.last()
    end

    rolled = [:v2, :v6, :v7, :v8, :v9, :v11]
    failed = [:v4, :v5, :v12]
    patch = fn mv -> Regex.run(~r/^\s+patch (\d+):/m, m[mv].out, capture: :all_but_first) end
    p3 = patch.(:v3_ab) |> List.wrap() |> List.first()
    p8 = patch.(:v8_ab) |> List.wrap() |> List.first()

    # the rolling deploy of v2, as the clients of each node saw it: one node after another
    v2_at =
      for t <- @tags,
          mv <- nodes[t]["moves"],
          mv["to"] == "v2/f2",
          into: %{},
          do: {t, mv["at"]}

    v2_order = v2_at |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
    v2_t0 = v2_at |> Map.values() |> Enum.min(fn -> 0 end)

    # the window in which c still answered v2 while a and b answered v3
    v3_on = fn t -> Enum.find_value(nodes[t]["moves"], &(&1["to"] == "v3/f3" && &1["at"])) end
    mixed_from = max(v3_on.("a") || 0, v3_on.("b") || 0)
    mixed_to = v3_on.("c") || 0
    mixed_fails = Enum.count(fa, &(&1["t"] >= mixed_from and &1["t"] <= mixed_to))

    # ticks that crossed releases: v2 and v3 were live together only while c lagged
    v3_to_v2 =
      sa["mixed"]
      |> Enum.filter(
        &(&1["from"] in ["a", "b"] and &1["from_v"] == 3 and &1["to"] == "c" and
            &1["to_key"] == "v2/f2")
      )
      |> Enum.map(& &1["ticks"])
      |> Enum.sum()

    v2_to_v3 =
      sa["mixed"]
      |> Enum.filter(&(&1["from"] == "c" and &1["from_v"] == 2 and &1["to_key"] == "v3/f3"))
      |> Enum.map(& &1["ticks"])
      |> Enum.sum()

    # the deadman, as pulse_a's audit trail recorded it
    deadman =
      Regex.run(
        ~r/a audit: cluster_auto_rollback: coordinator (\S+), release (\d+), undone on (\S+), laggards (\S+), why ([^\n]*)/,
        m.deadman.out
      )

    why = fn key ->
      case deadman && Regex.run(~r/\b#{key}: (\d+)/, List.last(deadman)) do
        [_, n] -> String.to_integer(n)
        _ -> 0
      end
    end

    {dm_up, dm_known, dm_elapsed} = {why.("up"), why.("known"), why.("elapsed_ms")}

    pulled =
      Regex.run(
        ~r/c audit: cluster_converge_attempt \d+: ok, source (pulse_\w), versions (\d+)/,
        m.c_caught_up.out
      )

    v8_on = fn t -> first_on.(t, "v8/f3") end

    swapped =
      "feed: terminate/2 while swapping: #{per_node} connection(s) handed over, none closed"

    count = fn text, s -> length(String.split(text, s)) - 1 end

    [
      {"the checker's own verdict is green (exit #{status_a}); brand-new clients that asked while " <>
         "their node switched and got a reply mixing the two releases (tolerated, a library limit): " <>
         "#{length(sa["fresh_mixed"] || [])} in the first run, #{length(sb["fresh_mixed"] || [])} after the restart",
       status_a == 0},
      {"the long-lived clients of each node went where each node went: " <>
         Enum.map_join(@tags, "; ", &"#{&1}: #{Enum.join(paths[&1], " -> ")}"),
       Enum.all?(@tags, &(paths[&1] == expected_path.(&1)))},
      {"after each of the #{length(moves_seen)} moves (counted per node) EVERY long-lived client of " <>
         "that node got the new format (slowest: #{moves_seen |> Enum.map(& &1["max_ms"]) |> Enum.max(fn -> "?" end)} ms after the first)",
       moves_seen != [] and
         Enum.all?(moves_seen, &(&1["reached"] == &1["clients"] and &1["missing"] == []))},
      # the cluster
      {"ROLLING: v2 went to the nodes one after another (#{Enum.map_join(v2_order, ", ", &"#{&1} +#{v2_at[&1] - v2_t0} ms")}); " <>
         "each rolling deploy (#{length(rolled)} with mix hotcode.deploy, and v10) answered for 3 nodes and pulse_a's " <>
         "version table then showed all three on the new release: converged",
       length(v2_order) == 3 and v2_at |> Map.values() |> Enum.uniq() |> length() == 3 and
         Enum.all?(rolled, &(json.(&1) == ["exit 0, ok true, status deployed, 3 node(s)"])) and
         Enum.all?(rolled ++ [:v10], fn mv ->
           m[mv].out =~
             ~r/version table on pulse_a@127.0.0.1: converged, 3 of 3 up, every node on pulse v\d+/
         end)},
      {"MIXED: v3 went to a and b only; for #{mixed_to - mixed_from} ms c answered v2/f2 while a and b " <>
         "answered v3/f3, every answer verified (#{mixed_fails} failures in that window); ticks crossed " <>
         "releases both ways: #{v3_to_v2} from v3 nodes reached c's clients on v2, #{v2_to_v3} from c (v2) " <>
         "reached clients on v3",
       mixed_to - mixed_from > 1_000 and mixed_fails == 0 and v3_to_v2 > 0 and v2_to_v3 > 0},
      {"REQUIRES across nodes: v4, signed with --requires #{p3} (v3's patch, live on a and b), was " <>
         "refused at :plan by pulse_c, which did not have it, before any node ran v4 (exit 4)",
       is_binary(p3) and m.v4_req.out =~ "REFUSED at :plan by pulse_c" and
         m.v4_req.out =~ "requires_not_applied" and m.v4_req.out =~ p3 and
         m.v4_req.out =~ "live elsewhere: pulse_a, pulse_b" and
         json.(:v4_req) == ["exit 4, ok false, error.kind refused (exit_code 4)"]},
      {"CONVERGE: c, behind in :report mode, did not move; in :converge it pulled v3 by itself " <>
         "#{(mixed_to - m.c_converge.t1) |> max(0)} ms after the mode changed (after_ms 3000): " <>
         "#{if pulled, do: "from #{Enum.at(pulled, 1)}'s store, release #{Enum.at(pulled, 2)}", else: "no pull in the audit trail"}; " <>
         "its converge state is :done",
       pulled != nil and Enum.at(pulled, 2) == p3 and mixed_to > m.c_converge.t0 and
         mixed_to - m.c_converge.t1 >= 2_500 and
         m.c_caught_up.out =~ "pulse_c@127.0.0.1: mode :converge, converge state :done"},
      {"HEALTH: with c's health gate failing, the roll of v6 reached c and stopped; every node it " <>
         "had reached was undone (#{Enum.join(undone, ", ")}), the cluster stayed on v3, no client saw a failure",
       m.v6_undone.out =~ "UNDONE: the health gate failed on pulse_c" and "a" in undone and
         "c" in undone and not (m.v6_undone.out =~ "NOT undone") and
         m.v6_undone.out =~ "every node on pulse v3" and
         json.(:v6_undone) == ["exit 5, ok false, error.kind failed (exit_code 5)"]},
      {"DEADMAN: v8 was signed with --auto-rollback-after 10s and pushed to a and b; c, in its " <>
         "maintenance window, gave up pulling after 3 attempts; in :converge nothing was undone after the deadline",
       is_binary(p8) and
         m.v8_ab.out =~
           "AUTO-ROLLBACK: undone cluster-wide if a reachable node has not progressed after 10 s" and
         m.gave_up.out =~ "pulse_c@127.0.0.1: mode :converge, converge state :failed, attempts 3" and
         m.gave_up.out =~ "vetoed_by_hook" and
         m.gave_up.out =~
           "pulse_a@127.0.0.1: mode :converge, deadline passed, still runs #{p8}: NOT undone" and
         m.gave_up.out =~
           "pulse_b@127.0.0.1: mode :converge, deadline passed, still runs #{p8}: NOT undone"},
      {"DEADMAN: in :auto the coordinator #{deadman && Enum.at(deadman, 1)} undid v8 (#{p8}) on " <>
         "#{deadman && Enum.at(deadman, 3)}, laggard #{deadman && Enum.at(deadman, 4)}, #{dm_elapsed} ms " <>
         "after it was applied, with #{dm_up} of #{dm_known} nodes visible (a strict majority); " <>
         "the cluster is on v6 again and c never answered as v8 before its window ended",
       deadman != nil and Enum.at(deadman, 1) == "pulse_a" and Enum.at(deadman, 2) == p8 and
         Enum.at(deadman, 4) == "pulse_c" and dm_up * 2 > dm_known and dm_elapsed >= 10_000 and
         m.deadman.out =~ "converged on v6" and
         Enum.all?(["a", "b"], &(is_integer(v8_on.(&1)) and v8_on.(&1) >= m.v8_ab.t0)) and
         is_integer(v8_on.("c")) and v8_on.("c") > m.maint_off.t1},
      # the single-node features, now on three nodes
      {"the nodes refused v4 and said why: #{refusal(m.v4.out)}",
       m.v4.out =~ "REFUSED" and m.v4.out =~ "invalid Unix time"},
      {"the nodes refused v5 and said why: #{refusal(m.v5.out)}",
       m.v5.out =~ "REFUSED" and m.v5.out =~ "has no downgrade(2, _) clause"},
      {"every failure the checker saw (#{length(fa)}) happened while v7 was live, none outside it (#{length(outside)})",
       outside == [] and inside != []},
      {"the regression showed both bugs: wrong checksums (#{count_kind(inside, "wrong_checksum")}) and skipped ticks (#{count_kind(inside, "tick_gap")})",
       count_kind(inside, "wrong_checksum") > 0 and count_kind(inside, "tick_gap") > 0},
      {"every reply in format 3 was computed by the NEW Rust module (nif #{Enum.join(nifs, ",")})",
       nifs == ["2"]},
      {"the column added before v3 (expand) was written: #{nif_rows} rows record their NIF",
       nif_rows > 0},
      # hooks
      {"HOOK: during c's maintenance window c's before_deploy hook vetoed the roll of v8 at :plan, " <>
         "and nothing answered as v8 before the deadman push",
       m.vetoed.out =~ "VETOED by pulse_c" and m.vetoed.out =~ "maintenance_window" and
         Enum.all?(@tags, &(is_integer(v8_on.(&1)) and v8_on.(&1) > m.vetoed.t1))},
      {"HOOK: after_deploy/after_rollback on each node announced the moves that changed its code, " <>
         "and nothing else, to every client of every node: " <>
         Enum.map_join(@tags, ", ", &"#{&1} #{length(notices[&1] || [])}"),
       Enum.all?(@tags, &(notices[&1] == expected_notices.(&1))) and
         Enum.all?(sa["notices"], &(&1["reached"] == 3 * per_client(sa)))},
      # supervision tree
      {"TREE: v8 added Pulse.Census to each node's running tree, its rollback removed it again",
       count.(m.v8.out, "Pulse.Workers: added Pulse.Census") == 3 and
         count.(m.down8.out, "Pulse.Workers: removed Pulse.Census") == 3},
      {"TREE: only v9, the next deploy, used it: #{sa["census"]["ticks"]} ticks counted the clients " <>
         "joined to their node (#{sa["census"]["min"]}..#{sa["census"]["max"]}), the first after v9 was pushed",
       sa["census"]["ticks"] > 0 and is_integer(sa["census"]["first_at"]) and
         sa["census"]["first_at"] >= m.v9.t0},
      # swap
      {"SWAP: v9 changed the feed's child spec and its rollback changed it back: on each node the " <>
         "process behind its #{per_node} TCP connections was replaced twice (#{length(swaps)} replacements), " <>
         "during those two moves, no connection reopened, #{feed["lines"]} lines answered once and in order " <>
         "(their counts are rows of the feed's table: the keeper held it while its owner was replaced)",
       count.(m.v9.out, "Pulse.Workers: changed Pulse.Feed") == 3 and
         count.(m.down9.out, "Pulse.Workers: changed Pulse.Feed") == 3 and
         Enum.all?(@tags, fn t ->
           mine = Enum.filter(swaps, &(&1["node"] == t))

           length(mine) == 2 and Enum.all?(mine, &(&1["conns"] == per_node)) and
             during.(Enum.at(mine, 0), :v9) and during.(Enum.at(mine, 1), :down9)
         end)},
      {"SWAPPING?: each replaced feed process ran terminate/2 in both swaps with swapping?() true " <>
         "and closed none of its #{per_node} connections; on the real shutdown before the restart it " <>
         "said bye: #{feed_bye(m.restart.out)}",
       count.(m.v9.out, swapped) == 3 and count.(m.down9.out, swapped) == 3 and
         m.restart.out =~ ~s(got "bye" and was closed by the node) and
         m.restart.out =~ ~r/feed: terminate\/2 on :shutdown: said bye to \d+ connection/},
      # application restart + two signers
      {"TWO SIGNERS: v10 pushed with one signature was refused (insufficient_signatures), with " <>
         "two but without --restart-app it was refused (application_callback), then rolled across the nodes",
       m.v10.out =~ "refused, as intended (insufficient_signatures)" and
         m.v10.out =~ "refused, as intended (application_callback)" and
         m.v10.out =~ "head now v10"},
      {"APP RESTART: each node's stats application's start/2 generations went " <>
         "#{Enum.map_join(@tags, ", ", &"#{&1} #{Enum.join(sa["stats"]["apps"][&1], " -> ")}")} " <>
         "(restarted in place by v10 and by its rollback), the counters went #{sa["stats"]["before"]} -> " <>
         "#{sa["stats"]["after"]}: never back, one per answer",
       Enum.all?(@tags, &(sa["stats"]["apps"][&1] == [1, 2, 1])) and
         count.(m.v10.out, @stats_restored) == 3 and count.(m.down10.out, @stats_restored) == 3 and
         sa["stats"]["after"] - sa["stats"]["before"] == sa["replies"] + sa["fresh"] and
         not Enum.any?(fa, &(&1["kind"] == "stats_went_back"))},
      # ETS tables
      {"TABLE: v11 rewrote each node's feed table rows v1 -> v2 through upgrade/2 and its rollback took " <>
         "them back through downgrade/2, #{per_node} rows each time, while their connections kept counting",
       count.(m.v11.out, "table :pulse_feed rows v1 -> v2 (#{per_node} rows)") == 3 and
         count.(m.down11.out, "table :pulse_feed rows v2 -> v1 (#{per_node} rows)") == 3},
      {"TABLE: the nodes refused v12 and said why: #{refusal(m.v12.out)}; the rows stayed on v2",
       m.v12.out =~ "REFUSED" and m.v12.out =~ "could not be rolled back" and
         m.v12.out =~ "add the downgrade clause" and not (m.v12.out =~ "table :pulse_feed rows") and
         m.down11.out =~ "rows v2 -> v1"},
      # requires + the CLI contract
      {"REQUIRES: v11 signed with --requires naming v7's rolled-back patch was refused before " <>
         "anything was loaded (requires_not_applied, exit 4); naming v10's live patch it was deployed",
       m.v11.out =~ ~r/--json: exit 4, ok false, error.kind refused/ and
         m.v11.out =~ "refused, as intended (requires_not_applied)" and
         m.v11.out =~ "head now v11"},
      {"CLI: every mix hotcode.deploy --json ended with a JSON line and the exit code CI reads: " <>
         "#{length(rolled)} deployed (#{inspect(json.(:v2))}), the vetoed one #{inspect(json.(:vetoed))}, " <>
         "the refused v4, v5 and v12 #{inspect(json.(:v12))}",
       Enum.all?(rolled, &(json.(&1) == ["exit 0, ok true, status deployed, 3 node(s)"])) and
         json.(:vetoed) == ["exit 4, ok false, error.kind refused (exit_code 4)"] and
         Enum.all?(failed, &(json.(&1) == ["exit 5, ok false, error.kind failed (exit_code 5)"]))},
      # persistence
      {"RESTART: each node booted from its v1 checkout and re-applied its stored patches by itself: " <>
         "#{boot_text(m.restart.out)} (and none of the rolled-back ones); mix hotcode.status --json lists 2",
       Enum.all?(@tags, &(boot_lines(m.restart.out, &1) == ["pulse v2", "pulse v3"])) and
         m.restart.out =~ ~r/hotcode.status --json \(exit 0\): history \["[^"]+","[^"]+"\]\n/ and
         m.restart.out =~ "every node on pulse v3"},
      {"RESTART: the second checker found every node on v3/f3 from the first answer, then each " <>
         "went #{Enum.join(sb["nodes"]["a"]["path"], " -> ")} with the two rollbacks; its verdict is green (exit #{status_b})",
       Enum.all?(@tags, &(sb["nodes"][&1]["path"] == ~w(v3/f3 v2/f2 v1/f1))) and status_b == 0}
    ]
  end

  # long-lived clients per node, from the first move's record
  defp per_client(s) do
    s["nodes"] |> Map.values() |> hd() |> Map.get("moves") |> hd() |> Map.get("clients")
  end

  defp recording(file) do
    ev = file |> File.stream!() |> Enum.map(&JSON.decode!/1)
    summary = Enum.find(ev, &(&1["event"] == "summary")) || raise("the checker wrote no summary")
    {summary, Enum.filter(ev, &(&1["event"] == "failure"))}
  end

  defp count_kind(fs, kind), do: Enum.count(fs, &(&1["kind"] == kind))

  defp refusal(out) do
    case Regex.run(~r/node: (.*?)(\e\[0m)?$/m, out) do
      [_, why | _] -> why
      _ -> "no reason printed"
    end
  end

  defp feed_bye(out) do
    case Regex.run(~r/feed: (a connection open across the stop [^\n]*)/, out) do
      [_, line] -> line
      _ -> "no line from ctl.exs"
    end
  end

  defp boot_lines(out, t) do
    for [_, v] <-
          Regex.scan(
            ~r/^  #{t} hook: deployed patch \d+: (pulse v\d+)[^\n]*\(while booting\)/m,
            out
          ),
        do: v
  end

  defp boot_text(out) do
    Enum.map_join(@tags, "; ", fn t ->
      case boot_lines(out, t) do
        [] -> "#{t} nothing re-applied"
        vs -> "#{t} re-applied " <> Enum.join(vs, ", ")
      end
    end)
  end

  # fail fast: if clients fail before the first move, nothing after it means anything
  defp healthy!(files) do
    ev =
      files.events |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    seconds = Enum.filter(ev, &(&1["event"] == "second"))
    failures = Enum.filter(ev, &(&1["event"] == "failure"))

    if failures != [] or Enum.all?(seconds, &(&1["replies"] == 0)),
      do: raise("the checker is not healthy before the first move:\n#{File.read!(files.log)}")

    IO.puts(
      "  healthy: #{seconds |> Enum.map(& &1["replies"]) |> Enum.sum()} replies, " <>
        "#{seconds |> Enum.map(&(&1["feed"] || 0)) |> Enum.sum()} feed lines, no failure"
    )
  end

  # -- processes --------------------------------------------------------------------------

  defp checker_files(scratch, tag),
    do: %{
      events: Path.join(scratch, "check_#{tag}.jsonl"),
      log: Path.join(scratch, "check_#{tag}.log"),
      stop: Path.join(scratch, "STOP_#{tag}")
    }

  defp ctl(args),
    do: System.cmd("elixir", [Path.join(@root, "ctl.exs") | args], stderr_to_stdout: true)

  defp ctl!(args) do
    {out, status} = ctl(args)
    IO.write(out)
    if status != 0, do: raise("elixir ctl.exs #{Enum.join(args, " ")} failed (exit #{status})")
    out
  end

  # `exec`, so the port's OS pid is the checker's VM: stopping it can only ever hit that pid
  defp start_checker(files) do
    cmd =
      "exec elixir '#{Path.join(@root, "check.exs")}' --stop '#{files.stop}' --out '#{files.events}' > '#{files.log}' 2>&1"

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :exit_status,
        args: ["-c", cmd]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    Process.put(:checker, {port, pid})
    IO.puts("  checker os pid #{pid}, log #{files.log}")
    port
  end

  # the checker prints its tables and its verdict when it stops
  defp stop_checker(port, files) do
    say("stopping the checker (it prints its tables and verdict)")
    File.write!(files.stop, "")

    status =
      receive do
        {^port, {:exit_status, status}} -> Process.delete(:checker) && status
      after
        90_000 -> raise "the checker did not stop within 90 s"
      end

    log = File.read!(files.log)

    case :binary.match(log, "Per version window") do
      {at, _} -> IO.write(binary_part(log, at, byte_size(log) - at))
      :nomatch -> IO.write(log)
    end

    status
  end

  defp kill_checker do
    with {_port, pid} <- Process.get(:checker),
         do: System.cmd("kill", ["#{pid}"], stderr_to_stdout: true)
  end

  defp psql(port, sql) do
    {out, 0} =
      System.cmd("psql", ~w(-h 127.0.0.1 -p #{port} -U postgres -d pulse -At -c) ++ [sql],
        env: [{"LC_ALL", "C"}]
      )

    out |> String.trim() |> String.to_integer()
  end

  defp say(text), do: IO.puts("\n\e[1m== #{text}\e[0m")
  defp wall, do: System.os_time(:millisecond)
end

# tui.exs loads this file for Demo.plan/0 and Demo.checks/6 and runs nothing
unless :persistent_term.get({Demo, :library}, false) do
  # exit non-zero only AFTER everything was stopped (System.halt would skip `after`)
  if Demo.run("--keep" in System.argv()) != true, do: System.halt(1)
end
