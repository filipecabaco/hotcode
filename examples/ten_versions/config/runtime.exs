import Config

config :ten_versions, port: String.to_integer(System.get_env("PORT", "4041"))

if public_key = System.get_env("DEMO_PUBKEY") do
  config :hotcode,
    trusted_keys: [%{name: "alice", public: public_key}],
    audience: "demo",
    allowed_prefixes: ["TenVersions"],
    store_dir: System.get_env("DEMO_STORE"),
    server: [port: String.to_integer(System.get_env("DEPLOY_PORT", "4751"))],
    # v8 changes the Ticker's child spec: keep its state (the tick count) through the swap
    retain_state: [:ticker]
end
