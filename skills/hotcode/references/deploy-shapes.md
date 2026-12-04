# Deployment shapes

How Hotcode fits each way an Elixir release is run, what config it needs, and where it stops.
The examples are drawn from real projects that were assessed for adoption, described generically.

Four questions decide every shape. Ask the human each one; do not guess.

1. **Transport.** How will the deploy command reach the node? HTTPS to `server:` (port 4747 by
   default, TLS required off loopback), loopback HTTP through an SSH or `fly proxy` tunnel, or
   Erlang distribution (needs the cookie: full trust).
2. **Keys.** Who signs, where private keys live (laptops, the CI secret store; never a server), and
   where the nodes read the public keys from (env or secret read in `config/runtime.exs`).
3. **store_dir.** Is there a disk that survives a restart of this node? Without one, a restarted
   node boots the image's code and silently drops every hot patch.
4. **Fleet.** One node, independent nodes, or nodes connected by Erlang distribution? Hotcode's
   roll, convergence, deadman and spread need distribution between the nodes.

## Fit table

| shape | verdict | what works | what is missing or must be decided |
|---|---|---|---|
| Mix release on a VM, systemd (tarball + symlink) | good | everything per node; roll and spread if the nodes are clustered | `store_dir` outside the release dir (systemd `StateDirectory=`); a symlink rollback onto an older tarball leaves stored patches built against another base: wipe `store_dir` on a full redeploy or declare `releases:` |
| Mix release in Docker on ECS/Fargate | fair | HTTPS deploys per task | Fargate disks are ephemeral (EFS or accept losing patches on task restart); a network path from CI to the task (VPN, Tailscale, a tunnel); no distribution between tasks means no roll: CI loops over tasks |
| Mix release on Kubernetes | fair | HTTPS through a ClusterIP service and `kubectl port-forward` or Tailscale; roll and spread when pods are clustered (libcluster) | `store_dir` on a PersistentVolume (StatefulSet) or accept that a restarted pod comes back on the image; immutable-image policy may forbid it: ask |
| Mix release on Fly.io, always on, with a volume | good | HTTPS on 4747 over the private network (`fly proxy`, WireGuard) or Tailscale; `store_dir` on the volume | a second port means a `[[services]]` entry or private-only access; Fly's private network is IPv6 (`server: [ip: {0, 0, 0, 0, 0, 0, 0, 0}]`, not covered by Hotcode's tests) |
| Fly.io or any platform that scales to zero (`auto_stop_machines`, `min_machines_running = 0`) | poor | patches apply while the machine runs | a stopped machine restarts from the image: patches are lost unless `store_dir` is on a volume; usually not worth it |
| Serverless, ephemeral disk, immutable image as policy | not a fit | nothing durable | say so and stop, unless the human accepts "a patch lives until the next image" |
| Desktop app (Tauri sidecar, Burrito, ampoule single binary) | not a fit | nothing | no operator to push to a user's machine; no pull flow in Hotcode; packed runtimes untested |
| CLI, escript, Mix task, library | not a fit | nothing | no long-running node |
| One node | good | `mix hotcode.deploy TARGET`, `--dry-run`, `rollback` | nothing extra |
| Independent nodes (no distribution) | fair | the same envelope pushed to each node by CI, one at a time | no built-in fan-out, no automatic undo of nodes already done, no `applied?/1` gate: the pipeline must loop, check, and roll back by hand |
| Erlang cluster, one region, up to tens of nodes | good | serial roll with a health check after each node and automatic undo; `convergence: [mode: :report or :converge]`; deadman with `:auto` | messages between nodes must work across two releases |
| Erlang cluster across regions, hundreds of nodes | good, more setup | canaries then `mode: :spread` with a signed rollout policy, per region caps, `members_backend: :syn` | the mixed-version window lasts the whole spread; envelope TTL must cover it |

## Mix release + systemd on VMs

A browser-automation control plane and a script-runner service were both shaped like this:
tarballs built in Docker, shipped over SSH, `bin/app start` under systemd, `Restart=always`.

* `store_dir: "/var/lib/my_app/hotcode"`, created by `StateDirectory=my_app` (owner = service
  user, mode `0700`). Never inside `/opt/my_app/current`: a redeploy replaces it.
* Transport options:
  * `server: [port: 4747]` on loopback (the default `ip`), reached with
    `ssh -L 4747:127.0.0.1:4747 host` from the machine that deploys. Plain HTTP is allowed on
    loopback, so no certificate is needed. No firewall change.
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

An internal Phoenix LiveView tool ran as one Fargate task per region behind a Cloudflare tunnel,
with no distribution between regions.

* The node needs a second listener for Hotcode. The app may stay on Cowboy; Hotcode's endpoint
  needs `{:plug, "~> 1.20"}` and `{:bandit, "~> 1.12"}` in the deps.
* Reachability is the hard part. Options: bind loopback and add an ingress rule to an existing
  tunnel sidecar that forwards to `127.0.0.1:4747` (plain HTTP stays on loopback); a self-hosted
  CI runner inside the VPC; Tailscale. Ask which the team already runs.
