defmodule Mix.Tasks.Hotcode.Sign do
  @shortdoc "Adds your signature to a patch envelope"
  @moduledoc """
      mix hotcode.sign patch.hcp --key alice.key [--yes] [--json]

  Signs the envelope in place. Each person runs this with their own key; a node
  with `threshold: 2` needs two different signers. `--key` takes a file, or `env:NAME` to
  read the key from an environment variable (a CI secret).

  A signature says "run exactly this code on production", so the task prints what
  it authorizes (audience, version, expiry, `force`, applications that may restart,
  every module it replaces or removes) and asks before signing; `--yes` skips the
  question for automation. It refuses an envelope whose statement does not match the
  code inside it (exit 4).
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [file]} = Hotcode.CLI.parse(argv, [key: [:string, :keep], yes: :boolean], 1)

    keys = Hotcode.CLI.keys(opts)
    if keys == [], do: Hotcode.CLI.fail(:usage, "--key is required")

    envelope =
      case File.read(file) do
        {:ok, bin} -> bin
        {:error, r} -> Hotcode.CLI.fail(:usage, "cannot read #{file}: #{:file.format_error(r)}")
      end

    # a signature is consent to run this code on production: show what it is first
    info =
      case Hotcode.Envelope.describe(envelope) do
        {:ok, info} -> info
        {:error, _} -> Hotcode.CLI.fail(:usage, "#{file} is not a readable envelope")
      end

    Hotcode.CLI.show_info(info)

    unless opts[:yes] == true or Hotcode.CLI.confirm?("Sign this?") do
      Hotcode.CLI.fail(:refused, "not signed (pass --yes to sign without being asked)")
    end

    signed =
      try do
        Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1))
      rescue
        e in ArgumentError ->
          Hotcode.CLI.fail(:refused, "refusing to sign: #{Exception.message(e)}")
      end

    File.write!(file, signed)
    {:ok, %{signatures: sigs}} = Hotcode.Envelope.unpack(signed)
    Hotcode.CLI.say("#{file}: #{length(sigs)} signature(s)")
    Hotcode.CLI.ok(%{file: file, signatures: length(sigs), envelope: info})
  end
end
