#!/usr/bin/env elixir
#
# Phoenix LiveView + Ecto/Postgres + Rustler NIFs, a failed release, a dependency bump, a big
# regression, and heavy rollbacks, under live connections.
#
#   elixir examples/live_edge/demo.exs [--keep]
#
# Needs: elixir/mix, a Rust toolchain (`cargo`), and PostgreSQL's `initdb`/`pg_ctl` on PATH;
# network for `mix deps.get` and crates.io; ports 4042, 4043 and 4752 free.
# It starts its OWN throwaway Postgres cluster on a free port and removes it afterwards: it
# never touches an existing database.
#
# A node runs a Phoenix endpoint (LiveView), a TCP server and an Ecto pool on Postgres. A
# separate OBSERVER process (observer.exs, which knows nothing about Hotcode) keeps 12 TCP
# connections and 12 real LiveView sessions open for the whole run, sending requests
# continuously and checking every reply: counts, Rust-NIF checksums, and the hub's push
# sequence. Underneath them this script deploys, with the real mix tasks:
#
#   v2  a shared struct changes          migrated in TCP sessions AND inside the LiveView processes
#   v3  a NEW Rust NIF, side by side     a Postgres column is added first (expand), no restart
#   v4  a BAD release                    a migration fails on some live sessions: undone automatically
#   v5  the fixed release                deploys
#   v6  a DEPENDENCY BUMP                phoenix_live_view 1.2.12 -> 1.2.15 and jason 1.4.3 -> 1.4.4
#   v7  a BIG REGRESSION                 buggy Rust NIF + counting bug + broken hub + reshaped state
#   then three ROLLBACKS                 v7 -> v6, v6 -> v5 (the dependency bump undone), v5 -> v3
#
# The observer must see ZERO anomalies in every window except v7's, where it must see the
# regression plainly, and zero again the moment the rollback finishes. Afterwards this script
# checks that the Postgres connections the application opened at the start are STILL the same
# backends, and that every counted request left a row.

