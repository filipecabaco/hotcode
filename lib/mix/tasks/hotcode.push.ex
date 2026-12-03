defmodule Mix.Tasks.Hotcode.Push do
  @shortdoc "Uploads a signed patch envelope to a running node/cluster"
  @moduledoc """
      mix hotcode.push patch.hcp TARGET [--key FILE] [--dry-run] [--local] [--cookie C] [--json]

  `TARGET` is `https://host:4747` (needs `--key` to sign the request) or a node
  name (`app@10.0.0.5`, cookie). Whatever the transport, the node decides by the
  signatures inside the envelope.

  `--key` takes a file, or `env:NAME` to read the key from an environment variable.
  `--json` prints the result as one JSON line, the last line of stdout (human text goes to
  stderr). Exit codes: 0 ok,
  2 usage, 3 node unreachable, 4 refused (nothing changed), 5 the roll failed. See the
  CI guide.
  """
  use Mix.Task

  @switches [
    key: [:string, :keep],
    cookie: :string,
    cacert: :string,
    dry_run: :boolean,
    local: :boolean
  ]

  @impl true
  def run(argv) do
    {opts, [file, target]} = Hotcode.CLI.parse(argv, @switches, 2)

    envelope =
      case File.read(file) do
        {:ok, bin} -> bin
        {:error, r} -> Hotcode.CLI.fail(:usage, "cannot read #{file}: #{:file.format_error(r)}")
      end

    push(envelope, target, opts)
  end

  @doc false
  def push(envelope, target, opts) do
    client = Hotcode.CLI.client(target, opts)

    plan =
      case Hotcode.Client.plan(client, envelope) do
        {:ok, plan} ->
          Hotcode.CLI.print_plan(plan)
          plan

        {:error, reason} ->
          Hotcode.CLI.fail_reason("plan refused", reason)
      end

    if opts[:dry_run] do
      Hotcode.CLI.ok(%{status: :planned, plan: plan})
    else
      case Hotcode.Client.deploy(
             client,
             envelope,
             if(opts[:local], do: [scope: :local], else: [])
           ) do
        {:ok, result} ->
          Hotcode.CLI.say("deployed: #{Hotcode.CLI.show(result)}")
          Hotcode.CLI.ok(%{status: :deployed, plan: plan, result: result})

        {:error, reason} ->
          Hotcode.CLI.fail_reason("deploy refused", reason)
      end
    end
  end
end
