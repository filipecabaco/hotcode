# Containers and Kubernetes

In a container, the image is the release. Every node the scheduler starts (a scale-up, a pod
rescheduled after a node drain, a crash, a rolling restart) boots the image's code, not the code
its peers were hot-patched to since. Disks are often ephemeral, the endpoint has to be reachable
from where you deploy, and GitOps tools see image tags, never loaded code.

None of that stops hot upgrades. It changes how you run them:

1. **Hot patch now, bake soon.** A hot deploy fixes the running pods in seconds, without dropping
   a connection. The next image, built from the same tree, makes the fix permanent.
2. **Clustered pods catch each other up.** A pod that boots the image pulls the signed patches it
   lacks from a peer, and is not Ready until it runs what its peers run.
3. **Deploy through a tunnel, never through a public port.** The endpoint stays on each pod's
   loopback; the commands reach one pod through `kubectl port-forward`, and that pod rolls the
   patch over its cluster.

This guide assumes the pods form an Erlang cluster (`dns_cluster`, libcluster). For containers
that are not clustered (ECS tasks behind a load balancer, independent machines), see the fleet
commands in [Deploying from CI](ci.md) and the container section of [Operations](operations.md).
The example [`examples/k8s`](../../examples/k8s/README.md) runs everything below on a local
Kubernetes, with a dashboard that shows it happening.

## Start from the generator

```
mix hotcode.gen.k8s --name web --namespace shop --image web:1    # HTTP/3 or other UDP: --udp-port 4433
```

writes `k8s/hotcode.yaml` (a StatefulSet, a headless Service for clustering, a Service for
HTTP, a NetworkPolicy, a PodDisruptionBudget and a deployer Role) and `rel/env.sh.eex`, and
prints the config, the plug and the Secret to add. The rest of this guide explains each piece.

## Reach the pods: targets

Keep Hotcode's endpoint on loopback (the default `server` config): nothing on the network can
talk to it. The commands open a tunnel for their own duration:

```
MIX_ENV=prod mix hotcode.deploy k8s://shop/statefulset/web --key deployer.key
mix hotcode.status   k8s://shop/statefulset/web --key deployer.key
mix hotcode.rollback k8s://shop/statefulset/web --key deployer.key
```

`k8s://NAMESPACE/KIND/NAME` runs `kubectl port-forward` (`KIND` is `pod`, `statefulset` or
`deployment`; `?context=C` picks a kubectl context, `?port=P` the endpoint port). kubectl picks
one pod of the workload; that pod plans the patch on every peer first, then rolls it pod by pod
behind the health check. A tunnel that cannot open (no such workload, no permission) fails the
command with exit 3 and kubectl's own message. `ssh://USER@HOST` (`ssh -L`) and `cmd:COMMAND`
(any command that forwards the local port `{port}`, such as `fly proxy {port}:4747 -a web`)
work the same way; a project can add its own scheme (`Hotcode.Target`).

The deployer's Role needs `pods` get and list, `pods/portforward` create, and get and patch on the
workload (for the annotation below). Never `pods/exec`: it runs anything, and no signature is
checked. The private key stays with the deployer; the pods hold only the public key, in a Secret.

## Cluster the pods

- A headless Service with `publishNotReadyAddresses: true`: one DNS record per pod, published
  before the pod is Ready, so a new pod joins the cluster (and can catch up) before it takes
  traffic.
- `RELEASE_NODE=app@$POD_IP` (from the downward API) and the distribution port pinned in
  `rel/env.sh.eex`, so a NetworkPolicy can allow EPMD and that port between your own pods only.
  With the cookie, distribution is remote code execution: keep it inside the namespace.
- Pin the distribution port only for the node itself (`start`, `daemon`), not for `bin/app rpc`
  and `remote`, or they collide with it.

## Keep patches across restarts

`store_dir` keeps every signed patch a pod applied; a pod that restarts with the same directory
replays them at boot, verified again. On Kubernetes:

| `store_dir` on | a restarted pod | a new or rescheduled pod |
|---|---|---|
| a PersistentVolumeClaim (StatefulSet `volumeClaimTemplates`) | replays its own patches | pulls from its peers (below) |
| an `emptyDir` | pulls from its peers | pulls from its peers |
| nothing | runs the image until the next deploy | runs the image until the next deploy |

Peers can only hand out patches they kept: give every pod a `store_dir`, even an `emptyDir`.

## Catch up, and only then take traffic

```elixir
# config/runtime.exs
config :hotcode,
  store_dir: System.get_env("HOTCODE_STORE"),
  # a pod behind its peers pulls the signed patches it lacks; 10 s instead of the default 60
  # keeps a scale-up short
  convergence: [mode: :converge, after_ms: 10_000]
```

With convergence (see [Clusters and mixed versions](clusters.md)), a pod whose release is behind
its peers' pulls the envelopes it lacks from a peer's store and deploys them through its own
loader, with its own keys, threshold and checks: a peer is never trusted for what it sends.

Until then the pod runs the image's older code, and must not take traffic. Put the probes in
your endpoint, before anything that touches application processes:

```elixir
plug Hotcode.Probes   # /healthz (liveness) and /readyz (readiness)
```