defmodule Demo do
  @tcp 4042
  @web 4043
  @http 4752
  @per_kind 12
  @settle 1_500

  def say(t), do: IO.puts("\n\e[1m#{t}\e[0m")
  def note(t), do: IO.puts("  #{t}")
  def wall, do: System.os_time(:millisecond)

  def run(keep?) do
    root = Path.expand(__DIR__)
    hotcode = Path.expand("../..", root)

    work =
      Path.join(
        System.tmp_dir!(),
        "hotcode_edge_#{:erlang.unique_integer([:positive])}_#{:crypto.strong_rand_bytes(3) |> Base.encode16()}"
      )

    node_dir = Path.join(work, "node")
    dev_dir = Path.join(work, "dev")
    pg_port = free_port()
    db = "ecto://postgres@127.0.0.1:#{pg_port}/edge"
    env = [{"HOTCODE_PATH", hotcode}, {"DATABASE_URL", db}]
    record = Path.join(work, "observed.jsonl")
    stop = Path.join(work, "STOP")

    for p <- [@tcp, @web, @http], not free?(p), do: raise("port #{p} is in use")
    for tool <- ["cargo", "initdb", "pg_ctl", "psql", "createdb", "mix"], do: need(tool)

    say("Setup: Postgres, a node (production) and a dev checkout, a signing key, an observer")
    File.mkdir_p!(work)
    Process.put(:nif_cache, Path.join(work, "nif_cache"))
    Process.put(:pg, %{dir: Path.join(work, "pg"), port: pg_port})

    try do
      start_postgres()
      note("throwaway Postgres on port #{pg_port}")

      for d <- [node_dir, dev_dir] do
        copy_project(root, d)
        build_nifs(d)
      end

      mix(["deps.get"], node_dir, env)
      File.cp!(Path.join(node_dir, "mix.lock"), Path.join(dev_dir, "mix.lock"))
      mix(["deps.get"], dev_dir, env)
      for d <- [node_dir, dev_dir], do: mix(["compile"], d, env)
      mix(["ecto.migrate"], node_dir, env)

      keys = Path.join(work, "keys")
      mix(["hotcode.gen_key", "alice", "--dir", keys], dev_dir, env)
      pub = keys |> Path.join("alice.pub") |> File.read!() |> String.trim()
      key = Path.join(keys, "alice.key")

      run_node(root, work, node_dir, dev_dir, key, pub, env, record, stop)
    after
      stop_postgres()
      if keep?, do: IO.puts("\nkept: #{work}"), else: File.rm_rf(work)
    end
  end

  defp run_node(root, work, node_dir, dev_dir, key, pub, env, record, stop) do
    node =
      start_node(
        node_dir,
        env ++ [{"DEMO_PUBKEY", pub}, {"DEMO_STORE", Path.join(work, "store")}]
      )

    observer = start_observer(root, record, stop)
    note("node up: TCP #{@tcp}, LiveView on http://127.0.0.1:#{@web}, deploy endpoint #{@http}")

    note(
      "observer (pid #{os_pid(observer)}) holds #{@per_kind} TCP connections + #{@per_kind} LiveView sessions open"
    )

    try do
      started = wall()
      Process.sleep(@settle * 2)
      healthy!(record)
      backends_before = backends()
      note("Postgres backends serving the app: #{length(backends_before)}")

      say("Deploying under the open connections")
      d2 = deploy(2, root, dev_dir, key, env)
      d3 = deploy(3, root, dev_dir, key, env, migrate: true)
      d4 = deploy(4, root, dev_dir, key, env, expect: :failure)
      d5 = deploy(5, root, dev_dir, key, env)

      d6 =
        deploy(6, root, dev_dir, key, env, expect_output: "jason 1.4.3 -> 1.4.4 (patch)")

      say(
        "The big one: v7 ships a buggy Rust NIF, a counting bug, a broken hub and reshaped state"
      )

      d7 = deploy(7, root, dev_dir, key, env)
      note("... and it stays live for a few seconds while the observer watches")
      Process.sleep(4_000)

      say("Rollback 1 of 3: undo v7 (state downgraded, the buggy NIF module unloaded)")
      rb1 = rollback("rollback of v7 -> v6", dev_dir, key, env, "facade back on the good NIF")
      say("Rollback 2 of 3: undo v6, the DEPENDENCY BUMP (LiveView and Jason go back down)")
      rb2 = rollback("rollback of v6 -> v5", dev_dir, key, env, "dependency modules restored")
      say("Rollback 3 of 3: undo v5 (and with it the fix)")

      rb3 =
        rollback("rollback of v5 -> v3", dev_dir, key, env, "state reshaped back: no more cents")

      finished = wall()
      backends_after = backends()
      File.write!(stop, "stop")
      wait_observer(observer)

      # counted only once the observer has stopped: every reply it saw is in the database by now
      rows = db_scalar("select count(*) from events")
      rows_algo = db_scalar("select count(*) from events where algo is not null")

      report(
        record,
        %{
          started: started,
          finished: finished,
          deploys: [d2, d3, d4, d5, d6, d7],
          rollbacks: [rb1, rb2, rb3],
          backends_before: backends_before,
          backends_after: backends_after,
          rows: rows,
          rows_algo: rows_algo
        },
        work
      )
    after
      File.write(stop, "stop")
      stop_node(node)
    end
  end

  # fail fast: if the observer already saw errors before the first deploy, nothing below means anything
  defp healthy!(record) do
    lines = record |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    errors = Enum.filter(lines, &(&1["kind"] in ["error", "fresh_error"]))
    replies = Enum.count(lines, &(&1["kind"] == "reply"))

    if errors != [] or replies == 0,
      do:
        raise(
          "the observer is not healthy before the first deploy (#{length(errors)} errors, #{replies} replies): #{inspect(Enum.take(errors, 2))}; see #{Process.get(:node_log)}"
        )

    note("healthy: #{replies} replies so far, no errors")
  end

  # -- deploy and rollback ----------------------------------------------------------------

  defp deploy(v, root, dev, key, env, opts \\ []) do
    install(root, dev, v)
    build_nifs(dev)

    if opts[:migrate] do
      note("(expand step, BEFORE the deploy: mix ecto.migrate adds a nullable column)")
      mix(["ecto.migrate"], dev, env)
    end

    if v == 6, do: mix(["deps.get"], dev, env)

    change = root |> Path.join("versions/v#{v}/CHANGE.txt") |> File.read!() |> String.trim()
    t0 = wall()

    {out, status} =
      mix_try(["hotcode.deploy", "http://127.0.0.1:#{@http}", "--key", key], dev, env)

    t1 = wall()
    expect = Keyword.get(opts, :expect, :success)

    case {status, expect} do
      {0, :success} ->
        if (needle = opts[:expect_output]) && not (out =~ needle),
          do: raise("expected the deploy output to say #{inspect(needle)}:\n#{out}")

        s = summarize(out)

        note(
          "v#{v}  #{pad("#{s.changed} changed, #{s.new} new", 22)} #{pad("#{t1 - t0} ms", 8)} #{change}"
        )

        for line <- bump_lines(out), do: note("      #{line}")

      {st, :failure} when st != 0 ->
        note("v#{v}  \e[33mREFUSED\e[0m by the node, as intended: #{failure_reason(out)}")
        note("      #{change}")

      _ ->
        raise "unexpected result for v#{v} (exit #{status}):\n#{out}"
    end

    Process.sleep(@settle)
    %{v: v, label: change, t0: t0, t1: t1, status: status}
  end

  defp rollback(label, dev, key, env, what) do
    t0 = wall()
    _ = mix(["hotcode.rollback", "http://127.0.0.1:#{@http}", "--key", key], dev, env)
    t1 = wall()
    note("#{pad(label, 24)} #{pad("#{t1 - t0} ms", 8)} #{what}")
    Process.sleep(@settle)
    %{label: label, t0: t0, t1: t1}
  end

  defp bump_lines(out),
    do:
      out
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ ~r/^\s*dependency /))
      |> Enum.map(&String.trim/1)

  defp failure_reason(out) do
    if out =~ "migration_failed" do
      "migration_failed: a live session could not be migrated, everything reverted"
    else
      out
      |> String.split("\n", trim: true)
      |> Enum.take(-2)
      |> Enum.join(" ")
      |> String.slice(0, 120)
    end
  end

  defp summarize(out) do
    patch = Regex.run(~r/(\d+) changed, (\d+) new, (\d+) removed/, out) || [nil, "0", "0", "0"]
    [c, n, r] = patch |> tl() |> Enum.map(&String.to_integer/1)
    %{changed: c, new: n, removed: r}
  end

  # the files of version `v`, laid over the dev checkout
  defp install(root, dev, v) do
    src = Path.join(root, "versions/v#{v}")

    for f <- File.ls!(src),
        f != "CHANGE.txt",
        do: File.cp_r!(Path.join(src, f), Path.join(dev, f))
  end

  # -- analysis -------------------------------------------------------------------------

  defp report(record, run, work) do
    ev = record |> File.stream!() |> Enum.map(&JSON.decode!/1)

    if ev == [],
      do:
        raise(
          "the observer recorded nothing: it crashed or never connected (run `elixir observer.exs` by hand to see why)"
        )

    replies = Enum.filter(ev, &(&1["kind"] == "reply"))
    pushes = Enum.filter(ev, &(&1["kind"] == "push"))
    fresh = Enum.filter(ev, &(&1["kind"] == "fresh"))
    stats = Enum.filter(ev, &(&1["kind"] == "stats"))
    opens = Enum.filter(ev, &(&1["kind"] == "open"))
    errors = Enum.filter(ev, &(&1["kind"] in ["error", "fresh_error"]))

    [d2, d3, d4, d5, d6, d7] = run.deploys
    [rb1, rb2, rb3] = run.rollbacks

    # A reply is anomalous if its NIF checksum is wrong or the count skipped. A push is anomalous
    # if the hub's sequence skipped. Everything is CLEAN except from the start of the v7 deploy
    # until the first rollback has finished (+ a short grace for in-flight replies).
    bad_start = d7.t0
    bad_end = rb1.t1 + 300
    anomalous? = fn e -> e["ck_ok"] == false or e["gap"] not in [nil, false] end
    in_bad? = fn e -> e["t"] >= bad_start and e["t"] <= bad_end end

    phases = [
      {"v1 baseline", run.started, d2.t0},
      {"v2 struct change", d2.t1, d3.t0},
      {"v3 new Rust NIF", d3.t1, d4.t0},
      {"v4 refused (still v3)", d4.t0, d5.t0},
      {"v5 fixed release", d5.t1, d6.t0},
      {"v6 dependency bump", d6.t1, d7.t0},
      {"v7 REGRESSION", d7.t0, rb1.t1},
      {"after rollback 1 (v6)", rb1.t1 + 300, rb2.t0},
      {"after rollback 2 (v5)", rb2.t1, rb3.t0},
      {"after rollback 3 (v3)", rb3.t1, run.finished}
    ]

    say("What the observer saw: #{length(opens)} connections, each opened once, never dropped")

    IO.puts(
      "  phase                      replies  tags    nif   bad checksums   count gaps   push gaps   p99 us"
    )

    rows =
      for {label, a, b} <- phases do
        rs = Enum.filter(replies, &(&1["t"] >= a and &1["t"] <= b))
        ps = Enum.filter(pushes, &(&1["t"] >= a and &1["t"] <= b))
        lat = rs |> Enum.map(& &1["lat_us"]) |> Enum.sort()

        p99 =
          if lat == [], do: 0, else: Enum.at(lat, min(length(lat) - 1, round(length(lat) * 0.99)))

        tags =
          rs |> Enum.map(& &1["v"]) |> Enum.uniq() |> Enum.sort() |> Enum.map_join(",", &"v#{&1}")

        nifs = rs |> Enum.map(& &1["nif"]) |> Enum.uniq() |> Enum.sort() |> Enum.join(",")
        bad_ck = Enum.count(rs, &(&1["ck_ok"] == false))
        gaps = Enum.count(rs, &(&1["gap"] not in [nil, false]))
        pgaps = Enum.count(ps, & &1["gap"])
        flag = if label =~ "REGRESSION", do: "  <-- the regression, seen from outside", else: ""

        IO.puts(
          "  #{pad(label, 26)} #{lpad(length(rs), 7)}  #{pad(tags, 6)}  #{pad(nifs, 4)}  #{lpad(bad_ck, 13)}   #{lpad(gaps, 10)}   #{lpad(pgaps, 9)}   #{lpad(p99, 6)}#{flag}"
        )

        %{
          phase: label,
          replies: length(rs),
          tags: tags,
          nif: nifs,
          bad_checksums: bad_ck,
          count_gaps: gaps,
          push_gaps: pgaps,
          p99_us: p99
        }
      end

    clean_replies = Enum.reject(replies, in_bad?)
    clean_pushes = Enum.reject(pushes, in_bad?)
    bad_replies = Enum.filter(replies, in_bad?)
    bad_pushes = Enum.filter(pushes, in_bad?)

    say(
      "The regression window, from outside (#{Float.round((bad_end - bad_start) / 1000, 1)} s from the v7 deploy to the end of rollback 1)"
    )

    for proto <- ["tcp", "lv"] do
      rs = Enum.filter(bad_replies, &(&1["proto"] == proto))
      n_ck = Enum.count(rs, &(&1["ck_ok"] == false))
      n_gap = Enum.count(rs, &(&1["gap"] not in [nil, false]))
      n_push = bad_pushes |> Enum.filter(&(&1["proto"] == proto)) |> Enum.count(& &1["gap"])
      who = if proto == "lv", do: "LIVEVIEW", else: "TCP"

      note(
        "#{who}: #{length(rs)} replies, #{n_ck} with a WRONG NIF checksum, #{n_gap} with a skipped count, #{n_push} skipped pushes"
      )
    end

    say("Invariants an outside client can check")

    tags_clean =
      clean_replies
      |> Enum.map(& &1["v"])
      |> Enum.chunk_by(& &1)
      |> Enum.map(&hd/1)
      |> Enum.uniq()

    nif_order = replies |> Enum.map(& &1["nif"]) |> Enum.chunk_by(& &1) |> Enum.map(&hd/1)
    calls = Enum.map(stats, & &1["calls"])
    cents_after = replies |> Enum.filter(&(&1["t"] >= rb3.t1)) |> Enum.count(& &1["cents"])

    per_conn_opens =
      opens |> Enum.frequencies_by(& &1["conn"]) |> Map.values() |> Enum.all?(&(&1 == 1))

    all_replies = length(replies) + length(fresh)
    kept = Enum.filter(run.backends_before, &(&1 in run.backends_after))

    checks = [
      {"all #{length(opens)} long-lived connections (#{@per_kind} TCP + #{@per_kind} LiveView) opened exactly once",
       length(opens) == 2 * @per_kind and per_conn_opens},
      {"no connection errors anywhere: through 6 deploys, one refused, a dependency bump and 3 rollbacks (#{length(errors)} errors)",
       errors == []},
      {"ZERO anomalies outside the regression window (#{length(clean_replies)} replies, #{length(clean_pushes)} pushes checked)",
       Enum.all?(clean_replies, &(not anomalous?.(&1))) and
         Enum.all?(clean_pushes, &(not &1["gap"]))},
      {"the regression WAS visible: #{length(Enum.filter(bad_replies, anomalous?))} bad replies in its window",
       Enum.any?(bad_replies, anomalous?)},
      {"the refused v4 never reached a client: tags seen outside the regression: #{Enum.map_join(tags_clean, " ", &"v#{&1}")}",
       4 not in tags_clean},
      {"the Rust NIF version went #{Enum.join(nif_order, " -> ")} (a new module, the bad one, and back)",
       nif_order == [1, 2, 3, 2]},
      {"the native app's call counter never went backwards (#{length(calls)} samples, #{List.first(calls)} -> #{List.last(calls)}): it was never restarted",
       calls == Enum.sort(calls)},
      {"after rollback 3 the state shape is v3's again: no `cents` on #{length(Enum.filter(replies, &(&1["t"] >= rb3.t1)))} replies",
       cents_after == 0},
      {"every NEW connection saw the code that was live: #{length(Enum.reject(fresh, in_bad?))} fresh connections outside the regression window, #{Enum.count(Enum.reject(fresh, in_bad?), &(&1["ck_ok"] == false))} bad",
       fresh |> Enum.reject(in_bad?) |> Enum.all?(&(&1["ck_ok"] != false))},
      {"Postgres: the #{length(run.backends_before)} backends the app opened at the start are STILL the same ones at the end (#{length(kept)} kept)",
       run.backends_before != [] and kept == run.backends_before},
      {"Postgres: every counted request left a row (#{run.rows} rows for #{all_replies} observed replies)",
       run.rows >= all_replies},
      {"Postgres: the column added before v3 was used (#{run.rows_algo} rows record the algorithm)",
       run.rows_algo > 0}
    ]

    for {text, ok?} <- checks,
        do: IO.puts("  #{if ok?, do: "\e[32m[ok]\e[0m", else: "\e[31m[FAIL]\e[0m"} #{text}")

    all? = Enum.all?(checks, &elem(&1, 1))

    File.write!(
      Path.join(work, "summary.json"),
      JSON.encode!(%{
        rows: rows,
        checks: Enum.map(checks, fn {t, ok} -> %{check: t, ok: ok} end),
        ok: all?,
        window_s: (bad_end - bad_start) / 1000,
        bad_replies: length(Enum.filter(bad_replies, anomalous?)),
        events: length(ev)
      })
    )

    say(
      if all?,
        do:
          "Verdict: a failed release, a dependency bump, a regression and three rollbacks under 24 live connections. Not one dropped.",
        else: "Verdict: FAILED, see above"
    )

    if all?, do: :ok, else: :failed
  end

  # -- postgres -------------------------------------------------------------------------

  defp start_postgres do
    %{dir: dir, port: port} = Process.get(:pg)

    {out, st} =
      System.cmd(
        "initdb",
        ["-D", dir, "-U", "postgres", "--auth=trust", "-E", "UTF8", "--locale=C"],
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}]
      )

    if st != 0, do: raise("initdb failed:\n#{out}")

    {out, st} =
      System.cmd(
        "pg_ctl",
        [
          "-D",
          dir,
          "-w",
          "-l",
          dir <> ".log",
          "-o",
          "-p #{port} -k #{dir} -c listen_addresses=127.0.0.1 -c fsync=off -c max_connections=60",
          "start"
        ],
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}]
      )

    if st != 0, do: raise("could not start postgres:\n#{out}")

    {out, st} =
      System.cmd("createdb", ["-h", "127.0.0.1", "-p", "#{port}", "-U", "postgres", "edge"],
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}]
      )

    if st != 0, do: raise("createdb failed:\n#{out}")
  end

  defp stop_postgres do
    case Process.get(:pg) do
      %{dir: dir} ->
        if File.exists?(Path.join(dir, "postmaster.pid")),
          do:
            System.cmd("pg_ctl", ["-D", dir, "-m", "immediate", "stop"],
              stderr_to_stdout: true,
              env: [{"LC_ALL", "C"}]
            )

      _ ->
        :ok
    end
  end

  defp psql(sql) do
    %{port: port} = Process.get(:pg)

    {out, 0} =
      System.cmd(
        "psql",
        ["-h", "127.0.0.1", "-p", "#{port}", "-U", "postgres", "-d", "edge", "-At", "-c", sql],
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}]
      )

    String.split(out, "\n", trim: true)
  end

  defp db_scalar(sql), do: sql |> psql() |> hd() |> String.to_integer()

  # the Postgres backend processes the application's connection pool holds
  defp backends do
    "select pid from pg_stat_activity where datname = 'edge' and pid <> pg_backend_pid() and backend_type = 'client backend'"
    |> psql()
    |> Enum.map(&String.to_integer/1)
    |> Enum.sort()
  end

  # -- rust -----------------------------------------------------------------------------

  # Each distinct crate is compiled exactly once and the same library is used wherever it is
  # needed. Linking is not reproducible, so two builds of the same crate differ byte for byte;
  # the beam embeds those bytes, so building the node's NIF and the dev checkout's separately
  # would make every deploy look like a NIF change.
  defp build_nifs(dir) do
    cache = Process.get(:nif_cache)
    File.mkdir_p!(cache)

    for crate <- Path.wildcard(Path.join(dir, "native/crates/v*")) do
      name = Path.basename(crate)

      source =
        File.read!(Path.join(crate, "Cargo.toml")) <> File.read!(Path.join(crate, "src/lib.rs"))

      hash = :crypto.hash(:sha256, source) |> Base.encode16(case: :lower) |> binary_part(0, 16)
      cached = Path.join(cache, "#{name}_#{hash}.so")
      unless File.exists?(cached), do: compile_crate(crate, name, cached, cache)

      target = Path.join(dir, "native/priv/nif_#{name}.so")
      File.mkdir_p!(Path.dirname(target))

      unless File.exists?(target) and File.read!(target) == File.read!(cached),
        do: File.cp!(cached, target)
    end
  end

  defp compile_crate(crate, name, out, cache) do
    {output, st} =
      System.cmd(
        "cargo",
        [
          "build",
          "--release",
          "--manifest-path",
          Path.join(crate, "Cargo.toml"),
          "--target-dir",
          Path.join(cache, "target")
        ],
        stderr_to_stdout: true
      )

    if st != 0,
      do: raise("could not build the Rust NIF #{name} (is cargo installed?):\n#{output}")

    built = Path.join(cache, "target/release/libedge_nif_#{name}")

    built =
      Enum.find([built <> ".dylib", built <> ".so"], &File.exists?/1) ||
        raise("no library built for #{name}")

    File.cp!(built, out)
  end

  # -- plumbing -------------------------------------------------------------------------

  defp need(tool),
    do: System.find_executable(tool) || raise("`#{tool}` is required on PATH for this demo")

  defp pad(t, n), do: String.pad_trailing(to_string(t), n)
  defp lpad(t, n), do: String.pad_leading(to_string(t), n)

  defp copy_project(from, to) do
    File.mkdir_p!(to)

    for e <- ["mix.exs", "config", "lib", "native", "priv"],
        do: File.cp_r!(Path.join(from, e), Path.join(to, e))

    File.mkdir_p!(Path.join(to, "native/priv"))
  end

  defp mix(args, dir, env) do
    {out, st} = mix_try(args, dir, env)
    if st != 0, do: raise("mix #{Enum.join(args, " ")} failed:\n#{out}")
    out
  end

  defp mix_try(args, dir, env),
    do: System.cmd("mix", args, cd: dir, env: env, stderr_to_stdout: true)

  defp start_node(dir, env) do
    env = Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    log = Path.join(Path.dirname(dir), "node.log")

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", "exec mix run --no-halt > #{log} 2>&1"],
        cd: dir,
        env: env
      ])

    Process.put(:node_log, log)
    for p <- [@tcp, @web, @http], do: wait_for(p, port)
    port
  end

  defp start_observer(root, record, stop) do
    Port.open({:spawn_executable, System.find_executable("elixir")}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: [Path.join(root, "observer.exs"), "#{@tcp}", "#{@web}", record, stop, "#{@per_kind}"]
    ])
  end

  defp wait_observer(port) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, _} -> wait_observer(port)
    after
      20_000 -> :ok
    end
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, p} -> p
      _ -> "?"
    end
  end

  defp stop_node(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         do: System.cmd("kill", [Integer.to_string(pid)])

    Process.sleep(500)

    # the node's VM can outlive the wrapper that started it: make sure the ports are released
    for p <- [@tcp, @web, @http] do
      {pids, _} =
        System.cmd("lsof", ["-nP", "-t", "-iTCP:#{p}", "-sTCP:LISTEN"], stderr_to_stdout: true)

      for pid <- String.split(pids, "\n", trim: true), do: System.cmd("kill", [pid])
    end

    Process.sleep(300)
  end

  defp wait_for(tcp, node_port, tries \\ 480) do
    flush(node_port)

    case :gen_tcp.connect(~c"127.0.0.1", tcp, [], 500) do
      {:ok, s} ->
        :gen_tcp.close(s)

      {:error, _} when tries > 0 ->
        Process.sleep(500)
        wait_for(tcp, node_port, tries - 1)

      {:error, r} ->
        raise "node did not open port #{tcp}: #{inspect(r)} (see #{Process.get(:node_log)})"
    end
  end

  defp flush(port) do
    receive do
      {^port, {:exit_status, s}} ->
        raise "node exited early (#{s}); see #{Process.get(:node_log)}"

      {^port, _} ->
        flush(port)
    after
      0 -> :ok
    end
  end

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, p} = :inet.port(s)
    :gen_tcp.close(s)
    p
  end

  defp free?(p) do
    case :gen_tcp.listen(p, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, s} -> :gen_tcp.close(s) && true
      _ -> false
    end
  end
end

# exit non-zero only AFTER the node, observer and Postgres have been stopped (halt skips `after`)
if Demo.run("--keep" in System.argv()) == :failed, do: System.halt(1)
