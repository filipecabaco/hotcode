import Config

port = fn name, default -> String.to_integer(System.get_env(name, default)) end

config :edge,
  tcp_port: port.("TCP_PORT", "4042"),
  ecto_repos: [Edge.Repo]

config :edge, Edge.Repo,
  url: System.get_env("DATABASE_URL", "ecto://postgres@127.0.0.1:5432/edge"),
  pool_size: 10

config :edge, EdgeWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: port.("WEB_PORT", "4043")],
  server: true,
  url: [host: "127.0.0.1"],
  check_origin: false,
  secret_key_base: String.duplicate("edge-demo-secret-", 5),
  live_view: [signing_salt: "edge-live-salt"],
  pubsub_server: Edge.PubSub

if public_key = System.get_env("DEMO_PUBKEY") do
  config :hotcode,
    trusted_keys: [%{name: "alice", public: public_key}],
    audience: "demo",
    # a patch may touch our own code and the dependencies we choose to let it bump
    allowed_prefixes: ["Edge", "EdgeWeb", "Native", "Phoenix.LiveView", "Jason"],
    store_dir: System.get_env("DEMO_STORE"),
    server: [port: port.("DEPLOY_PORT", "4752")],
    # Nothing else is needed for LiveView: a LiveView process runs our code (EdgeWeb.CounterLive)
    # and holds our structs, so Hotcode finds it by itself whenever a struct changes. Only
    # processes of code OUTSIDE allowed_prefixes that hold your structs (Bandit's WebSocket
    # handlers, say) have to be listed with `carriers:`.
    carriers: []
end
