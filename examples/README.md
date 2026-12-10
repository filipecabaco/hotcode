# Examples

Two examples. [`k8s/`](k8s/README.md) runs a clustered Phoenix LiveView dashboard as a
StatefulSet on a local Kubernetes (OrbStack): twelve versions moved forward and back with
`k8s://` targets from a container shaped like a CI deploy job, a regression caught by the
health-gated roll, pods that catch up before they are Ready, HTTP/1.1,
HTTP/2, HTTP/3 and UDP traffic that a deploy does not drop, and a control panel to drive it.
See the guide [Containers and Kubernetes](../docs/guides/containers.md).

The other is the whole library at work: [`pulse/`](pulse/README.md) is a small Phoenix
Channels app with Ecto/Postgres, a Rust NIF, a raw TCP feed and a second OTP application, with
its versions inside it. It runs as three nodes connected by Erlang distribution. You move the
cluster forward and back with the real `mix hotcode.*` tasks while a separate checker, a
different OS process that knows nothing about Hotcode, holds websockets and TCP connections open
to all three nodes, verifies every answer and shows that nothing fails while versions move. Run
it from the repository root:

```
elixir examples/pulse/demo.exs        # everything, automated, with a verdict (about 4 minutes warm)
elixir examples/pulse/tui.exs         # the same, as a live terminal dashboard
```

It needs `elixir`, `mix`, `cargo`, `epmd` (it comes with Erlang), PostgreSQL's command-line
tools (`initdb`, `pg_ctl`, `createdb`, `psql`) and nine ports: 4043, 4044 and 4752 for
`pulse_a`, 4053, 4054 and 4762 for `pulse_b`, 4063, 4064 and 4772 for `pulse_c`. The Erlang
cookie is random per run. See its README for what each node is given.

### What it shows, and what it does not

Every row is checked, by the checker from outside or by `demo.exs` against the checker's
recording and what the mix tasks printed, and turns the verdict red when it does not hold. The
one exception is the audit trail: `ctl.exs` reads back what each node recorded about the
cluster (pulls, the deadman), and `demo.exs` checks those lines; the per-deploy entries are
written and not read.

| feature | where |
|---|---|
| a rolling deploy across three nodes (`Hotcode.Rollout`): preflight on every node, then node by node, each behind a health gate; pulse_a's version table (`Hotcode.Cluster.members/0`) then shows every node on the new release | every `up`; v2 |
| a mixed cluster: two releases answering at once, every answer verified, ticks crossing releases between nodes in both directions | v3 on a and b only, c still on v2 |
| `--requires` across nodes: a release naming one that is live on two nodes but not on the third is refused at `:plan` by that node, before any node runs it | v4, while c is behind |
| converging forward (`convergence: [mode: :converge]`): a node that is behind pulls the signed envelope from a peer's `store_dir`; in `:report` it does not | c catches up with v3 |
| a roll one node cannot take: its health gate fails, and the nodes already done are undone | v6, first try |
| one node's `before_deploy` veto stops the whole roll at `:plan` | v8, first try |
| the deadman rollback (`--auto-rollback-after 10s`, mode `:auto`): the node that cannot follow gives up pulling, nothing is undone in `:converge`, then the coordinator undoes the release on the nodes that took it, with 3 of 3 nodes visible; the audit trail says why | v8 on a and b only |
| signed deploys over HTTP, signed rollback, the audit trail | every move |
| the two-signer threshold: `build`, `sign` by each, `push`; one signature refused | every move needs two; v10 goes the long way |
| automatic struct migration in live processes (Phoenix channels) | v2 |
| a change of reply format, every client converging on the newest | v2, v3 |
| a new Rust NIF side by side behind a facade, an additive Postgres migration first | v3 |
| a release refused because its migration raises, undone automatically | v4 |
| a release refused because it could not be rolled back (no `downgrade/2`) | v5 |
| a dependency bump, classified by semver, and undone by a rollback | v6 |
| a regression that only the checker sees, while it is live | v7 |
| hooks: `before_deploy` vetoes during a maintenance window, `after_deploy`/`after_rollback` announce every move | v8 (vetoed, then deployed), every move |
| supervision-tree reconciliation: a child added, then used by the NEXT deploy, removed by the rollback | v8, v9 |
| `Hotcode.Swap` through the holder: a child spec change with `retain_state`, the process owning 4 TCP connections replaced, no byte lost or repeated | v9 and its rollback |
| `Hotcode.Swap.swapping?/0` in `terminate/2`: the replaced feed process closes nothing; a real shutdown says `bye` and closes | v9 and its rollback; `ctl.exs restart` |
| ETS rows migrated with `Hotcode.Table`: `upgrade/2` on deploy, `downgrade/2` on rollback; the table kept by the keeper while its owner is replaced | v11 and its rollback; v9 |
| a release refused because its table could not be rolled back (no `downgrade/2` clause), rows untouched | v12 |
| `--requires`: a release naming a rolled-back release is refused before anything loads; naming a live one, accepted | v11 |
| the CLI contract: `--json` on every `mix hotcode.deploy`, exit 0 when deployed, 4 when refused before loading, 5 when loaded and put back; `mix hotcode.status --json` | every `up`; the veto (4); v4, v5, v12 (5); `ctl.exs restart` |
| in-place application restart (`Hotcode.AppSwap`): `--restart-app` signed plus `allow_app_restart`; refused without the flag; its worker's state kept | v10 and its rollback |
| persistence: the node restarted from its v1 checkout comes back on the deployed version by itself, and rolled-back patches stay gone | `ctl.exs restart` after v3 |
| Postgres untouched: the same backends, one row per answer | the checker |

