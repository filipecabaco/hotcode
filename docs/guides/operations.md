# Operations

Running Hotcode in production: configuration, commands, observability, clusters, and what to
do when something goes wrong.

## Configuration reference

All keys live under `config :hotcode`. Configure with `config/runtime.exs`. Required for any
deploy to be accepted: `trusted_keys`, `audience`, `allowed_prefixes`.

| key | default | meaning |
|---|---|---|
| `trusted_keys` | `[]` | Ed25519 **public** keys: base64 strings or `%{name: "alice", public: "..."}` |
| `audience` | none | environment name every signed statement must carry |
| `allowed_prefixes` | `[]` | module prefixes a patch may touch. `"MyApp"` matches `MyApp` and `MyApp.*`; a trailing `*` is a plain string prefix |
| `threshold` | `1` | distinct signers required for a deploy or a rollback |
| `store_dir` | none | persist patches, the replay counter, the revoked set and the audit log |
| `server` | none | `[port: 4747, ip: {127,0,0,1}, tls: [certfile: "...", keyfile: "..."]]` |
| `allow_app_restart` | `[]` | applications that may be restarted in place (the signers must also ask) |
| `retain_state` | `[]` | supervisor child ids whose state survives a spec change |
| `supervision` | `:auto` | `:report` reports child changes instead of applying them |
| `carriers` | `[]` | modules **outside** `allowed_prefixes` whose processes hold *your* structs and should be struct-migrated too (processes running your own code are found automatically) |
| `hosts` | `[]` | libraries that host your behaviour, so a deploy changing your module reaches their processes: `GenStage` and `:gen_event` (built in), `{Host, mod_key}`, `{Host, mod_key, state_key}` or `{Host, {M, F}}`. See [State migration](state-migration.md#behaviours-hosted-by-a-library) |
| `hooks` | `[]` | modules implementing `Hotcode.Hook` |
| `health_check` | none | `{module, function, args}` returning `:ok`/`true` or `{:error, _}`, run on each upgraded node |
| `settle` | `0` | ms to wait before the health check |
| `node_timeout` | `600_000` | ms to wait for one node during a rollout |
| `releases` | `[]` | releases this node's image already contains (built in, not hot-patched). They count as live for `--requires` and `Hotcode.Cluster.applied?/2`, next to the live hot patches. See [Clusters](clusters.md) |
| `expected_nodes` | `[]` | nodes the `applied?` gate must hear from; one that does not answer closes it |
| `cluster_cache_ms` | `1_000` | how long `Hotcode.Cluster.applied?/2` keeps an answer |
| `convergence` | `[mode: :report, after_ms: 60_000, interval_ms: 10_000, attempts: 3, backoff_ms: 5_000]` | the cluster-wide version table and its report: `mode: :off` disables it, `:report` reports and changes nothing, `:converge` also lets a reachable node that is behind pull the signed envelopes it lacks from a peer's `store_dir` and verify and deploy them itself ([Converging forward](clusters.md#converging-forward)); `after_ms` is how long a cluster may stay on two releases after a roll before it is reported (and before a lagging node pulls), `interval_ms` how often every node probes the others, `attempts` the pulls a node makes before it gives up and alerts, `backoff_ms` the wait between them (doubling). `:auto` does all of `:converge` and also runs the deadman: a release whose SIGNED statement carries `auto_rollback` (`--auto-rollback-after`) is undone on every node that has it when a reachable node has not caught up by the signed deadline, decided by one coordinator under the roll lock with a majority of the cluster visible ([Deadman rollback](clusters.md#deadman-rollback)); every node that should take part must run `:auto`, a node in another mode refuses the undo. `:spread` spreads a release whose signed statement carries a rollout policy from its canaries to every node ([Rolling out to a large cluster](epidemic-rollout.md)), and converges forward the others as `:converge` does |
| `members_backend` | `:local` | how the version table is kept: `:local` (announcements and a probe of every node) or `:syn` (a `:syn` scope; needs the `:syn` dependency). Every node of a cluster must use the same. See `Hotcode.Cluster.Members.Backend` |
| `syn_scope` | `:hotcode` | the `:syn` scope of `members_backend: :syn` |
| `region` | none | this node's region, a string or `{m, f, a}` (Realtime: `{Realtime.Nodes, :region, []}`); nodes without one share `"default"`. Used by the spread for its order and its cap |
| `canary` | `false` | `true`: picked first by `hotcode push --canary N` |
| `canary_check` | `Hotcode.Health.check/0` | `{m, f, a}` sampled on a canary every `sample_ms`: `:ok`/`true` good, `false`/`{:error, _}` bad, or a number from 0 to 1 |
| `spread` | `[sample_ms: 5_000, jitter_ms: 2_000, backoff_ms: 2_000, settle_ms: 0, tick_ms: 500, pull: true]` | `mode: :spread` timing: canary samples, the random wait before a pull, the wait after a busy source or a full cap (and between two pushes of one pusher), the wait before the health check after a pull, how often a node decides; `pull: false`: this node never fetches and asks to be pushed. See [Rolling out to a large cluster](epidemic-rollout.md) |
| `undo_concurrency` | `8` | holders the undo of a halted spread rolls back at the same time (the deadman's undo goes one node after the other) |
| `locked` | `false` | start with the kill switch engaged |
| `allow_core_overrides` | `[]` | core modules a signed patch may touch (almost never) |
| `insecure_http` | `false` | allow plain HTTP off loopback. Do not |
| `unsafe_allow_unsigned` | `false` | tests only. Logs an error at boot |

## Commands

| task | purpose |
|---|---|
| `mix hotcode.gen_key NAME` | create an Ed25519 key pair (private key `0600`, never overwritten) |
| `mix hotcode.build TARGET --out FILE` | diff your build against the live node and write an unsigned envelope. Options: `--restart-app APP` (repeatable), `--accept-major APP` (repeatable), `--requires VERSION` (repeatable), `--force`, `--ttl-minutes N`, `--version V`, `--auto-rollback-after D`, the `--rollout-*` flags and `--require-promote` ([Rolling out to a large cluster](epidemic-rollout.md#the-signed-policy)), `--cacert PEM`, `--json` |
| `mix hotcode.sign FILE --key K` | show what it authorizes, ask, add a signature. `--yes` skips the question |
| `mix hotcode.push FILE TARGET` | upload. `--dry-run` plans only; `--local` limits to the node that answers; `--canary N` / `--canary-region R` to the canaries of a release with a rollout policy |
| `mix hotcode.deploy TARGET --key K` | build, sign and push in one step, for single-signer setups |
| `mix hotcode.rollback TARGET --key K` | signed rollback. For a two-person rollback use `--out FILE`, `mix hotcode.sign`, then `--file FILE` |
| `mix hotcode.status TARGET --key K` | version, history and whether the node is accepting deploys. `--spread`: the spread of a release as that node sees the cluster |
| `mix hotcode.wait TARGET` | wait for a spread to finish (`--done`, default) or halt (`--halted`), `--timeout 30m`, `--interval 5s`: exit 0, 5 halted, 6 still going |
| `mix hotcode.resume TARGET --key K` | the signed resume of a HALTED spread (before its undo started); refused as `:undone` after it |
| `mix hotcode.promote TARGET --key K` | the signed promote of a release built with `--require-promote` (two signers: `--out`, `mix hotcode.sign`, `--file`) |
| `mix hotcode.describe FILE` | what an envelope authorizes (audience, versions, modules, patch sha256, signatures), without signing or sending |
| `mix hotcode.check` | the Hotcode Credo rules on your code, no configuration needed ([Credo rules](static-analysis.md)) |
| `mix hotcode.credo.install` | add the rules to your `.credo.exs` |
| `mix hotcode.install` | with Igniter (`mix igniter.install hotcode`): the node's configuration, Credo, the rules |

Every task that talks to a node takes `--json`, `--cacert PEM`, `--key FILE` or `env:NAME`, and
exits with a code that says what happened: see [Deploying from CI](ci.md). A stand-alone `hotcode`
command does `describe`, `sign`, `push`, `rollback`, `status`, `wait`, `promote`, `resume` and `gen-key`
without your project.

`TARGET` is `https://host:4747` (needs `--key` to sign the request) or a node name with
`--cookie`.

## Observability

### Audit log

`store_dir/audit.log` is append-only JSON lines. Each entry has `event`, `node`, `at` and
event-specific fields.

| event | meaning | alert? |
|---|---|---|
| `deployed` | a patch was applied; includes `signers` and the version | info |
| `rolled_back` | a patch was undone | info |
| `rollback_requested` | a rollback request arrived over HTTP | info |
| `rejected` | an envelope or stored patch was refused; `reason` says why | **yes**, in bulk |
| `lockout` | five rejections in a minute: deploys locked for five minutes | **yes** |
| `failed` | a deploy was accepted but failed (migration, load, ...) | **yes** |
| `deploy_crashed` | an exception mid-deploy; `code_restored` says if the old code is back | **yes** |
| `node_locked` | the node locked itself (incomplete undo, unrecoverable crash) | **page someone** |
| `persist_failed` | the code is live but could not be written to `store_dir` | **yes** |
| `app_restore_degraded` | an in-place restart lost a held socket | **yes** |

Unauthenticated HTTP noise is not written to the file (anyone could flood it); it is logged
and emitted as telemetry only.

### Telemetry

| event | measurements | metadata |
|---|---|---|
| `[:hotcode, :deploy]` | `duration_ms` | `version`, `result` (`:ok` or `:error`) |
| `[:hotcode, :rollback]` | `duration_ms` | `version`, `result` |
| `[:hotcode, :audit]` | none | everything in the audit entry |

Cluster convergence adds `[:hotcode, :cluster, :diverged]`, `:converged`, `:node_down`,
`:cannot_converge`, `:converge_failed` and `:auto_rollback`, described in
[Clusters](clusters.md#every-node-watches-the-cluster).

```elixir
# an exported function, not a closure: telemetry detaches a handler whose module a deploy replaced
:telemetry.attach("hotcode-alerts", [:hotcode, :audit], &MyApp.Alerts.handle/4, nil)

defmodule MyApp.Alerts do
  def handle(_event, _measurements, %{event: e} = meta, _config) do
    if e in [:rejected, :lockout, :node_locked], do: page(meta)
  end
end
```

## Hooks

`Hotcode.Hook` runs your code around a deploy, inside the loader (keep it quick):

```elixir
defmodule MyApp.HotHooks do
  @behaviour Hotcode.Hook

  @impl true
  def before_deploy(%{changed: changed}) do
    if MyApp.Billing in changed and MyApp.Billing.run_active?(),
      do: {:error, :billing_run_active},
      else: :ok
  end

  @impl true
  def after_deploy(_report), do: MyApp.Config.reload()
end

config :hotcode, hooks: [MyApp.HotHooks]
```

`before_deploy/1` may veto (`{:error, reason}`), and a `before_deploy/1` that *raises* vetoes
too (the safe reading). `after_deploy/1`, `after_rollback/1` and `after_app_restart/1` are
notifications: if one raises, it is ignored and the deploy stands.

`examples/pulse` configures one (`lib/pulse/hooks.ex`): its `before_deploy/1` vetoes every
deploy while a maintenance flag file exists (`{:error, :maintenance_window}`, v8 is refused that
way and deployed once the flag is gone), and its `after_deploy/1` and `after_rollback/1` log
what the deploy did to the supervision tree and which application was restarted, and announce
the move to the connected clients. Hooks also run when stored patches are re-applied at boot,
before your application has started: check that what a hook uses is running.

## Clusters

`mix hotcode.deploy` against any node rolls across that node and its peers that run Hotcode,
one at a time:

```
node 1: deploy ─▶ settle ─▶ health check ✓ ─▶ node 2: deploy ─▶ settle ─▶ health check ✗
                                                              ╰─▶ undo node 2 and node 1
```

* Configure `health_check` to something that proves the node is serving, not merely alive.
* `settle` gives new code time to take traffic before the check runs.
* A node whose call exceeds `node_timeout` is reported under `needs_attention` and is *not*
  rolled back blindly: it may still finish and commit. Check it by hand.
* Every node is asked for a dry run before any node is touched, so a patch one node would
  refuse never runs on the others, even briefly.
* One roll at a time: a roll started while another runs returns `reason: :roll_in_progress`
  at `stage: :plan` and touches nothing. Run it again once the first has returned.
* A failed roll undoes only the patch it applied. A node where another patch is on top by then
  is left alone and listed under `needs_attention`.
* During a rollout the cluster briefly runs two versions. Messages between nodes must be
  compatible across both, and a format change takes three releases (readers, then writers
  gated by `Hotcode.Cluster.applied?/1` and `--requires`, then cleanup). See
  [Clusters and mixed versions](clusters.md).
* `--local` deploys only to the node that answers, which works as a canary.
* For hundreds of nodes, let them spread the release themselves: `mode: :spread` and a signed
  rollout policy ([Rolling out to a large cluster](epidemic-rollout.md)).

## Dependency bumps

Bumping a dependency is an ordinary deploy: `mix deps.update`, `mix hotcode.deploy`. The build
diffs every application in `_build`, so the changed modules of the dependency are shipped
together with your own, and re-consolidated protocols travel with them. Three things decide
whether it is allowed:

1. **`allowed_prefixes`.** A dependency's modules are shipped only if their prefix is listed
   (`"Phoenix.LiveView"`, `"Jason"`). Otherwise they are reported as *not shipped* and the node
   keeps running the old ones. Listing a prefix is the operator saying "this dependency may be
   hot-loaded"; leave out anything you would rather restart for.
2. **Semantic versioning.** The patch records the version of every application it changes
   modules of (from the `.app` file), and the node classifies the change against what it runs
   (`Hotcode.Semver`):

   | change | example | result |
   |---|---|---|
   | patch | `1.4.3 -> 1.4.4` | allowed, reported |
   | minor | `1.4.4 -> 1.5.0` | allowed, reported |
   | pre-release | `1.5.0-rc.1 -> 1.5.0-rc.2` | allowed with a warning |
   | **major**, or `0.x` minor | `1.5.0 -> 2.0.0`, `0.4.9 -> 0.5.0` | **blocked** unless the signers accept it |
   | **downgrade** | `1.5.0 -> 1.4.2` | **blocked** unless the signers accept it |
   | not valid semver | `nightly` | **blocked** unless the signers accept it |

   Accepting is explicit and signed: `mix hotcode.deploy ... --accept-major jason`. It is part of
   the signed statement and shown by `mix hotcode.sign`, so a second signer sees it and a caller
   cannot add it later. Semver is the dependency author's promise, not proof: it decides
   *whether to ask*, it does not replace reading the changelog.
3. **Structs held in other processes.** If the bump changes a struct (yours or a dependency's),
   every process running code under `allowed_prefixes` that holds it in its state is migrated
   too, even though its own module did not change. They are found by looking at their state
   (nothing is suspended unless it holds the struct). Processes of code *outside*
   `allowed_prefixes` still need `carriers`.

What a bump **cannot** change: the `.app` file of a running application (`Application.spec/2`
keeps reporting the version the node booted with; Hotcode tracks the deployed version for the
next patch and reports it in the manifest), files in `priv/`, and anything an `@on_load` or NIF
does (see [NIFs](restart-free.md#nifs-ship-a-new-module-beside-the-old-one)). A rolling restart
brings the node onto the new `mix.lock` for real.

`examples/pulse` (v6) bumps `phoenix` and `jason` under 16 open Phoenix channels, replacing
`Phoenix.Channel.Server` under them, then rolls the bump back. Its `mix.lock` is part of every
version: resolve dependencies once, not separately on each machine that builds.

## Releases

* **Same toolchain.** Build deploys with the same OTP and Elixir as the running release; the
  patch records its builder's versions and the node refuses an OTP mismatch.
* **Same path, ideally.** Beams embed source paths in places (`?FILE` in Erlang dependencies).
  Deploys do not fail when a dependency differs byte for byte (see
  [Troubleshooting](troubleshooting.md#modules-outside-your-prefix-are-not-shipped)), but
  building in the same path as the release avoids spurious differences in your own code.
* **After a rolling restart.** Patches in `store_dir` are re-verified and re-applied before
  your application starts. When you ship a new release that already contains a patch, the
  stored patch becomes a no-op; when the release has moved past it, it is discarded.
* **Releasing Hotcode itself.** A patch cannot replace Hotcode's own modules (they are
  refused). Upgrade the library with a normal rolling deploy.

## Runbook

### A node is locked (`node_locked`, or `accepting: false` in status)

The node could not complete an undo or recover from a crash, so code and state may disagree.
1. Read the audit log and Logger output around the `node_locked` event.
2. Inspect the node. `mix hotcode.status`; check the application's health.
3. If the node is fine, call `Hotcode.unlock/0` on it. If not, restart it: with `store_dir`
   set it re-applies verified patches, which is a known state.

### `deploy_crashed`

An exception happened after the deploy started. If `code_restored: true` the node is back on
the old code and consistent; fix the cause (the Logger output has the stacktrace) and retry.
If `false` the node is locked: see above.

### Deploys refused after repeated failures (`lockout`)

Five rejected envelopes in a minute lock deploys for five minutes. Find out who sent them
(`rejected` entries). When resolved, wait, or call `Hotcode.unlock/0`.

### Revoking a signer

Remove their key from `trusted_keys` and deploy the config. They stop counting at once; stored
patches signed only by them stop verifying at the next boot.

### Emergency stop

`Hotcode.lock()` on a node refuses every deploy until `Hotcode.unlock()`.

### A deploy needs to be undone *now*

`mix hotcode.rollback TARGET --key K`. It needs the same signers as a deploy, and works while
the node is in failure lockout (but not while it is manually locked).
