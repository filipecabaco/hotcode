---
name: hotcode
description: Use when adopting, configuring, auditing for, converting code to, deploying with, or testing hot code upgrades with Hotcode (the `:hotcode` Elixir library, signed hot deploys that keep processes, state and sockets) in an Elixir project. Covers deciding whether the project's deployment fits, auditing code for hot-deploy hazards (stored closures, local receive loops, plain ETS, Application callbacks, NIFs, supervisor init side effects), installing and configuring keys and `config :hotcode`, converting GenServers to `Hotcode.Versioned` and ETS tables to `Hotcode.Table`, writing `Hotcode.Test` tests, CI and first-deploy procedures, and rollout strategy for single nodes, independent fleets and Erlang clusters.
---

# Hotcode adoption

You help a human adopt Hotcode in their Elixir project. Hotcode diffs a build against a running
node, ships only the changed beams in an envelope signed with Ed25519 keys, and loads them on the
node while processes keep running. Read this whole file before changing anything. The details are
in `references/`: `hazards.md`, `deploy-shapes.md`, `kubernetes.md`, `conversion-templates.md`,
`ci-recipes.md`, `troubleshooting.md`. The `docs/guides/` paths below are Hotcode's own guides, in
its repository and in `deps/hotcode/` of a project that depends on it.

Hotcode is experimental and has not run against a production fleet. Say so to the human before
they commit to it.

## When not to use Hotcode, and when to stop

Do not propose Hotcode, or stop and report, when any of these hold:

* There is nothing to keep across a restart: no long-lived connections (websockets, TCP, SSE,
  streams), no costly process or ETS state, no long in-flight work. A stateless single node that
  restarts in a second gains nothing.
* The deployment cannot keep a node alive or a patch durable: scale to zero, serverless, ephemeral
  disk with no accepted plan, or a team policy of immutable images only.
* It is a desktop app (Tauri, Burrito, ampoule), a CLI, an escript, a Mix task or a library.
* The toolchain is outside Elixir 1.17+ and OTP 26 to 29.
* The human wants dev-time reloading. That is Phoenix's code reloader, not Hotcode.

Stop and ask the human, without changing code, when:

* you cannot answer the four questions of STEP 0 (transport, keys, store_dir, fleet);
* the only way forward weakens trust (`--force`, `unsafe_allow_unsigned`, `insecure_http`, a lower
  `threshold`, broad `allowed_prefixes`, `allow_app_restart` for the main app);
* a deploy fails with `node_locked`, `code_restored: false`, or exit 5 with `needs_attention`;
* the work would need a git commit, a push, a branch, or a change to CI secrets, and the human has
  not asked for it.

## STEP 0: deployment shape

Run the audit (STEP 1) first if you can: its "DEPLOYMENT SHAPE" block answers most of this. Find
the project's rows in this table and show them to the human.

| shape | fit | notes |
|---|---|---|
| Mix release, VM + systemd | good | `store_dir` via `StateDirectory=`, outside the release dir; loopback server + SSH tunnel works without TLS |
| Mix release in Docker on ECS/Fargate | fair | ephemeral disk (EFS, `store_fetch` from a bucket, or accept losing patches on task restart); hard part is a network path from CI; `hotcode push --targets-cmd` over the tasks |
| Mix release on Kubernetes, clustered pods | good, more setup | `mix hotcode.gen.k8s`, then `k8s://NS/statefulset/APP` targets; ask about immutable-image policy. Procedure: `references/kubernetes.md` |
| Mix release on Kubernetes, pods not clustered | fair | independent nodes: `hotcode push --targets-cmd` over the pods, each with an HTTPS endpoint; a replaced pod runs the image until the next deploy (or `store_fetch`) |
| Fly.io, always on, with a volume | good | `store_dir` on the volume; reach 4747 over the private (IPv6) network or through `fly proxy` |
| Fly.io, always on, no volume (ephemeral disk) | fair | a restart returns to the image and loses patches: `store_fetch` from a bucket, a volume (ask), or the team accepts that a hot patch lasts until the next restart or release |
| Scale to zero, serverless, ephemeral only | not a fit | a stopped machine restarts on the image |
| Immutable image by policy | not a fit unless the human accepts patches that last until the next image | |
| Desktop / CLI / library | not a fit | stop |
| One node | good | `mix hotcode.deploy` |
| Independent nodes (no Erlang distribution) | good | `hotcode push patch.hcp --targets FILE`: canary, soak, bounded parallelism, health checks, signed undo of the nodes done; no `applied?/1` gate |
| Erlang cluster, tens of nodes | good | serial roll with health checks and automatic undo |
| Erlang cluster, hundreds of nodes | good, more setup | canaries then `mode: :spread` with a signed rollout policy |

