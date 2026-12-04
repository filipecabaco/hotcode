#!/usr/bin/env elixir
#
# The demo, as a live terminal dashboard.
#
#   elixir tui.exs                 set everything up, then move the node up and down by itself
#   elixir tui.exs --manual        the same, but you press n for each move
#   elixir tui.exs --replay FILE   replay a checker recording (check.exs --out FILE), no node needed
#       [--speed 4]                (replay only) play it N times faster
#   elixir tui.exs --hold          do not close the screen after the verdict (it closes itself after ~15 s)
#   elixir tui.exs --keep          keep the scratch directory and the node's logs at the end
#   elixir tui.exs --exit          leave as soon as the verdict is in (scripts)
#   elixir tui.exs --frame FILE    print the last frame of a recording as text (no terminal needed)
#
# It runs exactly what demo.exs runs (it loads demo.exs for the moves and the checks): ctl.exs
# start, check.exs in parallel, every move with the real mix tasks, the node restart and a second
# checker, but shows them while they happen: which version is answering, requests per second,
# latency, TCP feed lines, how many clients are on which reply format, every failure the checker
# sees, and the list of moves with their outcome. At the end it checks both recordings against
# the moves and shows the verdict in place of the panels. Exit status 0 only if it is green.
#
# Needs what ctl.exs needs, plus network the first time for the `breeze` package (terminal UI).

# BackBreeze sizes its render cache from :os_mon; give it a fixed limit instead
Mix.install([{:breeze, "~> 0.5.5"}, {:breeze_charts, "~> 0.1.0"}],
  config: [back_breeze: [render_cache_max_memory_bytes: 128 * 1_024 * 1_024]]
)

# the plan of moves and the checks are demo.exs's own: load it without running it
:persistent_term.put({Demo, :library}, true)
Code.require_file("demo.exs", __DIR__)

defmodule Tui.Plan do
  @moduledoc "The moves, in order, exactly as demo.exs runs them (Demo.plan/0)."
  # {name, ctl.exs arguments, what to expect, ms to stay on it afterwards}
  def steps, do: for({name, args, pause, label} <- Demo.plan(), do: {name, args, label, pause})
end

defmodule Tui.State do
  @moduledoc "Everything the screen shows, and how an event from the checker changes it. Pure."
  # seconds kept for the sparklines: they must fit in half of a 120-column screen
  @window 48

  def new(steps) do
    %{
      phase: "starting",
      started: System.monotonic_time(:second),
      now_key: nil,
      seconds: [],
      on: %{},
      totals: %{replies: 0, failures: 0, fresh: 0, ticks: 0},
      kinds: %{},
      recent: [],
      steps:
        Enum.map(steps, fn {_, args, text, _} ->
          %{
            cmd: args |> Enum.join(" ") |> String.replace("maintenance", "maint"),
            text: text,
            status: :pending
          }
        end),
      log: [],
      verdict: nil,
      checks: [],
      footer: nil
    }
  end

  def apply_event(st, %{"event" => "second"} = e) do
    seconds = Enum.take([e | st.seconds], @window)
    on = e["on"] || %{}
    key = on |> Enum.max_by(&elem(&1, 1), fn -> {st.now_key, 0} end) |> elem(0)

    %{
      st
      | seconds: seconds,
        on: on,
        now_key: key,
        totals: %{
          replies: st.totals.replies + e["replies"],
          failures: st.totals.failures + e["failures"],
          fresh: st.totals.fresh + e["fresh"],
          ticks: st.totals.ticks + e["ticks"]
        }
    }
  end

  def apply_event(st, %{"event" => "failure"} = e) do
    %{
      st
      | kinds: Map.update(st.kinds, e["kind"], 1, &(&1 + 1)),
        recent: Enum.take([e | st.recent], 7)
    }
  end

  def apply_event(st, _other), do: st

  def log(st, line), do: %{st | log: Enum.take([line | st.log], 6)}

  def step(st, idx, status) do
    %{st | steps: List.update_at(st.steps, idx, &%{&1 | status: status})}
  end

  def elapsed(st), do: System.monotonic_time(:second) - st.started
end

