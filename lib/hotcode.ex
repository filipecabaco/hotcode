defmodule Hotcode do
  @moduledoc """
  Drop-in hot code upgrades for any Elixir application, without restarts, and
  without a standing way in for anyone who does not hold a signing key.

  ## Setup

      # mix.exs
      {:hotcode, "~> 0.1"}

      # config/runtime.exs
      config :hotcode,
        trusted_keys: ["<public key from mix hotcode.gen_key>"],
        audience: "prod",
        allowed_prefixes: ["MyApp"],
        store_dir: "/var/lib/my_app/hotcode",
        server: [port: 4747, tls: [certfile: "...", keyfile: "..."]]   # optional

  Until `trusted_keys`, `audience` and `allowed_prefixes` are set, every deploy is
  refused. Nothing on the node can sign: private keys stay with the people
  deploying.

      mix hotcode.gen_key alice                          # once per person
      mix hotcode.deploy https://host:4747 --key alice.key --dry-run
      mix hotcode.deploy https://host:4747 --key alice.key

  ## What upgrades without a restart

    * code of any module, atomically, with the processes of changed modules
      suspended around the switch (`Hotcode.Loader`)
    * state: structs migrate by themselves (`Hotcode.StructMigrator`); meaning
      changes use `Hotcode.Versioned`
    * supervision trees: children added, removed or changed in place
      (`Hotcode.Supervision`), optionally keeping state and open sockets through
      the `Hotcode.Holder`
    * open TCP/UDP sockets, across a process replacement (`Hotcode.Handoff`)

  See `Hotcode.Trust` for the security model, `Hotcode.Analyzer` for what is still
  refused, and the README for limits.
  """

  @doc "Kill switch: refuse every deploy until `unlock/0`. Also available as `config :hotcode, locked: true`."
  def lock, do: Hotcode.Guard.lock()
  def unlock, do: Hotcode.Guard.unlock()

  @doc """
  Starts the HTTP endpoint at runtime. Options: `:port`, `:ip`, `:tls`
  (`[certfile:, keyfile:]`). Subject to the same rules as the configured server:
  keys must be configured, and plain HTTP is refused off loopback.
  """
  def serve(opts) do
    case Hotcode.Application.server_spec(opts) do
      [spec] -> Supervisor.start_child(Hotcode.Supervisor, spec)
      [] -> {:error, :refused}
    end
  end
end
