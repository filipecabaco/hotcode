defmodule Mix.Tasks.Hotcode.Promote do
  @shortdoc "Signs the end of the canary phase (releases built with --require-promote)"
  @moduledoc """
      mix hotcode.promote TARGET --key alice.key [--key bob.key] [--version V]
        [--out FILE | --file FILE] [--cookie C] [--cacert PEM] [--json]

  For a release built with `--require-promote`: its canaries pass their soak, then wait for this
  signed statement before they become spreaders. It names the release (`--version`, default the
  one the node is spreading, and the `seq` of its deploy statement), needs the same signature
  threshold as a deploy, and expires like one. The node verifies it, then forwards it to every
  canary it sees, and each of them verifies it again.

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
      else: promote(client, envelope)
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

  defp promote(client, envelope) do
    case Hotcode.Client.promote(client, envelope) do
      {:ok, info} ->
        Hotcode.CLI.say("promoted: #{Hotcode.CLI.show(info)}")
        Hotcode.CLI.ok(%{status: :promoted, result: info})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("promote refused", reason)
    end
  end

  defp build(client, opts) do
    keys = Hotcode.CLI.keys(opts)

    if keys == [] and opts[:out] == nil,
      do: Hotcode.CLI.fail(:usage, "--key is required: a promote is signed")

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
        Hotcode.Envelope.build_promote(
          audience: manifest["audience"],
          version: version,
          release_seq: seq
        )

      Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1))
    else
      {:error, reason} -> Hotcode.CLI.fail_reason("promote failed", reason)
    end
  end

  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil
end
