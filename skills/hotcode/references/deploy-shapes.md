# Deployment shapes

How Hotcode fits each way an Elixir release is run, what config it needs, and where it stops. Ask
the human the four questions of SKILL.md STEP 0 (transport, keys, `store_dir`, fleet) before you
use any of this; do not guess. Ways to reach a node:
`docs/guides/getting-started.md#reaching-the-node`.

## Fit table

| shape | verdict | what works | what is missing or must be decided |
|---|---|---|---|
| Mix release on a VM, systemd (tarball + symlink) | good | everything per node; roll and spread if the nodes are clustered | `store_dir` outside the release dir (systemd `StateDirectory=`); a symlink rollback onto an older tarball leaves stored patches built against another base: wipe `store_dir` on a full redeploy or declare `releases:` |
| Mix release in Docker on ECS/Fargate | fair | HTTPS deploys per task; `hotcode push --targets-cmd` over the running tasks (canary, health checks, undo) | Fargate disks are ephemeral (EFS, `store_fetch` from a bucket, or accept losing patches on task restart); a network path from CI to the task (VPN, Tailscale, a tunnel) |
| Mix release on Kubernetes | good when clustered | `k8s://NS/statefulset/APP` targets (`kubectl port-forward` to a loopback endpoint); roll and spread; new pods catch up before they are Ready | `store_dir` on a PVC or an `emptyDir`; baking; immutable-image policy may forbid it: ask. See `kubernetes.md` |
| Mix release on Fly.io, always on, with a volume | good | HTTPS on 4747 over the private network (`fly proxy`, WireGuard) or Tailscale; `store_dir` on the volume | a second port means a `[[services]]` entry or private-only access; Fly's private network is IPv6 (`server: [ip: {0, 0, 0, 0, 0, 0, 0, 0}]`, not covered by Hotcode's tests) |
| Fly.io or any platform that scales to zero (`auto_stop_machines`, `min_machines_running = 0`) | poor | patches apply while the machine runs | a stopped machine restarts from the image: patches are lost unless `store_dir` is on a volume or `store_fetch` hands them back at boot; usually not worth it |
| Serverless, ephemeral disk, immutable image as policy | not a fit | nothing durable | say so and stop, unless the human accepts "a patch lives until the next image" |
| Desktop app (Tauri sidecar, Burrito, ampoule single binary) | not a fit | nothing | no operator to push to a user's machine; no pull flow in Hotcode; packed runtimes untested |
| CLI, escript, Mix task, library | not a fit | nothing | no long-running node |
| One node | good | `mix hotcode.deploy TARGET`, `--dry-run`, `rollback` | nothing extra |
| Independent nodes (no distribution) | good | `hotcode push patch.hcp --targets FILE`: survey, canary, soak, bounded parallelism, optional order by a metadata key, health checks, signed undo of the nodes done, resume | no `applied?/1` gate, no convergence or deadman between nodes |
| Erlang cluster, up to tens of nodes | good | serial roll with a health check after each node and automatic undo; `convergence: [mode: :report or :converge]`; deadman with `:auto` | messages between nodes must work across two releases |
| Erlang cluster, hundreds of nodes | good, more setup | canaries then `mode: :spread` with a signed rollout policy, optional per-group caps (`group_by` a node metadata key), `members_backend: :syn` | the mixed-version window lasts the whole spread; envelope TTL must cover it |

## Mix release + systemd on VMs

* `store_dir: "/var/lib/my_app/hotcode"`, created by `StateDirectory=my_app` (owner = service
  user, mode `0700`). Never inside `/opt/my_app/current`: a redeploy replaces it.
* Transport options:
  * `server: [port: 4747]` on loopback (the default `ip`), with `ssh://USER@HOST` as the deploy
    target: the command opens its own `ssh -L`. It runs in batch mode, so key authentication must
    work without a prompt. No certificate and no firewall change.
  * `server: [port: 4747, ip: {10, 0, 0, 5}, tls: [certfile: ..., keyfile: ...]]` on a private
    interface, reached over a VPN or Tailscale, with `--cacert ca.pem` on the client.
* Distribution may be off on standalone boxes (`RELEASE_DISTRIBUTION=none`). Then each box is
  deployed separately and Hotcode's roll does not apply.
* A full redeploy (new tarball) contains the hot patches already: the stored patches become no-ops
  or are discarded (`no_longer_fits_this_release`). A rollback by repointing the symlink to an
  older tarball needs care: if that tarball is exactly the code a stored patch was built against,
  the node re-applies the patch at boot and the rollback is silently undone. In that procedure,
  first undo the hot patches with `hotcode rollback` (newest first: a rolled-back patch is
  recorded as revoked and never replayed), then repoint the symlink.

## Mix release in Docker on ECS/Fargate

* The node needs a second listener for Hotcode. The app may stay on Cowboy; Hotcode's endpoint
  needs `{:plug, "~> 1.20"}` and `{:bandit, "~> 1.12"}` in the deps.
* Reachability is the hard part. Options: bind loopback and add an ingress rule to an existing
  tunnel sidecar that forwards to `127.0.0.1:4747` (plain HTTP stays on loopback); a self-hosted
  CI runner inside the VPC; Tailscale. Ask which the team already runs.
* Ephemeral disk: a task replaced by ECS (deploy, OOM, health failure) comes back on the image.
  Either mount EFS for `store_dir`, or upload every pushed envelope to a bucket and set
  `store_fetch` (the node re-verifies and re-applies them at boot), or adopt the rule "every hot
  patch is merged to main and the next image contains it", and declare those releases in the
  image (`releases:`). Guide: `docs/guides/operations.md#ephemeral-disks-and-immutable-images`.
