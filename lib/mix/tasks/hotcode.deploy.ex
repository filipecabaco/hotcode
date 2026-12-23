defmodule Mix.Tasks.Hotcode.Deploy do
  @shortdoc "Build, sign and push in one step (single-signer setups)"
  @moduledoc """
      mix hotcode.deploy TARGET --key alice.key [--key bob.key] [--dry-run] [--force] [--local] [--json]

  Equivalent to `hotcode.build`, `hotcode.sign` with every `--key` given, and
  `hotcode.push`. If the node requires more signers than keys you hold here, use
  the three tasks separately and pass the file between people.

  `--version`, `--keep-dep`, `--add-app`, `--sync-deps`, `--requires`, `--restart-app`, `--accept-major`, `--auto-rollback-after`,
  `--auto-rollback-attempts`, `--ttl-minutes`, `--cookie`, `--cacert`, `--require-promote` and
  the `--rollout-*` flags are as for `mix hotcode.build`; `--canary N`,
  `--canary-match KEY=VALUE` and
  `--wait-for-old-code 60s` as for `mix hotcode.push`. `TARGET` takes the same forms as for
  `mix hotcode.push`, `k8s://` included (`--no-record`, `--during-rollout`, `--allow-uneven` as
  there).

  `--forward-only` is for pipelines, where an older job can run after a newer one: refused (exit
  4) unless the commit the node runs is an ancestor of `HEAD`, or `HEAD` itself. See
  `mix hotcode.build`.

  When the node runs this build already but another node of its cluster lacks a patch it has, there
  is still nothing to deploy, and the command says which node and exits 4: the cluster is not on
  this build yet (`--local` asks the one node only).

  `--key` takes a file or `env:NAME`; `--json` and the exit codes are as for
  `mix hotcode.push`. In CI see the CI guide.

  Build with the SAME OTP and Elixir as the running release (normally
  `MIX_ENV=prod`).
  """
  use Mix.Task

  @switches [
              key: [:string, :keep],
              cookie: :string,
              cacert: :string,
              dry_run: :boolean,
              force: :boolean,
              local: :boolean,
              version: :string,
              restart_app: [:string, :keep],
              accept_major: [:string, :keep],
              keep_dep: [:string, :keep],
              add_app: [:string, :keep],
              sync_deps: :boolean,
              requires: [:string, :keep],
              auto_rollback_after: :string,
              auto_rollback_attempts: :integer,
              ttl_minutes: :integer,
              canary: :integer,
              canary_match: [:string, :keep],
              wait_for_old_code: :string,
              record: :boolean,
              forward_only: :boolean,
              during_rollout: :boolean,
              allow_uneven: :boolean
            ] ++ Hotcode.CLI.rollout_switches()

  @impl true
  def run(argv) do
    {opts, [target]} = Hotcode.CLI.parse(argv, @switches, 1)
    Hotcode.CLI.auto_rollback_opt(opts)
    Hotcode.CLI.rollout_opt(opts, (opts[:ttl_minutes] || 15) * 60_000)
    Mix.Tasks.Hotcode.Build.compile(opts)
    keys = Hotcode.CLI.keys(opts)

    if keys == [],
      do: Hotcode.CLI.fail(:usage, "--key is required: deploys are authorized by signatures")

    case Mix.Tasks.Hotcode.Build.build(target, opts) do
      {:ok, envelope, summary} ->
        Hotcode.CLI.print_summary(summary)

        Mix.Tasks.Hotcode.Push.push(
          Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1)),
          target,
          opts
        )

      :no_changes ->
        everywhere!(target, opts)
        Hotcode.CLI.say("nothing to deploy: the node already runs this build")
        Hotcode.CLI.ok(%{status: :no_changes})

      {:no_changes, skipped} ->
        everywhere!(target, opts)

        Hotcode.CLI.say(
          "nothing to deploy; #{length(skipped)} module(s) differ but are not allowed by the node"
        )

        Hotcode.CLI.ok(%{status: :no_changes, not_allowed: skipped})
    end
  end

  # The patch was built against one node: that it needs nothing says nothing about the others.
  defp everywhere!(target, opts) do
    unless opts[:local] do
      case target |> Hotcode.CLI.client(opts) |> Hotcode.Client.status() do
        {:ok, status} -> status |> Hotcode.CLI.behind() |> all_there!()
        {:error, reason} -> Hotcode.CLI.fail_reason("could not ask the other nodes", reason)
      end
    end
  end

  defp all_there!([]), do: :ok

  defp all_there!(behind) do
    lines =
      Enum.map_join(behind, "\n", fn
        {node, :no_answer} -> "  #{node} did not answer"
        {node, versions} -> "  #{node} lacks #{Enum.join(versions, ", ")}"
      end)

    Hotcode.CLI.fail(
      :refused,
      "nothing to deploy: the node asked runs this build, but not every node does:\n#{lines}\n" <>
        "With convergence: [mode: :converge] a node that is behind catches up by itself.",
      %{status: :no_changes, behind: Map.new(behind)}
    )
  end
end
