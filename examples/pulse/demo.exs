#!/usr/bin/env elixir
#
# The whole walkthrough, automated: exactly the commands of README.md, with the checker running
# in parallel, then a verdict.
#
#   elixir examples/pulse/demo.exs [--keep]
#
# Needs what ctl.exs needs (elixir/mix, cargo, initdb/pg_ctl/createdb, psql) and ports 4043,
# 4044 and 4752 free. It runs `ctl.exs start` (its own throwaway Postgres on a free port, a
# node and a dev checkout, two signing keys), starts `check.exs`, moves the node
#
#   up v2, v3, v4 (refused), v5 (refused), v6 (dependency bump), v7 (the regression), down,
#   maintenance on, up v8 (vetoed by a hook), maintenance off, up v8 (a supervisor child added),
#   v9 (the child used; the TCP feed's process replaced), v10 (an application restarted in
#   place, signed by two people), v11 (the feed's ETS table rows rewritten; signed with
#   --requires), v12 (refused: its table could not be rolled back), then down x5:
#   v11 -> v10 -> v9 -> v8 -> v6 -> v3
#
# with the real mix tasks, stops the checker, RESTARTS the node (it must come back on v3 from
# its store, with no deploy), runs the checker again while it goes down x2 to v1, and checks what
# both checkers recorded against when each move really happened. Then `ctl.exs stop` removes all
# of it (the node and Postgres are stopped by pid and data directory, nothing else is touched).
# Exit status 0 only if the verdict is green.