Not in `pulse`, so covered only by the test suite and the guides: a **partition** (a node cut
off and healed; `test/support/test_cluster.ex` turns off Erlang's auto-connect to do it
reliably); a **fork** (two releases that are not in each other's history, never resolved
automatically); the deadman's other rails one by one (a minority, an unreachable node on the
head, a release another requires, never twice, a failed undo not retried:
`test/cluster_autorollback_test.exs`); and the `Hotcode.Cluster.applied?/1` gate in a sender.
pulse changes no message between its nodes that a receiver has to read: its ticks and notices
cross nodes, but the channel processes pass them to clients untouched. See the
[clusters guide](../docs/guides/clusters.md).

Also not shown: dynamic children re-adopted after an application restart
(`c:Hotcode.Hook.after_app_restart/1`, `test/app_swap_test.exs`); replacing a NIF *in place*
inside a restarted application (Rustler libraries cannot be upgraded in place; pulse ships a new
NIF module instead, v3); casts and calls waiting in a swapped process's mailbox being re-sent to
the new one (the feed's clients talk over TCP, whose bytes the holder keeps; the checker sees none
lost); and `mix hotcode.check`, the Credo rules. pulse does not depend on Credo: it would add
Credo and its dependencies to both checkouts of every run, and the rules would flag pulse's NIF
modules, which it ships on purpose.

## `pulse/`: the project, its versions, and a checker

```
examples/pulse/
  ctl.exs        elixir ctl.exs start | up [--only a,b] [--auto-rollback-after 10s] | down | goto N
                 | maintenance on|off [a,b,c] | health a|b|c fail|ok
                 | cluster [mode MODE [a,b,c] | wait [converged|gave-up]] | restart | status | stop
  check.exs      the bench and liveness checker, a separate OS process, on all three nodes
  demo.exs       both of the above, every move, a verdict
  tui.exs        the demo as a live terminal dashboard (Breeze)
  lib/ ...       version 1
  stats/         a second OTP application, started by the first, restarted in place by v10
  versions/vN    what version N changes, in full
```

Start the nodes, run the checker in a second terminal, then `elixir ctl.exs up` and
`elixir ctl.exs down` as often as you like. The checker shows each version taking over on each
node, how long each long-lived client took to receive the new reply format (tens of
milliseconds: its next request), the process behind each node's TCP connections being
replaced, every hook notice, and any failure the moment it happens.

`ctl.exs up` runs `mix hotcode.deploy --json` against pulse_a, which rolls the release across
the three nodes, and prints the exit code and the result line, as a CI job would read them.
`ctl.exs cluster` prints the version table and what each node's convergence is doing.