```yaml
startupProbe:   {httpGet: {path: /healthz, port: http}, periodSeconds: 2, failureThreshold: 60}
readinessProbe: {httpGet: {path: /readyz, port: http}, periodSeconds: 2}
livenessProbe:  {httpGet: {path: /healthz, port: http}, periodSeconds: 10, failureThreshold: 6}
```

`/healthz` touches no process, so the milliseconds a deploy suspends processes never trip
liveness. `/readyz` is `Hotcode.ready?/0` (`Hotcode.Readiness`):

- for `settle_ms` after boot (`config :hotcode, readiness: [settle_ms: 15_000]`), not ready:
  peers connect one by one, and the one that is ahead may not be known yet;
- then not ready while this pod is behind its cluster's head release; ready once it caught up,
  or when there is no peer, or a fork that an operator must resolve;
- once ready, ready for good: what a peer does later never takes a serving pod out of its
  Service;
- with convergence in `:report` (the default) or `:off`, always ready: nothing would catch the
  pod up, so waiting would be waiting forever.

The 503 says why (`not ready: settling`, `not ready: behind`). A pod whose pull fails (the
envelope expired, no peer kept one) stays not ready and the audit log says why
(`cluster_converge_failed`): it never serves an older release beside its cluster's.

## Gate the rollout on what users see

A roll goes one pod at a time: after each, it waits `settle` ms and runs your `health_check` on
that pod; a failure stops the roll and rolls back every pod already done.

```elixir
config :hotcode,
  health_check: {MyApp.Health, :check, []},
  # long enough for the pod's own traffic to exercise the new code
  settle: 2_000
```

A check that only asks whether the database answers passes for most regressions. Check what a
user would notice since this pod was upgraded: error rates, failed requests, client-reported
errors. The example's `Demo.Health` records its clients' error count on each deploy (from the
`[:hotcode, :deploy]` telemetry event) and fails if it grew: a release that breaks clients is
caught on the first pod or two, and rolled back by Hotcode before any other pod runs it.

## Bake, and tell the image what it contains

Hot patches are a fast path, not a replacement for images. Merge the change, build the image from
that tree, and roll it out as usual (CI should do this after every hot deploy):

- A pod booting the new image replays its stored patches as no-ops, or, when the image moved past
  several of them, drops them as `superseded` (at info level, audit `superseded`) instead of
  rejecting them.
- Declare in the image the releases it now contains, so a pod booting it is not taken for one
  that is behind peers that still run them as hot patches (it would try to pull them, and its
  replay counter would refuse them):

  ```dockerfile
  ARG HOTCODE_RELEASES=""
  RUN mix release && echo "$HOTCODE_RELEASES" > _build/prod/rel/my_app/HOTCODE_RELEASES
  ```

  ```elixir
  config :hotcode,
    releases:
      (case File.read(Path.join(System.get_env("RELEASE_ROOT", "/app"), "HOTCODE_RELEASES")) do
         {:ok, text} -> String.split(text)
         _ -> []
       end)
  ```

  Pass the names the pods report (`mix hotcode.status`, `history`). A pod whose image declares
  the cluster's head release is not behind it: convergence does not pull it, and it is Ready.
- Tag every build. The same tag twice does not change the workload, so nothing restarts.

## Record what runs

After a deploy or a rollback through a `k8s://` workload, the workload is annotated with the
release the pods run (`hotcode.dev/version`, `hotcode.dev/at`). The pod template is not touched,
so nothing restarts; Argo CD, Flux and `kubectl describe` can see that the pods run more than
their image. `--no-record` skips it.

## Build where the image was built

Build patches with the image's own build stage: same OTP, same Elixir, same paths, so the beams
match byte for byte. A Dockerfile `deploy` stage (the build stage plus kubectl) is the shape of a
CI deploy job; see [Deploying from CI](ci.md). A build stage without `git` is fine: the patch is
then named by its build time, or pass `--version`.

## Resources and density

- A memory limit, no CPU limit: CFS throttling stalls BEAM schedulers.
- `RELEASE_MODE=interactive` loads modules on first use: Hotcode diffs, checks and rolls back
  not-yet-loaded modules from disk. With one scheduler per small pod (`+S 1:1`, busy-waiting off)
  the example runs about 59 MiB per pod.
- `preStop` with a short sleep and a generous `terminationGracePeriodSeconds`: a rolling restart
  (not a hot deploy) drains sockets cleanly.
- A PodDisruptionBudget (`maxUnavailable: 1`) keeps node drains from taking down the cluster a
  roll is running on.

## Checklist

| | |
|---|---|
| endpoint | loopback; deploy with `k8s://` targets |
| RBAC | `pods/portforward`, workload get/patch; never `pods/exec` |
| clustering | headless Service, `publishNotReadyAddresses: true`, node name from the pod IP, pinned dist port, NetworkPolicy |
| `store_dir` | a PersistentVolumeClaim or an `emptyDir`, on every pod |
| catch-up | `convergence: [mode: :converge, after_ms: 10_000]` |
| probes | `plug Hotcode.Probes`; readiness on `/readyz`, liveness on `/healthz` |
| rollout | a `health_check` that sees what users see; a `settle` long enough for real traffic |
| bake | soon after each hot deploy; declare `releases:`; a new tag per build |
| GitOps | the workload annotation; telemetry on `[:hotcode, :audit]` (`rejected`, `failed`, `cluster_converge_failed`) |
