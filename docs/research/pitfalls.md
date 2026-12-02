# Hot Code Upgrades on the BEAM: Pitfalls and Failure Modes

Legend: **[V]** verified from a cited source (numbers refer to Sources); **[I]** my inference or general OTP knowledge, not directly confirmed by a fetched page. Many "war story" claims come from Hacker News comments and one third-party guide (S9); treat them as anecdotal.

## 1. Ranked pitfalls

| # | Sev | Pitfall | Symptom | Cause | Mitigation |
|---|-----|---------|---------|-------|------------|
| 1 | Critical | Purge kills lingering processes (two-version limit) | Processes die at upgrade or on the second reload; in-flight work, transactions, requests lost | Only current+old are kept; loading a third purges old and kills processes still in it; default appup purge is `brutal_purge` [V S1,S2,S9] | Use `soft_purge` for modules with long-lived processes; `check_process_code` before; fully qualified re-entry in loops |
| 2 | Critical | Missing/incorrect appup (esp. dependencies) | `make_relup` fails ("Could not open file ... .appup"), or upgrade "succeeds" while old code keeps running | Mix releases generate no appup/relup; every app with a version change needs an appup incl. transitive deps [V S3,S4,S9] | Castle/Forecastle or hand-write; review the `mix.lock` diff; assert loaded code version in tests |
| 3 | Critical | Stored anonymous funs go stale | `BadFunctionError`/`badfun` after upgrade, often delayed one reload | Fun is bound to the module version that created it [V S5,S9] | Store `{M,F,A}`; use `&Mod.pub_fun/n` exported captures; avoid closures in state, ETS, timers, mailboxes, telemetry handlers |
| 4 | Critical | Struct / state shape changes with no `code_change/3` | `KeyError`/`FunctionClauseError`, crash, supervisor restart, state lost | Existing process state and ETS rows keep old shape; code reload does not migrate [V S9] | `code_change/3` (or `/4` for gen_statem) per stateful process; expand-then-contract reads of both shapes |
| 5 | High | Processes that never make a fully-qualified call | Old code lingers, then process killed at next purge; new code never runs in that process | Local calls stay in the code version of the running process; only `Mod.fun()` external calls switch [V S1,S2,S9] | Re-enter via `__MODULE__.loop/1`; `Task.start(M,F,A)` not `fn`; use OTP behaviours (they do it for you) |
| 6 | High | Supervisor tree changes not applied | New child not started / removed child keeps running, no error | `{update, M, supervisor}` reloads `init/1` and the spec table only; children are not started/stopped automatically; child spec `id` cannot change; order matters [V S6,S9] | Hand-written `apply` instructions (`restart_child`, `terminate_child`, `delete_child`); verify with `which_children`; or ship tree changes as a full deploy |
| 7 | High | Rollback is not symmetric | Downgrade path untested/missing; on failure node may reboot into old release | Downgrade needs its own instructions and `code_change/3` for `{down, Vsn}`; new release is provisional until `make_permanent` [V S7,S9] | Test downgrade explicitly; `check_install_release` first; keep full-deploy fallback |
| 8 | High | Consolidated protocols not reloaded | `Protocol.UndefinedError`/`UndefinedFunction` for new `defimpl`/`@derive` | Consolidated protocol modules stay at boot version [V S9]; Distillery issue reported same symptom, never confirmed fixed [V S8] | Explicitly load changed modules from the `consolidated/` dir; or full deploy when adding impls |
| 9 | High | NIFs / ports / drivers | Process killed mid-NIF call, unload timing surprises, port programs not upgraded | NIF unload only on purge; non-Erlang code has no OTP upgrade support [V S6,S9] | Don't hot upgrade native-backed modules; `soft_purge` if you must |
| 10 | High | Mixed-version operation (cluster and in-flight messages) | Messages in the mailbox or from peer nodes in old format hit new code (and vice versa); bugs reproducible only with both versions loaded | Upgrade is per-node/rolling; old messages persist [V S9; anecdote S10] | Two-release compatibility for every cross-process/cross-node message and DB schema; add-only changes |
| 11 | High | Boot-time config/state stays stale | New env, telemetry handlers, Oban queues, `persistent_term` values not applied; `compile_env` mismatch only fails at later restart | Hot upgrade does not re-run `start/2`, vm.args, or boot-time `compile_env` check; `application:set_env` values disregarded [V S7,S9] | Implement `config_change/3`; boot-test the new release before installing; treat provider/vm.args changes as full deploys |
| 12 | Med-High | Phoenix/LiveView specifics | Static digest manifest stale; open LiveViews crash on old assigns/funs; library bump touches every module (136 modules for a LiveView bump) | Endpoint not restarted; channel processes not reachable by simple `code_change`; funs in assigns/hooks [V S9] | Treat `priv/static` or LiveView/Bandit bumps as full deploys; use `&__MODULE__.hook/3`; tolerate old assigns one release |
| 13 | Medium | OTP/Elixir version change | `systools` asks for non-existent `elixir.appup`; relup failure | Runtime/stdlib upgrades are not hot-upgradable [V S9] | Pin identical toolchains for both builds; deploy fully on version change |
| 14 | Medium | Mid-upgrade ordering/dependency cycles | Run-time errors in the window between loads | Circular module/process dependencies make a safe order impossible; processes started during the window may run old code [V S7] | Small, backward-compatible steps |
| 15 | Medium | Inlining, macros, compile-time deps | Callers keep old attribute/macro-expanded values even though dependency module reloaded | Module attributes and macros expand at compile time into the caller's beam; reloading only the callee changes nothing [I] | Ensure every caller module is also in the appup (Mix recompiles them; check the diff of loaded modules); avoid hot-upgrading compile-time-config changes |
| 16 | Medium | Cluster code distribution / security | Hot-patch drift across nodes; tooling executes arbitrary code remotely | Needs tracking of what each node has patched [V S10 claim]; distribution is trusted channel [V S10] | Track patch state; keep distribution inside one security boundary |
| 17 | Low-Med | Testing gap | Quiet-node tests pass, busy-node upgrade fails | Tests with empty data/scripted traffic don't show in-flight states [V S9] | Upgrade a node with open pages, running jobs, in-flight messages; tag upgrade tests; assert code version |

