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
  `mix hotcode.push`, `k8s://` included (`--no-record` to skip recording the release).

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
              record: :boolean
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
        Hotcode.CLI.say("nothing to deploy: the node already runs this build")
        Hotcode.CLI.ok(%{status: :no_changes})

      {:no_changes, skipped} ->
        Hotcode.CLI.say(
          "nothing to deploy; #{length(skipped)} module(s) differ but are not allowed by the node"
        )

        Hotcode.CLI.ok(%{status: :no_changes, not_allowed: skipped})
    end
  end
end
