# Containers and Kubernetes

Every node a scheduler starts (a scale-up, a rescheduled pod, a crash, a rolling restart) boots the
image's code, without the hot patches its peers received since. Disks are often ephemeral, the
endpoint has to be reachable from where you deploy, and GitOps tools see image tags, never loaded
code. That changes how you run hot upgrades:

1. **Hot patch first, bake soon.** A hot deploy fixes the running pods in seconds, without dropping
   a connection. The next image, built from the same tree, makes the fix permanent.
2. **Clustered pods catch each other up.** A pod that boots the image pulls the signed patches it
   lacks from a peer, and is not Ready until it runs what its peers run.
3. **Deploy through a tunnel, never through a public port.** The endpoint stays on each pod's
   loopback. The commands reach one pod through `kubectl port-forward`, and that pod rolls the
   patch over its cluster.

This guide assumes the pods form an Erlang cluster (`dns_cluster`, libcluster). For containers
that are not clustered (ECS tasks behind a load balancer, independent machines), see the fleet
commands in [Deploying from CI](ci.md) and [Ephemeral disks and immutable
images](operations.md#ephemeral-disks-and-immutable-images). The example [`examples/k8s`](../../examples/k8s/README.md) runs most of this on a local
Kubernetes, with a dashboard.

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

The deployer's Role needs `pods` get and list, `pods/portforward` create, get on the workload, and
what the [record](#record-what-runs) takes: `configmaps` create, and get and patch on that one
ConfigMap. Never `pods/exec`: it runs anything, and no signature is checked. And never patch on the
workload: whoever has it can run any image. (Up to 0.3.0 this guide asked for it: take it away.)
The private key stays with the deployer; the pods hold only the public key, in a Secret.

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
loader, with its own keys, threshold and checks: a peer is never trusted for what it sends. It can
do so for as long as a peer runs the patch, also after the envelope's own deadline
([why that is safe](security.md#the-store-directory)). A pod that starts while a patch is being
rolled out waits until the roll has ended.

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

- for `settle_ms` after boot (`config :hotcode, readiness: [settle_ms: 15_000]`, the default), not
  ready: peers connect one by one, and the one that is ahead may not be known yet;
- then not ready while this pod is behind its cluster's head release, or lacks an earlier patch
  that its peers run; ready once it caught up, or when there is no peer, or a fork that an operator
  must resolve;
- once ready, ready for good: what a peer does later never takes a serving pod out of its
  Service;
- with convergence in `:report` (the default) or `:off`, always ready: nothing would ever catch the
  pod up.

The 503 says why (`not ready: settling`, `not ready: behind`). A pod whose pull fails (the patch
does not fit its image, no peer kept the envelope) stays not ready and the audit log says why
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

A check that only asks whether the database answers misses most regressions. Check what a
user would notice since this pod was upgraded: error rates, failed requests, client-reported
errors. The example's `Demo.Health` records its clients' error count on each deploy (from the
`[:hotcode, :deploy]` telemetry event) and fails if it grew, so a release that breaks clients is
stopped on the first pod or two and rolled back.

## Bake, and tell the image what it contains

Hot patches do not replace images. Merge the change, build the image from that tree, and roll it
out as usual:

- A pod booting the new image replays its stored patches as no-ops, or, when the image moved past
  several of them, drops them as `superseded` (at info level, audit `superseded`) instead of
  rejecting them.
- **Declare in every image the releases it contains.** During the rollout the first new pod starts
  beside peers that still run the hot patches. Without the declaration it is taken for one that is
  behind them: it tries to pull patches that no longer fit, never turns Ready, and the rollout
  stops there. A patch is named after its commit, so the list is the git history:

  ```dockerfile
  ARG HOTCODE_COMMIT
  ARG HOTCODE_RELEASES
  ENV HOTCODE_COMMIT=$HOTCODE_COMMIT HOTCODE_RELEASES=$HOTCODE_RELEASES
  ```

  ```
  docker build \
    --build-arg HOTCODE_COMMIT=$(git rev-parse --short=12 HEAD) \
    --build-arg HOTCODE_RELEASES="$(git log -n 200 --abbrev=12 --format=%h | xargs)" .
  ```

  ```elixir
  config :hotcode,
    commit: System.get_env("HOTCODE_COMMIT"),
    releases: String.split(System.get_env("HOTCODE_RELEASES") || "")
  ```

  This needs a full clone, and patches deployed with `--version $(git rev-parse --short=12 HEAD)`.
  An image that contains exactly the hot-deployed code, and nothing newer, is recognised without
  it: the pod compares its modules with its peers'.
- Tag every build. The same tag twice does not change the workload, so nothing restarts.

## Record what runs

After a deploy or a rollback through a `k8s://` workload, the ConfigMap `NAME-hotcode-release` holds
the release the pods run (`version`, `at`, `workload`). `--no-record` skips it.

```
kubectl -n shop get configmap web-hotcode-release -o jsonpath='{.data.version}'
```

It is a note of what the last command did, not a view of the pods: nothing updates it when an image
rolls out or a pod fails to catch up. To know what runs, ask the pods (`mix hotcode.status`). Hotcode
creates the ConfigMap itself; keep it out of the manifests that Argo CD, Flux or Pulumi apply, or
they put their own copy back.

## In a pipeline

The image pipeline you have stays the source of truth. A hot deploy is a faster way to get a
commit of the main branch to the running pods, and an image of that commit follows.

**Start with a button.** Leave the pipeline alone and add one job, started by hand, for urgent
fixes. The next normal rollout then contains the fix. Only once that is routine, and image rollouts
are what you want fewer of, let the pipeline choose.

### The hot deploy job

It runs in the image's build stage plus kubectl, on a commit that is already on the main branch:

```
MIX_ENV=prod mix hotcode.deploy k8s://shop/statefulset/web --key env:HOTCODE_KEY --json \
  --version "$(git rev-parse --short=12 HEAD)" --forward-only
```

That one command refuses, with exit 4 and nothing changed, when:

| it finds | why it stops |
|---|---|
| a commit on the pods that is not an ancestor of this one (`--forward-only`) | an older job that runs late would put older code back |
| the workload rolling out another image | the pods run different code, and those being replaced take the patch with them |
| pods that do not run the same patches (`:nodes_differ`) | one missed a patch, and would carry this release's name without that patch's code |
| nothing to deploy to the pod it asked, while another lacks a patch | the cluster is not on this commit yet |
| any pod that would refuse the patch | see [what a roll does](clusters.md#what-a-roll-does) |

Around it, in the pipeline's own configuration:

- **One lock for both kinds of deploy.** Hot deploys and image rollouts of one environment go in the
  same concurrency group, queued, never cancelled half way. In GitHub Actions: `concurrency: {group:
  deploy-production, cancel-in-progress: false}` on both jobs. The check above catches a rollout
  that has started, not one that starts a second later.
- **Never retry by itself**, except after exit 3 (nothing was reached).
- **Keep the envelope** (`mix hotcode.build --out`, then `sign` and `push`) as an artifact named
  after the commit, if you must be able to show later what was loaded.
- **Hold the autoscaler** during a roll if it can remove pods quickly: a pod that goes away in the
  middle fails the roll.

### Hot, or an image?

Decide from the difference between the commit **the pods run** and `HEAD`, not from the last commit
alone: commits that were skipped in between count too.

```
running=$(kubectl -n shop get configmap web-hotcode-release -o jsonpath='{.data.version}')
git diff --name-only "$running"..HEAD
```

If the record says `release` (nothing hot is live) or is older than the last image rollout, start
from the image's commit instead. Changes
to `lib/` can go hot. Anything else goes as an image: `config/`, `priv/`, assets, NIFs, the
Dockerfile, OTP or Elixir, Hotcode itself. When in doubt, an image. Database migrations stay a step
of their own, before either.

An image rollout on every merge restarts the pods that a hot deploy has just spared, so a pipeline
that deploys hot builds images on its own schedule: every night, and before anything that cannot go
hot. Do not let that be weeks. Every hot patch is something a new pod must still apply before it
takes traffic.

### Undo

1. `mix hotcode.rollback k8s://shop/statefulset/web --key ...`: the pods, in seconds. Exit 5 means
   that some were rolled back and others were not: the output names them.
2. **`git revert` on the main branch.** Otherwise the next image, or the next hot deploy, brings the
   change back.
3. The next image is built as usual.

Rolling the image back (`kubectl rollout undo`) while hot patches are live is not an undo: the pods
start from the older image and pull the patches from their peers.

### Argo CD, Flux and Pulumi

- They compare manifests, so they never see a hot patch, and they need to know nothing about it.
- **Do not deploy hot from a sync hook.** A `PostSync` hook runs after the image of that commit has
  rolled out, when there is nothing left to patch, and a sync that is retried runs it again. Deploy
  from the pipeline.
- An image updater must not follow the images of the nightly bake into production by itself. Give
  them a tag of their own (`bake-*`) and promote one on purpose.
- Pulumi or Terraform should own the workload, the Role and the Secret, and not run
  `mix hotcode.deploy` as a command resource: it is an action, with an outcome that can be unknown,
  and not a state.

### Watch

Hotcode emits these on `[:hotcode, :audit]` and in `audit.log`. Alert on:

| event | what it means | do |
|---|---|---|
| `cluster_converge_failed` | a pod cannot catch up; it takes no traffic | read `last_error` ([Troubleshooting](troubleshooting.md#a-pod-stays-not-ready-readyz-answers-503)); usually an image without its `releases:` |
| `cluster_release_missing` | a pod carries the latest release without an earlier one | delete the pod, with its volume if `store_dir` is on one |
| `cluster_roll_interrupted` | the pod running a roll died in the middle of it | the others move on to the newest release; check it, or roll back |
| `cluster_diverged`, for longer than a few minutes | the pods run different releases | `mix hotcode.status` |
| `rejected`, `lockout` | someone offered a patch that is not valid | find out who |

And on Kubernetes' own signals: a pod not Ready for more than about five minutes, and an image older
than your longest gap between bakes.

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
| RBAC | `pods/portforward`, workload get, the record's ConfigMap; never `pods/exec`, never patch on the workload |
| keys | more than one trusted key while you replace one (`HOTCODE_PUBKEYS`); an `audience` per environment |
| clustering | headless Service, `publishNotReadyAddresses: true`, node name from the pod IP, pinned dist port, NetworkPolicy |
| `store_dir` | a PersistentVolumeClaim or an `emptyDir`, on every pod |
| catch-up | `convergence: [mode: :converge, after_ms: 10_000]` |
| probes | `plug Hotcode.Probes`; readiness on `/readyz`, liveness on `/healthz` |
| rollout | a `health_check` that sees what users see; a `settle` long enough for real traffic |
| bake | soon after each hot deploy; `HOTCODE_COMMIT` and `HOTCODE_RELEASES` in **every** image; a new tag per build |
| pipeline | one lock for hot deploys and rollouts; `--forward-only`; an undo is a rollback and a `git revert` |
| alerts | `cluster_converge_failed`, `cluster_release_missing`, `cluster_roll_interrupted`, `rejected` |
