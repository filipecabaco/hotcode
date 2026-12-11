# Hot code reloading: state transition and rollout

Date of research: 2026-12-02. Tags: **[V]** verified against a fetched source (URL in Sources), **[I]** inference or prior knowledge, not verified in this session.

The code here (`Hot.Versioned`, `Hot.Deploy`) is a sketch made before Hotcode was built. For the real
API see `Hotcode.Versioned` and the guides.

---

## A. State transition between process versions

### A.1 Mechanics

- **`code_change/3` (GenServer) [V][S1]**: `code_change(OldVsn, State, Extra) -> {ok, NewState} | {error, Reason}`.
  - `OldVsn` is `Vsn` on upgrade and `{down, Vsn}` on downgrade.
  - `Vsn` comes from the module's `vsn` attribute. Without one it is the beam checksum, so an explicit `@vsn` makes the migration key stable [S1].
  - `Extra` is the `Extra` from `{advanced, Extra}` in the appup.
  - `{error, Reason}` fails the upgrade and rolls back to the old release [S1].
  - If the appup says `{advanced, _}` and you did not implement `code_change`, the call crashes with `undef` [S1].
  - The default stub returns the state unchanged [S8].
- **`:sys.suspend/resume/change_code` [V][S2]**: `change_code` requires the process to be suspended. A suspended process only answers system messages. `:sys.replace_state/2` swaps the state through a function. If the function raises, the original state is kept (gen_server and gen_statem) [S2]. `replace_state` is the tool for ad-hoc surgery and tests. It does not touch module versions, so it is not a migration mechanism by itself.
- **Who calls `code_change` [V]**: either the release handler through an appup `{update, Mod, {advanced, Extra}}` [S1][S6], or your own loader calling `:sys.change_code/4` (what `fly_deploy` does [S5]).
- **gen_statem [V][S3]**: `code_change(OldVsn, OldState, OldData, Extra) -> {ok, NewState, NewData}`.
  - A change made here counts as a state rename, not a state change, so no state-enter call fires [S3].
  - A change of callback mode must also be handled in `code_change`, or the server most likely crashes [S3].
  - Elixir `GenStateMachine` follows the same contract (the `{:down, vsn}` tuple on downgrade) [S3].