Ask the human, and write down the answers:

1. **Transport**: how will the deploy command reach each node? HTTPS on `server:` (TLS needed off
   loopback), loopback HTTP through a tunnel the command opens itself (`k8s://NS/KIND/NAME` for
   `kubectl port-forward`, `ssh://USER@HOST` for `ssh -L`, `cmd:COMMAND` for any command that
   forwards local port `{port}` to the node's loopback 4747), or Erlang distribution (needs the
   cookie, which is full trust). Prefer a tunnel to a loopback endpoint, or HTTPS. A fleet push
   (`--targets`) takes `http://` and `https://` URLs only, so open its tunnels yourself.
2. **Keys**: who signs, how many signers (recommend `threshold: 2` for production: CI plus a
   person, or two people), where private keys live (laptops, the CI secret store, never a server),
   where the node reads public keys from (an env var or secret read in `config/runtime.exs`).
3. **store_dir**: which path survives a restart of the node, owned by the service user, mode 0700.
4. **Fleet**: one node, independent nodes, or a cluster; which nodes are the canaries, and
   whether the spread should be paced per group of nodes (by region, zone, tier: any label the
   human wants, set as node `metadata`).

Per-shape config and gaps: `references/deploy-shapes.md`.

## STEP 1: audit

Run the bundled script. It only reads files.

```
elixir PATH_TO_SKILL/scripts/audit.exs PROJECT_DIR            # human report
elixir PATH_TO_SKILL/scripts/audit.exs PROJECT_DIR --json     # for you to parse
elixir PATH_TO_SKILL/scripts/audit.exs PROJECT_DIR --all --exclude DIR    # every finding (default: 8 per hazard, --max N)
```

It prints the deployment shape (release, toolchain pins and whether they agree, Docker, Fly,
Kubernetes, ECS and systemd hints, distribution, clustering libraries, web server, `priv/static`,
CI actions), the module prefixes, and findings grouped by hazard with `file:line` and a fix. It
scans `.ex`/`.exs` under every `lib/` and skips `lib/mix/`, `deps/`, `_build/`, `test/`, comments
and docs. Read the code behind each finding before you act on it. If the project already depends
on Hotcode and Credo, also run `mix hotcode.check --strict lib/`.

The hazards, each detailed in `references/hazards.md` (detection, cause, fix):