| v | change | what it shows |
|---|---|---|
| 2 | a struct in every channel process's assigns gains a field; the reply format changes | rolled across the three nodes, one after another; state of live Phoenix channel processes migrated with no configuration and no migration code |
| 3 | a **new Rust NIF module** beside the old one; a Postgres column added first (expand); the reply nests the checksum | pushed to a and b only: c answers v2 meanwhile, then **pulls v3 from a peer** by itself; no restart, no socket touched |
| 4 | a state migration that raises on the live ticker; signed with `--requires` v3 | first **refused at `:plan` by c**, which lacks v3; then **refused** and undone; no client sees it |
| 5 | a state migration with its `downgrade/2` clause missing | **refused at deploy time**: it could not have been rolled back |
| 6 | **dependency bump**: phoenix 1.8.16 -> 1.8.17, jason 1.4.4 -> 1.4.5 | first **undone** when c's health gate fails; then `Phoenix.Channel.Server` replaced under 18 live channels on three nodes |
| 7 | a **regression**: wrong checksums, skipped tick numbers | seen from outside, only while it is live; rolled back, and later versions are built without it |
| 8 | a **new supervisor child** (`Pulse.Census`); first tried during c's maintenance window | **vetoed** at `:plan` by c's `before_deploy` hook; pushed to a and b with a 10 s **deadman** policy and **undone** by it; then deployed: the child is started in each running tree, nothing uses it yet |
| 9 | the ticker uses the census (ticks count the clients); the TCP feed's **child spec changes** | expand then contract; each node's feed process is **replaced through the holder**, its 2 connections and their counts kept |
| 10 | a new `Application.start/2` in the **stats application** | pushed with one signature: refused; with two but no `--restart-app`: refused; then **restarted in place**, its counter's state kept, no channel touched |
| 11 | the feed's **ETS table** gains a byte count per row (`Hotcode.Table`, vsn 2) | the rows are rewritten by `upgrade/2` while the feed process is suspended; signed with `--requires` v7 first (refused, exit 4: v7 was rolled back), then v10 |
| 12 | the table changes again, with no `downgrade/2` for the new shape | **refused** (exit 5): the rows go back as they were, the feed keeps counting |
| down | v11 -> v10 -> v9 -> v8 -> v6 -> v3 | the rows downgraded, the stats app restarted again, the feed process swapped back, the census removed, the bump undone |
| restart | the three VMs stopped and started again | the feed says `bye` to a connection open across the stop; each node comes back on v3 from its store with no deploy; a second checker run then goes down to v1 |

The full code of every change, the real output and how to make the checker fail are in
[pulse/README.md](pulse/README.md).

## What the examples found

Watching a real application from the outside found problems that the unit tests did not. All
are fixed, each with a regression test that fails without the fix.

Found by `pulse`:

1. **A release that could not be rolled back was accepted.** A missing `downgrade/2` clause
   showed up only at rollback time, when the process holding that state had to be killed. The
   loader now runs the downgrade chain on a copy of each migrated state before it commits, and
   refuses the deploy naming the missing clause.
2. **A `FunctionClauseError` raised inside a matching `upgrade/2` clause** (a helper that did
   not match) was reported as "no such step". It is now a failed step, with its message.
3. **A failed `code_change` reached the operator as `{:error, {:error, reason}}`** instead of
   the documented `reason`.
4. **The mix tasks looked for consolidated protocols where current Elixir no longer writes
   them** (`_build/ENV/consolidated` instead of `_build/ENV/lib/APP/consolidated`). Without
   them a patch compares the *unconsolidated* protocol beams of allowed dependencies
   (`Jason.Encoder`, say) with the consolidated ones the node runs, and ships them.
5. In the example itself: the node and the dev checkout resolved their dependencies separately
   and got different versions of `decimal`; `mix.lock` is now part of every version.
6. **Hooks were silently skipped under `mix run`.** With interactive code loading a hook module
   nothing had called yet is not loaded, `function_exported?/3` answered false, and every hook
   (the `before_deploy` veto included) was ignored. Hooks are now loaded before they are called.
