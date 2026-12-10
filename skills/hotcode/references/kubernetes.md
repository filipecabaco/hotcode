# Kubernetes: what the agent sets up, and checks

This is the agent's procedure. The guide for humans is `docs/guides/containers.md` in Hotcode's
repository, and `examples/k8s` there runs all of it on a local cluster.

## Decide first

Ask, and write down the answers:

* **Is the app clustered** (`dns_cluster`, libcluster, `RELEASE_NODE` set per pod)? Hotcode rolls a
  patch over an Erlang cluster from one pod. Not clustered: treat the pods as independent nodes
  (`hotcode push --targets-cmd`, see `ci-recipes.md`) and stop reading here. A fleet push needs an
  `http(s)://` URL per pod, so each pod needs an endpoint with TLS on its own address.
* **StatefulSet or Deployment?** A StatefulSet gives each pod a PersistentVolumeClaim for
  `store_dir`. A Deployment can use an `emptyDir`: with convergence, peers re-supply the patches.
  Without `store_dir` no peer can supply them.
* **Does the team allow code to change outside the image?** If not, stop.
* **Who deploys, from where?** A CI job (or a person) with `kubectl` access to the namespace and
  the release's build toolchain. The private key lives there. The pods get the public key only.

## Generate, then adapt

```
mix hotcode.gen.k8s --name APP --namespace NS --image IMAGE:TAG [--replicas 3] [--http-port 4000] [--udp-port 4433]
```

It writes `k8s/hotcode.yaml` (a StatefulSet) and `rel/env.sh.eex`, and prints the config, the plug
and the Secret. Without `--force` it stops if the manifest exists, and prints what an existing
`rel/env.sh.eex` must contain instead of writing it. Merge with the project's manifests rather than
replacing them: keep their image, resources, database and ingress. Check, in the result:

| item | must be |
|---|---|
| Hotcode endpoint | loopback (`server: [port: 4747]`, no `ip:`), no Service for 4747 |
| Role for deployers | `pods` get/list, `pods/portforward` create, the workload get/patch. **Never `pods/exec`** |
| headless Service | `publishNotReadyAddresses: true` (a pod joins the cluster before it is Ready) |
| node name | `RELEASE_NODE=app@$POD_IP`; distribution port pinned for `start`/`daemon` only |
| NetworkPolicy | EPMD and the pinned port between the app's own pods only |
| Secret | the cookie and the PUBLIC key, never a private key |
| `store_dir` | a PVC or an `emptyDir` on every pod (peers can only hand out what they kept) |
| probes | startup and liveness on `/healthz`, readiness on `/readyz` |
| resources | a memory limit, no CPU limit |

## Config

```elixir
# config/runtime.exs, only where the public key is set (the pods)
config :hotcode,
  trusted_keys: [%{name: "deployer", public: System.fetch_env!("HOTCODE_PUBKEY")}],
  audience: "NS",
  allowed_prefixes: ["MyApp", "MyAppWeb"],
  store_dir: System.get_env("HOTCODE_STORE"),
  server: [port: 4747],
  convergence: [mode: :converge, after_ms: 10_000],
  health_check: {MyApp.Health, :check, []},
  settle: 2_000
```

and in the endpoint, before the router and before anything that touches app processes:

```elixir
plug Hotcode.Probes
```

With `convergence: [mode: :converge]` a pod started from the image pulls its peers' patches, and
`/readyz` keeps it out of the Service until it has (`Hotcode.Readiness`). In mode `:report` (the
default) or `:off`, `/readyz` always answers 200.

`health_check`: write one that sees what users see since the pod was upgraded (error counters,
failed requests), not only "the database answers". It runs on each pod after `settle` ms; a
failure rolls back every pod already done.

## Deploy, status, rollback

```
MIX_ENV=prod mix hotcode.deploy k8s://NS/statefulset/APP --key deployer.key
mix hotcode.status   k8s://NS/statefulset/APP --key deployer.key
mix hotcode.rollback k8s://NS/statefulset/APP --key deployer.key
```

* `?context=CTX` picks the kubectl context, `?port=P` another endpoint port; `KIND` is `pod`,
  `statefulset` (`sts`) or `deployment` (`deploy`).
* Build in the image's own build stage (same OTP, Elixir, paths). A Dockerfile stage `deploy`
  (the build stage plus kubectl) is the CI job's image.
* Each deploy and rollback annotates the workload (`hotcode.dev/version`, `hotcode.dev/at`); tell
  the human that Argo CD and Flux otherwise see only the image tag. `--no-record` skips it.
* Exit 3 at once with kubectl's message: the tunnel did not open (name, context, RBAC).
* Do not set `public_urls` on the pods: the tunnel's requests are signed for `127.0.0.1` and a
  random port, and the node would answer 401.

## Bake

After a hot deploy, the change must reach the next image. Tell the human, and set it up:

1. merge the change to the branch the image is built from; build and roll out the image as usual;
2. declare in the image the hot releases it now contains. Otherwise its pods count as behind the
   peers that still run those releases as hot patches: they try to pull them, their own replay
   counter refuses them, and they never turn Ready:

   ```dockerfile
   ARG HOTCODE_RELEASES=""
   RUN mix release && echo "$HOTCODE_RELEASES" > _build/prod/rel/APP/HOTCODE_RELEASES
   ```

   ```elixir
   releases:
     (case File.read(Path.join(System.get_env("RELEASE_ROOT", "/app"), "HOTCODE_RELEASES")) do
        {:ok, text} -> String.split(text)
        _ -> []
      end)
   ```

   with the names the pods report (`mix hotcode.status`, the `history`);
3. a new image tag per build: the same tag does not change the workload and restarts nothing.

Stored patches the new image contains are dropped as `superseded` at boot, at info level. That is
not an error.

## Verify before handing over

* A pod that is deleted comes back, logs `caught up with the cluster`, and only then turns Ready
  (`kubectl get pod POD -o jsonpath='{.status.conditions}'`: Ready after the catch-up line).
* `kubectl get statefulset APP -o jsonpath='{.metadata.annotations}'` shows the deployed release.
* A deliberately failing health check (in a scratch namespace) stops a roll and rolls it back.

## Stop and ask when

* the only way to reach the pods is a public Service for 4747, or `pods/exec`;
* the app is not clustered and the human wants a cluster roll;
* a pod stays `not ready: behind` with `converge.state == :failed` (`last_error`): see
  `troubleshooting.md`; do not force it Ready.