| hazard | breaks how | fix | after fix |
|---|---|---|---|
| closure kept in state, ETS, `persistent_term`, a message, opts of a long-lived process, `{Task, fn}` child spec, Postgrex `configure: fn`, metrics `tag_values: fn` | `:badfun` after the second deploy of the module that built it | `&Mod.fun/n` or `{M, F, A}` | hot |
| `:telemetry.attach` / `:logger` filter with `fn` or `&local/n` | handler detached or filter dropped after two deploys | `&__MODULE__.fun/n` | hot |
| local receive or accept loop (`loop(s)` inside `receive`), plain `spawn` loop | process stays on displaced code; next deploy of the module refused (`:lingering_old_code`) | `__MODULE__.loop(s)`, or a GenServer | hot |
| long `Task`, `Task.Supervisor.start_child`, Oban or scheduler jobs | not migrated; block the next deploy while running | veto in `before_deploy/1`, or drain | hot, with a hook |
| plain `:ets.new` | rows not migrated; table dies with a replaced owner | `Hotcode.Table` if rows change, else flush in `after_deploy/1` | hot |
| `:protected`/`:private` table | cannot be a `Hotcode.Table` | keep plain and rebuild, or make public (ask) | hot |
| `:persistent_term.put` (often in `start/2`) | never migrated or re-run | version the key or re-put in `after_deploy/1` | hot |
| side effects in a Supervisor `init/1` | `init/1` runs again on deploy: named table exists, new tids restart children | move into an owner worker | restart-only until moved |
| `Application.start/2` side effects, inline child list | `start/2` never runs again | owner processes, a `MyApp.Supervisor` module | restart-only |
| any module with `use Application`, or a library `use` that expands to it | every change to it is blocked (`:application_callback`) | keep it tiny | restart-only |
| NIF, `@on_load`, Rustler | replacing it is blocked | new module beside the old, facade switch | restart-only otherwise |
| port or OS process owned by a process | dies with its owner | never swap or restart the owner | hot, in place only |
| `defimpl` of a stdlib or dependency protocol, `@derive Jason.Encoder` | not shipped (`:protocol_impl_not_shipped`) | ship with a release | restart-only |
| `compile_env`, `@x Application.get_env`, `@external_resource` | patch carries the build machine's values and files | build in the release's environment | hot |
| `priv/` (static assets, templates, migrations), `.app` | never in a patch | release | restart-only |
| process dictionary, `Agent` | never migrated | move into GenServer state | hot after the move |
| GenStage, Broadway, `gen_event`, Postgrex replication, Ranch/ThousandIsland handlers, `gen_statem` | found under the library's module: no `code_change`, no struct migration | `hosts:` entry; `code_change/4` by hand for `gen_statem` | hot, partly untested |
| Phoenix channels and LiveViews | their `code_change/3` runs on the socket (Phoenix forwards it); a new assign is not added without one; Cowboy transport state is not reachable | `use Hotcode.Versioned, vsn: N, gen_server: false` when assigns change, or read new assigns with defaults; Bandit: `carriers: [Bandit.DelegatingHandler]` | hot |
| `terminate/2` closing sockets | a swap's client is dropped | check `Hotcode.Swap.swapping?/0` | hot |
| registry from `Application.spec(app, :modules)` | new modules missing (the `.app` list never changes) | build from `Hotcode.Loader.modules(app)`, rebuild in `after_deploy/1` when `report.new` or `report.removed` is set | hot |
| `:erpc`, `:rpc`, `gen_rpc`, `{name, node}` calls, PubSub payloads | mixed releases during a roll; the plan warns `:cross_node_contract` for literal remote calls to functions a patch removes or adds | three releases: readers, gated writers, cleanup | hot, sequenced |

## STEP 2: classify, then show the human

Before you change any code, print a table with one row per stateful module or process kind:

```
| module / process | kind | state | verdict | change needed |
|---|---|---|---|---|
| MyApp.Cart | GenServer | plain map | needs conversion | use Hotcode.Versioned, vsn: 1 (hot, state kept) |
| MyApp.Feed.Listener | spawn_link accept loop | socket | needs conversion | GenServer acceptor or __MODULE__.accept |
| MyApp.Application | Application | - | restart-only | move ETS owner out |
| MyAppWeb.RoomChannel | Phoenix channel | assigns | hot-deployable | `use Hotcode.Versioned, vsn: 1, gen_server: false` before assigns change |
```

Verdicts: **hot-deployable** (works as is), **needs conversion** (say which template), or
**restart-only** (say why). Add the list of change types that must always ship as a normal
release for this project (`application.ex`, `config/`, `priv/`, `assets/`, `rel/`, NIF crates,
a new dependency with `priv/` or a NIF, dependency majors, toolchain). Wait for the human to agree before editing code.

## STEP 3: install and configure

Dependencies:

```elixir
{:hotcode, "~> 0.2.0"},
{:plug, "~> 1.20"}, {:bandit, "~> 1.12"},           # the HTTP deploy endpoint (also on Cowboy apps)
{:credo, "~> 1.7", only: [:dev, :test], runtime: false},
# {:jason, "~> 1.4"},                               # only on Elixir 1.17
# {:syn, "~> 3.3"},                                 # only for members_backend: :syn
# {:stream_data, "~> 1.1", only: :test},            # only for property round trips
```

With Igniter, `mix igniter.install hotcode --audience prod --threshold 2` adds the dependency,
writes `audience`, `allowed_prefixes`, `store_dir` and `threshold` to `config/runtime.exs`, and
adds Credo and the rules. It does not add `trusted_keys`, `server`, `:plug` or `:bandit`.
`allowed_prefixes` gets the app prefix, `MyAppWeb` for a Phoenix app and every other top-level
namespace defined under `lib/`, but no path dependencies. Check the list it prints.