* Fan-out over the tasks: `hotcode push patch.hcp --targets-cmd "<aws ecs list-tasks ...>"`
  from a runner inside the VPC (recipe in `docs/guides/ci.md#ecs-tasks`).
* Several `MIX_ENV` images (staging and prod built separately): build one patch per environment,
  with that environment's `MIX_ENV`, config, manifest and `audience`. The manifest records
  `MIX_ENV` and audience (`hotcode describe manifest.json`). A patch built with
  `MIX_ENV=staging` always gets a `:build_env` warning, which is expected there. A patch tested
  on staging has the same source as the production one but different beams. Recipe:
  `docs/guides/ci.md#several-environments-several-images`.

## Kubernetes

Clustered pods: follow `kubernetes.md`. Pods that are not clustered are independent nodes (below):
each needs an endpoint with TLS on its own address for the fleet push, and `store_fetch` from a
bucket if a replaced pod must come back with its patches.

## Fly.io

* Always-on machines with a volume: `store_dir: "/data/hotcode"` on the mount. Do not publish
  4747 as a public service unless the human asks.
* Fly's private network is IPv6: bind `server: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 4747, tls: ...]`.
  A loopback listener is not reachable there, and off loopback Hotcode needs TLS. From a runner on
  the private network (WireGuard) use `https://MACHINE_ID.vm.APP.internal:4747` with a certificate
  valid for that name (a private CA and `--cacert`). Or run `fly proxy 4747:4747 -a APP` and use
  `https://localhost:4747` with a certificate valid for `localhost`. Check it once with
  `--dry-run`.
* Process groups with different secrets (an admin group without an encryption key): give each its
  own `audience`, or do not run the Hotcode server on the group that must not change. Machines
  started later boot the image, not the patched code.
* `release_command` migrations do not run on a hot deploy. Run migrations first (expand, then
  contract).
* Scale to zero: patches are lost when a machine stops, unless `store_dir` is on a volume or
  `store_fetch` returns them at boot. Usually stop here and say the fit is poor.
* Machines without clustering: `hotcode push --targets` through one `fly proxy` per machine
  (recipe in `docs/guides/ci.md#fly-io-machines`).

## Independent nodes behind a load balancer

`hotcode push` takes a target list and does the fan-out:

1. Build once: `mix hotcode.build https://node-1:4747 --out patch.hcp --key env:HOTCODE_KEY`
   against one node, or `mix hotcode.build --manifest manifest.json --out patch.hcp` against the
   manifest saved with the release (all nodes must run the same release: the patch is bound to
   the code it replaces). `hotcode sign` (twice for `threshold: 2`).
2. `hotcode push patch.hcp --targets targets.txt --key env:HOTCODE_KEY --canary 1 --soak 5m
   --max-parallel 4 --health-url "https://{host}/healthz" --json`. `targets.txt` has one
   `https://host:4747 [key=value ...]` per line (free-form metadata). `--targets-cmd CMD` reads it
   from a command (ECS tasks, Fly machines), `--target URL` from the command line.
3. It surveys every node (status and dry run). A node already on the release is skipped, so a
   rerun resumes. It deploys the canaries, soaks, then does the rest (group by group with
   `--group-by`), and checks each node's status and the health URL. A canary failure, or more
   than `--max-failures` failures, halts the push and rolls back the nodes it changed with a
   rollback signed by the same keys (or `--rollback-file` for a pre-signed one when one key is
   below the threshold).
4. Exit 0: every node is on the release. 3 or 4: nothing changed anywhere. 5: read `targets` and
   `needs_attention` in the JSON.

The envelope's TTL (15 minutes by default) bounds the whole push: use `--ttl-minutes` at build
time. The same signed envelope is accepted once by each node (each node keeps its own replay
counter): after a halt that rolled nodes back, build a new patch. `Hotcode.Cluster.applied?/1`
needs distribution: without it, deploy readers everywhere before any writer, or gate on a
capability your nodes already exchange. Details: `docs/guides/ci.md#a-fleet-that-is-not-an-erlang-cluster`.

## Erlang clusters

* Up to tens of nodes: `mix hotcode.deploy TARGET` rolls node by node, preflight
  on every node first, health check after each, undo on failure. One roll at a time
  (`:roll_in_progress`). Add `expected_nodes` so a partition closes the `applied?/1` gate.
* Keep the cluster from drifting: `convergence: [mode: :converge]` (needs `store_dir` on the
  sources); `:auto` adds the deadman for releases signed with `--auto-rollback-after`.
* Large: `convergence: [mode: :spread]` on every node, the same
  `members_backend` everywhere (`:syn` needs `{:syn, "~> 3.3"}`), `metadata:` as a map or MFA
  (free-form labels; the policy may match canaries on them and group the spread by one key),
  `canary: true` on chosen nodes, a `canary_check`. The signers add `--rollout-*` flags; the
  operator pushes to the canaries only (`hotcode push r.hcp TARGET --canary 2`) and waits
  (`hotcode wait`). Size `--ttl-minutes` to the canary deadline plus the spread. Verify that every
  module named in your config exists (`metadata:` and `canary_check:` MFAs).
* `gen_rpc` and `:erpc` carry MFA calls between releases: list those calls and plan three releases
  (`hazards.md#cross_node`).

## Desktop, CLI and libraries

Desktop sidecars (Tauri, Burrito, ampoule) update by replacing the bundle. There is no operator
endpoint on a user's machine, and Hotcode has no client-side pull flow. Say "not a fit" and stop.
The same goes for escripts, CLIs that halt in `start/2`, Mix tasks and libraries.
