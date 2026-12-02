defmodule Mix.Tasks.Hotcode.GenKey do
  @shortdoc "Generates an Ed25519 signing key for deploys"
  @moduledoc """
      mix hotcode.gen_key NAME [--dir DIR]

  Writes `DIR/NAME.key` (private, mode 0600) and `DIR/NAME.pub`, and prints the
  public key to put in `config :hotcode, trusted_keys:`.

  The private key is what authorizes running code on your servers. Keep it off the
  servers and off CI unless CI is the deliberate signer; prefer a hardware token or
  an encrypted disk, and use `threshold: 2` so one stolen key is not enough.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [name]} = OptionParser.parse!(argv, strict: [dir: :string])
    dir = Keyword.get(opts, :dir, ".")
    File.mkdir_p!(dir)
    key_path = Path.join(dir, name <> ".key")
    pub_path = Path.join(dir, name <> ".pub")

    if File.exists?(key_path),
      do: Mix.raise("#{key_path} exists; refusing to overwrite a private key")

    {pub, priv} = Hotcode.Trust.generate_key()
    # create empty, restrict, THEN write: the secret is never readable by other users
    File.write!(key_path, "", [:exclusive])
    File.chmod!(key_path, 0o600)
    File.write!(key_path, "hotcode-ed25519-private\n" <> Base.encode64(priv) <> "\n")
    File.write!(pub_path, Base.encode64(pub) <> "\n")

    Mix.shell().info("""
    wrote #{key_path} (private, keep it secret) and #{pub_path}
    fingerprint: #{Hotcode.Trust.fingerprint(pub)}

    config :hotcode, trusted_keys: [%{name: "#{name}", public: "#{Base.encode64(pub)}"}]
    """)
  end
end
