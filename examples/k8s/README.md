# Hot code upgrades on Kubernetes, and what you can see while they happen

A clustered Phoenix LiveView dashboard running as a StatefulSet on a local Kubernetes
(OrbStack), with Postgres and a swarm of clients that call it from outside the cluster. Each release has its own colour. You can
watch a deploy roll across the pods while every websocket, Postgres connection and process stays
where it was.

| on the dashboard | what it proves |
|---|---|
| **one panel per pod**, with its release badge and uptime | each pod changed release in place; uptime never reset |
| **client sockets**: one square per websocket, coloured by the release that answered it last | the same sockets moved to new code; **reconnects** stays 0 |
| **errors** | every client checks that its sequence number only ever rises by one: state was kept |
| **postgres backends**: the backend pids each pod's pool holds | the same database connections before and after |
| **health banner**: client errors per second over the last 10 s, and the rollout's progress | green while the release is healthy, blue mid-rollout, solid red for a regression; back to green within seconds of a fix |
| **node-to-node traffic**: every pod pings every other pod's `Demo.Mesh` twice a second over Erlang distribution; a matrix coloured by the release that answered | the cluster kept talking through the deploy: **lost** stays 0, and mid-rollout the matrix shows old and new code answering each other |
| **ETS** on each pod: the latest reading of every client, the mesh counters, write counts | tables live as long as their owner process, and a deploy replaces code, not processes: same **owner** pid, same creation time, **writes** keeps counting |
| **protocols**: HTTP/1.1, HTTP/2, HTTP/3 and UDP; one dot per client, coloured by the release that answered it last; each client checks every answer | connections stay open across releases and no datagram goes unanswered: **dropped** stays 0 for all four. In v12 the UDP **process** pid changes while **socket since** does not |
| **connected since … · never reloaded** | the dashboard itself is a LiveView process, upgraded under you |
| **deploy activity**: Hotcode's telemetry from every pod | the rollout pod by pod, catch-ups, refusals and rollbacks |

## Run it

Needs `docker`, `kubectl`, and OrbStack with Kubernetes enabled (the `orbstack` context). From
this directory:

```
elixir ctl.exs start      # images, Postgres, 3 pods, 4 client containers (64 websockets, 16 connections
                          # each of HTTP/1.1, HTTP/2 and HTTP/3, 16 UDP devices), all on v1,
                          # and the control panel: http://localhost:4100
open http://localhost:4000
```

The control panel runs as a service of this machine, not of the terminal that started it. On
macOS it is a launchd agent (`~/Library/LaunchAgents/dev.hotcode.demo-panel.plist`): restarted
if it dies, back after a login, logging to `~/Library/Logs/hotcode-demo-panel.log`. Elsewhere it
is a detached process. `elixir ctl.exs panel` (re)starts it, `elixir ctl.exs panel stop` stops
it, and `elixir ctl.exs stop` removes it along with the cluster.

The control panel lists the twelve versions. Click one to move the cluster there, and watch the
real `mix hotcode.*` output stream in its output window. It also has buttons for status,
reset demo (a clean console, and every counter back to 0 in place: no pod restarts, no client
reconnects), scale (6/12/20) and bake. Every action runs
`ctl.exs`, one at a time (a second one, from the panel or a terminal, is refused), so the same
moves work from a terminal:

```
elixir ctl.exs versions     # the list, * marks what runs
elixir ctl.exs goto 7       # up: ONE patch straight to v7, every migration step in between
elixir ctl.exs goto 3       # down: signed rollbacks to exactly what ran before, then up if needed
elixir ctl.exs status       # mix hotcode.status: one line per pod, consistent or not
elixir ctl.exs reset-metrics  # errors, reconnects, lost pings back to 0, in place
elixir ctl.exs reset-clients  # restart the client containers instead (spreads them after a scale-up)
elixir ctl.exs kill         # delete a random pod: it comes back from the image and heals itself
elixir ctl.exs scale 12     # new pods boot v1 from the image and catch up before they are Ready
elixir ctl.exs bake         # build hotcode-demo:vN with what runs, roll the StatefulSet onto it
elixir ctl.exs stop
```