`config/runtime.exs`, inside the production branch, failing loudly when a key is missing:

```elixir
config :hotcode,
  trusted_keys: [
    %{name: "ci", public: System.fetch_env!("HOTCODE_PUB_CI")},       # PUBLIC halves only
    %{name: "alice", public: System.fetch_env!("HOTCODE_PUB_ALICE")}
  ],
  threshold: 2,
  audience: "prod",                                # one per environment; never shared with staging
  allowed_prefixes: ["MyApp", "MyAppWeb"],         # every top-level namespace you ship
  store_dir: "/var/lib/my_app/hotcode",            # durable, service user, 0700
  server: [port: 4747, ip: {10, 0, 0, 5}, tls: [certfile: "...", keyfile: "..."]],
  # public_urls: ["https://app-1.example:4747"],   # when clients use a fixed URL, see below
  health_check: {MyApp.HotHealth, :check, []},
  hooks: [MyApp.HotHooks]
```

* Until `trusted_keys`, `audience` and `allowed_prefixes` are all set, the node refuses every
  deploy and does not start the server.
* `allowed_prefixes`: `"MyApp"` matches `MyApp` and `MyApp.*`, **not** `MyAppWeb`. List every
  namespace the audit printed (`MyAppWeb`, `MyAppDatabase`, path-dependency apps), or use a plain
  string prefix with a trailing `*` (`"MyApp*"`). Leave dependencies out: their bumps then need a
  release, the safe default. A dependency change that cannot ship whole fails the build: show the
  human the report, and let them choose a release, a prefix, `--keep-dep APP` or `--sync-deps`
  (adds the new dependencies and removes the ones no longer in `mix.exs`; `--add-app APP` adds only
  one; the node also needs `sync_deps: :signed`, or `allow_new_apps` for additions). One that is
  still used is kept and the output says why. OTP, Elixir and Hotcode are always refused.
* `server`: loopback by default. Off loopback it needs `tls:`; plain HTTP is refused. Without
  `:bandit` loaded the server does not start (a warning is logged).
* `public_urls`: the URLs clients use to reach this node, each with its scheme. Requests signed
  for any other address get a 401, so a hostile entry in a target list cannot relay a signed
  request to this node. Leave it unset when deploys come through `k8s://`, `ssh://` or `cmd:`:
  those sign for `127.0.0.1` and a random port.
* Cluster keys only if the nodes are connected: `expected_nodes`, `convergence`, `metadata`,
  `canary`, `canary_check`, `members_backend` (STEP 8).
* Bandit WebSocket handlers holding your structs: `carriers: [Bandit.DelegatingHandler]`.
  Hosted behaviours: `hosts: [GenStage, :gen_event]` (a `gen_statem` host:
  `{Host, :mod_key, :state_key}` or `{Host, {M, F}}`).
* Thousands of processes under your prefixes (sockets, sessions): a struct change reads every
  one's state and suspends the holders. Propose `struct_scan: [only: [MyAppWeb.UserSocket, ...],
  max_processes: n]`. Measured costs: `docs/guides/operations.md#struct-scan-at-scale`.
* `block_on_closure_in_state: true` refuses a deploy while a touched process keeps a closure of a
  patched module (`:closure_in_state`); propose it once the closures the audit found are fixed.

Keys:

* Each signer runs `mix hotcode.gen_key NAME --dir ~/.hotcode` on their own machine. Without
  `--dir` it writes into the current directory, where a private key can be committed. It writes
  `NAME.key` (0600) and `NAME.pub`, and prints the public key.
* A CI key is generated once on a trusted machine. The content of its private file goes into the
  CI secret store (protected environment) and is used as `--key env:HOTCODE_KEY`.
* Never commit a private key, never put one on a server or in an image, never paste one into
  config. Make sure `*.key` is in `.gitignore`. Public keys go in env or secrets read at runtime,
  not `config/config.exs` (compile time).
* Recommend `threshold: 2`. With `threshold: 1` one stolen key can deploy.