* Ephemeral disk: a task replaced by ECS (deploy, OOM, health failure) comes back on the image.
  Either mount EFS for `store_dir`, or adopt the rule "every hot patch is merged to main and the
  next image contains it", and declare those releases in the image (`releases:`).
* Several `MIX_ENV` images (staging and prod built separately): a patch must be built with the
  target's `MIX_ENV` and signed for its `audience`. "Tested on staging" means the same source, not
  the same beams.

## Kubernetes

A Phoenix JSON API with a Rustler NIF ran as a Deployment (StatefulSet when clustered).

* `store_dir` on a PersistentVolumeClaim (StatefulSet) or an `emptyDir` with the same caveat as
  Fargate. Ask whether the team's policy allows code to change outside the image at all: some
  teams write "hot upgrades are not supported" in their docs.
* Transport: a ClusterIP Service for port 4747, TLS from a Secret, reached with
  `kubectl port-forward` or Tailscale. Argo CD can run the deploy as a PostSync hook Job
  (`ci-recipes.md`).
* A NIF module that does not change is never shipped. Changing it is restart-only.

## Fly.io

A Francis SaaS ran two process groups from one image on Fly, no volume, no clustering. A blog and
a small LiveView app ran with `auto_stop_machines` and `min_machines_running = 0`.

* Always-on machines with a volume: `store_dir: "/data/hotcode"` on the mount, `server` on
  4747. Reach it with `fly proxy 4747:4747 -a APP` (WireGuard) or Tailscale. Do not publish it as a
  public service unless the human asks.
* Fly's private network is IPv6. `server: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, tls: ...]` binds the IPv6
  wildcard (`:gen_tcp` accepts an 8-tuple without extra flags on OTP 29); Hotcode's tests do not
  cover it. Check it once with `--dry-run`.
* Process groups with different secrets (an admin group without an encryption key): give each its
  own `audience`, or do not run the Hotcode server on the group that must not change. Machines
  started later boot the image, not the patched code.
* `release_command` migrations do not run on a hot deploy. Run migrations first (expand, then
  contract).
* Scale to zero: patches are lost when a machine stops, unless `store_dir` is on a volume. Usually
  stop here and say the fit is poor.

## Independent nodes behind a load balancer

Hotcode has no fan-out command. The pipeline does it:

1. `mix hotcode.build https://node-1:4747 --out patch.hcp --key env:HOTCODE_KEY` against one node
   (all nodes must run the same release: the patch is bound to the code it replaces).
2. `hotcode sign` (twice for `threshold: 2`).
3. For each node, in order, canary first:
   `hotcode push patch.hcp https://node-N:4747 --key env:HOTCODE_KEY --json`; stop on any exit
   code other than 0; check `hotcode status https://node-N:4747 --key ... --json`.
4. On a failure, `hotcode rollback` each node already done, newest first.

The envelope's TTL (15 minutes by default) bounds the loop: use `--ttl-minutes` at build time.
The same signed envelope is accepted once by each node (each node keeps its own replay counter).
`Hotcode.Cluster.applied?/1` needs distribution: without it, deploy readers everywhere before any
writer, or gate on a capability your nodes already exchange.

## Erlang clusters

* Up to tens of nodes in one region: `mix hotcode.deploy TARGET` rolls node by node, preflight
  on every node first, health check after each, undo on failure. One roll at a time
  (`:roll_in_progress`). Add `expected_nodes` so a partition closes the `applied?/1` gate.
* Keep the cluster from drifting: `convergence: [mode: :converge]` (needs `store_dir` on the
  sources); `:auto` adds the deadman for releases signed with `--auto-rollback-after`.
* Large or multi-region: `convergence: [mode: :spread]` on every node, the same
  `members_backend` everywhere (`:syn` needs `{:syn, "~> 3.3"}`), `region:` as a string or MFA,
  `canary: true` on chosen nodes, a `canary_check`. The signers add `--rollout-*` flags; the
  operator pushes to the canaries only (`hotcode push r.hcp TARGET --canary 2`) and waits
  (`hotcode wait`). Size `--ttl-minutes` to the canary deadline plus the spread. Verify that every
  module named in your config exists (`region:` and `canary_check:` MFAs).
* A multi-region Phoenix service with libcluster, `:syn` and `gen_rpc` is the target shape for
  spread. Its data plane (`gen_rpc`, `:erpc`) carries MFA calls between releases: list them and
  plan expand/contract.

## Desktop, CLI and libraries

Desktop sidecars (Tauri, Burrito, ampoule) update by replacing the bundle. There is no operator
endpoint on a user's machine, and Hotcode has no client-side pull flow. `Hotcode.Loader.deploy_binary/2`
exists, but an app that fetches and applies its own patches is not documented or tested. Say "not
a fit" and stop. The same for escripts, CLIs that halt in `start/2`, Mix tasks and libraries.
