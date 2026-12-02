defmodule Mix.Tasks.Hotcode.Push do
  @shortdoc "Uploads a signed patch envelope to a running node/cluster"
  @moduledoc """
      mix hotcode.push patch.hcp TARGET [--key FILE] [--dry-run] [--local] [--cookie C]

  `TARGET` is `https://host:4747` (needs `--key` to sign the request) or a node
  name (`app@10.0.0.5`, cookie). Whatever the transport, the node decides by the
  signatures inside the envelope.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [file, target]} =
      OptionParser.parse!(argv,
        strict: [key: [:string, :keep], cookie: :string, dry_run: :boolean, local: :boolean]
      )

    push(File.read!(file), target, opts)
  end

  @doc false
  def push(envelope, target, opts) do
    client = Hotcode.CLI.client(target, opts)

    case Hotcode.Client.plan(client, envelope) do
      {:ok, plan} -> Hotcode.CLI.print_plan(plan)
      {:error, reason} -> Mix.raise("plan refused: #{Hotcode.CLI.show(reason)}")
    end

    unless opts[:dry_run] do
      case Hotcode.Client.deploy(
             client,
             envelope,
             if(opts[:local], do: [scope: :local], else: [])
           ) do
        {:ok, result} -> Mix.shell().info("deployed: #{Hotcode.CLI.show(result)}")
        {:error, reason} -> Mix.raise("deploy refused: #{Hotcode.CLI.show(reason)}")
      end
    end
  end
end
