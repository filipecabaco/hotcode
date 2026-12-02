defmodule Mix.Tasks.Hotcode.Sign do
  @shortdoc "Adds your signature to a patch envelope"
  @moduledoc """
      mix hotcode.sign patch.hcp --key alice.key

  Signs the envelope in place. Each person runs this with their own key; a node
  with `threshold: 2` needs two different signers.

  A signature says "run exactly this code on production", so the task prints what
  it authorizes (audience, version, expiry, `force`, applications that may restart,
  every module it replaces or removes) and asks before signing; `--yes` skips the
  question for automation. It refuses an envelope whose statement does not match the
  code inside it.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [file]} = OptionParser.parse!(argv, strict: [key: [:string, :keep], yes: :boolean])
    keys = Hotcode.CLI.keys(opts)
    if keys == [], do: Mix.raise("--key is required")

    envelope = File.read!(file)

    # a signature is consent to run this code on production: show what it is first
    case Hotcode.Envelope.describe(envelope) do
      {:ok, info} -> show(info)
      {:error, _} -> Mix.raise("#{file} is not a readable envelope")
    end

    unless opts[:yes] or Mix.shell().yes?("Sign this?") do
      Mix.raise("not signed")
    end

    signed =
      try do
        Enum.reduce(keys, envelope, &Hotcode.Envelope.sign(&2, &1))
      rescue
        e in ArgumentError -> Mix.raise("refusing to sign: #{Exception.message(e)}")
      end

    File.write!(file, signed)
    {:ok, %{signatures: sigs}} = Hotcode.Envelope.unpack(signed)
    Mix.shell().info("#{file}: #{length(sigs)} signature(s)")
  end

  defp show(info) do
    sh = Mix.shell()
    sh.info("")
    sh.info("  type:        #{info.type}")
    sh.info("  audience:    #{info.audience}")
    sh.info("  version:     #{info.version}")
    sh.info("  issued:      #{info.issued_at}")
    sh.info("  expires:     #{info.expires_at}")
    if info.force, do: sh.info("  FORCE:       overrides the analyzer's safety blocks")

    if info.restart_apps != [],
      do: sh.info("  RESTARTS:    #{Enum.join(info.restart_apps, ", ")} (in place)")

    if info.accept_major != [],
      do:
        sh.info(
          "  ACCEPTS:     breaking version changes of #{Enum.join(info.accept_major, ", ")}"
        )

    for {app, vsn} <- Map.get(info, :versions, []),
        do: sh.info("  app version: #{app} #{vsn}")

    if not info.patch_matches_statement and info.type == "deploy",
      do: sh.info("  WARNING:     the patch does not match the statement")

    for m <- Map.get(info, :replaces, []), do: sh.info("  replaces:    #{m}")
    for m <- Map.get(info, :removes, []), do: sh.info("  removes:     #{m}")
    sh.info("  signatures:  #{info.signatures} so far")
    sh.info("")
  end
end
