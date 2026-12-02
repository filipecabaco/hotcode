defmodule Mix.Tasks.Hotcode.Build do
  @shortdoc "Builds an unsigned patch envelope against a live node"
  @moduledoc """
      mix hotcode.build TARGET --out patch.hcp [--key FILE] [--force] [--ttl-minutes 15]

  Compiles, asks the node what it runs, and writes the smallest patch as an
  envelope bound to that node's audience, its current code (`base`) and a
  15-minute validity window. It carries no signatures yet: pass it around with
  `mix hotcode.sign` until `threshold` people have signed, then `mix hotcode.push`.

  `--restart-app my_app` (repeatable) records that the signers accept restarting that
  application IN PLACE (never the node) so changes to its `Application.start/2`,
  `@on_load` or NIF modules can apply. The node's operator must also list it in
  `config :hotcode, allow_app_restart:`. Workers keep their state and open sockets.

  `--accept-major APP` (repeatable) records that the signers accept a semver-major bump, a
  downgrade or a non-semver version of that application (usually a dependency). Without it
  the node refuses such a patch.

  `--force` records, inside the signed statement, that the signers accept
  overriding analyzer blocks. A caller cannot add it later.
  """
  use Mix.Task

  @switches [
    out: :string,
    key: [:string, :keep],
    cookie: :string,
    force: :boolean,
    ttl_minutes: :integer,
    version: :string,
    restart_app: [:string, :keep],
    accept_major: [:string, :keep]
  ]

  @impl true
  def run(argv) do
    {opts, [target]} = OptionParser.parse!(argv, strict: @switches)
    Mix.Task.run("compile")
    out = opts[:out] || Mix.raise("--out is required")

    case build(target, opts) do
      {:ok, envelope, summary} ->
        File.write!(out, envelope)
        Hotcode.CLI.print_summary(summary)
        Mix.shell().info("wrote #{out}; now: mix hotcode.sign #{out} --key YOUR.key")

      :no_changes ->
        Mix.shell().info("nothing to deploy: the node already runs this build")

      {:no_changes, skipped} ->
        Mix.shell().info(
          "nothing to deploy; #{length(skipped)} module(s) differ but are not allowed by the node"
        )
    end
  end

  @doc false
  def build(target, opts) do
    client = Hotcode.CLI.client(target, opts)

    with {:ok, remote} <- Hotcode.Client.manifest(client),
         audience when is_binary(audience) <-
           remote["audience"] || Mix.raise("the node has no :audience configured"),
         {:ok, bundle, summary} <-
           Hotcode.Patch.build(remote, Hotcode.CLI.compile_dirs(), Keyword.take(opts, [:version])) do
      envelope =
        Hotcode.Envelope.build(bundle,
          audience: audience,
          base: summary.base,
          force: opts[:force] || false,
          restart_apps: Keyword.get_values(opts, :restart_app),
          accept_major: Keyword.get_values(opts, :accept_major),
          ttl_ms: (opts[:ttl_minutes] || 15) * 60_000
        )

      {:ok, envelope, summary}
    else
      :no_changes -> :no_changes
      {:no_changes, skipped} -> {:no_changes, skipped}
      {:error, reason} -> Mix.raise("hotcode: #{inspect(reason)}")
    end
  end
end