## 2. Detail sections

### 2.1 Two versions and purge [V S1]
- Code server keeps current and old. Loading a third instance purges old; processes still *lingering* (direct references to the old code) are killed. `code:purge/1` kills them; `code:soft_purge/1` returns `false` and purges nothing if any exist. `erlang:check_process_code/3` detects them.
- Old code stays executable, but external calls to a module always resolve to current code.
- Consequence: two quick successive upgrades of the same module (or a reload in dev) can kill a process that never left the first version [V S2].
- In `release_handler`, appup `PrePurge`/`PostPurge` default to `brutal_purge`; change to `soft_purge` by hand so `install_release` returns `{error, {old_processes, Mod}}` rather than killing [V S9].

### 2.2 Processes that never leave old code [V S2,S9; I for general framing]
- A tail-recursive local call does not pick up new code. OTP behaviours (`gen_server`, etc.) loop through an external call in the generic module, so they upgrade; hand-rolled `spawn` loops need `__MODULE__.loop(...)`.
- `Task.start(fn -> ... end)` keeps the fun bound to the old version; start with `Task.start(Mod, :fun, args)` [V S9].
- Processes outside the supervision tree are not suspended/instructed by `release_handler`, and the upgrade still reports success [V S9].
- Timers: `timer:apply_*` with a local fun keeps old code; next upgrade yields `badfun` [V S5].

### 2.3 `code_change/3`
- Needed whenever state shape changes. For a literal struct use `%State{}` literal; calling another module that may still be old is risky [V S9]. A missing callback named in an appup crashes the process with `undef` [V S9].
- Failure behaviour: if `code_change` raises during `{update, Mod, ...}` the sys-managed process error propagates, and the release_handler install fails; failed install means reboot into the old release [V for the reboot S7]. That specific `code_change` failure path being cleanly rolled back is [I]: processes already changed may stay changed or be restarted by their supervisor, losing state.
- LiveView/channel processes cannot be reached by naive `code_change` [V S9]; Upward offers a transformer for it [V S12].

### 2.4 Supervisors [V S6]
- `{update, Module, supervisor}` also changes strategy/intensity (e.g. one_for_one to one_for_all) via the supervisor's internal state.
- Running children are unaffected by spec changes; new start fn only applies on later restart. Spec `id` can't change. New specs aren't auto-started; removed specs aren't auto-deleted. The `Modules` field in specs governs which processes get suspended for sync code replacement.
- Changing "residence" modules (gen_server/supervisor behaviour modules themselves) generally implies a restart. Included-application changes need a manual relup.

### 2.5 Appup/relup and Mix releases [V S3,S4,S6,S7]
- Mix docs: not supported out of the box because it is "very complicated to perform in practice", needs careful coding and extensive testing; blue/green, canary, rolling suggested instead. `include_erts: false` also disables hot upgrades.
- Distillery generated appups; its hot upgrade support did not survive the move into `mix release`; appups must be hand-written or produced by Castle/Forecastle/Jellyfish/Upward [V S3,S11,S12].
- Castle/Forecastle limits: no `restart_new_emulator`; `ref:` baselines may rebuild with different deps; restart transitions need an external supervisor (systemd/k8s) to restart on exit 0; upgrade stays provisional until committed [V S4,S11].
- `restart_new_emulator` must be the first relup instruction and needs heart; `restart_emulator` only once at the end [V S7].
- Interesting trap: the *old* running code executes the upgrade, so fixes to the upgrade tooling only help from the fixed version onward [V S9].

