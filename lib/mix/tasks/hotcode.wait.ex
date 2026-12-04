defmodule Mix.Tasks.Hotcode.Wait do
  @shortdoc "Waits for a release to finish spreading (or to halt)"
  @moduledoc """
      mix hotcode.wait TARGET [--done | --halted] [--timeout 30m] [--interval 5s]
        [--key FILE] [--cookie C] [--cacert PEM] [--json]

  Asks one node, every `--interval` (default 5 s, at least 1 s), how the spread of a release
  looks from there (`Hotcode.Spread.status/0`), until it is final or `--timeout` (default 30 m,
  at most 24 h) runs out. A CI job deploys to the canaries (`mix hotcode.push --canary N`) and
  then runs this, instead of driving every node itself.

  `--done` (the default) waits for every reachable node to run the release:

    * `0`: done (nodes that failed and rolled themselves back are listed in `failed`)
    * `5`: the spread halted (too many failures, or a canary missed its deadline); the JSON
      `detail` says why, and whether the release was undone (`undone`)
    * `6`: the time ran out and the spread is still going: nothing failed, nothing is final

  `--halted` is for a watcher that reacts to a halt: `0` when the spread halts, `6` when the time
  runs out or the spread finished without halting (the JSON `detail.phase` says which).

  `2` usage, `3` the node cannot be reached (a node that stops answering after the first poll is
  asked again until the timeout). The last line of stdout is the JSON result with `--json`.
  """
  use Mix.Task

  @switches [
    key: [:string, :keep],
    cookie: :string,
    cacert: :string,
    done: :boolean,
    halted: :boolean,
    timeout: :string,
    interval: :string
  ]

  @impl true
  def run(argv) do
    {opts, [target]} = Hotcode.CLI.parse(argv, @switches, 1)

    if opts[:done] && opts[:halted],
      do: Hotcode.CLI.fail(:usage, "--done and --halted exclude each other")

    until = if opts[:halted], do: :halted, else: :done
    timeout = duration(opts[:timeout] || "30m", "--timeout", 10_000)
    interval = duration(opts[:interval] || "5s", "--interval", 1_000)
    client = Hotcode.CLI.client(target, opts)

    # the first answer must come: a target that cannot be reached at all is exit 3 at once
    first =
      case Hotcode.Client.spread_status(client) do
        {:ok, st} -> st
        {:error, reason} -> Hotcode.CLI.fail_reason("wait", reason)
      end

    deadline = System.monotonic_time(:millisecond) + timeout
    loop(client, first, until, interval, deadline, nil)
  end

  defp duration(text, flag, floor) do
    case Hotcode.CLI.parse_duration(text, floor) do
      {:ok, ms} -> ms
      {:error, msg} -> Hotcode.CLI.fail(:usage, "#{flag}: " <> msg)
    end
  end

  defp loop(client, st, until, interval, deadline, last_line) do
    phase = phase(st)
    line = Mix.Tasks.Hotcode.Status.summary(st)
    if line != last_line, do: Hotcode.CLI.say(line)

    case {until, phase} do
      {:done, "done"} ->
        Hotcode.CLI.ok(%{status: :done, spread: st})

      {:done, "halted"} ->
        Hotcode.CLI.fail(:failed, "the spread halted: #{inspect(get(st, :halted))}", st)

      {:halted, "halted"} ->
        Hotcode.CLI.ok(%{status: :halted, spread: st})

      {:halted, "done"} ->
        Hotcode.CLI.fail(:pending, "the spread finished without halting", st)

      _ ->
        wait_more(client, st, until, interval, deadline, line)
    end
  end

  # not final yet: ask again after `interval`, unless the time is up
  defp wait_more(client, st, until, interval, deadline, line) do
    if System.monotonic_time(:millisecond) >= deadline do
      Hotcode.CLI.fail(
        :pending,
        "timed out waiting (phase #{inspect(phase(st))}): the spread is still going",
        st
      )
    else
      Process.sleep(interval)
      st = latest(Hotcode.Client.spread_status(client), st)
      loop(client, st, until, interval, deadline, line)
    end
  end

  defp latest({:ok, st}, _previous), do: st
  # one missed answer is not the end: ask again until the deadline
  defp latest({:error, _}, previous), do: previous

  defp phase(st), do: to_string(get(st, :phase))

  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil
end
