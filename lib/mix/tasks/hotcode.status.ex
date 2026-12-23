defmodule Mix.Tasks.Hotcode.Status do
  @shortdoc "Shows the hot-deploy history of each node"
  @moduledoc """
      mix hotcode.status TARGET --key FILE [--cookie C] [--spread] [--json]
      mix hotcode.status --targets FILE|- | --target URL ... | --targets-cmd CMD --key FILE [--json]

  `--spread` shows, instead of every node's history, the spread of a release as that one node
  sees the cluster (`Hotcode.Spread.status/0`, one call however large the cluster): its phase,
  the count of nodes per role (and per group, when the policy has `group_by`), the canaries' health, failures, whether it halted,
  and a rough time left.

  With a target list (as for `mix hotcode.push --targets`, see `Hotcode.Fleet`), each node of a
  fleet that is not an Erlang cluster is asked on its own: one line per node with its version
  and history (`targets` in the JSON). Exit 3 when any of them could not be reached.

  `--cacert FILE` is the CA that signed the node's TLS certificate (or `HOTCODE_CACERT`).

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
      {[target], false} -> one_node(target, opts)
      _ -> Hotcode.CLI.fail(:usage, "give either TARGET or --targets/--target/--targets-cmd")
    end
  end

  defp one_node(target, opts) do
    if opts[:spread], do: spread(target, opts), else: history(target, opts)
  end

  defp fleet(opts) do
    targets = Mix.Tasks.Hotcode.Push.targets!(opts)
    key = first_key!(Hotcode.CLI.keys(opts))
    ctx = [key: key, cacertfile: opts[:cacert] || System.get_env("HOTCODE_CACERT")]
    results = Hotcode.Fleet.status(targets, ctx: ctx)
    s = &Hotcode.CLI.safe/1

    for r <- results do
      Hotcode.CLI.say("#{r.target}#{metadata_text(r[:metadata], s)}  #{status_line(r, s)}")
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

  defp first_key!([key | _]), do: key
  defp first_key!([]), do: Hotcode.CLI.fail(:usage, "--key is required: it signs every request")

  defp status_line(%{error: e}, _s), do: "UNREACHABLE or refused: " <> Hotcode.CLI.show_failure(e)

  defp status_line(%{version: v, history: h}, s),
    do: "#{s.(v || "(release)")}  history: #{Enum.map_join(h, " ", s)}"

  defp history(target, opts) do
    case target |> Hotcode.CLI.client(opts) |> Hotcode.Client.status() do
      {:ok, status} ->
        Hotcode.CLI.say(show(status))
        Hotcode.CLI.ok(%{status: status})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("status failed", reason)
    end
  end

  # `inspect` counts its limit over the whole term: a fixed one would drop the last nodes
  @doc false
  def show(status) do
    nodes = get(status, :nodes)
    count = if is_map(nodes) or is_list(nodes), do: max(Enum.count(nodes), 1), else: 1
    inspect(status, pretty: true, limit: 40 * count, printable_limit: 200 * count)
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

  defp metadata_text(meta, _s) when meta in [nil, %{}], do: ""

  defp metadata_text(meta, s),
    do: " [" <> Enum.map_join(Enum.sort(meta), " ", fn {k, v} -> s.("#{k}=#{v}") end) <> "]"

  # One paragraph for a person. HTTP answers with string keys, distribution with atoms.
  @doc false
  def summary(st) do
    s = &Hotcode.CLI.safe/1
    head = "spread: " <> s.(get(st, :phase)) <> release_text(get(st, :release), s)

    nodes =
      "  nodes: " <>
        s.(get(st, :up)) <>
        " up of " <> s.(get(st, :known)) <> "; roles: " <> s.(inspect(get(st, :counts)))

    groups =
      for {group, counts} <- get(st, :groups) || %{},
          do: "  " <> s.(group) <> ": " <> s.(inspect(counts))

    halted = halted_lines(get(st, :halted), s)
    eta = eta_lines(get(st, :eta_ms))
    Enum.join([head, nodes] ++ groups ++ halted ++ eta, "\n")
  end

  defp release_text(rel, _s) when rel in [nil, false], do: ""

  defp release_text(rel, s),
    do: " (release " <> s.(get(rel, :version)) <> ", statement " <> s.(get(rel, :seq)) <> ")"

  defp halted_lines(nil, _s), do: []
  defp halted_lines(h, s), do: ["  HALTED: " <> s.(inspect(h))]

  defp eta_lines(ms) when is_integer(ms) and ms > 0,
    do: ["  about " <> Integer.to_string(div(ms, 1000)) <> " s left at the rate so far"]

  defp eta_lines(_ms), do: []

  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil
end
