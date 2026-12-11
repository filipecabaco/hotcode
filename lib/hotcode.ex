defmodule Hotcode do
  @moduledoc """
  Hot code upgrades for Elixir applications, without restarting the node. A node only
  runs patches signed by keys it trusts.

  Hotcode is experimental and has not been run against a production fleet.

  ## Setup

      # mix.exs
      {:hotcode, "~> 0.1.0"}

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
  refused, and the limits guide.
  """

  @doc "Kill switch: refuse every deploy until `unlock/0`. Also available as `config :hotcode, locked: true`."
  def lock, do: Hotcode.Guard.lock()
  def unlock, do: Hotcode.Guard.unlock()

  @doc """
  True when this node may take traffic: false while a node started from its image is behind
  its cluster and catching up (`Hotcode.Readiness`). Never blocks. For a readiness probe, use
  `plug Hotcode.Probes`, or:

      get "/readyz", do: send_resp(conn, if(Hotcode.ready?(), do: 200, else: 503), "")
  """
  @spec ready?() :: boolean()
  defdelegate ready?, to: Hotcode.Readiness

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