7. **A channel request could run half on the old code and half on the new.** A Phoenix channel
   process runs `PulseWeb.RoomChannel` inside `Phoenix.Channel.Server`, so it was not suspended
   when RoomChannel changed; one run of the checker caught a reply tagged v3 in the v2 format (a
   `stray_switch`). Processes whose initial call is in a changed module are now suspended too.
8. **Rolling back a release whose state version did not change killed the process.**
   `Hotcode.Versioned` had no clause for `{:down, vsn}` to the same `vsn`, so a rollback of v9
   (the ticker's code changed, its state did not) reported "unsupported transition" and the
   ticker was killed, restarting its tick numbers.
9. **A rolled-back child spec change stayed** (found while writing v9, by reading the loader;
   the checker now sees the fix work: the feed process is swapped back by the rollback). On
   rollback a supervisor re-read its `init/1` while the new code was still loaded, so it kept
   the new child spec and the child was never put back. Supervisors now re-read their children
   once the old code is back.
10. **A patch re-applied at boot and then rolled back was not revoked** (found while writing the
    restart step, by reading the store): the boot replay did not pass the patch's sequence
    number, so a copy of its file could come back at the next boot.
11. Not a bug, a limit, now documented: after an in-place application restart the new workers
    run on fresh state for a moment before their old state is restored. pulse's stats counter
    answers `:not_ready` until its state arrives (see
    [Restart-free replacement](../docs/guides/restart-free.md#between-start-and-restore)).
12. **A release refused for its table migration ran for a moment** (found while writing v12): it
    was loaded while the rows were rewritten and checked, and processes the deploy does not
    suspend ran it. The first v12 also changed `Pulse.version/0`, and 4 channel replies tagged
    v12 reached clients before the refusal (`refused_release_answered` and a `STRAY` switch).
    Table and `Hotcode.Versioned` chains are now checked on shadow copies before anything is
    loaded. v12, v4 and v5 still change only the modules the deploy suspends, as written then.
13. A limit, seen on three nodes: a brand-new channel that joins while a deploy or rollback
    replaces modules one by one is not suspended, and its first request can run half on each
    release. Twice during the rollback v3 -> v2 a new client got version 2 in reply format 3, and
    once during the push of v3 version 3 in format 2 (right count and checksum each time). The checker now tolerates exactly that mix, only for a request
    that overlaps a move of its node, and lists each one (see pulse's README).

Found by earlier examples (`ten_versions`, `live_edge`, `tcp_counter`, `in_vm_upgrade`,
`socket_handoff`; removed in favour of `pulse`, they remain in the git history):

1. *Do not ship code that depends on something the same deploy creates.* A session that called
   a supervisor child added by the same deploy crashed for a moment: children start after
   processes resume. Add the child in one deploy, use it in the next (pulse v8 and v9).
2. *Callers of a process that may be swapped must tolerate a gap.* While a child is swapped its
   registered name briefly does not exist. See
   [Restart-free replacement](../docs/guides/restart-free.md#when-others-call-the-process-you-swap).
3. A module an earlier patch *added* was not attributed to its application, so a later patch
   could not remove it. Patches now carry the owner of every module.
4. A struct that changes inside a process the patch does not touch (a LiveView, a channel, a
   session holding a dependency's struct) was not migrated. Hotcode now reaches any process
   running code under `allowed_prefixes` that holds a changed struct, found by looking at its
   state rather than by suspending everything (which deadlocked two processes that call each
   other).
5. LiveView processes report `{MyView, :mount, 3}` as their initial call and channels
   `{MyChannel, :join, 3}`, not `{_, :init, 1}`; `allowed_prefixes: ["Edge"]` does not match
   `EdgeWeb` (prefixes match whole module segments); connection processes must be
   `restart: :temporary` or their supervisor takes itself down.

## Tests double as examples

`test/` contains scenarios that go further than these demos: two nodes rolled with a failing
health check, applications restarted in place with a live socket, dynamic children re-adopted
by a hook, two applications where the second fails to start, a rolled-back patch trying to
return from the store, and hostile envelopes. Their fixtures live in `test/fixtures/`.