defmodule Demo do
  @root Path.expand(__DIR__)
  @settle_ms 3_000

  # {name, ctl.exs arguments, ms to stay on it afterwards, what it shows}. The checker runs
  # from the first move; `:restart` stops it, restarts the node and starts a second one.
  @plan [
    {:v2, ["up"], @settle_ms, "v2  struct gains a field, new reply"},
    {:v3, ["up"], @settle_ms, "v3  new Rust NIF module + a column"},
    {:v4, ["up"], @settle_ms, "v4  REFUSED: its migration raises"},
    {:v5, ["up"], @settle_ms, "v5  REFUSED: no downgrade clause"},
    {:v6, ["up"], @settle_ms, "v6  dependency bump: phoenix, jason"},
    # the regression stays live this long, so the checker sees plenty of it
    {:v7, ["up"], 5_000, "v7  REGRESSION: wrong answers"},
    {:down7, ["down"], @settle_ms, "back to v6"},
    {:maint_on, ["maintenance", "on"], 0, "a hook vetoes deploys from now"},
    {:vetoed, ["up"], 2_000, "v8  VETOED by the before_deploy hook"},
    {:maint_off, ["maintenance", "off"], 0, "deploys allowed again"},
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
    {:restart, ["restart"], 0, "node RESTARTED, patches re-applied"},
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

    try do
      say("elixir ctl.exs start")
      ctl!(["start"])
      pg_port = (run_file |> File.read!() |> JSON.decode!())["pg_port"]

      say("elixir check.exs   (in parallel, until the node is restarted)")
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
            say("elixir check.exs   (again, against the restarted node)")
            checker = start_checker(b)
            Process.sleep(@settle_ms)
            healthy!(b)
            {restart, {status_a, nif_rows, checker}}

          step, acc ->
            {move(step), acc}
        end)

      status_b = stop_checker(checker, b)
      verdict(checks(a.events, b.events, Map.new(moves), status_a, status_b, nif_rows))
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
        else: "\e[31mDEMO: RED\e[0m (the node log and every mix output are kept with --keep)"
    )

    ok?
  end

  # -- what the checkers recorded, against when each move happened ------------------------

  @doc "Every check, `{text, ok?}`: both checkers' recordings against the moves (also used by tui.exs)."
  def checks(events_a, events_b, m, status_a, status_b, nif_rows) do
    {sa, fa} = recording(events_a)
    {sb, _fb} = recording(events_b)
    windows = sa["windows"]

    # every failure must sit between the v7 deploy and the end of its rollback
    in_regression = fn f -> f["t"] >= m.v7.t0 and f["t"] <= m.down7.t1 + 500 end
    {inside, outside} = Enum.split_with(fa, in_regression)
    # only format 3 says which Rust library answered
    nifs = for w <- windows, String.ends_with?(w["key"], "f3"), uniq: true, do: w["nif"]
    moves_seen = sa["moves"]
    v8_from = Enum.find_value(windows, &(&1["key"] == "v8/f3" && &1["from"]))
    feed = sa["feed"]
    swaps = feed["replacements"]
    during = fn r, mv -> r["at"] >= m[mv].t0 and r["at"] <= m[mv].t1 + 500 end
    notices = Enum.map(sa["notices"], &{&1["event"], &1["v"]})

    expected_notices =
      [{"deployed", 2}, {"deployed", 3}, {"deployed", 6}, {"deployed", 7}, {"rolled_back", 6}] ++
        [{"deployed", 8}, {"deployed", 9}, {"deployed", 10}, {"deployed", 11}] ++
        [{"rolled_back", 10}, {"rolled_back", 9}, {"rolled_back", 8}, {"rolled_back", 6}] ++
        [{"rolled_back", 3}]

    # what ctl.exs printed from each `mix hotcode.deploy --json`: the exit code and the last line
    # (the last one: v11's first attempt is refused on purpose, see REQUIRES)
    json = fn mv ->
      ~r/--json: (exit \d+, [^\n]*)/
      |> Regex.scan(m[mv].out, capture: :all_but_first)
      |> List.last()
    end

    deployed = [:v2, :v3, :v6, :v7, :v8, :v9, :v11]
    failed = [:v4, :v5, :v12]

    swapped =
      "feed: terminate/2 while swapping: #{feed["conns"]} connection(s) handed over, none closed"

    [
      {"the checker's own verdict is green (exit #{status_a})", status_a == 0},
      {"the long-lived clients went #{Enum.join(sa["path"], " -> ")}",
       sa["path"] ==
         ~w(v1/f1 v2/f2 v3/f3 v6/f3 v7/f3 v6/f3 v8/f3 v9/f3 v10/f3 v11/f3 v10/f3 v9/f3 v8/f3 v6/f3 v3/f3)},
      {"after each of the #{length(moves_seen)} moves EVERY long-lived client got the new format " <>
         "(slowest: #{moves_seen |> Enum.map(& &1["max_ms"]) |> Enum.max(fn -> "?" end)} ms after the first)",
       moves_seen != [] and Enum.all?(moves_seen, &(&1["reached"] == 16 and &1["missing"] == []))},
      {"the node refused v4 and said why: #{refusal(m.v4.out)}",
       m.v4.out =~ "REFUSED" and m.v4.out =~ "invalid Unix time"},
      {"the node refused v5 and said why: #{refusal(m.v5.out)}",
       m.v5.out =~ "REFUSED" and m.v5.out =~ "has no downgrade(2, _) clause"},
      {"every failure the checker saw (#{length(fa)}) happened while v7 was live, none outside it (#{length(outside)})",
       outside == [] and inside != []},
      {"the regression showed both bugs: wrong checksums (#{count(inside, "wrong_checksum")}) and skipped ticks (#{count(inside, "tick_gap")})",
       count(inside, "wrong_checksum") > 0 and count(inside, "tick_gap") > 0},
      {"every reply in format 3 was computed by the NEW Rust module (nif #{Enum.join(nifs, ",")})",
       nifs == ["2"]},
      {"the column added before v3 (expand) was written: #{nif_rows} rows record their NIF",
       nif_rows > 0},
      # hooks
      {"HOOK: during the maintenance window the node's before_deploy hook vetoed v8, and nothing " <>
         "answered as v8 before the flag was lifted",
       m.vetoed.out =~ "VETOED" and m.vetoed.out =~ "maintenance_window" and
         is_integer(v8_from) and v8_from > m.maint_off.t1},
      {"HOOK: after_deploy/after_rollback announced the #{length(expected_notices)} moves that " <>
         "changed code, and nothing else, to every client: #{length(notices)} notices",
       notices == expected_notices and Enum.all?(sa["notices"], &(&1["reached"] == 16))},
      # supervision tree
      {"TREE: v8 added Pulse.Census to the running tree, its rollback removed it again",
       m.v8.out =~ "Pulse.Workers: added Pulse.Census" and
         m.down8.out =~ "Pulse.Workers: removed Pulse.Census"},
      {"TREE: only v9, the next deploy, used it: #{sa["census"]["ticks"]} ticks counted the joined " <>
         "clients (#{sa["census"]["min"]}..#{sa["census"]["max"]}), the first after v9 was pushed",
       sa["census"]["ticks"] > 0 and is_integer(sa["census"]["first_at"]) and
         sa["census"]["first_at"] >= m.v9.t0},
      # swap
      {"SWAP: v9 changed the feed's child spec and its rollback changed it back: the process " <>
         "behind the #{feed["conns"]} TCP connections was replaced twice (#{Enum.map_join(swaps, ", ", &"#{&1["from"]} -> #{&1["to"]}")}), " <>
         "during those two moves, no connection reopened, #{feed["lines"]} lines answered once and in order " <>
         "(their counts are rows of the feed's table: the keeper held it while its owner was replaced)",
       m.v9.out =~ "Pulse.Workers: changed Pulse.Feed" and
         m.down9.out =~ "Pulse.Workers: changed Pulse.Feed" and
         length(swaps) == 2 and Enum.all?(swaps, &(&1["conns"] == feed["conns"])) and
         during.(Enum.at(swaps, 0), :v9) and during.(Enum.at(swaps, 1), :down9)},
      {"SWAPPING?: the replaced feed process ran terminate/2 in both swaps with swapping?() true " <>
         "and closed none of its #{feed["conns"]} connections; on the real shutdown before the restart it " <>
         "said bye: #{feed_bye(m.restart.out)}",
       m.v9.out =~ swapped and m.down9.out =~ swapped and
         m.restart.out =~ ~s(got "bye" and was closed by the node) and
         m.restart.out =~ ~r/feed: terminate\/2 on :shutdown: said bye to \d+ connection/},
      # application restart + two signers
      {"TWO SIGNERS: v10 pushed with one signature was refused (insufficient_signatures), with " <>
         "two but without --restart-app it was refused (application_callback), then deployed",
       m.v10.out =~ "refused, as intended (insufficient_signatures)" and
         m.v10.out =~ "refused, as intended (application_callback)" and
         m.v10.out =~ "node now on v10"},
      {"APP RESTART: the stats application's start/2 generations went " <>
         "#{Enum.join(sa["stats"]["apps"], " -> ")} (restarted in place by v10 and by its rollback), " <>
         "its counter went #{sa["stats"]["before"]} -> #{sa["stats"]["after"]}: never back, one per answer",
       sa["stats"]["apps"] == [1, 2, 1] and m.v10.out =~ @stats_restored and
         m.down10.out =~ @stats_restored and
         sa["stats"]["after"] - sa["stats"]["before"] == sa["replies"] + sa["fresh"] and
         not Enum.any?(fa, &(&1["kind"] == "stats_went_back"))},
      # ETS tables
      {"TABLE: v11 rewrote the feed table's rows v1 -> v2 through migrate/2 and its rollback took " <>
         "them back through downgrade/2, #{feed["conns"]} rows each time, while their connections kept counting",
       m.v11.out =~ "table :pulse_feed rows v1 -> v2 (#{feed["conns"]} rows)" and
         m.down11.out =~ "table :pulse_feed rows v2 -> v1 (#{feed["conns"]} rows)"},
      {"TABLE: the node refused v12 and said why: #{refusal(m.v12.out)}; the rows stayed on v2",
       m.v12.out =~ "REFUSED" and m.v12.out =~ "could not be rolled back" and
         m.v12.out =~ "add the downgrade clause" and not (m.v12.out =~ "table :pulse_feed rows") and
         m.down11.out =~ "rows v2 -> v1"},
      # requires + the CLI contract
      {"REQUIRES: v11 signed with --requires naming v7's rolled-back patch was refused before " <>
         "anything was loaded (requires_not_applied, exit 4); naming v10's live patch it was deployed",
       m.v11.out =~ ~r/--json: exit 4, ok false, error.kind refused/ and
         m.v11.out =~ "refused, as intended (requires_not_applied)" and
         m.v11.out =~ "node now on v11"},
      {"CLI: every mix hotcode.deploy --json ended with a JSON line and the exit code CI reads: " <>
         "#{length(deployed)} deployed (#{inspect(json.(:v2))}), the vetoed one #{inspect(json.(:vetoed))}, " <>
         "the refused v4, v5 and v12 #{inspect(json.(:v12))}",
       Enum.all?(deployed, &(json.(&1) == ["exit 0, ok true, status deployed"])) and
         json.(:vetoed) == ["exit 4, ok false, error.kind refused (exit_code 4)"] and
         Enum.all?(failed, &(json.(&1) == ["exit 5, ok false, error.kind failed (exit_code 5)"]))},
      # persistence
      {"RESTART: the node booted from its v1 checkout and re-applied its stored patches by itself: " <>
         "#{boot_lines(m.restart.out)} (and none of the rolled-back ones); mix hotcode.status --json lists 2",
       boot_lines(m.restart.out) == "re-applied pulse v2, pulse v3" and
         m.restart.out =~ ~r/hotcode.status --json \(exit 0\): history \["[^"]+","[^"]+"\]\n/},
      {"RESTART: the second checker found it on #{List.first(sb["path"])} from the first answer, " <>
         "then went #{Enum.join(sb["path"], " -> ")} with the two rollbacks; its verdict is green (exit #{status_b})",
       sb["path"] == ~w(v3/f3 v2/f2 v1/f1) and status_b == 0}
    ]
  end

  defp recording(file) do
    ev = file |> File.stream!() |> Enum.map(&JSON.decode!/1)
    summary = Enum.find(ev, &(&1["event"] == "summary")) || raise("the checker wrote no summary")
    {summary, Enum.filter(ev, &(&1["event"] == "failure"))}
  end

  defp count(fs, kind), do: Enum.count(fs, &(&1["kind"] == kind))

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

  defp boot_lines(out) do
    case Regex.scan(~r/hook: deployed patch \d+: (pulse v\d+)[^\n]*\(while booting\)/, out) do
      [] -> "nothing re-applied"
      found -> "re-applied " <> Enum.map_join(found, ", ", &Enum.at(&1, 1))
    end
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
    say("stopping the checker (it prints its table and verdict)")
    File.write!(files.stop, "")

    status =
      receive do
        {^port, {:exit_status, status}} -> Process.delete(:checker) && status
      after
        60_000 -> raise "the checker did not stop within 60 s"
      end

    files.log
    |> File.read!()
    |> String.split("Per version window")
    |> List.last()
    |> then(&IO.write("Per version window" <> &1))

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
