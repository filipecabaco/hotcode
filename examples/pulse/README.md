# pulse: moving a live three-node Phoenix cluster between versions, and proving nothing broke

A small Phoenix Channels app (a websocket, `room:lobby`) with Ecto and Postgres, a Rust NIF, a raw
TCP feed backed by an ETS table, and a second OTP application. Its next eleven versions are in
`versions/vN`. It runs as three nodes, `pulse_a`, `pulse_b` and `pulse_c`, connected by Erlang
distribution and sharing one Postgres. You move the cluster forward and back with the real
`mix hotcode.*` tasks, while a separate checker holds websockets and TCP connections to all three
nodes and verifies every answer. Every deploy and rollback needs two signatures (alice and bob).

## Run it

Two terminals, from this directory (`examples/pulse`).

Terminal 1, the nodes and the moves:

```
elixir ctl.exs start      # throwaway Postgres, three nodes on v1, a dev checkout, two signing keys
```

Terminal 2, the checker (leave it running until the nodes are restarted):

```
elixir check.exs          # press q or Ctrl-C at the end for the tables and the verdict
```

Terminal 1 again, one move at a time:

```
elixir ctl.exs up                 # v2: rolled across a, b, c; a struct in every channel gains a field
elixir ctl.exs cluster mode report c      # c only watches from now on: it will not pull
elixir ctl.exs up --only a,b      # v3: a new Rust NIF + a Postgres column, on a and b only: c is behind
elixir ctl.exs up                 # v4, signed with --requires v3: REFUSED at :plan by c, which lacks v3
elixir ctl.exs cluster mode converge c    # c may pull now
elixir ctl.exs cluster wait       # c pulls v3 from a peer's store by itself; the cluster is on one release
elixir ctl.exs up                 # v4: REFUSED by the nodes (its state migration raises)
elixir ctl.exs up                 # v5: REFUSED by the nodes (it could not be rolled back)
elixir ctl.exs health c fail      # c's health gate fails from now on
elixir ctl.exs up                 # v6: rolled until c, whose health gate fails; UNDONE on every node it reached
elixir ctl.exs health c ok
elixir ctl.exs up                 # v6: a dependency bump, phoenix 1.8.16 -> 1.8.17 and jason 1.4.4 -> 1.4.5
elixir ctl.exs up                 # v7: a deliberate REGRESSION
elixir ctl.exs down               # back to v6 (later versions are built without v7)
elixir ctl.exs maintenance on c   # c's before_deploy hook now vetoes every deploy
elixir ctl.exs up                 # v8: VETOED by c at :plan, nothing changes anywhere
elixir ctl.exs up --only a,b --auto-rollback-after 10s   # v8 on a and b, signed with a deadman policy
elixir ctl.exs cluster wait gave-up       # c's pulls are vetoed, it gives up; in :converge nothing is undone
elixir ctl.exs cluster mode auto  # the deadman may act: v8 is undone on a and b
elixir ctl.exs cluster wait       # the cluster is on v6 again
elixir ctl.exs cluster mode converge
elixir ctl.exs maintenance off c
elixir ctl.exs up                 # v8: a new supervisor child, started by the deploy; nothing uses it yet
elixir ctl.exs up                 # v9: the child is used; the TCP feed's process is REPLACED, its connections kept
elixir ctl.exs up                 # v10: two people sign; the stats application is restarted IN PLACE
elixir ctl.exs up                 # v11: the feed's ETS rows are rewritten; signed with --requires
elixir ctl.exs up                 # v12: REFUSED by the nodes (its table could not be rolled back)
elixir ctl.exs goto 3             # down x5: v10, v9, v8, v6, v3 (each undone, the rows, the tree and the app included)
```