defmodule Tui.Source do
  @moduledoc "Where events come from: the checker's file as it grows, or a finished recording."

  # Follows a JSON-lines file as it is written, sending each event to `to`.
  def follow(path, to) do
    spawn_link(fn ->
      wait_for(path)
      {:ok, io} = File.open(path, [:read, :binary])
      loop(io, "", to)
    end)
  end

  defp wait_for(path) do
    unless File.exists?(path), do: Process.sleep(100) && wait_for(path)
  end

  defp loop(io, buf, to) do
    buf =
      case IO.binread(io, :eof) do
        data when is_binary(data) -> buf <> data
        _ -> buf
      end

    {lines, rest} = split(buf)
    for l <- lines, do: send(to, {:event, JSON.decode!(l)})
    Process.sleep(200)
    loop(io, rest, to)
  end

  defp split(buf) do
    parts = String.split(buf, "\n")
    {Enum.reject(Enum.drop(parts, -1), &(&1 == "")), List.last(parts)}
  end

  # Plays a recording back in (scaled) real time, sending moves as the summary dates them.
  def replay(file, speed, to) do
    events = file |> File.stream!() |> Enum.map(&JSON.decode!/1)
    summary = Enum.find(events, &(&1["event"] == "summary")) || %{"moves" => []}
    timeline = Enum.filter(events, &(&1["event"] in ["second", "failure"]))
    t0 = timeline |> Enum.map(& &1["t"]) |> Enum.min(fn -> 0 end)
    moves = summary["moves"] |> Enum.with_index() |> Enum.map(fn {m, i} -> {m["at"], i} end)

    spawn_link(fn ->
      items =
        Enum.map(timeline, &{&1["t"], {:event, &1}}) ++
          Enum.map(moves, fn {at, i} -> {at, {:move, i}} end)

      items
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(t0, fn {t, msg}, prev ->
        Process.sleep(max(0, round((t - prev) / speed)))
        send(to, msg)
        t
      end)

      send(to, {:replay_done, summary})
    end)
  end
end

