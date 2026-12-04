defmodule Mix.Tasks.Hotcode.Resume do
  @shortdoc "Signs the resume of a halted spread"
  @moduledoc """
      mix hotcode.resume TARGET --key alice.key [--key bob.key] [--version V]
        [--out FILE | --file FILE] [--cookie C] [--cacert PEM] [--json]

  For a release whose spread HALTED (too many failed nodes, or a canary missed its deadline) and
  was not undone: a signed statement that lets it go on. It names the release (`--version`,
  default the one the node is spreading, and the `seq` of its deploy statement), needs the same
  signature threshold as a deploy, expires like one, and cannot be replayed (each node keeps the
  `seq` of the last resume it applied). The node verifies it and, under the roll lock on every
  reachable node, delivers it to all of them, each verifying it again. Failures said before it no
  longer count, and each failed node is retried once.

  Refused (exit 4) once the release was undone (`:undone`), while an undo holds the lock
  (`{:busy, :roll_lock}`: run it again), when it is not halted, or for another release.

  For a two-person rule build it with `--out FILE`, pass the file around for `hotcode.sign`, and
  send it with `--file FILE`.

  Exit codes: 0 ok, 2 usage, 3 node unreachable, 4 refused. See the CI guide.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [target]} =
      Hotcode.CLI.parse(
        argv,
        [
          key: [:string, :keep],
          cookie: :string,
          cacert: :string,
          version: :string,
          out: :string,
          file: :string
        ],
        1
      )

    client = Hotcode.CLI.client(target, opts)
    envelope = envelope(opts[:file], client, opts)

    if opts[:out],
      do: write_out(opts[:out], envelope),
      else: resume(client, envelope)
  end

  defp envelope(nil, client, opts), do: build(client, opts)

  defp envelope(path, _client, _opts) do
    case File.read(path) do
      {:ok, bin} -> bin
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot read #{path}: #{:file.format_error(r)}")
    end
  end

  defp write_out(out, envelope) do
    case File.write(out, envelope) do
      :ok -> :ok
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot write #{out}: #{:file.format_error(r)}")
    end

    Hotcode.CLI.say("wrote #{out}; sign it with hotcode.sign, then --file")
    Hotcode.CLI.ok(%{status: :built, out: out})
  end

  defp resume(client, envelope) do
    case Hotcode.Client.resume(client, envelope) do
      {:ok, info} ->
        Hotcode.CLI.say("resumed: #{Hotcode.CLI.show(info)}")
        Hotcode.CLI.ok(%{status: :resumed, result: info})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("resume refused", reason)
    end
  end

  defp build(client, opts) do
    keys = Hotcode.CLI.keys(opts)

    if keys == [] and opts[:out] == nil,
      do: Hotcode.CLI.fail(:usage, "--key is required: a resume is signed")

    with {:ok, manifest} <- Hotcode.Client.manifest(client),
         {:ok, spread} <- Hotcode.Client.spread_status(client) do
      rel = get(spread, :release) || %{}
      version = opts[:version] || get(rel, :version)
      seq = get(rel, :seq)

      unless is_binary(version) and is_integer(seq) and version == get(rel, :version),
        do:
          Hotcode.CLI.fail(
            :refused,
            "the node is not spreading #{inspect(version || "a release")} (it sees #{inspect(rel)})"
          )

      envelope =
        Hotcode.Envelope.build_resume(
          audience: manifest["audience"],
          version: version,
          release_seq: seq
        )

      Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1))
    else
      {:error, reason} -> Hotcode.CLI.fail_reason("resume failed", reason)
    end
  end

  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil
end
