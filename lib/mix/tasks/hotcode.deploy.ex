defmodule Mix.Tasks.Hotcode.Deploy do
  @shortdoc "Build, sign and push in one step (single-signer setups)"
  @moduledoc """
      mix hotcode.deploy TARGET --key alice.key [--key bob.key] [--dry-run] [--force] [--local]

  Equivalent to `hotcode.build`, `hotcode.sign` with every `--key` given, and
  `hotcode.push`. If the node requires more signers than keys you hold here, use
  the three tasks separately and pass the file between people.

  Build with the SAME OTP and Elixir as the running release (normally
  `MIX_ENV=prod`).
  """
  use Mix.Task

  @switches [
    key: [:string, :keep],
    cookie: :string,
    dry_run: :boolean,
    force: :boolean,
    local: :boolean,
    version: :string,
    restart_app: [:string, :keep],
    accept_major: [:string, :keep]
  ]

  @impl true
  def run(argv) do
    {opts, [target]} = OptionParser.parse!(argv, strict: @switches)
    Mix.Task.run("compile")
    keys = Hotcode.CLI.keys(opts)
    if keys == [], do: Mix.raise("--key is required: deploys are authorized by signatures")

    case Mix.Tasks.Hotcode.Build.build(target, opts) do
      {:ok, envelope, summary} ->
        Hotcode.CLI.print_summary(summary)

        Mix.Tasks.Hotcode.Push.push(
          Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1)),
          target,
          opts
        )

      :no_changes ->
        Mix.shell().info("nothing to deploy: the node already runs this build")

      {:no_changes, skipped} ->
        Mix.shell().info(
          "nothing to deploy; #{length(skipped)} module(s) differ but are not allowed by the node"
        )
    end
  end
end
