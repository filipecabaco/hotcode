import Config

config :tcp_counter, port: String.to_integer(System.get_env("PORT", "4040"))

# Hotcode is configured only when a trusted PUBLIC key is provided. The node never holds a
# private key: whoever holds alice.key can deploy, nobody else can, and the node itself cannot.
if public_key = System.get_env("DEMO_PUBKEY") do
  config :hotcode,
    trusted_keys: [%{name: "alice", public: public_key}],
    audience: "demo",
    # a patch may touch TcpCounter.* and nothing else (never OTP, the stdlib or Hotcode)
    allowed_prefixes: ["TcpCounter"],
    store_dir: System.get_env("DEMO_STORE"),
    server: [port: String.to_integer(System.get_env("DEPLOY_PORT", "4750"))]
end