### 2.6 Native code [V S6,S9]
OTP provides no support for upgrading port programs; NIF unload only on purge. Practical rule: full deploy.

### 2.7 ETS, persistent_term, env, compile-time [V S7,S9; I where noted]
- ETS/persistent_term keep old-shaped data and stale funs; read both shapes for a release.
- Config: new `sys.config` is applied, precedence listed in S7; `config_change/3` callback fires after install. `runtime.exs` and providers are evaluated by old code. Environment is rebuilt, deleted keys removed [S9].
- `compile_env` mismatch surfaces only at next boot [V S9].
- Macros and module attributes inlined into callers [I]: ensure dependents are rebuilt and included; a hot upgrade only reloads modules whose beam changed in the relup.
- Protocol consolidation: see table #8.

### 2.8 Funs and the module/version link [V S5,S8,S9]
Local funs are closures tied to a specific module version. Survive one reload, die with `badfun` after the second. After a purge, `erlang:fun_info(F, env)` still works for inspection [S5]. Bitwalker's guess for the Distillery protocol bug was captured funs holding old protocol modules [S8, unconfirmed].

### 2.9 Mixed versions, DB, dependencies [V S9; anecdote S10]
- Replicas upgrade one at a time; messages and prepared statements span versions. In-place column type changes caused "cached plan must not change result type" for each pooled connection [S9].
- Migrations run before the upgrade against old code: must be backward compatible.
- Dependency bumps that change per-connection structs (Bandit HTTP/2 example) break open connections (`KeyError`, GOAWAY) [S9].

### 2.10 Why teams restrict or avoid it
- Mix maintainers' position: complexity, prefer rolling/blue-green [V S3].
- Claims from HN (anecdotal, unverified): Discord used hot patching extensively but mainly for emergency fixes via custom `:rpc`/`Code.eval_string` tooling; WhatsApp early on hot-loaded incrementally and built utilities to avoid loading anything that would kill processes; relups "a non-starter for anything non-trivial"; ~25% of bugs reproducible only with both code versions loaded; hot-loading untested for friendliness can crash all processes [S10]. **Correction to common belief:** I found no source saying Discord or WhatsApp abandoned hot loading; the evidence is that they use *restricted, hand-driven module loading* rather than appup/relup release upgrades.
- Elixir community tone: "distinction between relying on hot deploys and simply enjoying them" [S13 via S12 thread]; author who uses it mostly for Nerves/devices and small changes [S14].

## 3. Testing hot upgrades [V S9,S11; I partly]
- Build old and new releases in CI with same toolchain and unique versions; install old, load state, upgrade, assert code version (not only behaviour), then downgrade.
- Upgrade under load, with open LiveViews, a running job, in-flight messages, realistic data.
- Tag upgrade tests; stop deployments in `on_exit`; raise `:boot_timeout` for slow apps [S11].
- Read the generated relup: unexpectedly many modules loaded signals a dependency bump [S9].

## Sources
1. Erlang `code` module docs: https://www.erlang.org/doc/apps/kernel/code.html
2. Erlang FAQ / gotchas and lrascao write-up (two versions, local vs qualified calls, secondary): https://www.erlang.org/faq/problems , http://lrascao.github.io/fing-hot-code-load-how-does-it-work/
3. Mix.Tasks.Release docs (hot upgrades not supported, why): https://mix.hexdocs.pm/main/Mix.Tasks.Release.html
4. Castle announcement thread: https://forum.elixirforum.com/t/castle-hot-code-upgrade-support-for-elixir/55887
5. Erlang Forums, badfun after reload: https://erlangforums.com/t/function-clause-in-lists-foldl-during-live-upgrade/1576 (and search summary of related timer/fun cases; secondary)
6. OTP appup cookbook (supervisors, child specs, ports): https://www.erlang.org/doc/system/appup_cookbook.html
7. OTP release handling: https://www.erlang.org/doc/system/release_handling.html
8. Distillery issue 279 (protocols after upgrade): https://github.com/bitwalker/distillery/issues/279
9. deployex/beam-hotupgrades (third-party pitfalls guide, most specific claims here): https://github.com/deployex/beam-hotupgrades
10. HN thread, Discord/WhatsApp comments (anecdotal): https://news.ycombinator.com/item?id=42187761
11. Forecastle README: https://github.com/ausimian/forecastle
12. Elixir Forum, current approach to hot reloading: https://elixirforum.com/t/what-is-the-current-approach-to-doing-hot-code-reloading/65109 ; Upward: https://github.com/andrewtimberlake/upward
13. (quote relayed in S12 thread; original article not fetched)
14. Underjord, how I use hot code updates: https://underjord.io/how-i-use-erlang-hot-code-updates.html

Not covered/unverified: `sys:suspend` timeouts, Ecto-specific upgrade issues beyond prepared statements, and the exact rollback behaviour of a failing `code_change/3` (marked [I]).
