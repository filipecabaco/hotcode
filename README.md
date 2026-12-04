# Hotcode

Hotcode upgrades the code of a running Elixir application without restarting it: it ships only
the modules that changed, loads them atomically, migrates process state and keeps open sockets.
A node loads a patch only when it carries enough Ed25519 signatures from keys the node trusts.

> **Status: experimental.** Not published to Hex and not yet run against a production fleet.
> Read [What it does not do](#what-it-does-not-do) and [Limits](#limits) before relying on it.

## What it supports

### Changes applied to a running node

| change | how | guide |
|---|---|---|
| module code | changed beams load atomically; processes running them are suspended around the switch | [How it works](docs/guides/how-it-works.md) |
| a `defstruct` gains or loses fields | `Hotcode.StructMigrator` rebuilds the struct in every live process that holds it, and back on rollback | [State migration](docs/guides/state-migration.md) |
| state that changes meaning | `use Hotcode.Versioned, vsn: N` with one `migrate/2` and one `downgrade/2` per version step; a hand-written `code_change/3` also works | [State migration](docs/guides/state-migration.md) |
| ETS rows | `use Hotcode.Table, vsn: N` rewrites rows through `migrate/2` steps, and the table survives its owner being replaced | [ETS tables](docs/guides/state-migration.md#ets-tables) |
| behaviours hosted by a library (GenStage, `gen_event`) | list the host in `hosts:` | [Hosted behaviours](docs/guides/state-migration.md#behaviours-hosted-by-a-library) |
| supervisor children added, removed or changed | reconciled in place after the deploy; `retain_state:` keeps a changed child's state | [Supervision](docs/guides/restart-free.md#supervision-reconciliation) |
| a process that has to be replaced | `Hotcode.Swap.child/3` passes its state and sockets through `Hotcode.Holder` and re-sends its waiting mailbox; `Hotcode.Swap.swapping?/0` tells `terminate/2` not to close them | [Restart-free replacement](docs/guides/restart-free.md) |
| `Application.start/2`, or a replaced `@on_load` or NIF module | `Hotcode.AppSwap` restarts that one application inside the VM, when the signers ask for it and the operator allows it | [In-place restart](docs/guides/restart-free.md#in-place-application-restart) |
| a new NIF version | a new module beside the old one; the facade switches in the atomic load | [NIFs](docs/guides/restart-free.md#nifs-ship-a-new-module-beside-the-old-one) |
| a dependency bump | shipped like your own code and classified by semver; a major bump needs the signers' `--accept-major` | [Dependency bumps](docs/guides/operations.md#dependency-bumps) |
| a node restart | stored patches are re-verified and re-applied at boot | [After a restart](docs/guides/how-it-works.md#after-a-restart) |

### Safety

| feature | guide |
|---|---|
| Ed25519-signed envelopes; the node holds public keys only and refuses every deploy until `trusted_keys`, `audience` and `allowed_prefixes` are set | [Security](docs/guides/security.md) |
| `threshold: N` distinct signers for a deploy or a rollback | [In practice](docs/guides/security.md#in-practice) |
| a signature binds the patch hash, `audience`, a 15-minute expiry, a replay counter, the `base` code it replaces, and the `force`, `restart_apps`, `accept_major`, `requires` and `auto_rollback` fields | [What a signature binds](docs/guides/security.md#what-a-signature-binds) |
| `allowed_prefixes` limits which modules a patch may touch; OTP, the Elixir standard library and Hotcode are always refused | [Module policy](docs/guides/security.md#the-module-policy-limits-the-blast-radius) |
| a kill switch (`Hotcode.lock/0`) and a failure lockout (five refused envelopes in a minute lock deploys for five minutes) | [Brakes](docs/guides/security.md#brakes) |
| a dry run (`--dry-run`) and analyzer findings (`:otp_mismatch`, `:nif`, `:on_load`, `:major_bump`, `:removed_exports`, `:build_env` and others) that block or warn before anything loads | [Analyzer findings](docs/guides/troubleshooting.md#analyzer-findings) |
| `mix hotcode.sign` shows what a signature authorizes, and refuses an envelope whose statement does not match its code | [Signing](docs/guides/security.md#signing-is-informed-consent) |
| rollback is signed like a deploy and names the release it undoes; it is refused where another release is on top | [Rollback](docs/guides/how-it-works.md#rollback) |
| a failure at any step reverts the node; if the revert cannot complete, the node locks itself | [When something fails](docs/guides/how-it-works.md#when-something-fails) |
| `Hotcode.Hook`: `before_deploy/1` can veto a deploy; `after_deploy/1`, `after_rollback/1` and `after_app_restart/1` are notified | [Hooks](docs/guides/operations.md#hooks) |

### Clusters

| feature | guide |
|---|---|
| a roll deploys node by node with a health check after each, and undoes the nodes already done on failure | [What a roll does](docs/guides/clusters.md#what-a-roll-does) |
| every node runs a dry run before any node changes | [What a roll does](docs/guides/clusters.md#what-a-roll-does) |
| one roll at a time, under a cluster-wide lock | [What a roll does](docs/guides/clusters.md#what-a-roll-does) |
| mixed versions: `--requires` (signed) orders releases, `Hotcode.Cluster.applied?/1` gates a new message format, `expected_nodes` covers partitions, `releases:` declares what an image already contains | [Clusters](docs/guides/clusters.md) |
| convergence: every node tracks every node's release (`Hotcode.Cluster.members/0`); `:report` (the default) reports divergence, `:converge` lets a node that is behind pull signed envelopes from a peer | [Converging forward](docs/guides/clusters.md#converging-forward) |
| `:auto` adds a deadman: a release whose signed statement carries `auto_rollback` is undone cluster-wide if the cluster has not followed it by the deadline | [Deadman rollback](docs/guides/clusters.md#deadman-rollback) |

### Delivery

| feature | guide |
|---|---|
| `mix hotcode.gen_key`, `build`, `sign`, `push`, `deploy`, `rollback`, `status`, `describe` | [Commands](docs/guides/operations.md#commands) |
| a stand-alone `hotcode` escript (`describe`, `sign`, `push`, `rollback`, `status`, `gen-key`) that runs without your project | [Deploying from CI](docs/guides/ci.md) |
| a CI toolchain image (`docker/Dockerfile`), one tag per OTP and Elixir pair | [The image](docs/guides/ci.md#the-image) |
| `--json` on every command, and exit codes 0 to 5 that say what changed | [Deploying from CI](docs/guides/ci.md) |
| two transports: signed HTTPS requests (needs `plug` and `bandit`) and Erlang distribution (needs the cookie) | [Transports](docs/guides/getting-started.md#transports) |
| `--key env:NAME` reads a private key from a CI secret; the node can be reached over Tailscale | [The key in a secret manager](docs/guides/ci.md#the-key-lives-in-the-secret-manager), [Tailscale](docs/guides/ci.md#tailscale) |
| GitHub Actions workflows (one signer, or CI plus a human signer) and Argo Workflows / Argo CD manifests | [GitHub Actions](docs/guides/ci.md#github-actions), [Argo](docs/guides/ci.md#argo) |

### Developer tooling

| feature | guide |
|---|---|
| eleven Credo rules for hot-deploy mistakes (`@on_load`, NIFs, closures kept in state, missing migration steps, local receive loops, compile-time env, a `terminate` that closes a swapped socket and others) | [Credo rules](docs/guides/static-analysis.md) |
| `mix hotcode.check` runs them with no configuration; `mix hotcode.credo.install` adds them to `.credo.exs` | [Credo rules](docs/guides/static-analysis.md) |
| an Igniter installer: `mix igniter.install hotcode` (or `mix hotcode.install`) | [Getting started](docs/guides/getting-started.md) |
| `use Hotcode.Test`: build the next version in a test, deploy it under live processes, and assert the same pid, migrated state, rollback, a second deploy, ETS rows, no lost messages, and mixed-version `:peer` clusters | [Testing your hot deploys](docs/guides/testing.md) |

### Observability

| feature | guide |
|---|---|
| every deploy attempt, accepted or refused, goes to Logger, telemetry `[:hotcode, :audit]` and an append-only `audit.log` in `store_dir` | [Audit log](docs/guides/operations.md#audit-log) |
| telemetry `[:hotcode, :deploy]`, `[:hotcode, :rollback]` and cluster events (`[:hotcode, :cluster, :diverged]`, `:converged`, `:node_down`, `:cannot_converge`, `:converge_failed`, `:auto_rollback`) | [Telemetry](docs/guides/operations.md#telemetry) |

## Requirements and compatibility

* Elixir 1.17 or later, OTP 26 to 29.
* CI tests eight pairs: Elixir 1.17 with OTP 26 and 27, 1.18 with 26 and 27, 1.19 with 27 and
  28, 1.20 with 28 and 29. Developed on Elixir 1.20 / OTP 29.
* On Elixir 1.17, add `{:jason, "~> 1.4"}` to your deps (the `JSON` module arrived in 1.18).
* Optional dependencies: `plug` and `bandit` for the HTTP endpoint, `credo` for the rules,
  `igniter` for the installer, `stream_data` for the property form of `assert_roundtrip/3`.
* Build patches with the same OTP and Elixir as the running release. The node refuses another
  OTP and warns about another Elixir.

## What it does not do

* Upgrade OTP, Elixir or Hotcode itself. Those need a restart.
* Replace a loaded NIF or `@on_load` module, or apply an `Application.start/2` change, unless
  that application may be restarted in place.
* Change an application's `.app` file or `priv/` in a dependency bump.
* Migrate plain `:ets.new/2` tables, `:persistent_term`, the process dictionary, `Agent`, `Task`
  or plain `spawn` loops.
* Keep stored closures working: an `fn` kept in state, ETS or a message fails with `:badfun`
  after the second deploy that replaces its module.
* Translate messages between nodes on different releases. A message format change takes three
  releases (see [Clusters](docs/guides/clusters.md)).
* Protect against a holder of the Erlang cookie, a compromised signer's machine or a malicious
  patch its signers approved.

The details are in [Limits](#limits).

## What a change looks like

A TCP server with one process per connection, counting the lines a client sends. This is a
sketch for this page. The runnable version, with a checker that verifies nothing broke, is
[`examples/pulse`](examples/pulse/README.md).

**Step 1: the running app.** An ordinary GenServer. It knows nothing about Hotcode.

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0
end

defmodule TcpCounter.Session do
  use GenServer

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  @impl true
  def handle_info({:tcp, _socket, line}, state) do
    case String.trim(line) do
      "inc" ->
        state = %{state | count: state.count + 1}
        :gen_tcp.send(state.socket, "count=#{state.count}\n")
        {:noreply, state}

      "version" ->
        :gen_tcp.send(state.socket, "v1\n")
        {:noreply, state}
    end
  end
end
```

A client is connected and has counted twice:

```
$ nc 127.0.0.1 4040
inc
count=1
inc
count=2
```

**Step 2: change the code.** Version 2 remembers what it was asked. The new lines are marked:

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0, history: []          # new: history
end

defmodule TcpCounter.Session do
  use GenServer

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  @impl true
  def handle_info({:tcp, _socket, line}, state) do
    case String.trim(line) do
      "inc" ->
        state = %{state | count: state.count + 1, history: [:inc | state.history]}   # new
        :gen_tcp.send(state.socket, "v2 count=#{state.count}\n")                    # new: "v2"
        {:noreply, state}

      "version" ->
        :gen_tcp.send(state.socket, "v2\n")                                         # new: "v2"
        {:noreply, state}
    end
  end
end
```

There is no `code_change/3`, no migration function and no Hotcode macro.

**Step 3: deploy.** The task compiles, asks the node what it runs, ships only what differs and
signs it:

```
$ mix hotcode.deploy https://prod.example.com:4747 --key alice.key
patch 8f2c1d0: 2 changed, 0 new, 0 removed (8185 bytes)
  ~ Elixir.TcpCounter.Session
  ~ Elixir.TcpCounter.Session.State
1 process(es) will be suspended and migrated
deployed: "migrated" => 1, "ms" => 8, "ok" => true
```

**Step 4: the same client, on the same connection.** The count is intact and the reply comes
from the new code:

```
inc
v2 count=3
```

Hotcode suspended the session, loaded the new modules, rebuilt its state with `history: []` and
resumed it.

**Step 5: a change of meaning.** A new field is migrated without your help. A field whose meaning
changes needs a step from you. Here `count` changes from units to cents:

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0, history: []
end

defmodule TcpCounter.Session do
  use Hotcode.Versioned, vsn: 3                         # new: a GenServer with a version number

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  # new: upgrade, one clause per version step. Deploying from 1 runs migrate(1), then migrate(2)
  @impl true
  def migrate(1, state), do: state                      # v1 -> v2 only added a field: automatic
  def migrate(2, state), do: %{state | count: state.count * 100}     # v2 -> v3: units -> cents

  # new: and back, for rollback. It runs in THIS module, before the old code returns
  @impl true
  def downgrade(3, state), do: %{state | count: div(state.count, 100)}   # v3 -> v2: cents -> units
  def downgrade(2, state), do: state

  @impl true
  def handle_info({:tcp, _socket, line}, state) do
    case String.trim(line) do
      "inc" ->
        state = %{state | count: state.count + 100, history: [:inc | state.history]}   # cents
        :gen_tcp.send(state.socket, "v3 cents=#{state.count}\n")
        {:noreply, state}

      "version" ->
        :gen_tcp.send(state.socket, "v3\n")
        {:noreply, state}
    end
  end
end
```

Deploying it moves every live session from 2 to 3: a client at `count=3` is at `cents=300`, and
its next `inc` answers `v3 cents=400`. This needs the release being upgraded to declare its
version already. A plain GenServer (steps 1 and 2) has none, and Hotcode does not guess a
transition from it, so put `use Hotcode.Versioned, vsn: 1` in your next ordinary release.

**Step 6: roll back.** Rollback needs the same signers as a deploy, and runs `downgrade/2`:

```
$ mix hotcode.rollback https://prod.example.com:4747 --key alice.key
```

## Why

Rolling restarts drop every connection and rebuild every cache. OTP's hot upgrades (appup and
relup files) avoid that, but they are written by hand and Mix releases do not generate them.
Hotcode builds the patch from a diff against the running node and migrates state without an
appup.

## Quick start

```elixir
# mix.exs: not on Hex yet, so use a path or git dependency
# (`mix igniter.install hotcode` and `{:hotcode, "~> 0.1"}` in the guides apply once it is)
{:hotcode, path: "../hotcode"},
{:plug, "~> 1.20"}, {:bandit, "~> 1.12"}      # only for the HTTP endpoint
```

```
$ mix hotcode.gen_key alice          # once per person; the private key never goes on a server
```

```elixir
# config/runtime.exs: until the first three are set, every deploy is refused
config :hotcode,
  trusted_keys: [%{name: "alice", public: "QwsIC7hunlG7..."}],   # PUBLIC keys only
  audience: "prod",                                              # a patch for "staging" is refused here
  allowed_prefixes: ["MyApp"],                                   # modules a patch may touch
  store_dir: "/var/lib/my_app/hotcode",                          # keep patches across restarts
  server: [port: 4747, ip: {0, 0, 0, 0}, tls: [certfile: "...", keyfile: "..."]]
```

Ship one normal release. Then deploy from a build with the same OTP and Elixir:

```
mix hotcode.deploy https://host:4747 --key alice.key --dry-run   # what changes, what is risky
mix hotcode.deploy https://host:4747 --key alice.key             # roll it out, node by node
mix hotcode.rollback https://host:4747 --key alice.key           # needs the same signers as a deploy
```

For two signers, set `threshold: 2`. Each person then signs for themselves:
`mix hotcode.build`, `mix hotcode.sign` twice, `mix hotcode.push`. The full walkthrough is in
[Getting started](docs/guides/getting-started.md). To test a deploy before it reaches a node, see
[Testing your hot deploys](docs/guides/testing.md).

### See it run

```
elixir examples/pulse/demo.exs     # about 2 minutes (warm): Phoenix Channels, Ecto/Postgres, a Rust NIF, a TCP feed
elixir examples/pulse/tui.exs      # the same, as a live terminal dashboard
```

A node that needs two signatures per deploy goes through ten versions while an external checker
holds 16 websockets and 4 raw TCP connections open and verifies every answer. The versions cover
a struct migration, a new Rust NIF, two refused releases, a dependency bump, a regression, a hook
veto, a new supervisor child, a swap through the holder, an in-place application restart,
rollbacks and a node restart. Clusters are not part of the demo; the test suite runs them on real
nodes. The demo needs `cargo` and the PostgreSQL command-line tools. See
[examples/README.md](examples/README.md).

## Security

Hot loading is remote code execution by design. Hotcode lets a node load code only for the
holders of the private keys it trusts, for one specific patch, once, for one environment, within
15 minutes.

The node holds no secret, so a compromised server cannot create a deploy. The HTTP endpoint
authenticates every request, reads included, over a single-use challenge before it reads the
body, and answers every failure with the same `401`. Persisted patches are stored as signed
envelopes and re-verified at boot. Every attempt is audited.

Not protected: the Erlang distribution cookie (it already grants full access), a compromised
signer's machine, and a malicious patch its signers approved.

The [Security guide](docs/guides/security.md) has the threat model, every check in order, key
management and a deployment checklist. To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Documentation

| guide | contents |
|---|---|
| [Getting started](docs/guides/getting-started.md) | install, configure, deploy, add a second signer |
| [How it works](docs/guides/how-it-works.md) | each step of a deploy, and what happens when one fails |
| [Security](docs/guides/security.md) | threat model, what a signature binds, key management, checklist |
| [State migration](docs/guides/state-migration.md) | structs, `Hotcode.Versioned`, `code_change/3`, `Hotcode.Table`, hosted behaviours |
| [Restart-free replacement](docs/guides/restart-free.md) | the holder, swap, supervision changes, in-place application restart, NIFs |
| [Clusters and mixed versions](docs/guides/clusters.md) | rolls, mixed versions, message format changes, convergence, deadman rollback |
| [Deploying from CI](docs/guides/ci.md) | the toolchain image, `--json` and exit codes, GitHub Actions, Argo, Tailscale, keys in a secret manager |
| [Credo rules](docs/guides/static-analysis.md) | `mix hotcode.check` and the eleven rules |
| [Testing your hot deploys](docs/guides/testing.md) | `use Hotcode.Test` and its assertions |
| [Operations](docs/guides/operations.md) | configuration reference, commands, audit events, telemetry, hooks, runbook |
| [Troubleshooting](docs/guides/troubleshooting.md) | every refusal and failure, and what to do |
| [Examples](examples/README.md) | runnable demos |
| [Changelog](CHANGELOG.md), [Contributing](CONTRIBUTING.md), [Security policy](SECURITY.md) | |

API reference: `mix docs`.

## Limits

**Needs a restart:** OTP or Elixir upgrades; changes to Hotcode itself; replacing a loaded NIF or
`@on_load` module, and `Application.start/2` changes, unless the application may be restarted in
place (never a core application, or one that others depend on). A new NIF module needs no
restart. A dependency bump cannot change an application's `.app` file or `priv/`: the node keeps
reporting the version it booted with (Hotcode tracks the deployed one), and a rolling restart
brings it onto the new `mix.lock`.

**Not detected:**

* Funs stored in state, ETS or `persistent_term` that point at replaced code fail with `badfun`
  after the second deploy that replaces their module. Hotcode keeps one displaced version until
  the next deploy.
* Plain ETS tables are not migrated. A `Hotcode.Table` is (see
  [state migration](docs/guides/state-migration.md#ets-tables)).
* A plain `spawn` loop never leaves the code it started on.
* Messages between nodes must be compatible across two versions during a roll.

**Implementation limits:**

* Only `gen_server`, `gen_statem` and supervisors started with `proc_lib` are migrated. `Agent`
  and `Task` are skipped on purpose.
* Rollback needs the old binary, which the VM does not keep. If Hotcode cannot prove that the
  binary it has is what is loaded, the deploy is blocked.
* An in-place application restart keeps statically supervised `gen_*` workers with safe state.
  Plain processes, `Agent` and `Task` children, listening sockets and `:ssl` connections are lost
  and reported. Between the new `start/2` and the restore, a restarted worker runs on the state
  its own `init/1` built, so a call answered in that moment sees fresh state
  ([what to do about it](docs/guides/restart-free.md#between-start-and-restore)).
* If the old code cannot be put back after a failed migration, the processes not yet migrated are
  killed so their supervisors restart them. Many kills in one supervisor can exceed its restart
  intensity.
* `examples/pulse` demonstrates the features together (Phoenix Channels, Postgres, a Rust NIF, a
  dependency bump, hooks, supervision changes, a swap, an in-place application restart and a node
  restart, watched by an external checker), and is not part of `mix test`. LiveView and Bandit
  WebSocket handlers were demonstrated by an earlier example that is now only in the git history.
  The test suite covers each mechanism on its own.
* Keep `allow_app_restart` empty until you have tried an in-place restart against your real
  application tree. It is the one mechanism that interrupts running code. It has been tested with
  purpose-built applications (`examples/pulse` restarts one inside a live Phoenix node), never by
  restarting Bandit or Phoenix themselves.

## Verification

With `HOTCODE_REQUIRE_CLUSTER=1`, as CI runs it, `mix test` runs about 506 tests and 6 doctests.
About 40 of them are end to end and start real OS processes (`--exclude e2e` skips them). The
suite covers connections that survive a deploy with no lost or duplicated bytes, migration
chains, failed migrations, supervision changes, a TCP connection that survives an application
restart, two applications where the second fails to start, signed rolls across real `:peer`
nodes, HTTP and TLS, and forged, replayed, expired, mis-audienced and under-signed envelopes,
policy, lockout and hostile input. The end-to-end tests start a node with `mix run` and deploy a
bumped dependency to it with the real `mix hotcode.*` tasks over HTTP while a TCP client stays
connected; they also cover a stranger's key, a two-signer threshold and a patch that survives a
node restart.

Three independent adversarial reviews (two by Opus), and a later multi-agent Opus review of the
CI, Credo, ETS and cluster additions, found real problems: blind co-signing, memory exhaustion by
anonymous clients, a rolled-back patch returning from the store, and bugs introduced by earlier
fixes. All were fixed, each with a regression test that fails without the fix. None of the
reviews found a way to run code without a trusted key. That is evidence, not a guarantee; see
[SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE).
