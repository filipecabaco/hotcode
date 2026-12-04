defmodule Mix.Tasks.Hotcode.Status do
  @shortdoc "Shows the hot-deploy history of each node"
  @moduledoc """
      mix hotcode.status TARGET --key FILE [--cookie C] [--spread] [--json]
      mix hotcode.status --targets FILE|- | --target URL ... | --targets-cmd CMD --key FILE [--json]

  `--spread` shows, instead of every node's history, the spread of a release as that one node
  sees the cluster (`Hotcode.Spread.status/0`, one call however large the cluster): its phase,
  the count of nodes per role and per region, the canaries' health, failures, whether it halted,
  and a rough time left.

  With a target list (as for `mix hotcode.push --targets`, see `Hotcode.Fleet`), each node of a
  fleet that is not an Erlang cluster is asked on its own: one line per node with its version
  and history (`targets` in the JSON). Exit 3 when any of them could not be reached.

  Exit codes: 0 ok, 2 usage, 3 node unreachable, 4 refused. See the CI guide.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, args} =
      Hotcode.CLI.parse(
        argv,
        [
          key: [:string, :keep],
          cookie: :string,
          cacert: :string,
          spread: :boolean,
          targets: :string,
          target: [:string, :keep],
          targets_cmd: :string
        ],
        [0, 1]
      )

    fleet? = Enum.any?([:targets, :target, :targets_cmd], &Keyword.has_key?(opts, &1))

    case {args, fleet?} do
      {[], true} -> fleet(opts)
      {[target], false} -> if opts[:spread], do: spread(target, opts), else: history(target, opts)
      _ -> Hotcode.CLI.fail(:usage, "give either TARGET or --targets/--target/--targets-cmd")
    end
  end

  defp fleet(opts) do
    targets = Mix.Tasks.Hotcode.Push.targets!(opts)

    key =
      case Hotcode.CLI.keys(opts) do
        [key | _] -> key
        [] -> Hotcode.CLI.fail(:usage, "--key is required: it signs every request")
      end

    ctx = [key: key, cacertfile: opts[:cacert] || System.get_env("HOTCODE_CACERT")]
    results = Hotcode.Fleet.status(targets, ctx: ctx)
    s = &Hotcode.CLI.safe/1

    for r <- results do
      line =
        case r do
          %{error: e} ->
            "UNREACHABLE or refused: " <> Hotcode.CLI.show_failure(e)

          %{version: v, history: h} ->
            "#{s.(v || "(release)")}  history: #{Enum.map_join(h, " ", s)}"
        end

      Hotcode.CLI.say("#{r.target}#{if r.region, do: " [#{s.(r.region)}]", else: ""}  #{line}")
    end

    case for(%{error: _} = r <- results, do: r.target) do
      [] ->
        Hotcode.CLI.ok(%{targets: results})

      bad ->
        Hotcode.CLI.fail(:unreachable, "no status from: #{Enum.join(bad, ", ")}", %{
          targets: results
        })
    end
  end

  defp history(target, opts) do
    case target |> Hotcode.CLI.client(opts) |> Hotcode.Client.status() do
      {:ok, status} ->
        Hotcode.CLI.say(Hotcode.CLI.show(status))
        Hotcode.CLI.ok(%{status: status})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("status failed", reason)
    end
  end

  defp spread(target, opts) do
    case target |> Hotcode.CLI.client(opts) |> Hotcode.Client.spread_status() do
      {:ok, status} ->
        Hotcode.CLI.say(summary(status))
        Hotcode.CLI.ok(%{spread: status})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("status failed", reason)
    end
  end

  @doc false
  # One paragraph for a person. HTTP answers with string keys, distribution with atoms.
  def summary(st) do
    s = &Hotcode.CLI.safe/1
    rel = get(st, :release)

    head =
      "spread: " <>
        s.(get(st, :phase)) <>
        if(rel,
          do:
            " (release " <> s.(get(rel, :version)) <> ", statement " <> s.(get(rel, :seq)) <> ")",
          else: ""
        )

    nodes =
      "  nodes: " <>
        s.(get(st, :up)) <>
        " up of " <> s.(get(st, :known)) <> "; roles: " <> s.(inspect(get(st, :counts)))

    regions =
      for {region, counts} <- get(st, :regions) || %{},
          do: "  " <> s.(region) <> ": " <> s.(inspect(counts))

    halted =
      case get(st, :halted) do
        nil -> []
        h -> ["  HALTED: " <> s.(inspect(h))]
      end

    eta =
      case get(st, :eta_ms) do
        ms when is_integer(ms) and ms > 0 ->
          ["  about " <> Integer.to_string(div(ms, 1000)) <> " s left at the rate so far"]

        _ ->
          []
      end

    Enum.join([head, nodes] ++ regions ++ halted ++ eta, "\n")
  end

  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil
end
