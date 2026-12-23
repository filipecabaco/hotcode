# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project aims to follow
[Semantic Versioning](https://semver.org/) once it reaches 1.0.

## [Unreleased]

## [0.4.0] - 2026-12-23

### Fixed

- A pod that started more than 15 minutes after a hot deploy could never catch up: the patch had
  expired. A node now catches up with a patch that a peer runs, whatever its expiry; every other check
  stays. `convergence: [expired: :refuse]` keeps the old behaviour.
- A pod whose image already contains the hot-deployed code tried to pull it anyway and never turned
  Ready, unless the image declared it. It now compares its code with its peers'. An image with newer
  code than the patch must still declare `releases:`.
- A node that missed a patch could get a later one and then look up to date, with old code. A roll is
  refused when its targets do not run the same patched code (`:nodes_differ`; `--allow-uneven`), and
  a node in that state is reported and not ready.
- When the node running a roll died in the middle of it, the others waited up to 15 minutes before
  they did anything about it. They notice at once.
- A node that joined during a roll that then failed could keep the release, and give it back to the
  others. It waits for the roll to end, and a failed roll is undone there too.
- "Nothing to deploy" was decided by asking one node. If another one lacks a patch, the command names
  it and exits 4.
- `mix hotcode.rollback` exited 4 ("nothing changed") when only some nodes refused. It exits 5.

### Added

- `--forward-only` on `deploy` and `build`: refuses unless the commit the node runs is an ancestor of
  `HEAD`, so an older pipeline job that runs late cannot put older code back. `config :hotcode,
  commit:` names the image's commit.
- A deploy to a `k8s://` workload is refused while it rolls out another image (`--during-rollout`).
- `mix hotcode.gen.k8s`: several trusted keys, an audience per environment, the image's commit and
  releases, a health check, and `--service-account`.
- Guide: [hot deploys in a pipeline](docs/guides/containers.md#in-a-pipeline), beside the one that
  builds images.

### Changed

- The release is recorded in the ConfigMap `NAME-hotcode-release`, no longer in annotations on the
  workload. The deployer's Role had to be allowed to patch the workload for that, which let a
  deployer run any image. **Update the Role** (see the guide), then remove the old annotations:
  `kubectl annotate statefulset/NAME hotcode.dev/version- hotcode.dev/at-`.

## [0.3.0] - 2026-12-23

### Added

- A dependency added to `mix.exs`, and the new ones it brings, are found by the build: it lists them
  and asks whether to add and start them. `--sync-deps` answers yes for CI. `--add-app` still adds only
  what you name.
- A dependency taken out of `mix.exs` is removed from the running nodes, with what only it needed:
  stopped, unloaded and purged once the new code is live (`Hotcode.RemovedApps`). One that is still
  used is kept and the deploy says why; a removal never fails a deploy. A rollback starts it again.
- `config :hotcode, sync_deps: :signed`: one setting that lets signed patches add and remove
  dependencies, instead of naming each in `allow_new_apps` and `allowed_prefixes` beforehand. Off by
  default.
- `mix hotcode.status` lists the dependencies patches added, removed and kept.
- The build says when a dependency is missing only because of `MIX_ENV`.

### Fixed

- `mix hotcode.status` cut its output after 15 items and could hide the last nodes of a cluster.

## [0.2.1] - 2026-12-22

### Added

- The build says when the node still runs a dependency you removed: no patch unloads it.
- Guides: [TCP servers and clients](docs/guides/tcp.md), and one place that explains how
  dependencies are upgraded, added and removed ([How it works](docs/guides/how-it-works.md#dependencies)).

### Fixed

- `--add-app` with an application that is not in the build (an OTP one, or a misspelled name)
  claimed to have added it. It is refused now.
- `--add-app` with an application that no other one lists as required shipped its modules without
  starting it.
- A git or path dependency whose code changes under the same version ships whole or the build is
  refused, as for a version change.
- A swapped process that connects in `init/1` no longer leaves its second TCP connection open.

## [0.2.0] - 2026-12-22

Upgrading Hotcode itself needs a normal release, as always.

### Added

- Dependencies ship whole or the build is refused (`Hotcode.Dependencies`): a new application
  the running ones need, or a version change whose modules are only partly inside
  `allowed_prefixes`, stops `mix hotcode.build` and `deploy`. Before, a new application's
  modules were left out without a word. `--keep-dep APP` leaves one out on purpose.
- A patch can add a new application and start its supervision tree: `--add-app APP`, named in the
  signed statement and allowed by each node's `config :hotcode, allow_new_apps: [...]`. A rollback
  stops and removes it. No `priv/`, NIFs or `@on_load`. Every node needs 0.2.0: 0.1.0 would load
  the modules without starting the application.

### Fixed

- A rollback removes the stored file of the patch it undoes, not the newest one. When that patch
  had not been written (a full disk), an earlier, still live patch was deleted and lost at the
  next restart.
- A patch from `store_fetch` that is older than one in `store_dir` no longer breaks the next boot
  without the fetch source: it was refused as out of order, together with the files after it.

## [0.1.0] - 2026-12-10

The first release. Hotcode deploys changed modules to a running Elixir application and keeps its
processes, their state and their open sockets. It is experimental and has not run against a
production fleet.

It needs Elixir 1.17 or later and OTP 26 to 29.

### Deploying

- `mix hotcode.deploy` compares your build with what a live node runs, ships only the modules that
  changed, and loads them atomically while the affected processes are suspended.
- A failed deploy is undone. Missing or failing migration steps are found by running them on copies
  before anything loads, wherever that is possible.
- `--dry-run` reports what would change and what is risky: NIFs, closures kept in state, removed
  functions, major dependency bumps and more.
- `mix hotcode.rollback` goes back one release and downgrades the state.
- Patches are saved on the node and applied again after a restart.

### Migrating state

- A struct that gains or loses fields is rebuilt in every process that holds it, including
  Phoenix channels and LiveViews.
- `Hotcode.Versioned` migrates state that changes meaning, one `upgrade/2` and `downgrade/2` step
  per version. A hand-written `code_change/3` works too.
- `Hotcode.Table` does the same for ETS rows, and keeps the table when its owner is replaced.

### Replacing processes

- `Hotcode.Swap` replaces a process and hands its state, TCP and UDP sockets and waiting messages to
  the new one. `Hotcode.UDP.open/2` lets a UDP server on a fixed port be replaced.
- Children added to, removed from or changed in a supervisor are reconciled after the deploy.
- `Hotcode.AppSwap` restarts one application inside the VM, for changes that loading code cannot
  apply. Both the signers and the node's operator have to allow it.

### Security

- A node holds public keys only, and refuses every deploy until it is configured.
- A patch needs signatures from `threshold` trusted Ed25519 keys. They cover its contents, the
  environment, an expiry (15 minutes by default) and the code it replaces, and each patch is
  accepted once. Rollbacks are signed too.
- `allowed_prefixes` limits which modules a patch may replace. OTP, Elixir and Hotcode itself are
  always refused.
- Deploys go over HTTPS with every request signed, or over Erlang distribution.
- There is an audit log, a kill switch, and a lockout after repeated refused patches.

### Clusters

- A roll runs a dry run on every node, then upgrades one node at a time with a health check after
  each. A failed check undoes the nodes already done.
- Nodes report when a cluster is left on two releases. They can also be configured to catch up from
  each other, or to undo a release the cluster did not follow by a signed deadline.
- For large clusters, `convergence: [mode: :spread]` deploys to a few canaries and lets the other
  nodes pull the release from each other. The signed policy caps how many upgrade at once and how
  many failures stop it.
- `hotcode push --targets` deploys to a fleet of nodes that are not an Erlang cluster.
- `--requires` orders releases, and `Hotcode.Cluster.applied?/1` holds back a new message format
  until every node can read it.

### CI and containers

- The stand-alone `hotcode` command signs, pushes, inspects and rolls back without your project. The
  commands have `--json` output and documented exit codes, and a CI image recipe is included.
- `mix hotcode.manifest` lets a patch be built without a route to production.
- `k8s://` and `ssh://` targets open their own tunnel. `Hotcode.Probes` keeps a pod out of the load
  balancer until it runs its cluster's release, and `mix hotcode.gen.k8s` writes the manifests.

### Development tools

- `use Hotcode.Test` deploys the next version of a module inside a test and checks that processes,
  state and tables survive it, forward and back.
- `mix hotcode.check` runs seventeen Credo rules for code that breaks under hot deploys.
- `mix igniter.install hotcode` writes most of the configuration.
- `skills/hotcode/` is a skill for coding agents, with a read-only script that audits a project.
- `examples/pulse` is a three-node Phoenix cluster, and `examples/k8s` runs on local Kubernetes.

### Known limits

- Upgrading OTP, Elixir or Hotcode itself needs a restart.
- An anonymous function kept in state, ETS or a message fails with `:badfun` after the second deploy
  that replaces its module. The dry run finds only some of them.
- Plain ETS tables, `Agent`, `Task` and plain `spawn` loops are not migrated.
- Patches carry `.beam` files only: `priv/`, assets and database migrations need a release.
- TLS, DTLS and QUIC connections cannot be handed to a replacement process.
- Changing a message format between nodes takes three releases.
- Spreading a release over a large cluster has been tested in a simulation of 200 nodes, and not on
  a real cluster of that size.
- Leave `allow_app_restart` empty until you have tried an in-place restart on your own application.
- A holder of the Erlang cookie, or of a trusted signer's machine, can bypass the protections above.

The full list is in [Limits](docs/guides/limits.md).
