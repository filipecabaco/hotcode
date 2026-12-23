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
    allow_new_apps: [:lamp, :bulb],
    store_dir: System.get_env("DEMO_STORE"),
    server:
      [
        port: String.to_integer(System.get_env("DEPLOY_PORT", "4101")),
        ip:
          System.get_env("DEPLOY_IP", "127.0.0.1")
          |> String.to_charlist()
          |> :inet.parse_address()
          |> elem(1)
      ] ++
        if(System.get_env("TLS_CERT"),
          do: [tls: [certfile: System.get_env("TLS_CERT"), keyfile: System.get_env("TLS_KEY")]],
          else: []
        )
end

if System.get_env("SYNC_DEPS") == "1", do: config(:hotcode, sync_deps: :signed)

# failures a test can switch on, per node:
#   HEALTH_FAIL=1         the health check fails after this node takes a patch
#   SLOW_DEPLOY_MS=N      this node takes N ms to finish a deploy (an `after_deploy` hook)
#   NODE_TIMEOUT=N        a roll coordinated by this node gives up on a node after N ms
if System.get_env("HEALTH_FAIL") == "1",
  do: config(:hotcode, health_check: {DepApp.Health, :check, []})

if ms = System.get_env("SLOW_DEPLOY_MS"),
  do: config(:hotcode, hooks: [DepApp.SlowDeploy], slow_deploy_ms: String.to_integer(ms))

if t = System.get_env("NODE_TIMEOUT"),
  do: config(:hotcode, node_timeout: String.to_integer(t))
