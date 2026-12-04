defmodule Mix.Tasks.Hotcode.GenKey do
  @shortdoc "Generates an Ed25519 signing key for deploys"
  @moduledoc """
      mix hotcode.gen_key NAME [--dir DIR] [--force]

  Writes `DIR/NAME.key` (private, mode 0600) and `DIR/NAME.pub`, and prints the
  public key to put in `config :hotcode, trusted_keys:`. It never overwrites `NAME.key`; it
  refuses to overwrite an existing `NAME.pub` (which may be the public half of a key someone
  else holds) unless `--force` is given.

  The private key is what authorizes running code on your servers. Keep it off the
  servers; in CI keep it in the secret manager and read it with `--key env:NAME`; prefer a
  hardware token or an encrypted disk for people's keys, and use `threshold: 2` so one
  stolen key is not enough.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [name]} = Hotcode.CLI.parse(argv, [dir: :string, force: :boolean], 1)
    dir = Keyword.get(opts, :dir, ".")
    File.mkdir_p!(dir)
    key_path = Path.join(dir, name <> ".key")
    pub_path = Path.join(dir, name <> ".pub")

    if File.exists?(key_path),
      do: Hotcode.CLI.fail(:usage, "#{key_path} exists; refusing to overwrite a private key")

    if File.exists?(pub_path) and opts[:force] != true,
      do:
        Hotcode.CLI.fail(
          :usage,
          "#{pub_path} exists; refusing to overwrite it (pass --force to replace it)"
        )

    {pub, priv} = Hotcode.Trust.generate_key()
    # create empty, restrict, THEN write: the secret is never readable by other users
    File.write!(key_path, "", [:exclusive])
    File.chmod!(key_path, 0o600)
    File.write!(key_path, "hotcode-ed25519-private\n" <> Base.encode64(priv) <> "\n")
    File.write!(pub_path, Base.encode64(pub) <> "\n")

    Hotcode.CLI.say("""
    wrote #{key_path} (private, keep it secret) and #{pub_path}
    fingerprint: #{Hotcode.Trust.fingerprint(pub)}

    config :hotcode, trusted_keys: [%{name: "#{name}", public: "#{Base.encode64(pub)}"}]
    """)

    Hotcode.CLI.ok(%{
      name: name,
      private_key: key_path,
      public_key: pub_path,
      public: Base.encode64(pub),
      fingerprint: Hotcode.Trust.fingerprint(pub)
    })
  end
end
