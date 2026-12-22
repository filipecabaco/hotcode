import Config

# ROLE=server: the clustered web app (the StatefulSet). ROLE=swarm: the client containers,
# outside the cluster, that hold connections to it open (same image, nothing else started).
role = System.get_env("ROLE", "server")
pod = System.get_env("POD_NAME", "local")

config :demo, role: role, pod: pod

config :demo, Demo.Repo,
  # from the Secret; the default is only for a local `mix` build that never connects
  url: System.get_env("DATABASE_URL", "ecto://localhost/demo"),
  pool_size: String.to_integer(System.get_env("POOL_SIZE", "4")),
  # lets the dashboard find this pod's own backends in pg_stat_activity
  parameters: [application_name: "demo/#{pod}"]

config :demo, DemoWeb.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT", "4000"))],
  server: role == "server"

config :demo, Demo.Swarm,
  host: System.get_env("SWARM_HOST", "demo"),
  port: String.to_integer(System.get_env("SWARM_PORT", "4000")),
  clients: String.to_integer(System.get_env("SWARM_CLIENTS", "12")),
  # connections of each HTTP version, and devices sending UDP datagrams
  h1: String.to_integer(System.get_env("SWARM_H1", "4")),
  h2: String.to_integer(System.get_env("SWARM_H2", "4")),
  h3: String.to_integer(System.get_env("SWARM_H3", "4")),
  udp: String.to_integer(System.get_env("SWARM_UDP", "4"))

# Only the server pods get a public key. The machine that builds and signs patches never sets
# it, so this configures nothing there.
if public_key = System.get_env("HOTCODE_PUBKEY") do
  config :hotcode,
    trusted_keys: [%{name: "operator", public: public_key}],
    audience: System.get_env("HOTCODE_AUDIENCE", "demo-k8s"),
    allowed_prefixes: ["Demo", "DemoWeb", "Beacon"],
    # v13 adds this application to the running pods: the operator has to name it here
    allow_new_apps: [:beacon],
    # v12 changes this child's spec, so the process is replaced: keep its state and UDP socket
    retain_state: [Demo.Udp],
    # one PersistentVolume per pod (volumeClaimTemplates): patches survive a pod restart
    store_dir: System.get_env("HOTCODE_STORE"),
    # loopback only (the default): reached with `kubectl port-forward pod/...`, never a Service
    server: [port: 4747],
    # a pod that missed deploys (scale-up, reschedule) pulls them from its peers' stores;
    # /readyz (Hotcode.ready?/0, Hotcode.Readiness) keeps it out of the Service until then.
    # 10 s instead of the default 60 keeps a scale-up short
    convergence: [mode: :converge, after_ms: 10_000],
    # the hot-deployed releases this image was baked with (ctl.exs bake): a pod booting it runs
    # them cold, and is neither "behind" its peers nor kept out of the Service
    releases:
      (case File.read(Path.join(System.get_env("RELEASE_ROOT", "/app"), "HOTCODE_RELEASES")) do
         {:ok, text} -> String.split(text)
         _ -> []
       end),
    health_check: {Demo.Health, :check, []},
    # after each pod's upgrade, wait this long, then run Demo.Health on it: long enough for
    # its clients to exercise the new code (a regression shows up as client errors)
    settle: 2_000
end
