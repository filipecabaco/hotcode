# Features and support

Everything Hotcode does, with the guide that explains each item.

## Changes applied to a running node

| change | how | guide |
|---|---|---|
| module code | changed beams load atomically; processes running them are suspended around the switch | [How it works](how-it-works.md) |
| a `defstruct` gains or loses fields | `Hotcode.StructMigrator` rebuilds the struct in every live process that holds it, and back on rollback | [State migration](state-migration.md) |
| state that changes meaning | `use Hotcode.Versioned, vsn: N` with one `upgrade/2` and one `downgrade/2` per version step; a hand-written `code_change/3` also works | [State migration](state-migration.md) |
| ETS rows | `use Hotcode.Table, vsn: N` rewrites rows through `upgrade/2` steps, and the table survives its owner being replaced | [ETS tables](state-migration.md#ets-tables) |
| behaviours hosted by a library (GenStage, `gen_event`) | list the host in `hosts:` | [Hosted behaviours](state-migration.md#behaviours-hosted-by-a-library) |
| supervisor children added, removed or changed | reconciled in place after the deploy; `retain_state:` keeps a changed child's state | [Supervision](restart-free.md#supervision-reconciliation) |
| a process that has to be replaced | `Hotcode.Swap.child/3` passes its state and sockets through `Hotcode.Holder` and re-sends its waiting mailbox; `Hotcode.Swap.swapping?/0` tells `terminate/2` not to close them | [Restart-free replacement](restart-free.md) |
| a TCP server or client | connections stay open, and move with the state when their process is replaced; a listening socket is bound again | [TCP](tcp.md) |
| a UDP server on a fixed port, or an HTTP/3 server | `Hotcode.UDP.open/2` gives a replacement the socket it takes over; HTTP/3 connections stay open across deploys | [UDP and HTTP/3](udp.md) |
| `Application.start/2`, or a replaced `@on_load` or NIF module | `Hotcode.AppSwap` restarts that one application inside the VM, when the signers ask for it and the operator allows it | [In-place restart](restart-free.md#in-place-application-restart) |
| a new NIF version | a new module beside the old one; the facade switches in the atomic load | [NIFs](restart-free.md#nifs-ship-a-new-module-beside-the-old-one) |
| a dependency bump | shipped like your own code and classified by semver; a major bump needs the signers' `--accept-major` | [Dependency bumps](operations.md#dependency-bumps) |
| a new dependency, with its supervision tree | added and started in the running VM, found from `mix.exs`, when you and the signers agree and the operator allows it; no `priv/` or NIFs | [Adding an application](operations.md#adding-an-application) |
| a node restart | stored patches are re-verified and re-applied at boot | [After a restart](how-it-works.md#after-a-restart) |

## Safety

| feature | guide |
|---|---|
| Ed25519-signed envelopes; the node holds public keys only and refuses every deploy until `trusted_keys`, `audience` and `allowed_prefixes` are set | [Security](security.md) |
| `threshold: N` distinct signers for a deploy or a rollback | [In practice](security.md#in-practice) |
| a signature binds the patch hash, `audience`, a 15-minute expiry, a replay counter, the `base` code it replaces, and the `force`, `restart_apps`, `accept_major`, `requires` and `auto_rollback` fields | [What a signature binds](security.md#what-a-signature-binds) |
| `allowed_prefixes` limits which modules a patch may touch; OTP, the Elixir standard library and Hotcode are always refused | [Module policy](security.md#the-module-policy-limits-the-blast-radius) |
| a kill switch (`Hotcode.lock/0`) and a failure lockout (five refused envelopes in a minute lock deploys for five minutes) | [Brakes](security.md#brakes) |
| a dry run (`--dry-run`) and analyzer findings (`:otp_mismatch`, `:nif`, `:on_load`, `:major_bump`, `:removed_exports`, `:build_env`, `:closure_in_state`, `:cross_node_contract` and others) that block or warn before anything loads | [Analyzer findings](troubleshooting.md#analyzer-findings) |
| `mix hotcode.sign` shows what a signature authorizes, and refuses an envelope whose statement does not match its code | [Signing](security.md#signing-is-informed-consent) |
| rollback is signed like a deploy and names the release it undoes; it is refused where another release is on top | [Rollback](how-it-works.md#rollback) |
| a failure at any step reverts the node; if the revert cannot complete, the node locks itself | [When something fails](how-it-works.md#when-something-fails) |
| `Hotcode.Hook`: `before_deploy/1` can veto a deploy; `after_deploy/1`, `after_rollback/1` and `after_app_restart/1` are notified | [Hooks](operations.md#hooks) |

## Clusters

| feature | guide |
|---|---|
| a roll deploys node by node with a health check after each, and undoes the nodes already done on failure | [What a roll does](clusters.md#what-a-roll-does) |
| every node runs a dry run before any node changes | [What a roll does](clusters.md#what-a-roll-does) |
| one roll at a time, under a cluster-wide lock | [What a roll does](clusters.md#what-a-roll-does) |
| mixed versions: `--requires` (signed) orders releases, `Hotcode.Cluster.applied?/1` gates a new message format, `expected_nodes` covers partitions, `releases:` declares what an image already contains | [Clusters](clusters.md) |
| convergence: every node tracks every node's release (`Hotcode.Cluster.members/0`); `:report` (the default) reports divergence, `:converge` lets a node that is behind pull signed envelopes from a peer | [Converging forward](clusters.md#converging-forward) |
| `:spread`: a release whose signed statement carries a rollout policy goes to a few canaries, and the other nodes pull it from each other, a capped share at a time | [Rolling out to a large cluster](epidemic-rollout.md) |
| `:auto` adds a deadman: a release whose signed statement carries `auto_rollback` is undone cluster-wide if the cluster has not followed it by the deadline | [Deadman rollback](clusters.md#deadman-rollback) |
| a fleet of nodes that are not an Erlang cluster: `hotcode push --targets`, with canaries, health checks and undo | [Fleets](ci.md#a-fleet-that-is-not-an-erlang-cluster) |
| readiness: `plug Hotcode.Probes` (`/healthz`, `/readyz`, `Hotcode.ready?/0`); a node started from its image is not Ready until convergence caught it up, and a node whose image declares the head release is not behind it | [Catch up, and only then take traffic](containers.md#catch-up-and-only-then-take-traffic) |

## Delivery

| feature | guide |
|---|---|
| `mix hotcode.gen_key`, `manifest`, `build`, `sign`, `push`, `deploy`, `rollback`, `status`, `wait`, `promote`, `resume`, `describe` | [Commands](operations.md#commands) |
| a stand-alone `hotcode` escript (`describe`, `sign`, `push`, `rollback`, `status`, `wait`, `promote`, `resume`, `gen-key`) that runs without your project | [Deploying from CI](ci.md) |
| a CI toolchain image (`docker/Dockerfile`), one tag per OTP and Elixir pair | [The image](ci.md#the-image) |
| `--json` on the commands above, and exit codes 0 to 6 that say what changed | [Deploying from CI](ci.md) |
| two transports: signed HTTPS requests (needs `plug` and `bandit`) and Erlang distribution (needs the cookie) | [Transports](getting-started.md#transports) |
| `--key env:NAME` reads a private key from a CI secret; the node can be reached over Tailscale | [The key in a secret manager](ci.md#the-key-lives-in-the-secret-manager), [Tailscale](ci.md#tailscale) |
| GitHub Actions workflows (one signer, or CI plus a human signer) and an Argo Workflows template | [GitHub Actions](ci.md#github-actions), [Argo](ci.md#argo) |
| `--forward-only`: an older pipeline job that runs late cannot put older code back | [Exit codes](ci.md#exit-codes-and---json) |
| a hot deploy beside an image pipeline: when to use which, one lock, undo, alerts | [In a pipeline](containers.md#in-a-pipeline) |
| targets reached through a tunnel the command opens: `k8s://NAMESPACE/KIND/NAME` (`kubectl port-forward`), `ssh://`, `cmd:`, or a project's own; a ConfigMap records the release, and a deploy is refused while the workload rolls out another image | [Containers and Kubernetes](containers.md#reach-the-pods-targets) |
| `mix hotcode.gen.k8s`: StatefulSet, headless Service, NetworkPolicy, PodDisruptionBudget, deployer Role, `rel/env.sh.eex` | [Containers and Kubernetes](containers.md#start-from-the-generator) |

## Developer tooling

| feature | guide |
|---|---|
| seventeen Credo rules for hot-deploy mistakes (`@on_load`, NIFs, closures kept in state or in options, missing migration steps, local receive and accept loops, compile-time env, a `terminate` that closes a swapped socket and others) | [Credo rules](static-analysis.md) |
| `mix hotcode.check` runs them with no configuration; `mix hotcode.credo.install` adds them to `.credo.exs` | [Credo rules](static-analysis.md) |
| an Igniter installer: `mix igniter.install hotcode` (or `mix hotcode.install`) | [Getting started](getting-started.md) |
| `use Hotcode.Test`: build the next version in a test, deploy it under live processes, and assert the same pid, migrated state, rollback, a second deploy, ETS rows, no lost messages, and mixed-version `:peer` clusters | [Testing your hot deploys](testing.md) |

## Observability

| feature | guide |
|---|---|
| every deploy attempt, accepted or refused, goes to Logger, telemetry `[:hotcode, :audit]` and an append-only `audit.log` in `store_dir` | [Audit log](operations.md#audit-log) |
| telemetry `[:hotcode, :deploy]`, `[:hotcode, :rollback]` and cluster events (`[:hotcode, :cluster, :diverged]`, `:converged`, `:node_down`, `:cannot_converge`, `:converge_failed`, `:auto_rollback`), and `[:hotcode, :spread, ...]` | [Telemetry](operations.md#telemetry) |

## Requirements and compatibility

* Elixir 1.17 or later, OTP 26 to 29.
* CI tests eight pairs:

  | Elixir | OTP |
  |---|---|
  | 1.17 | 26, 27 |
  | 1.18 | 26, 27 |
  | 1.19 | 27, 28 |
  | 1.20 | 28, 29 |

* On Elixir 1.17, add `{:jason, "~> 1.4"}` to your deps (the `JSON` module arrived in 1.18).
* Optional dependencies: `plug` and `bandit` for the HTTP endpoint, `credo` for the rules,
  `igniter` for the installer, `stream_data` for the property form of `assert_roundtrip/3`, `syn` for
  `members_backend: :syn`.
* Build patches with the same OTP and Elixir as the running release. The node refuses another
  OTP and warns about another Elixir minor version.

## What it does not do

* Upgrade OTP, Elixir or Hotcode itself. Those need a restart.
* Replace a loaded NIF or `@on_load` module, or apply an `Application.start/2` change, unless
  that application may be restarted in place.
* Change an application's `.app` file or `priv/` in a dependency bump.
* Migrate plain `:ets.new/2` tables, `:persistent_term`, the process dictionary, `Agent`, `Task`
  or plain `spawn` loops.
* Keep stored closures working. An `fn` kept in state, ETS or a message fails with `:badfun`
  after the second deploy that replaces its module. The plan reports those it finds in the
  states of the processes a deploy touches (`:closure_in_state`).
* Translate messages between nodes on different releases. A message format change takes three
  releases (see [Clusters](clusters.md)).
* Protect against a holder of the Erlang cookie, a compromised signer's machine or a malicious
  patch its signers approved.

The details are in [Limits](limits.md).

## How it is tested

`mix test` runs more than 800 tests. About 40 of them are end to end and start real OS processes
(`--exclude e2e` skips them). The HTTP/3 one needs OTP 27. CI sets `HOTCODE_REQUIRE_CLUSTER=1`, which
makes the run fail when the cluster tests cannot start.

The suite covers connections that survive a deploy with no lost or duplicated bytes, migration
chains, failed migrations, supervision changes, a TCP connection that survives an application
restart, two applications where the second fails to start, signed rolls across real `:peer`
nodes, HTTP and TLS, the module policy, the lockout, and envelopes that are forged, replayed, expired,
under-signed or meant for another environment. Spreading a release over a large cluster is tested on
small `:peer` clusters and in a simulation of 200 nodes.

The end-to-end tests start a node with `mix run` and deploy a bumped dependency to it with the
real `mix hotcode.*` tasks over HTTP while a TCP client stays connected. They also cover a
stranger's key, a two-signer threshold and a patch that survives a node restart.

[`examples/pulse`](../../examples/README.md) runs the features together on three nodes, watched
by a checker in a separate OS process. [`examples/k8s`](../../examples/k8s/README.md) runs on local
Kubernetes. Neither is part of `mix test`.

What has been reviewed for security is in [SECURITY.md](../../SECURITY.md#what-has-been-reviewed).