| version | what changes | what it shows |
|---|---|---|
| v1 | baseline (green) | |
| v2 | a struct in every live channel gains `peak`; a new metric (amber) | struct migration inside live Phoenix channels |
| v3 | the Reporter's state changes meaning; bar charts (blue) | `Hotcode.Versioned` `upgrade/2` and `downgrade/2` |
| v4 | a new module, `Demo.Insights`, and a panel that uses it (pink) | adding modules; rollback removes them |
| v5 | the channel struct gains `recent`; every client becomes a sparkline (orange) | a second struct change, on top of the first |
| v6 | the Reporter gains a memory history (cyan) | a three-step migration chain (v1 → v6 runs upgrade 1, 2) |
| v7 | a per-version node legend (lime) | watch a rollout move node by node |
| v8 | a light theme, under pages that stay open (violet) | the LiveView process itself is upgraded; the page never reloads |
| v9 | its state migration raises (yellow) | **refused**: the node puts everything back, no other node is touched |
| v10 | sequence numbers skip (red) | **caught**: the health check sees client errors on the first upgraded pod, and Hotcode rolls back every pod it upgraded. No other pod ever runs it |
| v11 | the fix (emerald) | the **finale**: passes the health check on every pod, pod by pod |
| v12 | how the UDP server is started (indigo) | a process **replaced** under traffic: it cannot change in place, so a new one takes its socket and its counts. Not one of the 16 devices loses a datagram, and the HTTP connections stay |

### Every protocol

The clients are Docker containers outside the cluster (`docker ps --filter label=hotcode-demo=swarm`).
They know one address, the LoadBalancer's, so what they measure is what a user would: every
connection crosses the LoadBalancer and the Service before it reaches a pod.

| protocol | port | served by | what holds the connection |
|---|---|---|---|
| websocket | 4000/tcp | Bandit, a Phoenix channel | a process per connection; the channel's state is migrated |
| HTTP/1.1, kept alive | 4000/tcp | Bandit, `DemoWeb.Hit` | a process per connection, in Bandit |
| HTTP/2 | 4000/tcp | Bandit, `DemoWeb.Hit` | the same, and a process per request |
| HTTP/3 | 4433/udp | `quic`, `Demo.H3` | a process per connection, in the library |
| UDP | 4001/udp | `Demo.Udp` | nothing: every device shares one socket, in one process |

The TCP ones need nothing from the app: a deploy touches neither the listener nor the connections,
and each request runs the release of the moment. (HTTP/2 here is without TLS, which clients accept
and browsers do not.) UDP takes more, because its clients share one socket on a fixed port:

* `Demo.H3` (port 4433): HTTP/3 with the pure Erlang `quic` package. Its connections belong to the
  library's processes, which no deploy touches. The handler is a module, so each request runs the
  release of the moment.
* `Demo.Udp` (port 4001): a GenServer with the socket and every device's count in its state. It
  opens the socket with `Hotcode.UDP.open/2`, and `config :hotcode, retain_state: [Demo.Udp]`
  keeps it when v12 replaces the process. With `:gen_udp.open/2` the new process would find the
  port taken by the old one.

A port is TCP unless it says `protocol: UDP`: in the pod, the Service **and** the NetworkPolicy.
The guide is [UDP, HTTP/3 and other datagram protocols](../../docs/guides/udp.md).

The counts are per pod, so a pod that dies (`kill`) does show up as dropped connections and lost
datagrams: nothing carries a connection to another machine.

### Self-healing

Three things put the cluster right without anyone stepping in:

| what goes wrong | what heals it | show it with |
|---|---|---|
| a release that breaks something users notice | the **health-gated rollout**: one pod at a time; after each, `settle` (2 s) passes and `config :hotcode, health_check:` runs on that pod. `Demo.Health` checks the database and that the pod's clients reported no new errors since its upgrade. A failure stops the rollout and rolls back every pod already upgraded | v10 |
| a release whose state migration crashes | the pod puts every module and process back; no other pod is touched | v9 |
| a pod dies and Kubernetes replaces it from the image (the base release) | convergence (`convergence: [mode: :converge]`): the new pod pulls the signed patches it missed from a peer's store, verified with its own keys, and `/readyz` (`Hotcode.Readiness`) keeps it out of the Service until it runs what they run | `elixir ctl.exs kill`, `scale` |

The health check has a cost, and it is visible: the first pod of the rollout runs v10 for its
settle window, and its clients count the skipped numbers they saw. Those clients keep a red ring
(and their errors in the total) until **Reset demo**.