Then q in terminal 2 (the checker's verdict), and in terminal 1:

```
elixir ctl.exs restart            # the three VMs are stopped and started again: they come back on v3 by themselves
elixir ctl.exs goto 1             # (with `elixir check.exs` running again) down x2: v2, v1
elixir ctl.exs cluster            # the version table, and what each node's convergence is doing
elixir ctl.exs status             # what runs now, what `up` and `down` would do
elixir ctl.exs stop               # stops the nodes and Postgres (only what `start` started) and removes it all
```

Or everything at once, with a verdict at the end and a non-zero exit on any failure:

```
elixir demo.exs           # about 4 minutes (the first run also builds the deps and two Rust crates)
elixir tui.exs            # the same as a live terminal dashboard (Breeze); closes itself after the verdict
```

`tui.exs` also replays a recording without a node (`--replay FILE [--speed 4]`, where FILE is
what `check.exs --out FILE` wrote), renders the last frame of one as text (`--frame FILE`), and
takes `--manual` (press n for each move), `--hold` (keep the screen after the verdict), `--exit`
(leave as soon as the verdict is in) and `--keep`. Its "on" panel lists the clients of each node
by the version and format they get (`a v3/f3`, `c v2/f2`).

You need `elixir`, `mix`, `cargo`, `epmd` (it comes with Erlang; the first node starts it) and
PostgreSQL's `initdb`, `pg_ctl`, `createdb` and `psql` on the `PATH`, network access the first time
(hex and crates.io), and these ports free:

| node | websocket | TCP feed | deploys (HTTP) |
|---|---|---|---|
| `pulse_a@127.0.0.1` | 4043 | 4044 | 4752 |
| `pulse_b@127.0.0.1` | 4053 | 4054 | 4762 |
| `pulse_c@127.0.0.1` | 4063 | 4064 | 4772 |

Postgres is a throwaway cluster on a free port, under the system temp directory; nothing touches
a database you already run. Erlang distribution uses `epmd` (4369) and a port it picks per node.
The cookie is random per run and kept in the run file, `$PULSE_RUN` (default
`<tmp>/hotcode_pulse.run.json`). `ctl.exs start` prints how to attach a shell with it.

### The three nodes

`ctl.exs start` compiles v1 once and copies the build to `WORK/nodes/a/app`, `.../b/app` and
`.../c/app`, the way three hosts get one release image. The copies are identical, so a patch built
against one node fits all three. Each node is `mix run --no-halt` in its copy, with
`-name pulse_X@127.0.0.1 -setcookie COOKIE` and its own environment:

| variable | what | a | b | c |
|---|---|---|---|---|
| `WEB_PORT`, `FEED_PORT`, `DEPLOY_PORT` | its ports | 4043, 4044, 4752 | 4053, 4054, 4762 | 4063, 4064, 4772 |
| `PULSE_STORE` | `store_dir`: its signed patches and its `audit.log` | `WORK/nodes/a/store` | `.../b/store` | `.../c/store` |
| `PULSE_HOOK_LOG` | what its `Pulse.Hooks` writes | `WORK/nodes/a/hooks.log` | ... | ... |
| `PULSE_MAINTENANCE` | the flag its `before_deploy` hook looks at | `WORK/nodes/a/MAINTENANCE` | ... | ... |
| `PULSE_UNHEALTHY` | the flag its health gate looks at | `WORK/nodes/a/UNHEALTHY` | ... | ... |
| `PULSE_PEERS` | `expected_nodes`: all three names | same on all three | | |

The rest of the configuration is the same [`config/runtime.exs`](config/runtime.exs) on every node
(excerpt [under v1](#v1-the-app-that-is-running)). Its convergence timings are short, for the demo.
`ctl.exs cluster mode MODE [a,b,c]` changes the mode on running nodes; Hotcode reads it on every
check.

Hotcode probes the `expected_nodes` every second, and Erlang distribution connects on first
contact, so the nodes find each other. `start` waits until each one sees the other two and its
version table lists all three. `ctl.exs` joins as a hidden node to read the version table and to
set the mode. A hidden node is not in `Node.list/0`, so it is never a deploy target. Every deploy,
rollback and status goes through the mix tasks over HTTP.

### The commands behind `ctl.exs`

`ctl.exs` runs the mix tasks in the dev checkout (`WORK/dev`) and prints what they say. An `up` is

```
mix hotcode.deploy http://127.0.0.1:4752 --json --key WORK/keys/alice.key --key WORK/keys/bob.key
```

pulse_a receives it and rolls it across the cluster (`Hotcode.Rollout`): every node is asked for
a preflight first, then each node in turn deploys, waits 600 ms and runs its health gate. A
failure undoes the nodes already done. A `down` is `mix hotcode.rollback` with the same two keys.
Holding both keys in one place is a shortcut for the demo.

With `--json` the last line of the output is the result as JSON, and the exit code says what
happened (see the [CI guide](../../docs/guides/ci.md#exit-codes-and---json)). `up` prints both:

```
  --json: exit 0, ok true, status deployed, 3 node(s)                    # deployed (one answer per node)
  --json: exit 4, ok false, error.kind refused (exit_code 4)             # refused, no node ran it (the veto, --requires)
  --json: exit 5, ok false, error.kind failed (exit_code 5)              # the roll failed, nothing is left of it (v4, v5, v12, the health gate)
```

After a roll, `up` waits (8 s at most) until pulse_a's version table shows all three nodes `:up`
on the new release.

`up --only a,b` builds once against pulse_a, both sign, and the same file is pushed to each named
node alone (`--local`: no roll to its peers):

```
mix hotcode.build http://127.0.0.1:4752 --out WORK/v3-only.hcp --key WORK/keys/alice.key [--requires P] [--auto-rollback-after 10s]
mix hotcode.sign WORK/v3-only.hcp --yes --key WORK/keys/alice.key
mix hotcode.sign WORK/v3-only.hcp --yes --key WORK/keys/bob.key
mix hotcode.push WORK/v3-only.hcp http://127.0.0.1:4752 --local --json --key WORK/keys/alice.key
mix hotcode.push WORK/v3-only.hcp http://127.0.0.1:4762 --local --json --key WORK/keys/alice.key
```

`--requires` names releases that must be live on every node. v4 is signed with v3's patch, and v11
is deployed twice:

```
mix hotcode.deploy http://127.0.0.1:4752 --json --requires V7_PATCH --key ... --key ...    # refused: requires_not_applied
mix hotcode.deploy http://127.0.0.1:4752 --json --requires V10_PATCH --key ... --key ...   # deployed
```

v10 goes the way two people would:

```
mix hotcode.build http://127.0.0.1:4752 --out WORK/v10.hcp --key WORK/keys/alice.key
mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/alice.key
mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key    # refused: insufficient_signatures
mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/bob.key
mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key    # refused: nobody asked for the restart
mix hotcode.build http://127.0.0.1:4752 --out WORK/v10.hcp --key WORK/keys/alice.key --restart-app pulse_stats
mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/alice.key
mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/bob.key                       # shows RESTARTS: pulse_stats (in place)
mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key    # deployed
```

`--yes` skips the question `mix hotcode.sign` asks after showing what the signature authorizes.

The other commands:

* `maintenance on|off [a,b,c]` creates or removes `WORK/nodes/X/MAINTENANCE`, which a node's
  `before_deploy` hook looks at. `health X fail|ok` does the same with `UNHEALTHY` and the health
  gate.
* `cluster mode` calls `Application.put_env(:hotcode, :convergence, ...)` on each node over
  distribution.
* `cluster wait` polls until all three nodes run one release and each node's lineage is
  `:converged`, then prints each node's `Members.report/0` and what its audit trail
  (`store/audit.log`) recorded about the cluster. `cluster wait gave-up` waits until every lagging
  node's converge state is `:failed` and the head release's deadman deadline has passed.
* `restart` opens a connection to pulse_a's feed, stops the three VMs with SIGTERM, reads what the
  feed said on that connection, starts each node again in its copy (which still holds v1 on disk)
  and runs `mix hotcode.status --json`.

## The cluster, step by step

Every `up` is a rolling deploy across the three nodes. `demo.exs` also checks these six things,
which need more than one node:

1. **A rolling deploy.** v2 reaches the nodes one after another, about 700 ms apart (the deploy,
   600 ms of `settle`, the health gate). No client sees a failure, and pulse_a's version table then
   shows all three nodes on the new release.
2. **A mixed cluster.** v3 is pushed to a and b only. For several seconds c answers v2 (reply
   format 2) while a and b answer v3 (format 3), and every answer is verified. Ticks cross
   releases both ways.
3. **`requires` across nodes.** v4 names v3's patch, which is live on a and b but not on c. The
   roll's preflight stops at c (`requires_not_applied`, exit 4) before any node runs v4.
4. **Converging forward.** c was set to `:report` before v3, so it stayed behind. Set to
   `:converge`, it pulls v3's signed envelope from a's or b's `store_dir` 3 s later (`after_ms`) and
   verifies it like any upload. The audit trail names the source.
5. **A roll that one node cannot take.** With c's health gate failing, the roll of v6 stops at c
   and is undone on every node it reached. Whether b is among them depends on the order of the
   roll. The cluster stays on v3.
6. **The deadman rollback.** c is in its maintenance window, so the roll of v8 is refused at
   `:plan`. v8 is then signed with `--auto-rollback-after 10s` and pushed to a and b only. c tries
   to pull it three times, is vetoed each time, and gives up (converge state `:failed`). In
   `:converge` mode nothing more happens, even after the 10 s. In `:auto` mode the coordinator,
   pulse_a (the lowest name on the head release), checks that this is safe and undoes v8 on a and b:
   one line of releases, the deadline passed, 3 of 3 nodes visible, a strict majority, no
   unreachable node on the head, nothing requires it, c gave up, and the roll lock free. The audit
   trail records why.

## What you should see

The output below is from one run of `elixir demo.exs`, abridged. Patch names are build times, and
`WORK` is the run's directory. First v2, then v3 on a and b, v4 refused by c, and c catching up:

```
up: v1 -> v2  the Counter struct in every channel gains a field (migrated in place); replies {v, count, ck, prev}  (rolled across a, b, c)
  patch 1796344336: 3 changed, 0 new, 0 removed (8025 bytes)
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Counter
    ~ Elixir.PulseWeb.RoomChannel
  6 process(es) will be suspended and migrated
  rolled across 3 node(s): pulse_a, pulse_b, pulse_c
  --json: exit 0, ok true, status deployed, 3 node(s)
  a hook: deployed patch 1796344336: pulse v2
  b hook: deployed patch 1796344336: pulse v2
  c hook: deployed patch 1796344336: pulse v2
  version table on pulse_a@127.0.0.1: converged, 3 of 3 up, every node on pulse v2 (patch 1796344336)
cluster head now v2 (3374 ms: build the patch, sign, send, apply)

up: v2 -> v3  a NEW Rust NIF module beside the old one + a Postgres column added first; replies nest the checksum  (pushed to a, b only)
  new migration: mix ecto.migrate, BEFORE the deploy (one database for all nodes)
  alice builds the patch: mix hotcode.build http://127.0.0.1:4752 --out WORK/v3-only.hcp --key WORK/keys/alice.key
    patch 1796344344: 4 changed, 1 new, 0 removed (364126 bytes)
  alice signs it: mix hotcode.sign WORK/v3-only.hcp --yes --key WORK/keys/alice.key
    WORK/v3-only.hcp: 1 signature(s)
  bob signs it: mix hotcode.sign WORK/v3-only.hcp --yes --key WORK/keys/bob.key
    WORK/v3-only.hcp: 2 signature(s)
  pushed to pulse_a@127.0.0.1 only: mix hotcode.push WORK/v3-only.hcp http://127.0.0.1:4752 --local --json --key WORK/keys/alice.key
    --json: exit 0, ok true, status deployed, 1 node(s)
  pushed to pulse_b@127.0.0.1 only: mix hotcode.push WORK/v3-only.hcp http://127.0.0.1:4762 --local --json --key WORK/keys/alice.key
    --json: exit 0, ok true, status deployed, 1 node(s)
  a hook: deployed patch 1796344344: pulse v3
  b hook: deployed patch 1796344344: pulse v3
  version table on pulse_a@127.0.0.1: behind, 3 of 3 up
    pulse_a@127.0.0.1  up  pulse v3  patch 1796344344  on it 2093 ms
    pulse_b@127.0.0.1  up  pulse v3  patch 1796344344  on it 628 ms
    pulse_c@127.0.0.1  up  pulse v2  patch 1796344336  on it 10309 ms
cluster head now v3 (4545 ms: build the patch, sign, send, apply)

up: v3 -> v4  REFUSED on purpose: the Ticker's state migration raises on the live state (signed with --requires v3)  (rolled across a, b, c)
  signed with --requires 1796344344 (v3's patch)
  patch 1796344352: 1 changed, 0 new, 0 removed (6483 bytes)
    ~ Elixir.Pulse.Ticker
  1 process(es) will be suspended and migrated
  --json: exit 4, ok false, error.kind refused (exit_code 4)
REFUSED at :plan by pulse_c (843 ms): {:requires_not_applied, ["1796344344"]}: the release it names is not live there (live elsewhere: pulse_a, pulse_b). No node ran v4: the roll stops before it touches any. `up` will try v4 again.

(elixir ctl.exs cluster mode converge c; elixir ctl.exs cluster wait)
waiting for the cluster to be on one release
  converged on v3 after 3534 ms
  pulse_a@127.0.0.1: mode :converge, converge state :idle, attempts 0
  pulse_b@127.0.0.1: mode :converge, converge state :idle, attempts 0
  pulse_c@127.0.0.1: mode :converge, converge state :done, attempts 0
  c audit: cluster_converge_attempt 1: ok, source pulse_b, versions 1796344344
  version table on pulse_a@127.0.0.1: converged, 3 of 3 up
    pulse_a@127.0.0.1  up  pulse v3  patch 1796344344  on it 11531 ms
    pulse_b@127.0.0.1  up  pulse v3  patch 1796344344  on it 10066 ms
    pulse_c@127.0.0.1  up  pulse v3  patch 1796344344  on it 245 ms
```

c's health gate fails during the roll of v6:

```
(elixir ctl.exs health c fail; elixir ctl.exs up)
up: v3 -> v6  a dependency bump: phoenix 1.8.16 -> 1.8.17, jason 1.4.4 -> 1.4.5  (rolled across a, b, c)
  --json: exit 5, ok false, error.kind failed (exit_code 5)
UNDONE: the health gate failed on pulse_c ({:unhealthy, "disk full (simulated by ctl.exs health)"}); the nodes it had reached were rolled back: pulse_c undone, pulse_b undone, pulse_a undone (3634 ms). The cluster still runs v3.
```

c's hook vetoes the roll of v8. Pushed to a and b with a deadman policy, v8 is undone once the
mode is `:auto`:

```
up: v6 -> v8  a NEW supervisor child (Pulse.Census), started by the deploy; nothing uses it yet  (rolled across a, b, c)
VETOED by pulse_c's before_deploy hook (Pulse.Hooks: :maintenance_window) (829 ms): the roll stopped at :plan, nothing was loaded on any node, the cluster still runs v6.

waiting for c to give up pulling, and for the deadman deadline
  pulse_c@127.0.0.1: mode :converge, converge state :failed, attempts 3, last error {:vetoed_by_hook, Pulse.Hooks, :maintenance_window}
  head 1796344412 on a, b: undo after 10000 ms (4460 ms from now)
  pulse_a@127.0.0.1: mode :converge, deadline passed, still runs 1796344412: NOT undone
  pulse_b@127.0.0.1: mode :converge, deadline passed, still runs 1796344412: NOT undone
  c audit: cluster_converge_attempt 1: error, source pulse_b, reason {:vetoed_by_hook, Pulse.Hooks, :maintenance_window}
  c audit: cluster_converge_attempt 2: error, source pulse_a, reason {:vetoed_by_hook, Pulse.Hooks, :maintenance_window}
  c audit: cluster_converge_attempt 3: error, source pulse_a, reason {:vetoed_by_hook, Pulse.Hooks, :maintenance_window}
  c audit: cluster_converge_failed after 3 attempt(s): {:vetoed_by_hook, Pulse.Hooks, :maintenance_window}

convergence mode :auto on pulse_a@127.0.0.1, pulse_b@127.0.0.1, pulse_c@127.0.0.1 (converge, plus the deadman rollback of a release signed with a policy)
  a audit: cluster_auto_rollback: coordinator pulse_a, release 1796344412, undone on pulse_b,pulse_a, laggards pulse_c, why %{known: 3, up: 3, after_ms: 10000, laggards: [:"pulse_c@127.0.0.1"], elapsed_ms: 12526}
```

The checker prints one line a second: the version and reply format of each node's long-lived
clients, throughput, latency, new clients, ticks, feed lines and failures. It also announces every
move, hook notice and replaced feed process as it sees them. Here v3 goes to a and b only, and c
follows by itself:

```
00:32:25  a v2/f2x6 b v2/f2x6 c v2/f2x6    570 req/s  p50 0.3 p99 2.3 max 2.4 ms  new 72/s  ticks  538/s  feed  768/s  failures 0
-- a: v3/f3 is answering (first client at 00:32:26.316)
-- a: all 6 long-lived clients are on v3/f3, 0 ms after the first
00:32:26  a v3/f3x6 b v2/f2x6 c v2/f2x6    537 req/s  p50 0.3 p99 144.9 max 156.0 ms  new 70/s  ticks  544/s  feed  764/s  failures 0
-- b: v3/f3 is answering (first client at 00:32:27.781)
00:32:27  a v3/f3x6 b v3/f3x6 c v2/f2x6    551 req/s  p50 0.3 p99 130.3 max 155.4 ms  new 71/s  ticks  540/s  feed  764/s  failures 0
00:32:36  a v3/f3x6 b v3/f3x6 c v2/f2x6    568 req/s  p50 0.4 p99 2.6 max 3.5 ms  new 72/s  ticks  535/s  feed  752/s  failures 0
-- hook on c: deployed patch 1796344344, pulse v3 (00:32:37.603)
-- c: v3/f3 is answering (first client at 00:32:37.603)
-- c: all 6 long-lived clients are on v3/f3, 0 ms after the first
00:32:37  a v3/f3x6 b v3/f3x6 c v3/f3x6    536 req/s  p50 0.4 p99 122.7 max 150.8 ms  new 70/s  ticks  541/s  feed  768/s  failures 0
00:32:38  a v3/f3x6 b v3/f3x6 c v3/f3x6    572 req/s  p50 0.4 p99 3.0 max 3.2 ms  new 71/s  ticks  541/s  feed  756/s  failures 0
```

At the end it prints a table per node (latency and failures per version window, and how long each
client took to reach each version), its checks and a verdict. `demo.exs` then checks the recordings
against when each move happened. Some of its lines:

```
  [ok]   after each of the 52 moves (counted per node) EVERY long-lived client of that node got the new format (slowest: 36 ms after the first)
  [ok]   ROLLING: v2 went to the nodes one after another (a +0 ms, b +745 ms, c +1478 ms); each rolling deploy (6 with mix hotcode.deploy, and v10) answered for 3 nodes and pulse_a's version table then showed all three on the new release: converged
  [ok]   MIXED: v3 went to a and b only; for 9822 ms c answered v2/f2 while a and b answered v3/f3, every answer verified (0 failures in that window); ticks crossed releases both ways: 1248 from v3 nodes reached c's clients on v2, 1248 from c (v2) reached clients on v3
  [ok]   REQUIRES across nodes: v4, signed with --requires 1796344344 (v3's patch, live on a and b), was refused at :plan by pulse_c, which did not have it, before any node ran v4 (exit 4)
  [ok]   CONVERGE: c, behind in :report mode, did not move; in :converge it pulled v3 by itself 3756 ms after the mode changed (after_ms 3000): from pulse_b's store, release 1796344344; its converge state is :done
  [ok]   HEALTH: with c's health gate failing, the roll of v6 reached c and stopped; every node it had reached was undone (c, b, a), the cluster stayed on v3, no client saw a failure
  [ok]   DEADMAN: v8 was signed with --auto-rollback-after 10s and pushed to a and b; c, in its maintenance window, gave up pulling after 3 attempts; in :converge nothing was undone after the deadline
  [ok]   DEADMAN: in :auto the coordinator pulse_a undid v8 (1796344412) on pulse_b,pulse_a, laggard pulse_c, 12526 ms after it was applied, with 3 of 3 nodes visible (a strict majority); the cluster is on v6 again and c never answered as v8 before its window ended
  [ok]   every failure the checker saw (9049) happened while v7 was live, none outside it (0)
  [ok]   the regression showed both bugs: wrong checksums (4927) and skipped ticks (4122)
  [ok]   HOOK: during c's maintenance window c's before_deploy hook vetoed the roll of v8 at :plan, and nothing answered as v8 before the deadman push
  [ok]   TWO SIGNERS: v10 pushed with one signature was refused (insufficient_signatures), with two but without --restart-app it was refused (application_callback), then rolled across the nodes
  [ok]   REQUIRES: v11 signed with --requires naming v7's rolled-back patch was refused before anything was loaded (requires_not_applied, exit 4); naming v10's live patch it was deployed
  [ok]   RESTART: the second checker found every node on v3/f3 from the first answer, then each went v3/f3 -> v2/f2 -> v1/f1 with the two rollbacks; its verdict is green (exit 0)

DEMO: GREEN
```

How to read it:

* `c v2/f2x6` means that the 6 long-lived clients of node c get replies from version 2, in reply
  format 2. The checker learns the version from the replies; it knows nothing about Hotcode.
* Convergence is judged per node. After every move of a node, each of its 6 long-lived clients, on
  one websocket it never reopened, gets its first reply in the new version within a few tens of
  milliseconds and never flips back on its own. A rollback, a pull and an undo by the deadman are
  moves too.
* The nodes' paths differ: c has no `v8 -> v6`, because the deadman undid v8 on a and b only. Which
  nodes show the excursion to v6 and back when c's health gate fails depends on the roll order.
* Failures appear only while v7 is live. The verdict requires that they were seen there
  (`--expect-bad`, default 7) and nowhere else.
* A right count on the TCP feed after v9, v11, v12 and their rollbacks means that the table survived
  its owner's replacement, and that its rows were migrated and downgraded without losing a line.
* Each node's stats application must count every answer it gave exactly once, and the generation
  of the `start/2` that ran goes 1 -> 2 -> 1.

### Make it go red

Each of these, one change on a copy of this directory, turned the verdict red. They were run on a
single-node version of this example, so the numbers differ on three nodes.

* `elixir check.exs --expect-bad 0` and go up to v7: the regression is no longer excused.
* Kill one channel process on a node (`ctl.exs start` prints the `iex --remsh` line): the client
  sees `phx_error` and has to join again. Both are failures.
* Remove `retain_state: [Pulse.Feed]` from `config/runtime.exs`: v9 restarts the feed process
  without its state, and its connections close (`feed_closed`).
* Make the v9 ticker report five clients too many: every one of its ticks is a `census_wrong`.
* Remove `hooks: [Pulse.Hooks]`: nothing vetoes v8, every later `up` lands one version early, and
  the demo stops when `up` has nothing left to deploy.
* Remove `store_dir:`: after `ctl.exs restart` there is nothing to re-apply, and `down` finds
  nothing to roll back.
* Set `threshold: 1`: the push with alice's signature alone gets past the signature check, and
  `ctl.exs` stops because it expected `insufficient_signatures`.
* Set `supervision: :report`: v8 only reports the child it would add, v9's ticks carry no client
  count, and v9 does not replace the feed process.
* Sleep 30 ms in the stats application's `start/2` and take out the counter's wait for its state:
  calls are answered from a fresh counter, and the restore overwrites what they counted (38 of
  45770 answers in that run). With the wait left in, the sleep is harmless.

## What each version changes

Every `versions/vN` directory holds the files that differ from the version before it, in full.
`ctl.exs` builds version N as the project plus every overlay up to N, writes it into the dev
checkout, compiles and deploys it. It skips the releases the nodes refuse, and v7 once it has been
rolled back: v8 is built on v6. Each version also changes `Pulse.version/0`, except the refused ones
(v4, v5, v12).

### v1: the app that is running

A channel process per client keeps a `%Pulse.Counter{}` in `socket.assigns` for as long as the
client stays. Every `"inc"` goes through the Rust NIF, Postgres and the stats application:

```elixir
# lib/pulse/counter.ex
defmodule Pulse.Counter do
  @moduledoc "Kept in each channel's `socket.assigns.counter` for as long as the client stays."
  defstruct n: 0

  @doc "Counts one request: a checksum from the Rust NIF, a row in Postgres, one more served."
  def bump(%__MODULE__{} = c, client) do
    n = c.n + 1
    ck = Pulse.Native.checksum("pulse-#{n}")
    :ok = Pulse.Hit.record(client, n, ck)
    PulseStats.count()
    {%{c | n: n}, ck}
  end
end
```

The other parts that matter for a hot deploy:

* [`lib/pulse/ticker.ex`](lib/pulse/ticker.ex) broadcasts a numbered tick to every client ten times
  a second, with what the stats application reports. It is a `Hotcode.Versioned` GenServer from the
  first release, so a later release can change what its state means. A plain GenServer has no version
  to migrate from.
* [`lib/pulse/workers.ex`](lib/pulse/workers.ex) supervises the children that versions change.
  Hotcode reconciles a supervisor's children only when the supervisor's module changes in a deploy,
  so they live apart from the repo and the endpoint. Its `init/1` runs again on every such deploy:
  keep it free of side effects.
* [`lib/pulse/feed.ex`](lib/pulse/feed.ex) owns every feed connection. Its sockets are in its state,
  and each connection's line count is a row of a `Hotcode.Table`
  ([`lib/pulse/feed/lines.ex`](lib/pulse/feed/lines.ex)), so a deploy can change what a row holds
  and the table survives its owner being replaced.
* [`lib/pulse/feed/acceptor.ex`](lib/pulse/feed/acceptor.ex) owns the feed's listening socket.
  A listening socket is never handed off, so it is not in the process that gets swapped.
* [`stats/`](stats) is a separate OTP application with one worker. `pulse` lists it with
  `runtime: false` and starts it itself, because an application another running application depends
  on is never restarted in place.
* [`lib/pulse/hooks.ex`](lib/pulse/hooks.ex) has the node's `Hotcode.Hook`s. `before_deploy/1`
  vetoes every deploy while the maintenance flag file exists. `after_deploy/1` and
  `after_rollback/1` write a line to the hook log and tell every client (a `"notice"` event).
* [`lib/pulse/native.ex`](lib/pulse/native.ex) is the facade over the NIF module
  `Pulse.Native.V1`.
* [`lib/pulse/health.ex`](lib/pulse/health.ex) is the health gate: the endpoint and the stats
  application answer, and the flag file that `ctl.exs health X fail` writes does not exist.

`Pulse.Feed` tests `swapping?/0` in its `terminate/2`. `Hotcode.Swap` stops the process it replaces with the
supervisor's own `:shutdown`, the reason a real shutdown gives, and by then its sockets belong to
the replacement. Any process can close a port, owner or not. Without the test it
would close the connections the new process is about to receive (abridged):

```elixir
# lib/pulse/feed.ex
  @impl true
  def terminate(reason, st) do
    if Hotcode.Swap.swapping?() do
      # the sockets were handed to the process that replaces this one: close nothing
    else
      # say "bye" on each socket and close it
    end
  end
```

The Hotcode part of the node's configuration:

```elixir
# config/runtime.exs (excerpt)
  config :hotcode,
    # the node holds only PUBLIC keys; the private ones stay with the people who deploy
    trusted_keys: [
      %{name: "alice", public: alice},
      %{name: "bob", public: System.fetch_env!("PULSE_BOB_PUB")}
    ],
    # every deploy and every rollback needs BOTH of them
    threshold: 2,
    audience: "demo",
    # our code, the stats application, and the two dependencies versions/v6 bumps
    allowed_prefixes: ["Pulse", "PulseWeb", "PulseStats", "Phoenix", "Jason"],
    # the operator's half of an in-place application restart; the signers' half is
    # `--restart-app pulse_stats`, inside the signed statement
    allow_app_restart: [:pulse_stats],
    # a child whose spec changes is replaced; this one keeps its state and sockets
    retain_state: [Pulse.Feed],
    hooks: [Pulse.Hooks],
    # every applied patch is stored here and re-applied when the node boots
    store_dir: System.get_env("PULSE_STORE"),
    server: [port: port.("DEPLOY_PORT", "4752")],
    expected_nodes: ..., # all three, from PULSE_PEERS
    # a rolling deploy waits this long on each node, then runs the health gate there
    health_check: {Pulse.Health, :check, []},
    settle: 600,
    convergence: [mode: ..., after_ms: 3_000, interval_ms: 1_000, attempts: 3, backoff_ms: 500]
```

Nothing in it mentions channels. A channel process runs inside `Phoenix.Channel.Server` but reports
`{PulseWeb.RoomChannel, :join, 3}` as its initial call, which is under `allowed_prefixes`, so
Hotcode finds it whenever a struct it holds changes.

A client's view of v1 (the raw frames, without the ticks):

```
-> ["1","1","room:lobby","phx_join",{"client":"alice"}]
<- ["1","1","room:lobby","phx_reply",{"status":"ok","response":{"v":1}}]
-> ["1","2","room:lobby","inc",{}]
<- ["1","2","room:lobby","phx_reply",{"status":"ok","response":{"n":1,"ck":1471352680}}]
```

A tick is `{"seq": N, "from": "pulse_a@127.0.0.1", "v": 1, "stats": {"served": S, "app": 1}}`.
The three nodes share one PubSub (Phoenix.PubSub over Erlang distribution), so a client joined
to pulse_a gets the ticks of pulse_b and pulse_c too: `seq` counts per sending node. On the
feed, a client sends lines and gets back `"<n> <line> <pid>"`, `n` counting the lines of that
connection.

### v2: a struct in every channel's state changes shape, and so does the reply

`Pulse.Counter` gains `last`, the checksum this client got last time, and the reply becomes
`{v, count, ck, prev}`. The deploy adds `last: nil` to the counter inside every live channel
process; there is no migration code.

```elixir
# versions/v2/lib/pulse/counter.ex
defmodule Pulse.Counter do
  @moduledoc "Kept in each channel's `socket.assigns.counter` for as long as the client stays."
  # v2: `last` remembers the checksum this client got last time
  defstruct n: 0, last: nil

  @doc "Counts one request: a checksum from the Rust NIF, a row in Postgres, one more served."
  def bump(%__MODULE__{} = c, client) do
    n = c.n + 1
    ck = Pulse.Native.checksum("pulse-#{n}")
    :ok = Pulse.Hit.record(client, n, ck)
    PulseStats.count()
    {%{c | n: n, last: ck}, ck}
  end
end
```

The same connection, across the deploy (`prev` is `null` once: the field was just added):

```
<- ["1","5","room:lobby","phx_reply",{"status":"ok","response":{"n":4,"ck":1555240775}}]
<- ["1","6","room:lobby","phx_reply",{"status":"ok","response":{"count":5,"prev":null,"v":2,"ck":1538463156}}]
<- ["1","7","room:lobby","phx_reply",{"status":"ok","response":{"count":6,"prev":1538463156,"v":2,"ck":1588796013}}]
```

### v3: a new Rust NIF beside the old one, a Postgres column added first, a nested reply

A NIF library cannot be replaced inside a module that already loaded one, so the new library
ships as a new module, `Pulse.Native.V2`, and the facade switches to it. The library is embedded
in the module's beam, so the patch carries it. `ctl.exs` builds each crate with cargo once
(cached by a hash of its source) and gives the node and the dev checkout the same bytes: linking
is not reproducible, and separate builds would make every deploy look like a NIF change.

The new crate's `init!` names the new module, and the facade changes one line:

```rust
// versions/v3/native/crates/v2/src/lib.rs
rustler::init!("Elixir.Pulse.Native.V2");
```

```elixir
# versions/v3/lib/pulse/native.ex
  @nif Pulse.Native.V2
```

The schema change comes first: `ctl.exs` runs this migration with `mix ecto.migrate`
before the deploy. The column is nullable, so the running v2 code ignores it; a rollback leaves
it in place. A deploy ships beams, never migrations.

```elixir
# versions/v3/priv/repo/migrations/20260102000000_add_nif_to_hits.exs
defmodule Pulse.Repo.Migrations.AddNifToHits do
  use Ecto.Migration

  # EXPAND: a nullable column, added BEFORE the code that writes it is deployed. The running
  # code ignores it, and it stays when that deploy is rolled back.
  def change do
    alter table(:hits) do
      add(:nif, :integer)
    end
  end
end
```

`Pulse.Hit` writes the new column, and the reply nests the checksum with the NIF that computed it:

```
<- ["1","10","room:lobby","phx_reply",{"status":"ok","response":{"count":9,"prev":1353909347,"v":2,"ck":1337131728}}]
<- ["1","11","room:lobby","phx_reply",{"status":"ok","response":{"count":10,"prev":1337131728,"checksum":{"value":1726031752,"nif":2},"v":3}}]
```

### v4: a bad release, refused

The ticker's `started` (unix milliseconds) becomes `since` (a `DateTime`). The migration uses
`DateTime.from_unix!/1`, which takes seconds, so it raises on the live ticker. The node runs
the migration on a copy of the ticker's state, sees it fail, and refuses the release before any of
its modules is loaded. The checker sees no tick missing.

```elixir
# versions/v4/lib/pulse/ticker.ex: the migration
  @impl true
  def upgrade(1, s),
    do: s |> Map.delete(:started) |> Map.put(:since, DateTime.from_unix!(s.started))

  @impl true
  def downgrade(2, s),
    do: s |> Map.delete(:since) |> Map.put(:started, DateTime.to_unix(s.since, :millisecond))
```

### v5: a release that could not be rolled back, refused

The migration is fixed, but the `downgrade(2, state)` clause was forgotten. Deployed, it would work
until someone needed to roll it back: the rollback would fail, and the ticker would have to be
killed. Before it migrates a process, the node runs the upgrade chain and then the downgrade chain
on a copy of the state, and refuses the release when a step is missing or raises. So it finds out at
deploy time.

### v6: a dependency bump

Two patch releases, deployed like any other change. The `mix.lock` is part of every version,
so the node and the dev checkout build exactly the same dependencies.

```elixir
# versions/v6/mix.exs: the two lines that differ from v1's
      # v6: two patch bumps, shipped like any other change
      {:phoenix, "== 1.8.17"},
      {:jason, "== 1.4.5"},
```

The patch has 16 modules. One is `Phoenix.Channel.Server`, the code every live channel process
runs, which is replaced under them:

```
patch 1796253728: 16 changed, 0 new, 0 removed (285361 bytes)
  dependency jason 1.4.4 -> 1.4.5 (patch)
  dependency phoenix 1.8.16 -> 1.8.17 (patch)
  ~ Elixir.Jason.Codegen
  ~ Elixir.Jason.Encode
  ~ Elixir.Phoenix.Channel.Server
  ...
1 process(es) will be suspended and migrated
  [info] jason 1.4.4 -> 1.4.5 (patch)
  [info] phoenix 1.8.16 -> 1.8.17 (patch)
```

### v7: a deliberate regression

Two bugs that crash nothing: the checksum is taken before the count is incremented, so every answer
carries the previous request's checksum, and the ticker counts in steps of two. The ticker also
gets the uptime that v4 and v5 tried to add, this time with both directions, so the rollback runs a
real `downgrade/2` on the live ticker. It is rolled back right away, and later versions are built
without it.

Seen from a client: count 31's checksum is count 30's.

```
<- ["1","31","room:lobby","phx_reply",{"status":"ok","response":{"count":30,"prev":3756564936,"checksum":{"value":4075192602,"nif":2},"v":6}}]
<- ["1","32","room:lobby","phx_reply",{"status":"ok","response":{"count":31,"prev":4075192602,"checksum":{"value":4075192602,"nif":2},"v":7}}]
```

### v8: a hook vetoes it, then a supervisor child is added

With `elixir ctl.exs maintenance on c`, c's `Pulse.Hooks.before_deploy/1` vetoes the first `up` to
v8 at `:plan`, before anything is loaded on any node. After the maintenance window (and the deadman
step above) the same release goes through. It adds [`Pulse.Census`](versions/v8/lib/pulse/census.ex)
to `Pulse.Workers`; Hotcode sees the child list change and starts the new child in the running
tree. Nothing calls it yet: children are started after the deploy's processes resume, so code in the
same deploy could call it before it exists. Add the child first, use it in the next deploy.

```elixir
# versions/v8/lib/pulse/workers.ex: the child list
    children = [
      Pulse.Ticker,
      # owns every feed connection: config :hotcode, retain_state: [Pulse.Feed]
      Pulse.Feed,
      {Pulse.Feed.Acceptor, Application.fetch_env!(:pulse, :feed_port)},
      # v8: a NEW child, started by the deploy. Nothing uses it before versions/v9.
      Pulse.Census
    ]
```

### v9: the child is used, and the TCP feed's process is replaced

The ticker asks the census how many clients are joined (and tolerates its absence). The feed's
child spec changes (a 10 s shutdown) and so does its `init/1`, which now sets a process flag that
only a new process can have. A changed spec means the running process must be replaced; because
`Pulse.Feed` is in `retain_state`, Hotcode swaps it through the holder: the old process is
suspended, its state and its 2 sockets move to `Hotcode.Holder`, a new process starts from the
new code, gets them back, and the bytes that arrived in between are replayed to it in order.

The counts are rows of the feed's table. When the old process stops, the table passes to Hotcode's
table keeper (its ETS heir), and `Lines.create()` in the new process's `init/1` takes it over with
its rows. The old process runs its `terminate/2` with `swapping?/0` true and closes nothing.

```elixir
# versions/v9/lib/pulse/workers.ex: the child list
    children = [
      Pulse.Ticker,
      # v9: a CHANGED spec (10 s to drain on shutdown, and a new init/1, see Pulse.Feed). The
      # running process must be replaced for either to apply; `retain_state: [Pulse.Feed]`
      # makes Hotcode swap it through the holder, keeping its state and its sockets.
      Supervisor.child_spec(Pulse.Feed, shutdown: 10_000),
      {Pulse.Feed.Acceptor, Application.fetch_env!(:pulse, :feed_port)},
      Pulse.Census
    ]
```

```elixir
# versions/v9/lib/pulse/feed.ex: init/1
  # v9: the mailbox lives off the process heap (many connections, bursts of lines). A
  # process flag can only be set by the process itself: code_change/3 cannot do it, a NEW
  # process started from this init/1 can. Its state, sockets and table are then handed over.
  def init(nil) do
    Process.flag(:message_queue_data, :off_heap)
    # terminate/2 runs on a supervisor's shutdown only in a process that traps exits
    Process.flag(:trap_exit, true)
    # a new table, or the one the keeper held since the previous owner stopped
    {:ok, _} = Lines.create()
    {:ok, %{conns: %{}}}
  end
```

The checker sees the feed connections keep counting, and only the pid in the answers change:

```
-- feed: the process behind the TCP connections was replaced, <0.1008.0> -> <0.6830.0>; the connections stayed open
```

### v10: a new `Application.start/2`, two signers, an application restarted in place

`start/2` runs only when an application starts, so a patch that changes one is refused unless
the application may be restarted in place. That takes two permissions: the signers put
`--restart-app pulse_stats` in the signed statement, and the node's operator lists it in
`allow_app_restart` (config above). Hotcode then stops `pulse_stats` (its counter's state is held
by `Hotcode.Holder`), loads the new code, starts it with the new `start/2`, and gives the counter
its state back. The channels, the feed and the ticker, in the other application, keep running;
their calls to the counter wait for it, with a short bounded retry.

```elixir
# versions/v10/stats/lib/pulse_stats/application.ex: start/2
    # this start/2 ran (ticks report `stats.app` 2)
    :persistent_term.put(PulseStats, 2)
```

`ctl.exs` deploys it the long way (see [The commands behind
`ctl.exs`](#the-commands-behind-ctlexs)):

```
up: v9 -> v10  a new Application.start/2 in the stats app: restarted IN PLACE; two signers, build/sign/sign/push  (rolled across a, b, c)
  alice builds the patch: mix hotcode.build http://127.0.0.1:4752 --out WORK/v10.hcp --key WORK/keys/alice.key
    patch 1796344446: 2 changed, 0 new, 0 removed (3578 bytes)
  alice signs it: mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/alice.key
    WORK/v10.hcp: 1 signature(s)
  pushed with ONE signature: mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key
    node: {:insufficient_signatures, %{required: 2, valid: 1}}
    refused, as intended (insufficient_signatures)
  bob signs it too: mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/bob.key
    WORK/v10.hcp: 2 signature(s)
  pushed with both, but nobody asked to restart pulse_stats: mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key
    node: {:blocked, [%{code: :application_callback, message: "PulseStats.Application is an Application callback; start/2 will not run again", module: PulseStats.Application, severity: :block}]}
    refused, as intended (application_callback)
  alice builds it again, asking for the restart: mix hotcode.build http://127.0.0.1:4752 --out WORK/v10.hcp --key WORK/keys/alice.key --restart-app pulse_stats
    patch 1796344448: 2 changed, 0 new, 0 removed (3577 bytes)
  alice signs: mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/alice.key
    RESTARTS:    pulse_stats (in place)
    WORK/v10.hcp: 1 signature(s)
  bob signs (and sees RESTARTS: pulse_stats): mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/bob.key
    RESTARTS:    pulse_stats (in place)
    WORK/v10.hcp: 2 signature(s)
  pushed: mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key
    0 process(es) will be suspended and migrated
    [warn] PulseStats.Application is an Application callback; start/2 will not run again; application pulse_stats will be restarted in place
  a hook: deployed patch 1796344448: pulse v10; pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0
  b hook: deployed patch 1796344448: pulse v10; pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0
  c hook: deployed patch 1796344448: pulse v10; pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0
  version table on pulse_a@127.0.0.1: converged, 3 of 3 up, every node on pulse v10 (patch 1796344448)
cluster head now v10 (6403 ms: build the patch, sign, send, apply)
```

### v11: an ETS table changes what it stores, signed with `--requires`

The feed's table gains a byte count per connection: rows go from `{socket, lines}` to
`{socket, lines, bytes}`. The feed process reads and writes the new shape, so both modules change
in the same patch:

```elixir
# versions/v11/lib/pulse/feed/lines.ex
  use Hotcode.Table, vsn: 2, name: :pulse_feed

  # the bytes sent before this release were not counted: they start at 0
  @impl true
  def upgrade(1, {socket, lines}), do: {socket, lines, 0}

  @impl true
  def downgrade(2, {socket, lines, _bytes}), do: {socket, lines}
```

```elixir
# versions/v11/lib/pulse/feed.ex: the two lines that use the new rows
    # v11: rows are {socket, lines, bytes} (Pulse.Feed.Lines, vsn 2)
    :ets.insert(:pulse_feed, {socket, 0, 0})
    ...
    [n, _bytes] = :ets.update_counter(:pulse_feed, socket, [{2, 1}, {3, byte_size(line)}])
```

The node suspends the feed process. Before it loads anything, it runs a copy of the rows through
`upgrade(1, row)` and a sample of the results back through `downgrade(2, row)`, to check that the
deploy can be undone. Then it loads the new code and rewrites the rows. The feed's connections
(2 per node) keep counting from where they were. A rollback runs `downgrade(2, row)` from the v11
module before the old code is loaded. The deploy report does not list tables, so `Pulse.Hooks`
compares `Hotcode.Table.versions/0` before and after each move.

`ctl.exs` signs v11 with `--requires`, which puts release names in the signed statement; the
node refuses the release unless each one is live. The first attempt names v7's patch, which was
rolled back, so it is refused before anything is loaded. The second names v10's patch:

```
up: v10 -> v11  the feed's ETS table gains a byte count: its rows are rewritten (Hotcode.Table); signed with --requires v10  (rolled across a, b, c)
  requires 1796344394 (v7's patch, rolled back: not live)
    --json: exit 4, ok false, error.kind refused (exit_code 4)
    refused, as intended (requires_not_applied)
  requires 1796344448 (v10's patch, live)
  patch 1796344457: 3 changed, 0 new, 0 removed (11455 bytes)
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Feed
    ~ Elixir.Pulse.Feed.Lines
  1 process(es) will be suspended and migrated
  rolled across 3 node(s): pulse_a, pulse_b, pulse_c
  --json: exit 0, ok true, status deployed, 3 node(s)
  a hook: deployed patch 1796344457: pulse v11; table :pulse_feed rows v1 -> v2 (2 rows)
  b hook: deployed patch 1796344457: pulse v11; table :pulse_feed rows v1 -> v2 (2 rows)
  c hook: deployed patch 1796344457: pulse v11; table :pulse_feed rows v1 -> v2 (2 rows)
  version table on pulse_a@127.0.0.1: converged, 3 of 3 up, every node on pulse v11 (patch 1796344457)
cluster head now v11 (3580 ms: build the patch, sign, send, apply)
```

### v12: a table change that could not be rolled back, refused

v12 adds a last-seen time to each row, `{socket, lines, bytes, last_at}`, with `upgrade(2, row)`
but no `downgrade(3, row)`:

```elixir
# versions/v12/lib/pulse/feed/lines.ex: the chain
  def upgrade(1, {socket, lines}), do: {socket, lines, 0}
  def upgrade(2, {socket, lines, bytes}), do: {socket, lines, bytes, 0}

  # downgrade(3, _) was forgotten
  def downgrade(2, {socket, lines, _bytes}), do: {socket, lines}
```

The node runs the rows through the new chain on a copy, takes a sample back down, finds no clause,
and refuses the release before any of its modules is loaded (see
[Refused before or after loading](../../docs/guides/how-it-works.md#refused-before-or-after-loading)).
The sample is at most 200 rows. On an empty table there is nothing to check, and the missing clause
would only show at rollback.

```
up: v11 -> v12  REFUSED on purpose: the feed's table changes again but has no downgrade clause (no way back)
  patch 1796342035: 2 changed, 0 new, 0 removed (10519 bytes)
    ~ Elixir.Pulse.Feed
    ~ Elixir.Pulse.Feed.Lines
  1 process(es) will be suspended and migrated
  node: table :pulse_feed could not be rolled back after this migration (table :pulse_feed: no downgrade(3, _) clause matches the row {#Port<0.33>, 9648, 4832, 0}): add the downgrade clause
  --json: exit 5, ok false, error.kind failed (exit_code 5)
REFUSED by pulse_a, as intended (863 ms): everything was put back, the cluster still runs v11. `up` has nothing left.
```

### Going back down, and a restart

`down` rolls back the last deploy. Each rollback runs the new code's `downgrade/2` (for process
state and for table rows) and struct downgrades first, then loads the old code: v11 -> v10 takes
the feed's rows back to `{socket, lines}`, v10 -> v9 restarts the stats application again on
its old `start/2` (its counter's state kept), v9 -> v8 puts the feed's old child spec back and
replaces its process again (connections kept), v8 -> v6 removes the census from the tree, v6 ->
v3 undoes the dependency bump, v3 -> v2 unloads `Pulse.Native.V2` (the column stays), and v2 ->
v1 removes `last` from the counter in every channel. Each one is announced by the hook:

```
a hook: rolled_back patch 1796257883: pulse v9; pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0
a hook: rolled_back patch 1796257876: pulse v8; Pulse.Workers: changed Pulse.Feed
a hook: rolled_back patch 1796257871: pulse v6; Pulse.Workers: removed Pulse.Census
```

`elixir ctl.exs restart` stops the three VMs and starts them again, each in its own copy of the
build, which holds v1 on disk. Every patch a node applied and did not roll back is in its
`store_dir` as the signed envelope (c's copy of v3 is the one it pulled from b). At boot Hotcode
verifies each one again and re-applies it before the application starts. This is a real shutdown,
so on the connection that `ctl.exs` opened to the feed beforehand, `terminate/2` (with `swapping?/0`
false) says `bye` and closes it:

```
restart: the three VMs are stopped and started again (the checkout on disk is still v1)
  feed: a connection open across the stop got "bye" and was closed by the node
  stopped os pids 32014, 32016, 32023
  pulse_a@127.0.0.1 store: 2 signed patch(es) on disk, re-verified at boot
  pulse_b@127.0.0.1 store: 2 signed patch(es) on disk, re-verified at boot
  pulse_c@127.0.0.1 store: 2 signed patch(es) on disk, re-verified at boot
the nodes: mix run --no-halt (logs: WORK/nodes/*/node.log)
  connected: every node sees the other two, and its version table lists all three
  a feed: terminate/2 on :shutdown: said bye to 1 connection(s) and closed them
  a hook: deployed patch 1796344336: pulse v2 (while booting)
  a hook: deployed patch 1796344344: pulse v3 (while booting)
  b feed: terminate/2 on :shutdown: said bye to 0 connection(s) and closed them
  b hook: deployed patch 1796344336: pulse v2 (while booting)
  b hook: deployed patch 1796344344: pulse v3 (while booting)
  c feed: terminate/2 on :shutdown: said bye to 0 connection(s) and closed them
  c hook: deployed patch 1796344336: pulse v2 (while booting)
  c hook: deployed patch 1796344344: pulse v3 (while booting)
  hotcode.status --json (exit 0): history ["1796344344","1796344336"]
  version table on pulse_a@127.0.0.1: converged, 3 of 3 up, every node on pulse v3 (patch 1796344344)
nodes restarted (os pids 35404, 35406, 35408, 1832 ms); they should answer as v3 without any deploy
```

The second checker run starts on the restarted nodes and sees `v3/f3` from its first answer,
then follows the last two rollbacks down to v1.

## The checker

`check.exs` is an Elixir script with no dependencies: a websocket client on `:gen_tcp` that speaks
the Phoenix V2 serializer, and a line client for the feed. It reads the three nodes' ports from the
run file (or `--node TAG:WEBSOCKET:FEED`, repeated). On each node it runs:

* 6 long-lived clients (`--clients`), each joined once and sending `"inc"` every 20-40 ms;
* 1 loop of brand-new clients (`--fresh`) that connect, join, ask once and leave;
* 2 long-lived TCP feed connections (`--feeds`) that keep 4 lines in flight.

That makes 18 long-lived websockets and 6 TCP connections. It checks:

* every reply, in any format (v1 `{n, ck}`, v2 `{v, count, ck, prev}`, v3
  `{v, count, checksum: {value, nif}, prev}`): the count rose by exactly one, the checksum is the
  FNV-1a of `"pulse-N"`, recomputed here, and `prev` is the checksum it got last time;
* every tick, from every node (the PubSub is shared, so each client gets the ticks of all
  three): per sending node, its number follows the last one, `stats.served` never goes
  backwards, and from v9 `clients` is plausible for that node (between its 6 long-lived clients
  and 6 plus two per loop of new ones). It counts the ticks each node sent to the clients of the
  others, and those that crossed releases (a v3 node's tick reaching a client whose node runs v2);
* every feed line: answered once, in order, with the right count and echo; and which process
  answered, so a replacement shows;
* every `notice` a node's hook broadcasts: each must reach all 18 long-lived clients, whichever
  node they are on;
* every move, node by node: all long-lived clients of that node must follow within
  `--converge-ms` (2000), none may switch on its own, and a brand-new client must get the
  version that is live on its node at that moment. Nodes move at different times (a roll goes
  node by node, a node can be left behind), so each node is judged on its own;
* from outside, before and after: Postgres (`psql`: the same 15 backends, one row per answer)
  and each node's stats application (a client that joins that node and reads one of its ticks:
  `served` went up by exactly one per answer, summed over the nodes).

Any error, timeout, closed socket or channel, rejoin, reconnection, wrong answer, gap, a refused
release answering anything (`--refused 4,5,12`), a client held back or a stray switch is a failure,
printed when it happens. `--out FILE` records every failure, every second and the summary as
JSON lines (this is how `demo.exs` and `tui.exs` read it). `--stop FILE`, `--duration S`,
SIGTERM, `q` and Ctrl-C all stop it the same way: clients finish what is in flight, then the
report.

## What is and is not shown

Everything runs on three nodes on one machine, beside the checker. The latencies show that nothing
stalls, not what a network would add. Hotcode is experimental, and this is a demonstration rather
than a load test.

Not shown here:

* A partition. Cutting a node off and healing it needs Erlang's auto-connect turned off, as
  `test/support/test_cluster.ex` does for the test suite; pulse's nodes would reconnect at once.
  Partitions, forks and the deadman's other checks are covered by `test/cluster_*_test.exs`
  and the [clusters guide](../../docs/guides/clusters.md).
* A change of message format between nodes. pulse's ticks and notices cross nodes, but no node reads
  another node's message. `test/cluster_wire_test.exs` shows the expand/contract order and the
  `Hotcode.Cluster.applied?/1` gate.
* Lost casts. Casts and calls waiting in a swapped process's mailbox are re-sent to the new process,
  but the checker verifies only that no byte of the feed was lost. A cast sent by name between the
  old process's mailbox being read and the new one registering is dropped (see
  [When others call the process you swap](../../docs/guides/restart-free.md#when-others-call-the-process-you-swap)).
* A table with writers the deploy does not suspend, which can lose writes made during the migration
  (see `Hotcode.Table`, "Writers"). The feed's table has one writer, and it is suspended.
* Dynamic children, listeners and `:ssl` connections in an application restarted in place. Those are
  covered by the test suite. Phoenix and Bandit themselves are never restarted.
* A restart that no one notices. Restarting the VMs drops every connection, so the checker is
  stopped before it and a second one started after.
* The Credo rules (`mix hotcode.check`): pulse does not depend on Credo.

Good to know:

* The health gate is a flag file. It stands in for a node that does not serve after a release.
* v4 changes only `Pulse.Ticker`, which v3 does not touch, so c's base check passes and the refusal
  is `requires_not_applied`. The node checks the base before `requires`: a release that also changed
  a module v3 changed would be refused on c with `base_mismatch`.
* The channels' counter is migrated automatically because it only gains or loses a field. Other
  changes of a struct need a migration.
* A connection accepted in the few milliseconds in which `Pulse.Feed` is swapped may be closed. The
  checker opens its feed connections once, so it does not exercise this.

A library limit does show up. A deploy or rollback replaces modules one by one, and a channel
created between Hotcode listing the processes to suspend and the switch is not suspended. Its first
request can run half on each release. This was seen in three of six full runs on three nodes: twice
on the rollback v3 -> v2, where a brand-new client got version 2 in reply format 3, and once on the
push of v3, where one got version 3 in format 2. The count and the checksum were right each time.

The checker tolerates that mix only for a brand-new client whose request overlaps a move of its
node (from 250 ms before the first long-lived client switched to 250 ms after the last one did). It
lists each tolerated reply in its checks and in the summary (`fresh_mixed`). Any other mismatch is
`new_client_not_on_newest` and turns the verdict red.

## Files

```
examples/pulse/
  README.md          this file
  ctl.exs            start | up [--only a,b] [--auto-rollback-after 10s] | down | goto N
                     | maintenance on|off [a,b,c] | health a|b|c fail|ok
                     | cluster [mode MODE [a,b,c] | wait [converged|gave-up]] | restart | status | stop
  check.exs          the bench and liveness checker (no dependencies), on all three nodes
  demo.exs           ctl.exs + check.exs, all the moves, a restart of the nodes, a verdict
  tui.exs            the same as a terminal dashboard (Breeze); --replay, --frame
  mix.exs, mix.lock, config/, lib/, priv/, native/crates/v1/    version 1
  stats/                                                        the stats application (v1)
  versions/v2 ... v12                                           what each version changes
```
