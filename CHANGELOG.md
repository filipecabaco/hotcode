# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project aims to follow
[Semantic Versioning](https://semver.org/) once it reaches 1.0.

## [Unreleased]

First public version, released under the MIT license. Experimental: not yet published to Hex
and not yet run against a production fleet.

### Added

- **Deploying.** `mix hotcode.build`, `sign`, `push`, `deploy`, `rollback` and `status`:
  build the smallest patch against what a live node runs, sign it, and apply it atomically
  with processes suspended around the switch, state migrated and everything undone on
  failure.
- **Authorization.** Default-deny nodes that hold only Ed25519 public keys. Signed envelopes
  bind the patch hash, audience, expiry, a replay counter equal to the issue time, the code
  the patch replaces and the `force` / `restart_apps` flags. `threshold` signers, a module
  policy (`allowed_prefixes`, never OTP, the standard library or Hotcode), signed rollback,
  a kill switch, a failure lockout and an audit log.
- **HTTP endpoint** where every request is signed over a stateless single-use challenge
  issued by the node, verified before any body byte is read. TLS required off loopback.
- **State migration.** Automatic migration of changed structs; `Hotcode.Versioned` for
  changes of meaning; support for hand-written `code_change/3`; downgrade on rollback.
- **Restart-free replacement.** `Hotcode.Holder`, `Handoff` and `Swap` move a process's state
  and open sockets to its replacement; supervision-tree changes are applied in place;
  `Hotcode.AppSwap` restarts one application (not the node) for `Application.start/2`,
  `@on_load` and NIF changes, behind a signed request and an operator opt-in.
- **Persistence.** Patches survive restarts: stored as signed envelopes, re-verified and
  replayed at boot, with a revoked set for rolled-back patches.
- **Clusters.** Node-by-node rollout with a health gate and automatic undo.
- **Extension points.** `Hotcode.Hook` callbacks, telemetry events, `health_check`.
- **Dependency bumps.** Semver classification of every application version change
  (`Hotcode.Semver`): patch and minor bumps are reported; a major bump, a `0.x` minor bump, a
  downgrade or a non-semver version is blocked unless the signers accept it
  (`--accept-major APP`, part of the signed statement). The node tracks the deployed version of
  each application, since a running application's `.app` file cannot change.
- **New NIF / `@on_load` modules** are a warning, not a block: they are loaded first, before the
  atomic batch, and unloaded again if the batch fails. This is how a Rustler NIF is upgraded
  (a new module beside the old one, behind a facade); only *replacing* a loaded one is blocked.
- **Struct migration reaches every process that holds the struct**, not only those of changed
  modules: processes running code under `allowed_prefixes` are found by inspecting their state
  (this is what makes LiveViews and dependency-struct holders work without configuration).
- Examples (`examples/`), guides (`docs/guides/`), and a test suite of 169 tests, including real
  `:peer` nodes, TLS, live sockets, fault injection and 7 end-to-end tests that drive real OS
  processes and the real mix tasks. `examples/live_edge` runs Phoenix LiveView, Ecto/Postgres and
  Rust NIFs under 24 live connections and an external observer.

### Fixed (found by the `ten_versions` observer example)

- A module that an earlier patch added is now attributed to its application on the node, so a
  later patch can remove it. Patches carry the owner of every module they ship and the node
  remembers it (and restores it on rollback). Previously such a removal was silently skipped.

- Hotcode's own HTTP endpoint processes are never deploy targets. With
  `carriers: [Bandit.DelegatingHandler]` (needed to migrate WebSocket state held by Bandit), the
  process serving the deploy request itself was matched; it is blocked waiting for the loader, so
  the loader's `:sys.suspend` timed out and the deploy aborted. Found by the `live_edge` example.

### Security

Three independent adversarial reviews, two by Opus. Findings that were fixed before this
release include: a second signer who could be tricked into signing a statement for different
code than the one inspected; anonymous clients able to make a node buffer large bodies or
evict operators' challenges; a rolled-back patch returning from the store at the next boot;
a rollback that made the next boot forget older patches; an unbounded replay counter that one
dishonest signer could use to block all later deploys; and several paths in the in-place
application restart that left an application stopped or a socket closed. Each has a
regression test that fails without the fix. See [SECURITY.md](SECURITY.md).

### Known limits

See the [README](README.md#limits). In particular: leave `allow_app_restart` empty until
in-place restarts have been tried against your real application tree.