defmodule Tui.Driver do
  @moduledoc "Runs the real thing: ctl.exs and check.exs, the way demo.exs does."
  @root Path.expand(__DIR__)

  def run(ui, opts) do
    pid = spawn(fn -> drive(ui, opts) end)
    :persistent_term.put(:tui_driver, pid)
    pid
  end

  # the user left early: ask the driver to stop, and wait until the node and Postgres are gone
  def shutdown do
    with pid when is_pid(pid) <- :persistent_term.get(:tui_driver, nil),
         true <- Process.alive?(pid) do
      ref = Process.monitor(pid)
      send(pid, :abort)
      IO.puts("removing the node and Postgres...")

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        240_000 -> IO.puts("the node did not stop in time; see ctl.exs stop")
      end
    end
  end

  defp drive(ui, opts) do
    tag = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    scratch = Path.join(System.tmp_dir!(), "hotcode_pulse_tui_#{tag}")
    File.mkdir_p!(scratch)
    run_file = Path.join(scratch, "run.json")
    System.put_env("PULSE_RUN", run_file)
    send(ui, {:scratch, scratch})
    # one checker until the node is restarted, a second one after it
    a = %{events: Path.join(scratch, "check_a.jsonl"), stop: Path.join(scratch, "STOP_a")}
    b = %{events: Path.join(scratch, "check_b.jsonl"), stop: Path.join(scratch, "STOP_b")}

    result =
      try do
        send(ui, {:phase, "setting up (Postgres, Rust, the node: a few minutes the first time)"})
        ctl(ui, ["start"], 0)
        Tui.Source.follow(a.events, ui)
        checker = start_checker(a, scratch)
        send(ui, {:phase, "running"})
        nap(Demo.settle_ms())

        {moves, {status_a, nif_rows, checker}} =
          Tui.Plan.steps()
          |> Enum.with_index()
          |> Enum.map_reduce({nil, nil, checker}, fn {{name, args, _text, pause}, i}, acc ->
            if opts.manual, do: wait_for_enter(ui, i)

            # the restart ends the first checker's run; a second one watches the restarted node
            {status_a, nif_rows, checker} =
              if name == :restart do
                send(ui, {:phase, "stopping the checker before the restart"})
                {_, _, checker} = acc
                nif_rows = nif_rows(run_file)
                File.write!(a.stop, "")
                {wait_checker(checker), nif_rows, nil}
              else
                acc
              end

            send(ui, {:step, i, :running})
            t0 = System.os_time(:millisecond)
            {out, status} = ctl(ui, args, i)
            t1 = System.os_time(:millisecond)
            refused? = out =~ "REFUSED" or out =~ "VETOED" or out =~ "UNDONE"

            send(
              ui,
              {:step, i,
               if(status != 0, do: :failed, else: if(refused?, do: :refused, else: :ok))}
            )

            if status != 0, do: raise("elixir ctl.exs #{Enum.join(args, " ")} failed")

            checker =
              if name == :restart do
                Tui.Source.follow(b.events, ui)
                send(ui, {:phase, "running (second checker, after the restart)"})
                start_checker(b, scratch)
              else
                checker
              end

            nap(if name == :restart, do: Demo.settle_ms(), else: pause)
            {{name, %{args: args, t0: t0, t1: t1, out: out}}, {status_a, nif_rows, checker}}
          end)

        send(ui, {:phase, "stopping the checker"})
        File.write!(b.stop, "")
        status_b = wait_checker(checker)
        {:ok, Map.new(moves), status_a, status_b, nif_rows, a.events, b.events}
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :throw, :abort -> {:error, "stopped by you"}
      after
        kill_checker()
        send(ui, {:phase, "removing the node and Postgres"})
        ctl(ui, ["stop" | if(opts.keep, do: ["--keep"], else: [])], nil)
      end

    send(ui, {:driver_done, result})
  end

  # manual mode: the view sends :next when you press n
  defp wait_for_enter(ui, i) do
    send(ui, {:footer, "press n to run move #{i + 1}   (q quits and removes the node)"})

    receive do
      :next -> :ok
      :abort -> throw(:abort)
    end

    send(ui, {:footer, nil})
  end

  # sleeps, but wakes at once if the user quit
  defp nap(ms) do
    receive do
      :abort -> throw(:abort)
    after
      ms -> :ok
    end
  end

  # runs ctl.exs, streaming its lines to the log, returns {output, exit status}
  defp ctl(ui, args, _step) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4096},
        args: [Path.join(@root, "ctl.exs") | args]
      ])

    collect(ui, port, [])
  end

  defp collect(ui, port, acc) do
    receive do
      {^port, {:data, {_, line}}} ->
        clean = Regex.replace(~r/\e\[[0-9;]*m/, line, "")
        if String.trim(clean) != "", do: send(ui, {:log, clean})
        collect(ui, port, [line | acc])

      {^port, {:exit_status, status}} ->
        {acc |> Enum.reverse() |> Enum.join("\n"), status}
    end
  end

  defp start_checker(%{events: events, stop: stop}, scratch) do
    log = Path.join(scratch, Path.basename(events, ".jsonl") <> ".log")

    cmd =
      "exec elixir '#{Path.join(@root, "check.exs")}' --quiet --stop '#{stop}' --out '#{events}' > '#{log}' 2>&1"

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :exit_status,
        args: ["-c", cmd]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    Process.put(:checker, pid)
    port
  end

  defp wait_checker(port) do
    receive do
      {^port, {:exit_status, status}} -> Process.delete(:checker) && status
    after
      60_000 -> raise "the checker did not stop within 60 s"
    end
  end

  defp kill_checker do
    with pid when is_integer(pid) <- Process.get(:checker),
         do: System.cmd("kill", ["#{pid}"], stderr_to_stdout: true)
  end

  defp nif_rows(run_file) do
    with {:ok, body} <- File.read(run_file),
         %{"pg_port" => port} <- JSON.decode!(body),
         {out, 0} <-
           System.cmd(
             "psql",
             ~w(-h 127.0.0.1 -p #{port} -U postgres -d pulse -At -c) ++
               ["select count(*) from hits where nif is not null"],
             env: [{"LC_ALL", "C"}],
             stderr_to_stdout: true
           ) do
      out |> String.trim() |> String.to_integer()
    else
      _ -> 0
    end
  end
end

defmodule Tui.Verdict do
  @moduledoc "What demo.exs checks at the end (Demo.checks/6), from both checkers' recordings and when each move happened."

  def from_moves(moves, status_a, status_b, nif_rows, events_a, events_b) do
    checks = Demo.checks(events_a, events_b, moves, status_a, status_b, nif_rows)
    ok? = Enum.all?(checks, &elem(&1, 1))

    text =
      if ok?,
        do:
          "GREEN: #{length(checks)} checks, #{length(Tui.Plan.steps())} moves. No client saw anything it should not have.",
        else: "RED: #{Enum.count(checks, &(not elem(&1, 1)))} of #{length(checks)} checks failed."

    {if(ok?, do: :green, else: :red), text, checks}
  end

  # a replay has no moves of its own: the checker's summary already holds its verdict
  def from_summary(summary) do
    checks = for c <- summary["checks"] || [], do: {c["check"], c["ok"]}
    ok? = summary["ok"] == true

    {if(ok?, do: :green, else: :red),
     if(ok?,
       do: "GREEN (the recording's own verdict)",
       else: "RED (the recording's own verdict)"
     ), checks}
  end
end

defmodule Tui.View do
  @moduledoc "State -> what the template shows. Pure: the same state always gives the same frame."

  def derive(st) do
    last = List.first(st.seconds)
    asc = Enum.reverse(st.seconds)
    failing? = Enum.any?(Enum.take(st.seconds, 2), &(&1["failures"] > 0))

    %{
      st: st,
      key: st.now_key || "-",
      failing?: failing?,
      clock: clock(Tui.State.elapsed(st)),
      stats: if(last, do: stats(last), else: "waiting for the checker..."),
      rps: Enum.map(asc, & &1["replies"]),
      p99: Enum.map(asc, &div(&1["p99_us"], 100)),
      rps_max: asc |> Enum.map(& &1["replies"]) |> Enum.max(fn -> 0 end),
      clients:
        st.on
        |> Enum.sort()
        |> Enum.map(fn {k, n} -> "#{k}  #{String.duplicate("█", n)} #{n}" end),
      total:
        "#{st.totals.replies} replies, #{st.totals.fresh} new clients, #{st.totals.failures} failures",
      steps: steps(st.steps),
      kinds: kinds(st.kinds),
      recent: st.recent |> Enum.take(4) |> Enum.map(&recent/1),
      verdict_text: with({_, text} <- st.verdict, do: text),
      verdict_ok?: match?({:green, _}, st.verdict),
      checks: checks(st.checks),
      moves_line: moves_line(st.steps, st.totals),
      footer: st.footer || List.first(st.log) || ""
    }
  end

  # the failed checks first, as many as a 34-row screen holds (the full list is printed when
  # the screen closes)
  @max_checks 26
  defp checks(list) do
    {bad, good} = Enum.split_with(list, fn {_, ok?} -> not ok? end)
    shown = Enum.take(bad ++ good, @max_checks)
    rows = Enum.map(shown, fn {t, ok?} -> %{text: String.slice(t, 0, 108), ok?: ok?} end)
    more = length(list) - length(shown)

    if more > 0,
      do:
        rows ++
          [
            %{
              text:
                "... and #{more} more checks#{if length(bad) <= @max_checks, do: ", all ok"} (listed when the screen closes)",
              ok?: length(bad) <= @max_checks
            }
          ],
      else: rows
  end

  defp moves_line(steps, totals) do
    count = fn status -> Enum.count(steps, &(&1.status == status)) end

    "#{length(steps)} moves: #{count.(:ok)} done, #{count.(:refused)} refused or vetoed by the node, " <>
      "#{count.(:failed)} failed.  #{totals.replies} replies verified, #{totals.failures} failures seen"
  end

  defp stats(l) do
    "#{l["replies"]} req/s  p50 #{ms(l["p50_us"])} p99 #{ms(l["p99_us"])} ms  " <>
      "ticks #{l["ticks"]}/s  feed #{l["feed"] || 0}/s"
  end

  defp steps(list) do
    list
    |> Enum.with_index(1)
    |> Enum.map(fn {s, i} ->
      {mark, class, tail} =
        case s.status do
          :pending -> {" ", "text-muted", ""}
          :running -> {">", "text-warning font-bold", ""}
          :ok -> {"✓", "text-success", ""}
          :refused -> {"✗", "text-accent font-bold", "  (refused)"}
          :failed -> {"!", "text-error font-bold", "  FAILED"}
        end

      %{
        text:
          "#{mark} #{String.pad_leading(to_string(i), 2)} #{String.pad_trailing(s.cmd, 9)} #{s.text}#{tail}",
        class: class
      }
    end)
  end

  defp kinds(k) when map_size(k) == 0, do: nil

  defp kinds(k),
    do:
      k
      |> Enum.sort_by(&(-elem(&1, 1)))
      |> Enum.map_join("   ", fn {kind, n} -> "#{kind} x#{n}" end)

  defp recent(f),
    do:
      "#{clock_ms(f["t"])} #{String.pad_trailing(to_string(f["kind"]), 14)} #{f["who"]} #{String.slice(to_string(f["detail"]), 0, 24)}"

  defp ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 1)
  defp clock(s), do: :io_lib.format("~2..0B:~2..0B", [div(s, 60), rem(s, 60)]) |> to_string()

  defp clock_ms(t) do
    {_, {h, m, s}} = :calendar.system_time_to_local_time(t, :millisecond)
    :io_lib.format("~2..0B:~2..0B:~2..0B", [h, m, s]) |> to_string()
  end
end

defmodule Tui.Dash do
  @moduledoc "The screen. A Breeze view: events from the checker and the driver arrive as messages."
  use Breeze.View
  import Breeze.Charts

  def mount(opts, term) do
    st = Tui.State.new(Tui.Plan.steps())
    me = self()

    driver =
      cond do
        file = opts[:replay] ->
          Tui.Source.replay(file, opts[:speed] || 4.0, me)
          nil

        opts[:static] ->
          nil

        true ->
          Tui.Driver.run(me, %{manual: opts[:manual] || false, keep: opts[:keep] || false})
      end

    term =
      assign(term, Tui.View.derive(st))
      |> assign(
        driver: driver,
        manual: opts[:manual] || false,
        exit_when_done: opts[:exit] || false,
        stay: opts[:hold] || false
      )

    {:ok, term}
  end

  # after the verdict the screen closes by itself (the verdict stays in the scrollback);
  # `s` keeps the screen, `--hold` never closes it
  def handle_info({:closing, n}, term) do
    cond do
      term.assigns.stay ->
        {:noreply, term}

      n <= 0 ->
        {:stop, term}

      true ->
        Process.send_after(self(), {:closing, n - 1}, 1_000)

        st = %{
          term.assigns.st
          | footer: "closing in #{n} s   (s keeps this screen, q leaves now)"
        }

        {:noreply, assign(term, Tui.View.derive(st))}
    end
  end

  def handle_info(msg, term) do
    term = update(term, msg)

    # --exit: leave as soon as the verdict is in (for scripts and CI)
    if term.assigns.exit_when_done and term.assigns.verdict_text,
      do: {:stop, term},
      else: {:noreply, term}
  end

  # keys: q quits (and tells the driver to remove the node), n is the next move in manual mode
  def handle_event(:input, %{"key" => "s"}, term) do
    st = %{term.assigns.st | footer: "press q to leave"}
    {:noreply, term |> assign(stay: true) |> assign(Tui.View.derive(st))}
  end

  def handle_event(:input, %{"key" => "n"}, term) do
    if term.assigns.driver, do: send(term.assigns.driver, :next)
    {:noreply, term}
  end

  def handle_event(_, _, term), do: {:noreply, term}

  # -- every message is one change of the state -------------------------------------------

  defp update(term, msg) do
    st = term.assigns.st

    case msg do
      {:event, e} ->
        put(term, Tui.State.apply_event(st, e))

      {:move, i} ->
        put(term, mark_move(st, i))

      {:phase, p} ->
        put(term, %{st | phase: p})

      {:footer, f} ->
        put(term, %{st | footer: f})

      {:log, line} ->
        put(term, Tui.State.log(st, line))

      {:step, i, status} ->
        put(term, Tui.State.step(st, i, status))

      {:driver, pid} ->
        assign(term, driver: pid)

      {:replay_done, summary} ->
        done = Enum.map(st.steps, &if(&1.status == :running, do: %{&1 | status: :ok}, else: &1))
        finish(term, %{st | steps: done}, Tui.Verdict.from_summary(summary), "replay finished")

      {:driver_done, {:ok, moves, status_a, status_b, nif_rows, events_a, events_b}} ->
        verdict = Tui.Verdict.from_moves(moves, status_a, status_b, nif_rows, events_a, events_b)
        finish(term, st, verdict, "finished")

      {:driver_done, {:error, why}} ->
        finish(term, st, {:red, "the demo could not run: #{why}", []}, "failed")

      _other ->
        term
    end
  end

  defp finish(term, st, {color, text, checks}, phase) do
    :persistent_term.put(:tui_verdict, color)
    :persistent_term.put(:tui_report, {text, checks})
    unless term.assigns.stay, do: Process.send_after(self(), {:closing, 12}, 3_000)

    put(term, %{
      st
      | verdict: {color, text},
        checks: checks,
        phase: phase,
        footer: "press q to leave"
    })
  end

  # replay: a move arriving marks the previous one done and this one running
  defp mark_move(st, i) do
    st = if i > 0, do: Tui.State.step(st, i - 1, :ok), else: st
    Tui.State.step(st, i, :running)
  end

  defp put(term, st), do: assign(term, Tui.View.derive(st))

  # once the verdict is in, it takes the screen: the panels would not fit beside it
  def render(assigns) do
    ~H"""
    <box class="w-screen">
      <box class="px-1 font-bold">
        PULSE  three nodes, hot code upgrades under load    most clients on [{@key}]    {@st.phase}    {@clock}
      </box>
      <box :if={@verdict_text} class={"border px-1 " <> if(@verdict_ok?, do: "border-success", else: "border-error")}>
        <box class={"font-bold " <> if(@verdict_ok?, do: "text-success", else: "text-error")}>VERDICT  {@verdict_text}</box>
        <box :for={c <- @checks} class={if(c.ok?, do: "text-success", else: "text-error font-bold")}>
          {if c.ok?, do: "[ok]  ", else: "[FAIL]"} {c.text}
        </box>
        <box class="text-muted">{@moves_line}</box>
      </box>
      <box :if={!@verdict_text} class="grid grid-cols-1 lg:grid-cols-2 gap-x-1">
        <box>
          <box class={"border px-1 " <> if(@failing?, do: "border-error", else: "border-success")}>
            <box class="font-bold">now</box>
            <box>{@stats}</box>
            <box>req/s  <.sparkline values={@rps} class="text-success" /> {@rps_max} max</box>
            <box>p99    <.sparkline values={@p99} class="text-warning" /></box>
            <box :for={c <- @clients} class="text-primary">on  {c}</box>
            <box class="text-muted">{@total}</box>
          </box>
          <box class={"border px-1 " <> if(@kinds, do: "border-error text-error", else: "border-success text-success")}>
            <box class="font-bold">failures the checker saw</box>
            <box :if={!@kinds}>none: nothing a client sent went wrong</box>
            <box :if={@kinds} class="font-bold">{@kinds}</box>
            <box :for={r <- @recent}>{r}</box>
          </box>
        </box>
        <box>
          <box class="border border-primary px-1">
            <box class="font-bold">moves (the real hotcode mix tasks)</box>
            <box :for={s <- @steps} class={s.class}>{s.text}</box>
          </box>
        </box>
      </box>
      <box class="px-1 text-muted">{@footer}</box>
    </box>
    """
  end
end

defmodule Tui.Main do
  def run(argv) do
    {o, _} =
      OptionParser.parse!(argv,
        strict: [
          manual: :boolean,
          keep: :boolean,
          replay: :string,
          speed: :float,
          frame: :string,
          exit: :boolean,
          hold: :boolean
        ]
      )

    cond do
      file = o[:frame] -> frame(file)
      true -> interactive(o)
    end
  end

  # `--frame FILE`: no terminal needed. Feeds a whole recording into the view and prints the last
  # frame as text, which is how the README shows what the screen looks like.
  defp frame(file) do
    events = file |> File.stream!() |> Enum.map(&JSON.decode!/1)
    session = Breeze.Test.start!(Tui.Dash, size: {120, 34}, start_opts: [static: true])

    for e <- events,
        e["event"] in ["second", "failure"],
        do: Breeze.Test.info(session, {:event, e})

    summary = Enum.find(events, &(&1["event"] == "summary")) || %{"moves" => []}

    for {_, i} <- Enum.with_index(summary["moves"]) do
      Breeze.Test.info(session, {:move, i})
    end

    if summary["checks"], do: Breeze.Test.info(session, {:replay_done, summary})
    IO.puts(Breeze.Test.render_text!(session))
  end

  defp interactive(o) do
    start_opts = [
      replay: o[:replay],
      speed: o[:speed],
      manual: o[:manual] || false,
      keep: o[:keep] || false,
      exit: o[:exit] || false,
      hold: o[:hold] || false
    ]

    :persistent_term.put(:tui_verdict, nil)
    :persistent_term.put(:tui_report, nil)

    Breeze.Server.run(
      view: Tui.Dash,
      start_opts: start_opts,
      global_keybindings: [{"q", "Quit", fn _event, term -> {:stop, term} end}]
    )

    # left with q before the end of a live run: the node and Postgres must still be removed
    Tui.Driver.shutdown()

    # the screen is gone (alternate screen): leave the result in the scrollback
    with {text, checks} <- :persistent_term.get(:tui_report, nil) do
      for {t, ok?} <- checks, do: IO.puts("#{if ok?, do: "[ok]  ", else: "[FAIL]"} #{t}")
      IO.puts("VERDICT  #{text}")
    end

    case :persistent_term.get(:tui_verdict) do
      :green -> System.halt(0)
      _ -> System.halt(1)
    end
  end
end

Tui.Main.run(System.argv())
