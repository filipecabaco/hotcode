# Running Hotcode on Kubernetes: what it would take

Date of research: 2026-12-05. Tags: **[V]** verified against this repository's code or docs (file
and line given) or a fetched source (in Sources), **[I]** inference or prior knowledge, not
verified in this session.

The question: what would we need so that Kubernetes is an easy place to run Hotcode, and not
merely a possible one?

**Short answer.** Every mechanism Kubernetes needs already exists: a per-node HTTPS endpoint,
fleet push with `--targets-cmd`, `store_dir`, `store_fetch`, `releases:`, and cluster roll and
spread over Erlang distribution. What is missing is the glue between them:
- a supported way to address each pod;
- something that puts the signed envelopes where new pods can fetch them;
- a probe endpoint;
- runtime config helpers;
- tested manifests.

Our own Kubernetes docs also recommend a route that cannot work (a load-balanced Service). None
of the gaps needs a change to the security model. An operator with a `HotPatch` custom resource
is possible later, but is not needed for "easy".

---

## 1. What already works

- **One node, or one Erlang cluster, reached through one pod [V].**
  - A `POST /deploy` without `scope=local` rolls to `[node() | Node.list()]`, the connected nodes that run the loader (`lib/hotcode/rollout.ex:112-117`).
  - So with libcluster or dns_cluster forming the cluster, reaching any one pod is enough to roll every pod, node by node with health checks and undo.
  - Spread mode handles large clusters (`docs/guides/epidemic-rollout.md`).
- **Pods that are not clustered [V].**
  - `hotcode push --targets / --targets-cmd` pushes to a list of URLs, with canaries, soak, bounded parallelism and undo of the nodes done (`docs/guides/ci.md:289-363`).
  - The list format is `URL [key=value ...] [health=URL]`, one per line.
- **A restarted or new pod catching up [V].**
  - Patches replayed at boot from `store_dir`, or fetched at boot through `store_fetch`, are fully verified, but **expiry is skipped** (`lib/hotcode/store.ex:17-19, 47`).
  - So a pod that comes back hours later re-applies the patches as long as it can read them.
  - `Hotcode.Store.fetch_dir/1` reads `*.hcp` from a mounted directory (`lib/hotcode/store.ex:43-44`).
- **A new image [V].**
  - Patches the image already contains become no-ops. Patches the image has moved past are discarded as `no_longer_fits_this_release`.
  - `releases:` declares what an image contains, for `--requires` and `applied?` (`docs/guides/operations.md:470-497`).