A healthy rollout takes about 2 s per pod because of that settle window: it is the time a
pod's clients get to exercise the new code before the next pod is touched.

A jump deploys one patch with everything between the two versions. A rollback undoes exactly
one deploy, so `goto 3` from a v8 reached by a single jump goes back to where that jump started,
then up to v3.

## More nodes

`elixir ctl.exs scale 30` runs 30 app pods (plus the 4 client containers, and Postgres) in about
2.3 GiB. Each pod is about 59 MiB, down from about 140, because of three settings in `k8s/demo.yaml`:

* `RELEASE_MODE=interactive`: modules load on first use, 347 instead of all 1,556 at boot.
  Hotcode diffs, checks and rolls back not-yet-loaded modules from disk.
* `ERL_FLAGS="+S 1:1 +SDcpu 1:1 +SDio 1 +A 1 +sbwt none ..."`: one scheduler per pod, no
  busy-waiting.
* `POOL_SIZE=2`, with Postgres `max_connections=200`.

Measured on this cluster: each pod's switch takes 25-110 ms; a rollout adds a 2 s settle per
pod, the time its clients get to exercise the new code before the health check. Scaling 3 → 6
on v7 had each new pod pull its four patches about 13 s after it booted, and turn Ready 2 s later
(the readiness settle window). A signed rollback across 30 pods took 1.4 s.

## What `ctl.exs` does, and what Hotcode does

`ctl.exs` only picks a version and copies its files into the deploy container (the
Dockerfile's `deploy` stage: the build stage plus kubectl, run with the cluster's kubeconfig,
the shape of a CI job). Everything else is Hotcode's toolkit:

```
mix hotcode.deploy   k8s://hotcode-demo/statefulset/demo --key operator.key
mix hotcode.rollback k8s://hotcode-demo/statefulset/demo --key operator.key
mix hotcode.status   k8s://hotcode-demo/statefulset/demo --key operator.key
```

opens the port-forward for the command, plans on every pod before touching any, rolls pod by
pod behind the health check, and annotates the StatefulSet with the release that runs. The app
uses `plug Hotcode.Probes` and `convergence: [mode: :converge]`; `mix hotcode.gen.k8s` generates
the same shape of manifest for your app. The guide "Containers and Kubernetes"
([`docs/guides/containers.md`](../../docs/guides/containers.md)) explains each part.

## How it is wired

```
                      kubectl port-forward pod/demo-0  (Hotcode's endpoint: pod loopback only)
  builder ──────────────────────────────────────────────▶ demo-0 ──erpc:9100──▶ demo-1, demo-2, …
  (the image's build stage:                                   preflight on all, then one at a time,
   same OTP, Elixir, paths;                                   health-checked
   holds the private key)
                                     swarm, outside ──ws──▶ Service demo:4000 ◀── your browser
                                                ──h1, h2──▶     demo:4000
                                                ──h3──▶         demo:4433/udp
                                                ─udp──▶         demo:4001/udp
  a new pod ──joins (dns_cluster)──▶ convergence pulls its peers' patches ──▶ /readyz 200
```

* **`Dockerfile`**: the `build` stage builds the release *and* is where patches are built
  (`ctl.exs` keeps it running as `hotcode-demo-builder`). `DEMO_VERSION=N` bakes
  `versions/v2..vN`. The runtime stage runs as uid 1000.
* **`k8s/demo.yaml`**: everything below, in one file.
* **`rel/env.sh.eex`**: `RELEASE_NODE=demo@$POD_IP`, distribution pinned to port 9100.
* **`config/runtime.exs`**: Hotcode only where `HOTCODE_PUBKEY` is set (the server pods);
  the endpoint stays on loopback; `convergence: [mode: :converge, after_ms: 10_000]`, and
  `releases:` read from the file a bake writes into the image.
* **`lib/demo_web/endpoint.ex`**: `plug Hotcode.Probes`: `/healthz` (liveness) and `/readyz`
  (`Hotcode.ready?/0`), touching no process a deploy suspends.

## Kubernetes practices this follows, and why