Ship this as one normal release.

## STEP 4: convert code

Templates with before and after code: `references/conversion-templates.md`. Rules:

* **Structs**: a field added or removed needs no code. Struct migration fills defaults.
* **`use Hotcode.Versioned, vsn: N`** for state that changes meaning, and for plain maps.
  `upgrade(k, state)` takes vk to vk+1; `downgrade(k, state)` takes vk to vk-1 and lives in the
  newer module. Bump `vsn` only when the state changes. Keep every old step. Steps must be pure.
  It replaces `use GenServer` and passes other options to it
  (`use Hotcode.Versioned, vsn: 1, restart: :temporary`). On a Phoenix channel or LiveView use
  `gen_server: false`: only `code_change/3` is generated, and Phoenix forwards it with the socket.
  Introducing it on a running module can be a hot deploy if it starts at `vsn: 1`: the live state
  is taken as version 1 and kept. Change the state in the next release (`vsn: 2`). Going from an
  unversioned module straight to `vsn: 2` or higher is refused (`{:unsupported_transition, _, _}`).
* **`use Hotcode.Table, vsn: N, name: :t`** for ETS rows that change shape or must survive their
  owner: `:public` only, `create/0` in the owner, `adopt/3` for an existing table.
* **`Hotcode.Swap.child(sup, id)`** to replace a static child keeping state and sockets; every
  `terminate/2` that closes sockets checks `Hotcode.Swap.swapping?()`.
* **Closures** to `&Mod.fun/n` or `{M, F, A}`; local loops to `__MODULE__.loop`.
* **Supervisors**: move side effects out of `init/1`; move an inline root child list into a
  `MyApp.Supervisor` module. Add a child in one deploy and use it in the next.
* **Hooks**: `Hotcode.Hook.before_deploy/1` to veto (jobs running, a drain in progress),
  `after_deploy/1` to re-put `persistent_term`, rebuild registries, flush caches.
* Every conversion that changes how a process is built (new owner, new supervisor) ships in a
  normal release before the first hot deploy that relies on it.

Make small, separate changes per module so the human can review each.

## STEP 5: tests

Use `use Hotcode.Test` (not `ExUnit.Case`; it is always synchronous). Keep next versions under
`test/releases/<name>/`, outside `elixirc_paths`.

```elixir
defmodule MyApp.CartUpgradeTest do
  use Hotcode.Test

  test "the chain upgrades and rolls back" do
    assert assert_upgrades(MyApp.Cart, %{items: ["a"]}, from: 1) == %{items: [{"a", 0}], total: 0}
    assert_roundtrip(MyApp.Cart, %{items: ["a"]}, from: 1)
  end

  test "a live cart survives the deploy, twice" do
    {:ok, pid} = MyApp.Cart.start_link([])
    v2 = build("test/releases/cart_v2")
    assert_survives_deploy(pid, v2, state: &match?(%{total: 0}, &1), rollback: true)
    assert_survives_redeploy(pid, v2, times: 2, probe: &MyApp.Cart.items/1)
  end
end
```

* `assert_table_upgrade/3` and `assert_table_deploy/3` for each `Hotcode.Table`.
* `with_load/3` plus `assert_no_lost_messages/2` for processes that take traffic.
* `Hotcode.Test.Cluster.start/2` for mixed-version tests on real `:peer` nodes (needs `epmd`; tag
  them and exclude the tag where distribution cannot start).
* `mix hotcode.check --strict lib/` runs the seventeen Credo rules (exit 16 on a finding). Without
  a path it reads what the project's `.credo.exs` includes, often `test/` too, where deliberate
  loops in test helpers fail it. Plain `mix credo lib/` reads zero files and says "no issues": use
  `"lib/**/*.ex"` there.
* The rules miss closures built in another module or passed through `Keyword.get(opts, :x, fn ...)`
  defaults, option names outside HC0012's `keys:` list, `sni_fun`/`verify_fun` set through
  variables, handler `fn`s given to `ws`/`socket`/`on`-style registrations, changes to
  `use Application` modules, `.app` module registries and `:protected` tables. The audit script
  reports most of those as leads.
* At deploy time the plan adds `:closure_in_state` (closures of patched modules in the states of
  the processes it touches) and `:cross_node_contract` (remote calls to functions the patch
  removes or adds).