- **Agent [I, weakly V][S8]**: an Agent is a GenServer with a fixed internal module (`Agent.Server`). You do not own its `code_change`. Migrate with `:sys.replace_state(agent, &migrate/1)`. If you need versioned state, replace the Agent with a GenServer. The Agent docs also describe `Agent.update(pid, M, F, A)` for swapping the function, not the shape.
- **Task [I]**: short-lived. There is nothing to migrate. Old-code tasks finish on old code, which is why `:code.soft_purge` (rather than `purge`) is the safe cleanup. A long-lived `Task.Supervisor` child is just a process with a stack frame in old code.
- **LiveView [V for fly_deploy approach][S5]**: LiveView processes are GenServers owned by Phoenix, so you do not own `code_change`. `assigns` therefore live in someone else's state. `fly_deploy` does not migrate assigns. It finds LiveView pids and sends `{:phoenix_live_reload, "fly_deploy", source_path}` so they re-render with the new code [S5]. [I] Rule for assigns: new code must tolerate old-shape assigns (use `assign_new`, default to `nil`, never assume a key exists), or force a remount by dropping the socket.
- **Orphan processes [V][S9]**: a process outside the supervision tree that never had its state migrated dies when new code meets old state (reported in AppSignal's application upgrade guide). Anything that holds state in a module you reload needs a migration path.
- **Failure mode [V][S9]**: `code_change` runs synchronously during the upgrade. If it raises, the whole application upgrade fails and stays on, or reverts to, the previous version.

### A.2 Eager versus lazy migration (design discussion [I])

| | Eager (`code_change`) | Lazy (migrate on first message) |
|---|---|---|
| When | during suspend, all at once | when the process next handles a message |
| Pro | all-or-nothing; failure rolls back before traffic resumes; handlers only know the new shape | no stop-the-world pause; works for processes you cannot suspend (LiveView, Agents) |
| Con | pause scales with the slowest migration; state size matters | the handler must accept old shapes until every process has migrated; downgrade is harder; migrations never finish for idle processes |
| Use for | GenServers you own | processes you do not own, or very large state |

Hybrid that works well: eager `code_change` that only stamps and normalizes the cheap fields, plus an `upgrade/2` function reused lazily on the paths that read old data.

### A.3 Pattern: versioned state struct + `upgrade/2` clauses [I, sketch]

```elixir
defmodule Hot.Versioned do
  @moduledoc "Wraps GenServer.code_change with an explicit state-version chain."
  defmacro __using__(opts) do
    quote do
      use GenServer
      @state_vsn unquote(Keyword.fetch!(opts, :vsn))
      @vsn @state_vsn   # explicit, so OldVsn is not a beam checksum

      @impl true
      def code_change(old_vsn, state, extra) do
        from = state_vsn(state)
        to = @state_vsn
        dir = if match?({:down, _}, old_vsn), do: :down, else: :up
        # chain one step at a time: 1->2->3 (or 3->2->1 on downgrade)
        {:ok, Hot.Versioned.chain(__MODULE__, state, from, to, dir, extra)}
      rescue
        e -> {:error, {:migration_failed, Exception.message(e)}}
      end

      defp state_vsn(%{__vsn__: v}), do: v
      defp state_vsn(_legacy), do: 0   # pre-versioning state
      defoverridable code_change: 3
    end
  end

  def chain(_mod, state, v, v, _dir, _extra), do: state
  def chain(mod, state, from, to, :up, extra) when from < to,
    do: chain(mod, mod.upgrade(from, state, extra), from + 1, to, :up, extra)
  def chain(mod, state, from, to, :down, extra) when from > to,
    do: chain(mod, mod.upgrade({:down, from}, state, extra), from - 1, to, :down, extra)
end

defmodule Counter do
  use Hot.Versioned, vsn: 3
  defstruct [:count, :label, :meta, __vsn__: 3]

  # one clause per edge; each returns state at version N+1 (or N-1)
  def upgrade(0, n, _) when is_integer(n),    do: %{count: n, __vsn__: 1}
  def upgrade(1, %{} = s, _),                  do: Map.merge(s, %{label: "", __vsn__: 2})
  def upgrade(2, %{} = s, _),                  do: struct(__MODULE__, Map.merge(s, %{meta: %{}, __vsn__: 3}))
  def upgrade({:down, 3}, %__MODULE__{} = s, _), do: s |> Map.from_struct() |> Map.drop([:meta]) |> Map.put(:__vsn__, 2)
  # ... GenServer callbacks ...
end
```

Properties of this layout:
- Each version edge is one small, pure function, so it is easy to unit-test.
- Stamping `__vsn__` inside the state lets lazy migration, `:sys.replace_state`, and snapshots (ETS, disk) use the same chain.
- Downgrade clauses are optional but should exist for any version you may roll back to.

### A.4 Property-based testing of migrations [I, sketch with StreamData]

```elixir
defmodule CounterMigrationTest do
  use ExUnit.Case
  use ExUnitProperties

  property "every old state migrates to a valid current state" do
    check all old <- Generators.state_v1() do          # generator kept next to the v1 struct
      assert %Counter{__vsn__: 3} = Hot.Versioned.chain(Counter, old, 1, 3, :up, [])
    end
  end

  property "up then down is the identity on fields that exist in both versions" do
    check all s <- Generators.state_v2() do
      up = Hot.Versioned.chain(Counter, s, 2, 3, :up, [])
      assert Hot.Versioned.chain(Counter, up, 3, 2, :down, []) == s
    end
  end

  test "real process survives change_code" do
    {:ok, pid} = GenServer.start_link(Counter, nil)
    :sys.replace_state(pid, fn _ -> LegacyShapes.v1() end)   # plant old shape
    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, Counter, 1, [])               # calls code_change/3
    :ok = :sys.resume(pid)
    assert %Counter{__vsn__: 3} = :sys.get_state(pid)
  end
end
```

Keep frozen generators for every shape you ever shipped (one module per version). The check "old shape -> current shape" then guards every upgrade path, and CI fails if somebody deletes a clause. `Forecastle.UpgradeCase` and `Forecastle.Deployment` go further and run a real old-release to new-release install in a test [V][S4].

### A.5 Caveats [V/I]
- Code loaded in two versions: a process in a tail-recursive loop only moves to new code on a fully-qualified call. gen_server does that after `code_change`, but your own `spawn`-based loops must call `__MODULE__.loop/1` [I].
- Only two versions of a module can exist at once. Loading a third needs `:code.purge` first, which kills processes still running the oldest code [I, standard OTP behavior; see `code:purge` docs].
- Struct definition changes: `%Mod{}` is expanded at compile time. Callers compiled against the old struct need recompiling too (all dependents appear in the md5 diff in B.3) [I].

---

## B. Easy upload and roll of a new version on running servers

### B.1 Tool landscape (status as of 2026-12-02)

| Tool | What it does | Status | Last release | Source |
|---|---|---|---|---|
| OTP `release_handler` + `relup`/`appup` | canonical `unpack_release`, `install_release`, `make_permanent` | alive (OTP 29.1.x docs) | OTP 29.1.3 | [S6] |
| **Castle** (`ausimian`) | runtime side: `bin/castle unpack/install/commit/remove` on a Mix release. Requires Elixir 1.18+, ERTS in release | **alive, active** | 1.3.1, 2026-11-03 | [S4][S10] |
| **Forecastle** (`ausimian`) | build side: generates appup/relup (hot or restart), `upgrade_from:` baselines, `mix castle.appup.gen`, upgrade test helpers | **alive, active** | 1.2.2, 2026-11-03 | [S4][S11] |
| **fly_deploy** (`chrismccord`) | no appups; ships all beams to S3, `:sys.suspend` / `:code.load_file` / `:sys.change_code` / `:sys.resume`; forward-only | alive | 0.4.3, 2026-08-26 | [S5][S12] |
| Distillery | legacy appup/relup support for Elixir releases | **dead/superseded** by `mix release` (last release 2.1.1, 2019-07) | 2019-07-01 | [S13] |
| `rebar3_appup_plugin` | Erlang-side appup generator (for `rebar3 relup`) | alive | 2.4.11, 2026-03-26 | [S14] |
| `liveness` (hex) | **not an upgrade tool**: "a declarative busy wait" (useful for health-check polling in tests) | stale (single 2019 release) | 1.0.0, 2019-10-18 | [S15] |
| `mix_appup`, `appup` as hex package names | not found: `hex.pm/api/packages/mix_appup` and `/appup` returned 404 | not found / unverified | n/a | (fetched) |
| Phoenix code reloader, Livebook, `Mix.install`, `:c.nl/1` | dev-time reload / distribution | not verified this session | n/a | [I] |

Notes on Castle/Forecastle [V][S4]:
- `Castle.customize/1` wraps the release steps; `upgrade_from: ["tar:artifacts/my_app-1.0.0.tar.gz"]` makes `mix release` emit a tarball that contains a relup for upgrade and downgrade.
- You must write an appup per owned application (`{:update, Mod, {:advanced, []}}`), or draft one with `mix castle.appup.gen`. `mix castle.appup` checks that the appup covers the modules that changed.
- `install` resolves config providers in a temporary VM, then asks OTP to install. The version stays provisional until `commit`. A restart before commit returns to the previous permanent version.
- A relup containing `restart_emulator` makes `install` wait across a restart, with an external supervisor required.
- Limitations: no Windows, one Castle per node.

OTP semantics [V][S6]: `install_release` evaluates the relup; on error the system reboots on the old release. Only one permanent release exists. A downgrade is another `install_release`. `check_install_release(Vsn, [:purge])` speeds up install by pre-purging.

### B.2 Simpler alternatives and what they cost

1. **Ship changed beams only (fly_deploy style) [V][S5]**: no appup or relup. Detect with `:code.modified_modules()`. Four phases: suspend all affected processes, load code, `:sys.change_code/4` each, resume all. No cross-process ordering and no `Application.config_change`. It cannot change the supervision tree, add apps or deps, or upgrade NIFs. It is **forward-only**: rollback means a cold deploy [S5]. A restarted machine reapplies the stored hot upgrade on top of the base image at boot (`startup_reapply_current`, using `:c.lm()` before the tree starts) [S5].
2. **`:code.atomic_load/1` / `prepare_loading` + `finish_loading` [V][S7]**: all listed modules load at the same instant or none do. The two-step form lets you suspend between prepare and finish to minimize pause: `{:ok, prepared} = :code.prepare_loading(mods)`, suspend, `:ok = :code.finish_loading(prepared)`, resume. `finish_loading` returns `{:error, [{mod, :not_purged}]}` if an old version still exists, so purge first.
3. **`:c.nl/1`, `:erpc` multi-node, `Code.compile`, `Mix.install` [I]**: `:c.nl(Mod)` loads the module on all connected nodes from the local object code. It is fine in dev, but it has no verification, ordering, or rollback. `:erpc.multicall(nodes, :code, :load_binary, [...])` is the programmatic equivalent and gives per-node results. `Code.compile_string` in a running node compiles source and has no relation to release artifacts, so avoid it for production [I]. Phoenix reloader and Livebook are dev-only mechanisms [I].
4. **Blue/green or rolling restart [V as practice][S9]**: many production teams prefer it. `fly_deploy` itself offers `--mode blue_green` [S5]. The cost is lost in-memory state. The benefit is no code_change risk.

### B.3 Minimal design: upload, verify, diff, load, roll

```
HTTP POST /deploy (tar.gz of ebin/*.beam + manifest.json + signature)
  -> verify signature
  -> stage to disk (never in /ebin yet)
  -> diff by md5: new_beam_md5 != Mod.module_info(:md5)
  -> compute order and affected processes
  -> :code.prepare_loading(changed)         # parses beams, no effect on running code
  -> suspend affected pids (:sys.suspend)   # all before any load (fly_deploy lesson)
  -> :code.purge / soft_purge old versions
  -> :code.finish_loading(prepared)         # atomic
  -> :sys.change_code(pid, Mod, old_vsn, extra) for each pid
  -> :sys.resume all
  -> health check; on failure -> rollback (below)
  -> later: :code.soft_purge(Mod) for each, once old code is unreferenced
```

Sketch [I]:

```elixir
defmodule Hot.Deploy do
  # 1. verify: Ed25519 over the SHA-256 of the manifest; manifest lists {module, md5}
  def verify!(manifest_bin, sig, pub), do: true = :crypto.verify(:eddsa, :none, manifest_bin, sig, [pub, :ed25519])

  # 2. diff: only modules whose md5 differs (or are not loaded)
  def changed(new_beams) do
    for {mod, bin} <- new_beams,
        :erlang.md5(bin) != safe_md5(mod),   # beam file md5 differs from the loaded module
        do: {mod, bin}
  end
  defp safe_md5(mod) do
    Code.ensure_loaded?(mod) && mod.module_info(:md5)   # compile-info md5; see caveat below
  end

  # 3. affected processes: those whose current code is a changed module
  def affected(mods) do
    for pid <- Process.list(),
        {:dictionary, d} = Process.info(pid, :dictionary),
        {:"$initial_call", {m, _, _}} <- [List.keyfind(d, :"$initial_call", 0) || {nil, {nil, nil, 0}}],
        m in mods or Enum.any?(mods, &(:erlang.check_process_code(pid, &1) )),
        do: pid
  end

  def roll(new_beams) do
    changed = changed(new_beams)
    mods = Keyword.keys(changed)
    old = for m <- mods, Code.ensure_loaded?(m), do: {m, m.module_info(:attributes)[:vsn], current_binary(m)}
    {:ok, prepared} = :code.prepare_loading(for {m, b} <- changed, do: {m, ~c"hot/#{m}.beam", b})
    pids = affected(mods)
    try do
      Enum.each(pids, &:sys.suspend(&1, 10_000))
      Enum.each(mods, &(:code.purge(&1)))
      :ok = :code.finish_loading(prepared)
      for pid <- pids, m <- [initial_module(pid)], m in mods, do: :ok = :sys.change_code(pid, m, old_vsn(old, m), [])
      :ok
    catch kind, err -> {:error, rollback(old, pids, {kind, err})}
    after
      Enum.each(pids, &(try do :sys.resume(&1) catch _, _ -> :ok end))
    end
  end
end
```

Caveats and open points (all [I] unless noted):
- **md5**: `module_info(:md5)` is the md5 stored in the beam. For a faithful comparison, compute the md5 from the same representation on both sides, or compare with `:beam_lib.md5/1` on the staged beam against the loaded module's md5. Do not compare a hash of the whole file with the stored md5. Also `:code.modified_modules()` compares disk with loaded code and is what fly_deploy uses [V][S5].
- **Ordering**: `fly_deploy` explicitly has no ordering and relies on suspending everything first [V][S5]. To do better, compute the dependency graph with `:xref` or `Mix.Tasks.Xref` (struct, macro, and behaviour users), and load in dependency order inside the single `finish_loading` call. `atomic_load` already makes the group atomic [V][S7], so ordering mostly matters for `code_change` order, not load order.
- **Rollback**: keep the previous beams (the binaries you captured before loading) in memory and on disk, and keep the previous state versions. Rollback = repeat the same cycle with old beams, and `code_change` receives `{:down, vsn}`, so you must ship downgrade clauses. Only two code versions exist per module, so after a roll you must `soft_purge` before another rollback or roll. The OTP release handler reboots on the old release when install fails [V][S6], while fly_deploy is forward-only [V][S5]. The design above has to implement rollback itself.
- **Cluster roll**: use `:erpc.call(node, Hot.Deploy, :roll, [beams], timeout)` one node at a time, or in small waves. After each node, run a health check (HTTP or `:erpc` probe of a canary `GenServer.call`), wait `liveness`-style until healthy, then continue. Halt and roll back the touched nodes if a check fails. During the roll the cluster runs mixed versions, so messages and `:erpc`/distributed `GenServer.call` between nodes must be tolerant of both versions (make the protocol additive) [I].
- **Boot persistence**: a node that restarts must come up on the new code (fly_deploy reapplies at startup [V][S5]; Castle uses `releases/` and `commit` [V][S4]). Otherwise a crash reverts you silently.
- **Not hot-loadable [V][S5]**: NIFs, port drivers, supervision tree shape, new apps, ERTS or OTP version. For these use a cold or rolling deploy, or Castle with `restart_emulator` [S4].
- **Security**: the upload endpoint is remote code execution by design. Require a signature (pinned public key on the node, key not on the server that handles the upload), mTLS or auth on the endpoint, and an allow-list of module name prefixes. Never auto-load from user-supplied paths [I].
- **Process suspension scope**: suspending everything that runs changed code, including supervisors, blocks their `call`s for the duration. fly_deploy reports typical suspension under about 1 second and a configurable `suspend_timeout` default of 10 s [V][S5].

### B.4 Recommendation [I]

- If you only need "ship new logic to GenServers you own": build the fly_deploy-style flow (changed beams only), add the versioned-state macro (A.3), and add a real rollback. It is a small amount of code on top of `:code.prepare_loading` / `finish_loading` and `:sys.*`.
- If you need audited, reversible upgrades with ordering guarantees and downgrade scripts: use Castle + Forecastle (both active as of Nov 2026) and spend the effort on appups and upgrade tests (`Forecastle.UpgradeCase`) [S4].
- If upgrades are rare or state is disposable: rolling restart.

---

## Sources

- [S1] gen_server (code_change/3), OTP 29.1.3: https://www.erlang.org/doc/apps/stdlib/gen_server.html
- [S2] sys (suspend, change_code, replace_state): https://www.erlang.org/doc/apps/stdlib/sys.html
- [S3] gen_statem (code_change/4, state rename, callback mode): https://www.erlang.org/doc/apps/stdlib/gen_statem.html
- [S4] Castle README (Forecastle, appup/relup, `bin/castle`, testing): https://hexdocs.pm/castle/readme.html and https://github.com/ausimian/castle
- [S5] fly_deploy README (phases, limitations, rollback, LiveView): https://github.com/chrismccord/fly_deploy
- [S6] release_handler (unpack_release, install_release, make_permanent): https://www.erlang.org/doc/man/release_handler and https://www.erlang.org/doc/system/release_handling.html
- [S7] code (atomic_load, prepare_loading, finish_loading): https://www.erlang.org/doc/apps/kernel/code.html and https://www.erlang.org/doc/apps/erts/codeloading
- [S8] Elixir Agent and GenServer docs: https://hexdocs.pm/elixir/GenServer.html and https://hexdocs.pm/elixir/main/Agent.html
- [S9] AppSignal, application code upgrades: https://blog.appsignal.com/2021/09/14/application-code-upgrades-in-elixir.html ; hot code reloading guide: https://blog.appsignal.com/2021/07/27/a-guide-to-hot-code-reloading-in-elixir.html ; forum thread on clustered deployments: https://elixirforum.com/t/are-you-using-a-clustered-elixir-deployment/32988/
- [S10] hex.pm castle: https://hex.pm/api/packages/castle
- [S11] hex.pm forecastle: https://hex.pm/api/packages/forecastle
- [S12] hex.pm fly_deploy: https://hex.pm/api/packages/fly_deploy
- [S13] hex.pm distillery: https://hex.pm/api/packages/distillery
- [S14] hex.pm search "appup" (rebar3_appup_plugin): https://hex.pm/api/packages?search=appup&sort=recent_downloads
- [S15] hex.pm liveness: https://hex.pm/api/packages/liveness

Not covered / not verified: Livebook runtime internals, Phoenix code reloader internals, Gigalixir hot-upgrade story, `rebar3 relup` details, a Hex package called `mix_appup`, property-based-testing prior art for code_change. Treat the corresponding statements as inference.
