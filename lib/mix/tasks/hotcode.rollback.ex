defmodule Mix.Tasks.Hotcode.Rollback do
  @shortdoc "Reverts the last hot deploy (needs the same signers as a deploy)"
  @moduledoc """
      mix hotcode.rollback TARGET --key alice.key [--key bob.key] [--local] [--cookie C] [--cacert FILE]
        [--no-record] [--json]
      mix hotcode.rollback TARGET --out FILE [--key alice.key]     # build and sign only
      mix hotcode.rollback TARGET --file FILE [--key alice.key]    # send one that is signed
  A rollback is a signed statement naming the version it undoes, with the same
  signature threshold, audience, expiry and replay rules as a deploy. One stolen key
  cannot undo a deploy that needed two people. For a two-person rule build the
  statement with `--out FILE`, pass the file around for `hotcode.sign`, and send it
  with `--file FILE`. `TARGET` takes the same forms as for `mix hotcode.push`, `k8s://`
  included (`--no-record` to skip recording the release).

  Exit codes: 0 every node rolled back, 2 usage, 3 node unreachable, 4 refused (nothing changed),
  5 failed: some nodes were rolled back and others were not, or a node did not answer in time. The
  cluster is then on two releases; the output names the nodes. See the CI guide.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [target]} =
      Hotcode.CLI.parse(
        argv,
        [
          local: :boolean,
          key: [:string, :keep],
          cookie: :string,
          cacert: :string,
          out: :string,
          file: :string,
          record: :boolean
        ],
        1
      )

    client = Hotcode.CLI.client(target, opts)

    envelope =
      if opts[:file],
        do: read_file(opts[:file]),
        else: build(client, opts)

    if opts[:out] do
      write_file(opts[:out], envelope)
      Hotcode.CLI.say("wrote #{opts[:out]}; sign it with hotcode.sign, then --file")
      Hotcode.CLI.ok(%{status: :built, out: opts[:out]})
    else
      client
      |> Hotcode.Client.rollback(envelope, if(opts[:local], do: [scope: :local], else: []))
      |> rolled_back(fn -> Hotcode.CLI.record(target, client, opts) end)
    end
  end

  defp rolled_back({:ok, result}, record) do
    Hotcode.CLI.say(Hotcode.CLI.show(result))

    # the cluster answers with one result per node: a refusal is in there, not in the status
    if refused = refused_nodes(result) do
      kind = kind(result, refused)

      what =
        if kind == :refused,
          do: "rollback refused by",
          else: "the cluster is on two releases now: NOT rolled back on"

      Hotcode.CLI.fail(kind, "#{what}: #{Hotcode.CLI.show_failure(refused)}", result)
    end

    record.()
    Hotcode.CLI.ok(%{status: :rolled_back, result: result})
  end

  defp rolled_back({:error, reason}, _record),
    do: Hotcode.CLI.fail_reason("rollback failed", reason)

  @doc false
  # refused: every node said no, so nothing changed. Anything else that is not a success is
  # `:failed`: some nodes changed, or one that gave no answer may have
  def kind(result, refused) do
    nodes = nodes(result)
    unknown? = Enum.any?(nodes, fn {_, res} -> no_answer?(res) end)
    if length(refused) == map_size(nodes) and not unknown?, do: :refused, else: :failed
  end

  defp no_answer?({:error, {:erpc, _}}), do: true
  # over HTTP a reason that is not a string or an atom is its inspected text
  defp no_answer?(%{"error" => "{:erpc, " <> _}), do: true
  defp no_answer?(_), do: false

  defp nodes(result) when is_map(result), do: Map.get(result, "nodes", result)
  defp nodes(_), do: %{}

  @doc false
  def refused_nodes(result) do
    case for {node, res} <- nodes(result), failed?(res), do: node do
      [] -> nil
      bad -> bad
    end
  end

  # distribution: {:error, _}; HTTP (JSON): %{"error" => _} or an "ok" => false object
  defp failed?({:error, _}), do: true
  defp failed?(%{"error" => _}), do: true
  defp failed?(%{"ok" => false}), do: true
  defp failed?(_), do: false

  defp read_file(path) do
    case File.read(path) do
      {:ok, bin} -> bin
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot read #{path}: #{:file.format_error(r)}")
    end
  end

  defp write_file(path, bin) do
    case File.write(path, bin) do
      :ok -> :ok
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot write #{path}: #{:file.format_error(r)}")
    end
  end

  defp build(client, opts) do
    keys = Hotcode.CLI.keys(opts)
    if keys == [], do: Hotcode.CLI.fail(:usage, "--key is required: a rollback is signed")

    with {:ok, manifest} <- Hotcode.Client.manifest(client),
         {:ok, status} <- Hotcode.Client.status(client) do
      version = status |> node_entry(manifest["node"]) |> entry_version()

      unless version,
        do: Hotcode.CLI.fail(:refused, "the node reports no hot-deployed version to roll back")

      envelope =
        Hotcode.Envelope.build_rollback(
          audience: manifest["audience"],
          target_version: version
        )

      Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1))
    else
      {:error, reason} -> Hotcode.CLI.fail_reason("rollback failed", reason)
    end
  end

  # HTTP answers with string keys, distribution with the node name as an atom
  defp node_entry(status, node) do
    status
    |> Map.get("nodes", status)
    |> Enum.find_value(&entry_of(&1, to_string(node)))
  end

  defp entry_of({n, v}, node), do: if(to_string(n) == node, do: v)

  defp entry_version(%{} = e), do: e["version"] || Map.get(e, :version)
  defp entry_version(_), do: nil
end