* These tests do not cover a whole-release diff or signatures. STEP 7 does.

## STEP 6: build, release, CI

Details and full workflow files: `references/ci-recipes.md`.

* Pin the release's exact OTP and Elixir in `mise.toml` or `.tool-versions`, the Dockerfile and
  CI (`otp-version: "28.5.0.5"`, not `"28"`). The plan only blocks on another OTP major
  (`:otp_mismatch`) and warns on another Elixir minor.
* Build patches with the release's `MIX_ENV`, `mix.lock` and config, ideally in the same path
  (run inside the release Dockerfile's builder stage).
* `hotcode` (an escript) signs, pushes, rolls back, checks status and waits without the project.
  Get it from the CI image (`docker/Dockerfile` in Hotcode's repository).
* Exit codes: 0 ok (also "nothing to deploy"), 1 error, 2 usage, 3 unreachable (only safe retry),
  4 refused (nothing ran), 5 roll failed or outcome unknown, 6 `wait` still going. `--json` puts
  one JSON line last on stdout.
* GitHub Actions: every `uses:` must run on `node24`. Verify each exact ref with
  `gh api "repos/OWNER/REPO/contents/action.yml?ref=TAG" -q .content | tr -d '\n' | base64 --decode | grep -E '^[[:space:]]*using:'`
  and pin the newest `node24` major. Never guess a version.
* The key lives in a protected environment and reaches only the step that signs or deploys, never
  the one that runs `deps.get` or compiles.
* In a pipeline pass `--forward-only` (needs the full git history). Never deploy hot from an Argo CD
  hook: it runs after the image has rolled out.
* Kubernetes: the deploy job runs the image's build stage plus kubectl, and targets
  `k8s://NS/statefulset/APP`; after every hot deploy, bake the next image. Every image declares its
  `commit:` and `releases:` (`references/kubernetes.md`).
* Add a gate that sends changes to restart-only paths to the normal release pipeline
  (`references/ci-recipes.md`).

## STEP 7: first deploy

1. The first release with Hotcode, keys and config has shipped normally and runs.
2. Rehearse in staging (its own `audience`), with a trivial change to one module:
   `mix hotcode.deploy TARGET --key K --dry-run`. Read the plan: changed, new and removed modules
   (anything unexpected, such as `MyAppWeb.*` "not shipped", means a prefix is missing), the
   process count to suspend, and every finding (`references/troubleshooting.md`). Stop on a
   block: the dry run itself exits 0. It also does not check the signature threshold or the other
   nodes.
   With no staging, rehearse against a prod release started locally (`MIX_ENV=prod mix release`,
   its own `store_dir`) and build the patch from another directory: a dev node that deploys from
   its own `_build` is refused (`:no_rollback_binary`). The rehearsal node needs whatever the
   `health_check` reads (a database), or the deploy is undone at stage "health".
3. Deploy for real. With `threshold: 1`: `mix hotcode.deploy TARGET --key K`. With `threshold: 2`
   and one key, that command is refused (`insufficient_signatures`, exit 4). Run
   `mix hotcode.build TARGET --out p.hcp --key K`, have each signer run
   `mix hotcode.sign p.hcp --key K`, then `mix hotcode.push p.hcp TARGET --key K`. Check
   `mix hotcode.status TARGET --key K` and the app's health.
4. Rehearse the undo: `mix hotcode.rollback TARGET --key K` (same signers as a deploy). With
   `threshold: 2`: `--out rb.hcp`, `hotcode sign`, `--file rb.hcp`. Confirm the old version.
5. Restart the staging node and confirm the patch is re-applied from `store_dir` (or, on an
   ephemeral disk, from `store_fetch`, or that the team accepts it is not).
6. Deploy two successive changes to the same module, to flush out `:badfun` and lingering code.
7. Only then propose production, with the human present.

## STEP 8: rollout strategy

* **One node**: `mix hotcode.deploy TARGET`, dry run first.
* **Independent nodes** (no distribution): build once against one node or against the manifest
  saved with the release (`mix hotcode.build --manifest manifest.json --out patch.hcp`; all nodes
  must run the same release), sign once, then `hotcode push patch.hcp --targets targets.txt
  --key K --canary 1 --soak 5m --max-parallel N --health-url ... --json`. It surveys every node,
  deploys the canary, soaks, and rolls the rest (group by group with `--group-by KEY` over the
  targets' `key=value` metadata). On failure it rolls back the nodes it changed (signed by the
  same keys, or `--rollback-file`). A rerun skips nodes already on the release. Use
  `--ttl-minutes` long enough for the whole fleet. `Hotcode.Cluster.applied?/1`, convergence,
  deadman and spread do not exist here: say so.
* **Erlang cluster, small**: `mix hotcode.deploy` rolls node by node (preflight on every node,
  health check after each, undo on failure). Set `health_check` and `settle`. Add
  `expected_nodes`. `convergence: [mode: :report]` (default) reports drift; `:converge` pulls
  missing envelopes from peers (needs `store_dir`); `:auto` adds the deadman for releases built
  with `--auto-rollback-after`. `--local` deploys to one node as a canary.
* **Large cluster**: `convergence: [mode: :spread]` on every node, the same `members_backend`
  everywhere, `metadata:` with whatever labels the human wants to select or group nodes by,
  `canary: true` on chosen nodes, a `canary_check`. Build with `--rollout-soak` (required with
  any other `--rollout-*` flag), `--rollout-canary`, `--rollout-max-unavailable` and
  `--rollout-halt-failures`. Add `--rollout-canary-match KEY=VALUE` to pick canaries by metadata,
  `--rollout-group-by KEY` to cap and order the spread per group, `--require-promote` for a
  signed go-ahead after the canaries pass, `--auto-rollback-after` to have a halted release
  undone. Push with `--canary N`, then `hotcode wait`. Size `--ttl-minutes` to cover the whole
  spread.
* **Mixed versions**: a change to anything nodes send each other takes three releases (readers;
  writers gated by `applied?/1`, built with `--requires r1 --version r2`; cleanup). Roll back only
  the newest release.
* **Migrations**: hot deploys run no Ecto migrations, and a patch does not carry
  `priv/repo/migrations`. Expand first (a release, or `mix ecto.migrate` from CI), deploy hot,
  contract in a later release (`docs/guides/limits.md#database-migrations`).

## Final report and rules of conduct

End with this report, filled in:

```
HOTCODE ADOPTION REPORT
shape:            <shape>, <fit verdict>
answers:          transport=<..> keys=<..> store_dir=<..> fleet=<..>   (or: UNANSWERED)
audit:            <warn>/<info>; hazards fixed: <list>; left as leads: <list>
classification:   <n> hot-deployable, <n> converted, <n> restart-only (table above)
restart-only:     <paths and change types that must ship as a release>
config:           trusted_keys=<count> threshold=<n> audience=<..> allowed_prefixes=<..> store_dir=<..>
tests:            <files>; result: <pass/fail/not run>
checks run:       mix compile --warnings-as-errors=<..> mix hotcode.check --strict=<..> mix test=<..>
dry run:          <done against TARGET / not done: why>
rollback rehearsed: <yes/no>
not verified:     <everything you could not run or check, plainly>
next steps for the human: <ordered list>
```

Rules:

* Never weaken trust config: no `--force`, `unsafe_allow_unsigned`, `insecure_http`, lower
  `threshold`, or broader `allowed_prefixes` than the code needs, and no unsigned-deploy flags in
  production config. Only the human decides `--accept-major`, `allow_app_restart`, `--sync-deps`,
  `--add-app`, `allow_new_apps` and `sync_deps`.
* Never commit, print or move a private key. Never add one to a repository, an image or a server.
* Make no git commits, branches or pushes unless the human asked. If asked, keep each commit small
  and reviewable (dependency and config; each conversion; tests; CI).
* Never claim a hot deploy works without running the tests and a `--dry-run` against a real node.
  If you could not run them, say so.
* State what you could not verify: anything the audit flagged that you did not read, and the
  shapes Hotcode's own tests do not cover (Cowboy transport state, a real
  `Postgrex.ReplicationConnection` host, an IPv6 wildcard listener, packed runtimes).
* Read-only on infrastructure: do not deploy, restart or roll back anything unless the human
  asked for that action on that target.
