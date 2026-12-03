import Config

port = fn name, default -> String.to_integer(System.get_env(name, default)) end

# ctl.exs and demo.exs point this at their own throwaway Postgres; there is no default on
# purpose, so the example can never write to a database you already run
config :pulse, Pulse.Repo,
  url: System.get_env("DATABASE_URL") || raise("set DATABASE_URL (elixir ctl.exs start does)"),
  pool_size: 5

config :pulse, PulseWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: port.("WEB_PORT", "4043")],
  server: true,
  check_origin: false,
  secret_key_base: String.duplicate("pulse-demo-secret-", 5),
  pubsub_server: Pulse.PubSub

config :pulse,
  # the raw TCP feed (Pulse.Feed)
  feed_port: port.("FEED_PORT", "4044"),
  # Pulse.Hooks: deploys are vetoed while this file exists; moves are logged here
  maintenance_flag: System.get_env("PULSE_MAINTENANCE"),
  hook_log: System.get_env("PULSE_HOOK_LOG")

if alice = System.get_env("PULSE_ALICE_PUB") do
  config :hotcode,
    # the node holds only PUBLIC keys; the private ones stay with the people who deploy
    trusted_keys: [
      %{name: "alice", public: alice},
      %{name: "bob", public: System.fetch_env!("PULSE_BOB_PUB")}
    ],
    # every deploy and every rollback needs BOTH of them
    threshold: 2,
    audience: "demo",
    # what a patch may touch: our code, the stats application, and the two dependencies
    # versions/v6 bumps. A channel process runs our code (PulseWeb.RoomChannel) and holds our
    # structs, so Hotcode finds it whenever a struct changes: no `carriers:` needed
    allowed_prefixes: ["Pulse", "PulseWeb", "PulseStats", "Phoenix", "Jason"],
    # the operator's half of an in-place application restart (the signers' half is
    # `--restart-app pulse_stats`, inside the signed statement)
    allow_app_restart: [:pulse_stats],
    # a child whose spec changes is replaced; this one keeps its state and sockets
    retain_state: [Pulse.Feed],
    hooks: [Pulse.Hooks],
    # every applied patch is stored here and re-applied when the node boots
    store_dir: System.get_env("PULSE_STORE"),
    server: [port: port.("DEPLOY_PORT", "4752")]
end
