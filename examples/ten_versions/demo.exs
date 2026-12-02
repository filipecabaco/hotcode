#!/usr/bin/env elixir
#
# One application, ten versions, watched from the outside.
#
#   elixir examples/ten_versions/demo.exs [--keep]
#
# An observer (observer.exs, a separate OS process that knows nothing about Hotcode) holds ONE
# TCP connection open for the whole run and sends `inc` every 20 ms, while also opening a
# fresh connection every 100 ms. Meanwhile ten versions of the server are deployed underneath
# it with the real mix tasks, each changing a different kind of thing (see versions/vN/CHANGE.txt).
#
# At the end the observer's recording is checked against what an outside client can verify:
#   * the connection never dropped and was never re-opened
#   * every inc was applied exactly once (the count rose by exactly 1 per reply)
#   * from v4 on, cents == 100 * n (the migrated count means what it should)
#   * the version only ever went forward, and ticks never went backwards
#
# Needs mix + elixir on PATH and network for `mix deps.get`. Ports 4041 and 4751 must be free.

defmodule Demo do
  @tcp 4041
  @http 4751
  @versions 10
  @settle 1_000

  def say(t), do: IO.puts("\n\e[1m#{t}\e[0m")
  def note(t), do: IO.puts("  #{t}")

  def run(keep?) do
    root = Path.expand(__DIR__)
    hotcode = Path.expand("../..", root)

    work =
      Path.join(
        System.tmp_dir!(),
        "hotcode_ten_#{:erlang.unique_integer([:positive])}_#{:crypto.strong_rand_bytes(3) |> Base.encode16()}"
      )

    node_dir = Path.join(work, "node")
    dev_dir = Path.join(work, "dev")
    env = [{"HOTCODE_PATH", hotcode}]
    record = Path.join(work, "observed.jsonl")
    stop = Path.join(work, "STOP")

    for p <- [@tcp, @http], not free?(p), do: raise("port #{p} is in use")

    say("Setup: a node (production) and a dev checkout, a signing key, an observer")
    for d <- [node_dir, dev_dir], do: copy_project(root, d)

    for d <- [node_dir, dev_dir],
        do:
          (
            mix(["deps.get"], d, env)
            mix(["compile"], d, env)
          )

    keys = Path.join(work, "keys")
    mix(["hotcode.gen_key", "alice", "--dir", keys], dev_dir, env)
    pub = keys |> Path.join("alice.pub") |> File.read!() |> String.trim()
    key = Path.join(keys, "alice.key")

    node =
      start_node(
        node_dir,
        env ++ [{"DEMO_PUBKEY", pub}, {"DEMO_STORE", Path.join(work, "store")}]
      )

    observer = start_observer(root, record, stop)

    note(
      "node up on #{@tcp}; observer watching from a separate OS process (pid #{os_pid(observer)})"
    )

    try do
      Process.sleep(@settle)
      say("Deploying versions 2..#{@versions} under the observer's open connection")
      deploys = for v <- 2..@versions, do: deploy(v, root, dev_dir, key, env)
      Process.sleep(@settle)

      say("Rolling version #{@versions} back (a signed request)")
      t0 = wall()
      mix(["hotcode.rollback", "http://127.0.0.1:#{@http}", "--key", key], dev_dir, env)

      rollback = %{
        v: @versions + 1,
        label: "rollback of v#{@versions}",
        t0: t0,
        t1: wall(),
        summary: %{}
      }

      Process.sleep(@settle)

      File.write!(stop, "stop")
      wait_observer(observer)
      report(record, deploys ++ [rollback], work)
    after
      File.write(stop, "stop")
      stop_node(node)
      if keep?, do: IO.puts("\nkept: #{work}"), else: File.rm_rf(work)
    end
  end

  # -- one deploy ---------------------------------------------------------------------

  defp deploy(v, root, dev, key, env) do
    install(root, dev, v)
    change = root |> Path.join("versions/v#{v}/CHANGE.txt") |> File.read!() |> String.trim()
    t0 = wall()
    out = mix(["hotcode.deploy", "http://127.0.0.1:#{@http}", "--key", key], dev, env)
    t1 = wall()
    s = summarize(out)

    note(
      "v#{String.pad_trailing(Integer.to_string(v), 2)} #{String.pad_trailing("#{s.changed} changed #{s.new} new #{s.removed} removed", 28)} #{String.pad_leading("#{s.ms} ms", 6)}   #{change}"
    )

    Process.sleep(@settle)
    %{v: v, label: change, t0: t0, t1: t1, summary: s}
  end

  defp install(root, dev, v) do
    lib = Path.join(dev, "lib/ten_versions")

    for f <- File.ls!(lib),
        f not in ["application.ex", "listener.ex"],
        do: File.rm!(Path.join(lib, f))

    src = Path.join(root, "versions/v#{v}")

    for f <- File.ls!(src),
        String.ends_with?(f, ".ex"),
        do: File.cp!(Path.join(src, f), Path.join(lib, f))
  end

  defp summarize(out) do
    pick = fn re ->
      case Regex.run(re, out) do
        [_, x] -> String.to_integer(x)
        _ -> 0
      end
    end

    patch = Regex.run(~r/(\d+) changed, (\d+) new, (\d+) removed/, out) || [nil, "0", "0", "0"]
    [c, n, r] = patch |> tl() |> Enum.map(&String.to_integer/1)

    %{
      changed: c,
      new: n,
      removed: r,
      ms: pick.(~r/"ms" => (\d+)/),
      migrated: pick.(~r/"migrated" => (\d+)/)
    }
  end

  # -- analysis -------------------------------------------------------------------------

  defp report(record, deploys, work) do
    ev = record |> File.stream!() |> Enum.map(&JSON.decode!/1)

    if ev == [],
      do:
        raise(
          "the observer recorded nothing: it crashed or never connected (run `elixir observer.exs` by hand to see why)"
        )

    long = Enum.filter(ev, &(&1["kind"] == "long"))
    fresh = Enum.filter(ev, &(&1["kind"] == "fresh"))
    opens = Enum.count(ev, &(&1["kind"] == "long_open"))
    errors = Enum.count(ev, &(&1["kind"] in ["long_error", "fresh_error"]))
    gaps = Enum.count(long, & &1["gap"])

    # consecutive replies from the same version form one "run"; the last run is the rollback
    runs = Enum.chunk_by(long, & &1["v"])

    say("What the observer saw: ONE connection, opened once, never dropped")

    IO.puts(
      "  version   replies  count (first..last)   p50 us   p99 us   max us   ticks/s   new connections"
    )

    rows =
      runs
      |> Enum.with_index()
      |> Enum.map(fn {rs, i} ->
        v = hd(rs)["v"]
        label = if i == length(runs) - 1 and i > 9, do: "v#{v} (rolled back)", else: "v#{v}"
        lat = rs |> Enum.map(& &1["lat_us"]) |> Enum.sort()
        pct = fn p -> Enum.at(lat, min(length(lat) - 1, round(length(lat) * p))) end
        ticks = rs |> Enum.map(& &1["tick"]) |> Enum.reject(&is_nil/1)
        secs = (List.last(rs)["t"] - hd(rs)["t"]) / 1000

        rate =
          if length(ticks) > 1 and secs > 0,
            do: Float.round((List.last(ticks) - hd(ticks)) / secs, 1)

        fc = Enum.count(fresh, &(&1["t"] >= hd(rs)["t"] and &1["t"] <= List.last(rs)["t"]))
        pad = &String.pad_leading(to_string(&1), &2)

        IO.puts(
          "  #{String.pad_trailing(label, 17)}#{pad.(length(rs), 3)}   #{pad.("#{hd(rs)["n"]}..#{List.last(rs)["n"]}", 19)}   #{pad.(pct.(0.5), 6)}   #{pad.(pct.(0.99), 6)}   #{pad.(List.last(lat), 6)}   #{pad.(rate || "-", 7)}   #{pad.(fc, 5)}"
        )

        %{
          version: label,
          replies: length(rs),
          n_first: hd(rs)["n"],
          n_last: List.last(rs)["n"],
          p50_us: pct.(0.5),
          p99_us: pct.(0.99),
          max_us: List.last(lat),
          ticks_per_s: rate,
          new_connections: fc
        }
      end)

    say("The slowest replies, and what was happening")

    for e <- long |> Enum.sort_by(& &1["lat_us"], :desc) |> Enum.take(3) do
      d = Enum.find(deploys, &(e["t"] >= &1.t0 - 5 and e["t"] <= &1.t1 + 50))

      where =
        if d, do: "while deploying #{d.label |> String.slice(0, 50)}", else: "between deploys"

      note(
        "#{String.pad_leading(Integer.to_string(e["lat_us"]), 6)} us   v#{e["v"]} count=#{e["n"]}   #{where}"
      )
    end

    say("Invariants an outside client can check")
    versions = Enum.map(runs, &hd(&1)["v"])
    cents = Enum.filter(long, & &1["cents"])
    ticks = long |> Enum.map(& &1["tick"]) |> Enum.reject(&is_nil/1)

    long_born =
      long
      |> Enum.filter(&(&1["v"] == 10 and &1["born"]))
      |> Enum.map(& &1["born"])
      |> Enum.uniq()

    fresh_born =
      fresh
      |> Enum.filter(&(&1["v"] == 10 and &1["born"]))
      |> Enum.map(& &1["born"])
      |> Enum.uniq()

    worst = long |> Enum.map(& &1["lat_us"]) |> Enum.max()

    checks = [
      {"the connection was opened once and never re-opened", opens == 1},
      {"no connection or request errors, on the long connection or the #{length(fresh)} fresh ones",
       errors == 0},
      {"every inc applied exactly once: the count rose by 1 per reply (#{length(long)} replies, #{gaps} gaps)",
       gaps == 0},
      {"version went #{Enum.join(versions, " -> ")}", versions == Enum.to_list(1..10) ++ [9]},
      {"cents == 100 x count on all #{length(cents)} replies that carry it (the meaning change was migrated)",
       Enum.all?(cents, &(&1["cents"] == 100 * &1["n"]))},
      {"the tick count never went backwards across #{length(ticks)} samples (state kept through the swap)",
       ticks == Enum.sort(ticks)},
      {"the old connection reports born=#{inspect(long_born)}, new connections born=#{inspect(fresh_born)}",
       long_born == ["unknown"] and fresh_born == ["v10"]},
      {"no reply took longer than 100 ms (worst: #{worst} us)", worst < 100_000}
    ]

    for {text, ok?} <- checks,
        do: IO.puts("  #{if ok?, do: "\e[32m[ok]\e[0m", else: "\e[31m[FAIL]\e[0m"} #{text}")

    all? = Enum.all?(checks, &elem(&1, 1))

    File.write!(
      Path.join(work, "summary.json"),
      JSON.encode!(%{
        rows: rows,
        deploys: Enum.map(deploys, &Map.drop(&1, [:t0, :t1])),
        checks: Enum.map(checks, fn {t, ok} -> %{check: t, ok: ok} end),
        ok: all?
      })
    )

    say(
      if all?,
        do:
          "Verdict: ten versions and a rollback underneath one open connection. Nothing dropped, nothing applied twice.",
        else: "Verdict: FAILED, see above"
    )

    if all?, do: :ok, else: :failed
  end

  # -- plumbing -------------------------------------------------------------------------

  defp wall, do: System.os_time(:millisecond)

  defp copy_project(from, to) do
    File.mkdir_p!(to)

    for e <- ["mix.exs", "config", "lib", "versions"],
        do: File.cp_r!(Path.join(from, e), Path.join(to, e))
  end

  defp mix(args, dir, env) do
    {out, st} = System.cmd("mix", args, cd: dir, env: env, stderr_to_stdout: true)
    if st != 0, do: raise("mix #{Enum.join(args, " ")} failed:\n#{out}")
    out
  end

  defp start_node(dir, env) do
    env = Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["run", "--no-halt"],
        cd: dir,
        env: env
      ])

    for p <- [@tcp, @http], do: wait_for(p, port)
    port
  end

  defp start_observer(root, record, stop) do
    Port.open({:spawn_executable, System.find_executable("elixir")}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: [Path.join(root, "observer.exs"), "#{@tcp}", record, stop]
    ])
  end

  defp wait_observer(port) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, _} -> wait_observer(port)
    after
      15_000 -> :ok
    end
  end

  defp os_pid(port),
    do:
      (case Port.info(port, :os_pid) do
         {:os_pid, p} -> p
         _ -> "?"
       end)

  defp stop_node(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         do: System.cmd("kill", [Integer.to_string(pid)])

    Process.sleep(500)

    # the node's VM can outlive the wrapper that started it: make sure the ports are released
    for p <- [@tcp, @http] do
      {pids, _} =
        System.cmd("lsof", ["-nP", "-t", "-iTCP:#{p}", "-sTCP:LISTEN"], stderr_to_stdout: true)

      for pid <- String.split(pids, "\n", trim: true), do: System.cmd("kill", [pid])
    end

    Process.sleep(300)
  end

  defp wait_for(tcp, node_port, tries \\ 120) do
    flush(node_port)

    case :gen_tcp.connect(~c"127.0.0.1", tcp, [], 500) do
      {:ok, s} ->
        :gen_tcp.close(s)

      {:error, _} when tries > 0 ->
        Process.sleep(500)
        wait_for(tcp, node_port, tries - 1)

      {:error, r} ->
        raise "node did not open port #{tcp}: #{inspect(r)}"
    end
  end

  defp flush(port) do
    receive do
      {^port, {:exit_status, s}} -> raise "node exited early (#{s})"
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  defp free?(p) do
    # reuseaddr: connections from a previous run may still be in TIME_WAIT on this port
    case :gen_tcp.listen(p, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, s} -> :gen_tcp.close(s) && true
      _ -> false
    end
  end
end

# exit non-zero only AFTER the node and observer have been stopped (halt skips `after`)
if Demo.run("--keep" in System.argv()) == :failed, do: System.halt(1)
