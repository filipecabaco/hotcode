defmodule Mix.Tasks.Hotcode.Rollback do
  @shortdoc "Reverts the last hot deploy (needs the same signers as a deploy)"
  @moduledoc """
      mix hotcode.rollback TARGET --key alice.key [--key bob.key] [--local] [--cookie C]

  A rollback is a signed statement naming the version it undoes, with the same
  signature threshold, audience, expiry and replay rules as a deploy. One stolen key
  cannot undo a deploy that needed two people. For a two-person rule build the
  statement with `--out FILE`, pass the file around for `hotcode.sign`, and send it
  with `--file FILE`.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [target]} =
      OptionParser.parse!(argv,
        strict: [
          local: :boolean,
          key: [:string, :keep],
          cookie: :string,
          out: :string,
          file: :string
        ]
      )

    client = Hotcode.CLI.client(target, opts)

    envelope =
      cond do
        opts[:file] -> File.read!(opts[:file])
        true -> build(client, opts)
      end

    if opts[:out] do
      File.write!(opts[:out], envelope)
      Mix.shell().info("wrote #{opts[:out]}; sign it with mix hotcode.sign, then --file")
    else
      case Hotcode.Client.rollback(
             client,
             envelope,
             if(opts[:local], do: [scope: :local], else: [])
           ) do
        {:ok, result} -> Mix.shell().info(Hotcode.CLI.show(result))
        {:error, reason} -> Mix.raise("rollback failed: #{Hotcode.CLI.show(reason)}")
      end
    end
  end

  defp build(client, opts) do
    keys = Hotcode.CLI.keys(opts)
    {:ok, manifest} = Hotcode.Client.manifest(client)
    {:ok, status} = Hotcode.Client.status(client)

    version =
      status
      |> Map.get("nodes", status)
      |> Map.get(manifest["node"])
      |> then(&(&1["version"] || Map.get(&1, :version)))

    unless version, do: Mix.raise("the node reports no hot-deployed version to roll back")

    envelope =
      Hotcode.Envelope.build_rollback(audience: manifest["audience"], target_version: version)

    Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1))
  end
end