| practice | in `k8s/demo.yaml` | why it matters for hot upgrades |
|---|---|---|
| deploy through `kubectl port-forward pod/<name>` | Hotcode's endpoint on loopback, no Service | the endpoint is never on the network; no TLS needed |
| least-privilege deployers | Role `hotcode-deployer`: `pods` get/list, `pods/portforward` create, StatefulSet get/patch | `pods/exec` runs anything with no signature checked: never grant it to deployers |
| distribution locked down | port pinned to 9100; NetworkPolicy: default deny, EPMD + 9100 from the app's pods only | with the cookie, distribution is full remote code execution |
| secrets | cookie, public key and database URL in a Secret | the node holds only the PUBLIC key; the private one stays in the builder |
| restricted Pod Security | namespace enforces `restricted`; non-root uid, no capabilities, seccomp, read-only root | the release writes only to `RELEASE_TMP=/tmp` (emptyDir) and `store_dir` |
| clustering | headless Service, `publishNotReadyAddresses: true`, `name@POD_IP` | a new pod must join BEFORE it is Ready, to catch up |
| `store_dir` | a volume per pod (`volumeClaimTemplates`) | a restarted pod replays its own patches, and peers pull from it; with convergence, an `emptyDir` would also do |
| probes | startup (boot + replay), readiness `/readyz`, generous liveness | no traffic on old code; a deploy's suspension (milliseconds) never trips liveness |
| availability | PodDisruptionBudget `maxUnavailable: 1`, topology spread | node drains never take the cluster below the rollout's quorum |
| shutdown | `preStop: sleep 5`, `terminationGracePeriodSeconds: 45` | a rolling restart (not a hot deploy) drains sockets cleanly |
| resources | requests, a memory limit, no CPU limit | CFS throttling stalls BEAM schedulers |
| `enableServiceLinks: false` | on every pod | the `demo` Service would inject `DEMO_PORT=tcp://…` and clash with your variables |
| record what runs | `mix hotcode.deploy k8s://…` annotates the StatefulSet `hotcode.dev/version` | Argo CD and Flux compare manifests and image tags, never loaded code |
| bake after deploying | `ctl.exs bake`: the image is built with the patches, and declares their names (`releases:`) | restarts no longer depend on the stored patches (dropped as `superseded`); a baked pod is not taken for one that is behind its peers |

Not done here because it is a local demo, and worth doing in production: pin images by digest
(`image@sha256:…`) instead of tags; ship Hotcode's `[:hotcode, :audit]` and `[:hotcode,
:deploy]` telemetry to your metrics and alert on `cluster_converge_failed`, `rejected`, `failed` and
patches that differ across pods; TLS distribution (`inet_tls_dist`) only if the network between
pods is not trusted (NetworkPolicy first); rotate the cookie with a rolling restart.

## What this demo found, and what changed in Hotcode

Every case below was run against this cluster before and after the change.

| situation | before | now |
|---|---|---|
| a pod started from the image (scale-up, reschedule, no volume) | pulled its peers' patches after `after_ms`, but took traffic on the image's older code until then | `Hotcode.ready?/0` and `plug Hotcode.Probes`: not Ready until it runs its cluster's release |
| reaching pods | a hand-rolled `kubectl port-forward` per command, fresh ports, stale forwards | `k8s://NS/KIND/NAME`, `ssh://`, `cmd:` targets open a tunnel for the command; a failed tunnel is exit 3 at once, in kubectl's words |
| GitOps tools and `kubectl describe` | no trace of hot patches | the workload is annotated with the release that runs after each deploy and rollback |
| an image baked after several hot deploys | every stored patch `rejected`, at `[error]`, on every pod | `superseded`, at info, when the release contains them |
| a baked pod among peers still running the same code as hot patches | taken for a pod behind them: tried to pull, refused its own patches, and (with readiness) never Ready | an image that declares its releases (`releases:`) is not behind them: no pull, Ready |
| no `git` in the build image | building a patch crashed (`:enoent`) | versioned by timestamp |
| a manifest to start from | none | `mix hotcode.gen.k8s` |

Still on you:

* **Build patches in the image's build stage**: same OTP, Elixir and paths. The `deploy`
  stage of the Dockerfile (build + kubectl) is what a CI deploy job should run.
* **Long-lived connections never rebalance.** Clients stay on the pods that were Ready when they
  connected. A hot deploy keeps them there; a rolling restart reshuffles them.
* **GitOps tools do not see hot patches.** Record them (the annotation) and bake them.
