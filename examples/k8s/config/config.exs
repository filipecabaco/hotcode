import Config

config :demo, ecto_repos: [Demo.Repo]

config :demo, DemoWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: Demo.PubSub,
  secret_key_base: String.duplicate("demo-demo-secret-", 5),
  live_view: [signing_salt: "demo-lv-salt"],
  check_origin: false

config :phoenix, :json_library, Jason
config :logger, level: :info
