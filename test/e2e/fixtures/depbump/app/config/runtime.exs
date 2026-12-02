import Config

config :dep_app, port: String.to_integer(System.get_env("TCP_PORT", "4100"))

if public_key = System.get_env("DEMO_PUBKEY") do
  config :hotcode,
    trusted_keys:
      [%{name: "alice", public: public_key}] ++
        if(bob = System.get_env("DEMO_PUBKEY2"), do: [%{name: "bob", public: bob}], else: []),
    threshold: String.to_integer(System.get_env("THRESHOLD", "1")),
    audience: "e2e",
    allowed_prefixes: String.split(System.get_env("ALLOWED", "DepApp"), ","),
    store_dir: System.get_env("DEMO_STORE"),
    server: [port: String.to_integer(System.get_env("DEPLOY_PORT", "4101"))]
end