- **Keys [V].**
  - Nodes hold public keys only. The private key lives in the deployer's secret store, passed as `--key env:HOTCODE_KEY` (`docs/guides/ci.md:61-78`).
  - This maps directly onto a ConfigMap (public keys, audience) and a Secret (the deployer's key, the TLS key pair).

## 2. The gaps, by what Kubernetes needs

### 2.1 Reaching one pod (the docs are wrong today)

- **[V]** Every request is two steps: `GET /challenge`, then the signed request. A challenge is an HMAC under a secret made at boot on that node (`lib/hotcode/guard.ex:90-130`), so a challenge from one pod is refused by another.
- **[V]** The getting-started guide says so: a load balancer that splits the two requests gets a `401`, so deploy to each node by its own address (`docs/guides/getting-started.md:220-222`).
- **[V]** Yet the Kubernetes material recommends a ClusterIP Service on 4747 (`skills/hotcode/references/deploy-shapes.md:25, 89`). The Argo examples target `https://app.prod.svc:4747`, a load-balanced name (`docs/guides/ci.md:532, 567`).
  - Whether the client's keep-alive happens to pin both requests to one pod is not documented. Do not rely on it **[I]**.
  - `kubectl port-forward svc/...` does pin one pod for the life of the forward, so that path works by accident **[I]**.
- **[V]** The listener binds an IP tuple (`lib/hotcode/application.ex:50-100`) and refuses plain HTTP off loopback without `insecure_http: true`. A pod must bind `{0,0,0,0}` with TLS.
  - The certificate must be valid for the exact host in the target URL (`docs/guides/ci.md:411-412`). For pod-IP targets that means IP SANs. For a StatefulSet it can be the per-pod DNS names of a headless Service **[I]**.
- **[V]** `public_urls` binds a signed request to the URL the client wrote (`docs/guides/security.md:363-401`). For per-pod targets it has to be per pod, for example built from the downward API's `POD_IP` in `config/runtime.exs`. This is not documented anywhere **[I]**.

What is needed:
1. Fix the docs (S): never a ClusterIP Service for 4747.
   - A **headless Service** gives per-pod DNS: `pod-N.svc.ns.svc.cluster.local` for a StatefulSet, A records of every pod IP for a Deployment **[I]**.
   - A clustered app targets any one pod address.
   - An unclustered one lists every pod.
2. A documented TLS story for pods (S to M): IP SANs, or StatefulSet DNS names, or cert-manager issuing a per-pod certificate **[I]**.

### 2.2 Listing the pods (fleet push)

- **[V]** There is no built-in discovery. Recipes exist for Fly, ECS and SSH (`docs/guides/ci.md:365-431`), but not for Kubernetes.
- **[V]** `--health-url` templates `{host}` only (`lib/hotcode/fleet.ex:541-546`), so a health port other than 4747 needs a `health=` on each line.

What is needed:
1. A `--targets-cmd` recipe (S). It needs a ServiceAccount, plus a Role allowing `get/list/watch` on `pods` or `endpointslices` **[I]**:

   ```
   kubectl get pods -l app=my-app -o json | jq -r '.items[]
     | select(.status.phase == "Running" and .status.podIP != null)
     | "https://\(.status.podIP):4747 node=\(.spec.nodeName) health=http://\(.status.podIP):4000/healthz"'
   ```

2. Optionally, a built-in `--targets-k8s SELECTOR` that reads EndpointSlices with the in-cluster service account (M). It would also provide the zone, from the EndpointSlice `zone` field **[I]**, for `--group-by`. Not needed if the recipe is good.

### 2.3 New and restarted pods: someone has to write the bucket

This is the gap that matters most in practice. Pods are replaced all the time: evictions, node drains, scale-up, OOM kills. A pod on the image's code is behind without knowing it (`docs/guides/operations.md:480-482`, **[V]**).

- **[V]** Pulling from a peer (`convergence: :converge`, `:auto`, `:spread`) **is** bound by the envelope's expiry, 15 minutes by default (`lib/hotcode/envelope.ex:31`). It is refused as `:expired`, and that is final (`lib/hotcode/cluster/members.ex:67-71`, `docs/guides/clusters.md:258`).
  - So peers only help a pod that was already up during the roll.
  - The default mode is `:report`, which changes nothing (`docs/guides/operations.md:38`).
- **[V]** The boot paths have no such limit, but only `store_dir` on a PersistentVolume (a StatefulSet) works out of the box.
  - For a Deployment, `store_fetch` needs a place holding every pushed envelope.
  - **Nothing in Hotcode writes that place**: the operator must upload each envelope, and delete it again on rollback (`docs/guides/operations.md:498-499, 527-531`).
- **[V]** The closest prior art, FlyDeploy, solves exactly this.
  - Its orchestrator uploads each hot upgrade to an S3 bucket, along with a `current.json` that names the image the upgrade applies to.
  - Every machine compares its own image ref at boot and applies the upgrade only on a match. A new cold deploy changes the ref, and the stale upgrade is skipped [S1].
  - Hotcode's `base` fit check already does the "skip what no longer fits" half.

What is needed:
1. **`push` (and `deploy`, `rollback`) write the envelope store** (M). The CLI already holds the signed bytes it sends, and an upload is not a trust decision: a fetched envelope is verified like a stored one (`lib/hotcode/store.ex:44-50`).
   - Add a destination: `--publish s3://bucket/prefix` or `--publish dir:/mnt/patches`.
   - On a successful deploy, upload the envelope and update an index.
   - On a successful rollback, remove the envelope (or record the revocation in the index) so fresh pods do not re-apply undone code.
2. **A ready-made `store_fetch` for that layout** (S to M): `Hotcode.Store.fetch_index/1` over HTTPS (a presigned or public-read prefix), next to the existing `fetch_dir/1`. A plain-HTTP fetcher keeps Hotcode free of an AWS SDK **[I]**.
3. **Recommend `convergence: :converge`** in the Kubernetes guide, so a pod that missed a roll by seconds pulls from a peer, while the bucket covers everything older.

### 2.4 Probes

- **[V]** The Hotcode server has no unauthenticated route but `/challenge` (`lib/hotcode/server.ex:3-30`). `Hotcode.Health.check/0` runs the app's `health_check` after a deploy (`lib/hotcode/health.ex`), but Kubernetes cannot call it.
- **[I]** What Kubernetes wants:
  - Liveness that stays green through an upgrade: a failing liveness probe restarts the container and throws the patch away.
  - Readiness that can go red while a node is locked, rolling back, or (with `store_fetch`) has not finished applying its patches at boot.
  - OpenKruise does the readiness part with a custom readiness gate during an in-place update [S5].

What is needed: `Hotcode.Plug.Health` (S), mountable in the app's own router.
- It returns 200 or 503 from `Hotcode.Health.check/0` and the loader state.
- It needs no secret, and leaks nothing beyond up or down.
- Document `startupProbe` for boot-time fetch, and `readinessProbe` and `livenessProbe` separately.

### 2.5 Seeing which code each pod runs

- **[I]** Kubernetes shows the image, not the hot patches.
  - Argo CD and Flux compare manifests, not memory, so they show "Synced" while pods run patched code [S6].
  - A rollout that reaches only some pods is invisible to `kubectl`.
- **[V]** Hotcode already knows the answer per node (`/status`, `Hotcode.Cluster` version table, telemetry, audit log).

What is needed (M): optionally, the node annotates its own Pod, for example `hotcode.dev/release=<version>` and `hotcode.dev/seq=<n>`. This needs `patch` on its own pod, using the downward API's `POD_NAME`.
- Then `kubectl get pods -L hotcode.dev/release` shows drift.
- Argo CD's `ignoreDifferences` keeps it out of the sync diff [S6].
- Kubernetes Events per deploy would be a cheaper first step **[I]**.

### 2.6 Configuration and clustering

- **[V]** `trusted_keys`, `audience`, the TLS paths, `public_urls`, `metadata` and the bind `ip` are all set by hand in `config/runtime.exs`. The `ip` is a tuple, so a pod has to parse an env var itself.
- **[V]** `expected_nodes` is a static list (`lib/hotcode/cluster.ex:54, 214`). With pod names that change on every restart (`app@<pod-ip>`), it can only go stale. A stale entry closes the `applied?` gate and counts against the deadman's majority (`lib/hotcode/cluster/members.ex:103`).
- **[I]** Forming the cluster is libcluster's job (Kubernetes, Kubernetes.DNS and Kubernetes.DNSSRV strategies) [S2][S3]. A StatefulSet with a headless Service, `RELEASE_NODE=app@$(hostname -f)` and `publishNotReadyAddresses: true` lets pods cluster before they are ready [S2][S4].

What is needed:
1. `Hotcode.Config.from_env/0` or documented env names (S): `HOTCODE_BIND`, `HOTCODE_TRUSTED_KEYS` (or a file), `HOTCODE_AUDIENCE`, `HOTCODE_TLS_CERT`/`_KEY`, `HOTCODE_PUBLIC_URL` (built from `POD_IP`), and `HOTCODE_METADATA`.
2. `expected_nodes` as `{m, f, a}` (S), so it can come from libcluster's view or DNS. Otherwise, document that it should stay empty on Kubernetes.
3. A `mix hotcode.releases` step that writes the `releases:` file at image build (S) (`docs/guides/operations.md:488-497`).

### 2.7 Manifests, and testing them

- **[V]** The Argo manifests were never run (`docs/guides/ci.md:593-595`). There is no Kubernetes test.
- **[I]** The Argo CD PostSync Job should wait for the new image's rollout before pushing. A patch built against the new image fails with `base_mismatch` on pods still running the old one.

What is needed (M): an `examples/kubernetes/` directory, and a CI job that runs it on `kind`.
- It contains a StatefulSet and a Deployment variant, the headless Service, a NetworkPolicy allowing 4747 only from the deploy namespace, the ConfigMap and Secret, and a deploy Job with RBAC and the `--targets-cmd` recipe.
- The CI job deploys pulse (or a smaller app), hot-patches it, deletes a pod, and checks that the new pod comes back patched.
- A Helm chart can come later. Most teams already have their own chart and only need the values to add **[I]**.

### 2.8 Policy

- **[I]** Some teams forbid code that differs from the image. No Kubernetes policy we found bans BEAM hot loading outright.
- **[I]** Hot loading keeps working with `readOnlyRootFilesystem: true`: modules are loaded in memory, and only `store_dir` writes to disk. That needs a volume anyway.
- **[I]** The SLSA-style "running code equals the attested artifact" argument is answered by signed envelopes plus an audit log, and by baking patches into the next image soon.
- The guide should put this first (`skills/hotcode/references/deploy-shapes.md:86-88` already says to ask).

## 3. Prior art, and what to take from it

| | how it fits Kubernetes | take |
|---|---|---|
| FlyDeploy (`mix fly_deploy.hot`) [S1] **[V]** | the orchestrator uploads a tarball and `current.json` (keyed to the base image ref) to S3; machines re-apply on boot when their image ref matches, and ignore it after a cold deploy; refuses supervision-tree, config, NIF and VM changes | the deployer writes the store, not the operator (2.3); image identity decides what to re-apply |
| OpenKruise CloneSet in-place update [S5] **[I, from search summaries]** | `InPlaceIfPossible` vs `InPlaceOnly`; a readiness gate keeps the pod out of endpoints during the update; its hot-update loses the change when the pod is rebuilt unless a sidecar persists it | readiness during a deploy (2.4); persistence is the known failure |
| Kubernetes in-place pod resize (GA in 1.35) [S7] **[I]** | desired spec vs observed status, `PodResizePending` / `InProgress` conditions | the vocabulary for a future `HotPatch` resource status |
| Tilt `live_update` [S8] **[I]** | syncs files into running containers, re-syncs after a container restart, falls back to a rebuild | re-apply on restart; fallback to a normal rollout |
| Distillery / Gigalixir hot upgrades [S9] **[I]** | relup-based, opt-in; rolling deploys stay the default | position hot deploys as the opt-in path next to a normal rollout |

We found no Kubernetes operator that does BEAM hot upgrades **[I]**. Bonny would be the way to write one in Elixir [S10].

## 4. Proposed order of work

Phase 1 makes the existing pieces usable. Phase 2 removes manual steps. Phase 3 is optional.

| # | change | size | why |
|---|---|---|---|
| 1 | Kubernetes guide: headless Service, never ClusterIP; TLS for pods; `public_urls` from `POD_IP`; the `--targets-cmd` recipe with RBAC; `store_dir` on a StatefulSet PVC vs `store_fetch`; `convergence: :converge`; probes; policy first. Fix `deploy-shapes.md` and the Argo examples, and add a wait for the rollout before the PostSync push | S | the current advice gives a `401` |
| 2 | `--publish` on `push`/`deploy`/`rollback`: upload the envelope and an index on success, remove it on rollback; `Hotcode.Store.fetch_index/1` to read it at boot | M | the one gap that loses patches silently |
| 3 | `Hotcode.Plug.Health` for readiness and liveness probes | S | Kubernetes cannot ask Hotcode today |
| 4 | Runtime config from env (`HOTCODE_BIND`, keys, TLS, public URL, metadata); `expected_nodes` as `{m, f, a}` | S | less hand-written `runtime.exs` per pod |
| 5 | `examples/kubernetes/` plus a `kind` job in CI: patch, delete a pod, check it comes back patched | M | the manifests are untested today |
| 6 | Pod annotations or Kubernetes Events with the live release | M | `kubectl` and Argo show which code runs |
| 7 | `mix hotcode.releases` to write the `releases:` file at image build | S | baking patches into the next image is the long-term answer |
| 8 | Later: `--targets-k8s SELECTOR`; a Helm chart; a `HotPatch` resource and an operator (Bonny) with spec/status per pod | L | only once 1-5 are in use |

## 5. Open questions

- Should `--publish` support S3 natively? It would need SigV4 signing, which is doable without an SDK. Or should it only write a directory (a mounted volume), with an `{m, f, a}` hook for other stores?
- On rollback, should the index record a revocation (append-only), or should the envelope be deleted? Append-only is safer for audit, but the fetcher must then honour revocations.
- Should the node annotate its own Pod? That needs RBAC on the app's service account, which some security reviews will resist. Events from the deploy Job avoid giving the app that permission.
- Is `kind` in CI worth its run time, or is a nightly job enough?

## Sources

- [S1] FlyDeploy docs, "Startup Reapply Process", "How It Works Internally": https://hexdocs.pm/fly_deploy/FlyDeploy.html (fetched 2026-12-05, v0.4.3)
- [S2] libcluster `Cluster.Strategy.Kubernetes.DNSSRV`: https://hexdocs.pm/libcluster/Cluster.Strategy.Kubernetes.DNSSRV.html
- [S3] libcluster `Cluster.Strategy.Kubernetes`: https://hexdocs.pm/libcluster/Cluster.Strategy.Kubernetes.html
- [S4] "How to connect nodes in Kubernetes before application startup" (`publishNotReadyAddresses`): https://elixirforum.com/t/how-to-connect-nodes-in-kubernetes-before-application-startup/65877
- [S5] OpenKruise CloneSet in-place update: https://openkruise.website.cncfstack.com/docs/user-manuals/cloneset ; KruiseGame hot update: https://openkruise.cncfstack.com/kruisegame/user-manuals/hot-update ; https://www.alibabacloud.com/blog/explaining-in-place-pod-updates-in-a-kubernetes-cluster_597133
- [S6] Argo CD diffing customization (`ignoreDifferences`): https://argo-cd.readthedocs.io/en/latest/user-guide/diffing/
- [S7] Kubernetes v1.35 in-place pod resize GA: https://kubernetes.io/blog/2025/12/19/kubernetes-v1-35-in-place-pod-resize-ga/
- [S8] Tilt live_update: https://docs.tilt.dev/live_update_reference.html
- [S9] Distillery upgrades and downgrades: https://hexdocs.pm/distillery/1.5.0/upgrades-and-downgrades.html ; Gigalixir: https://www.gigalixir.com/docs/modify-app/distillery
- [S10] Bonny, Kubernetes operators in Elixir: https://github.com/coryodaniel/bonny

Sources S2 to S10 were seen through search results in this session and not read in full, except
where a point is tagged **[V]**.
