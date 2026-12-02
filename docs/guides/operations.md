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
| `hooks` | `[]` | modules implementing `Hotcode.Hook` |
| `health_check` | none | `{module, function, args}` returning `:ok`/`true` or `{:error, _}`, run on each upgraded node |
| `settle` | `0` | ms to wait before the health check |
| `node_timeout` | `600_000` | ms to wait for one node during a rollout |
| `locked` | `false` | start with the kill switch engaged |
| `allow_core_overrides` | `[]` | core modules a signed patch may touch (almost never) |
| `insecure_http` | `false` | allow plain HTTP off loopback. Do not |
| `unsafe_allow_unsigned` | `false` | tests only. Logs an error at boot |

## Commands

| task | purpose |
|---|---|
| `mix hotcode.gen_key NAME` | create an Ed25519 key pair (private key `0600`, never overwritten) |
| `mix hotcode.build TARGET --out FILE` | diff your build against the live node and write an unsigned envelope. Options: `--restart-app APP` (repeatable), `--accept-major APP` (repeatable), `--force`, `--ttl-minutes N`, `--version V` |
| `mix hotcode.sign FILE --key K` | show what it authorizes, ask, add a signature. `--yes` skips the question |
| `mix hotcode.push FILE TARGET` | upload. `--dry-run` plans only; `--local` limits to the node that answers |
| `mix hotcode.deploy TARGET --key K` | build, sign and push in one step, for single-signer setups |
| `mix hotcode.rollback TARGET --key K` | signed rollback. For a two-person rollback use `--out FILE`, `mix hotcode.sign`, then `--file FILE` |
| `mix hotcode.status TARGET --key K` | version, history and whether the node is accepting deploys |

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

```elixir
:telemetry.attach("hotcode-alerts", [:hotcode, :audit], fn _, _, %{event: e} = meta, _ ->
  if e in [:rejected, :lockout, :node_locked], do: MyApp.Alerts.page(meta)
end, nil)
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
* During a rollout the cluster briefly runs two versions. Messages between nodes must be
  compatible across both.
* `--local` deploys only to the node that answers, which is a reasonable canary.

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

`examples/live_edge` bumps `phoenix_live_view` and `jason` under open LiveView sessions, then
rolls the bump back.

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
