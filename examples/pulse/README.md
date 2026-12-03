# pulse: moving a live Phoenix app between versions, and proving nothing broke

A small Phoenix app with **Phoenix Channels** (a websocket, `room:lobby`), **Ecto/Postgres**, a
**Rust NIF**, a **raw TCP feed** with an **ETS table** and a **second OTP application**, and its
next eleven versions inside it (`versions/vN`). You move the running node forward and back with the real `mix
hotcode.*` tasks, while a separate **bench and liveness checker** hammers it and verifies every
answer. The node needs **two signatures** (alice and bob) for every deploy and every rollback.

## Run it

Two terminals, from this directory (`examples/pulse`).

Terminal 1, the node and the moves:

```
elixir ctl.exs start      # throwaway Postgres, the node on v1, a dev checkout, two signing keys
```

Terminal 2, the checker (leave it running until the node is restarted):

```
elixir check.exs          # press q or Ctrl-C at the end for the tables and the verdict
```

Terminal 1 again, one move at a time:

```
elixir ctl.exs up                 # v2: a struct in every channel gains a field; the reply format changes
elixir ctl.exs up                 # v3: a new Rust NIF module + a Postgres column; the format changes again
elixir ctl.exs up                 # v4: REFUSED by the node (its state migration raises)
elixir ctl.exs up                 # v5: REFUSED by the node (it could not be rolled back)
elixir ctl.exs up                 # v6: a dependency bump, phoenix 1.8.16 -> 1.8.17 and jason 1.4.4 -> 1.4.5
elixir ctl.exs up                 # v7: a deliberate REGRESSION
elixir ctl.exs down               # back to v6 (later versions are built without v7)
elixir ctl.exs maintenance on     # the node's before_deploy hook now vetoes every deploy
elixir ctl.exs up                 # v8: VETOED, nothing changes
elixir ctl.exs maintenance off
elixir ctl.exs up                 # v8: a new supervisor child, started by the deploy; nothing uses it yet
elixir ctl.exs up                 # v9: the child is used; the TCP feed's process is REPLACED, its connections kept
elixir ctl.exs up                 # v10: two people sign; the stats application is restarted IN PLACE
elixir ctl.exs up                 # v11: the feed's ETS rows are rewritten; signed with --requires
elixir ctl.exs up                 # v12: REFUSED by the node (its table could not be rolled back)
elixir ctl.exs goto 3             # down x5: v10, v9, v8, v6, v3 (each undone, the rows, the tree and the app included)
```

Then q in terminal 2 (the checker's verdict), and in terminal 1:

```
elixir ctl.exs restart            # the node's VM is stopped and started again: it comes back on v3 by itself
elixir ctl.exs goto 1             # (with `elixir check.exs` running again) down x2: v2, v1
elixir ctl.exs status             # what runs now, what `up` and `down` would do
elixir ctl.exs stop               # stops the node and Postgres (only what `start` started) and removes it all
```

Or everything at once, with a verdict at the end and a non-zero exit on any failure:

```
elixir demo.exs           # about 2 minutes (the first run also builds the deps and two Rust crates)
elixir tui.exs            # the same as a live terminal dashboard (Breeze); closes itself after the verdict
```

`tui.exs` also replays a recording without a node (`--replay FILE [--speed 4]`, where FILE is
what `check.exs --out FILE` wrote), renders the last frame of one as text (`--frame FILE`), and
takes `--manual` (press n for each move), `--hold` (keep the screen after the verdict), `--exit`
(leave as soon as the verdict is in) and `--keep`.

**Needs** `elixir`/`mix`, `cargo`, PostgreSQL's `initdb`, `pg_ctl`, `createdb` and `psql` on the
`PATH`, network the first time (hex and crates.io), and the ports **4043** (websocket), **4044**
(TCP feed) and **4752** (deploys) free. Postgres is a throwaway cluster on a free port, under the
system temp directory; nothing touches a database you already run. `ctl.exs` keeps its state in
`$PULSE_RUN` (default `<tmp>/hotcode_pulse.run.json`).

### The commands behind `ctl.exs`

`ctl.exs` only runs the real mix tasks, in the dev checkout (`WORK/dev`), and prints what they
say. Every `up` is

```
mix hotcode.deploy http://127.0.0.1:4752 --json --key WORK/keys/alice.key --key WORK/keys/bob.key
```

and every `down` is `mix hotcode.rollback` with the same two keys: holding both keys in one place
is a shortcut for the demo. With `--json` the last line of the output is the result as JSON, and
the exit code says what happened (see the [CI guide](../../docs/guides/ci.md#exit-codes-and---json)).
`up` prints both:

```
  --json: exit 0, ok true, status deployed                               # deployed
  --json: exit 4, ok false, error.kind refused (exit_code 4)             # refused before anything was loaded (the veto)
  --json: exit 5, ok false, error.kind failed (exit_code 5)              # loaded, then put back (v4, v5, v12)
```

v11 is deployed twice, with `--requires`, which names releases that must be live on the node:

```
mix hotcode.deploy http://127.0.0.1:4752 --json --requires V7_PATCH --key ... --key ...    # refused: requires_not_applied
mix hotcode.deploy http://127.0.0.1:4752 --json --requires V10_PATCH --key ... --key ...   # deployed
```

v10 goes the way two people would, one step at a time:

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

(`--yes` skips the question `mix hotcode.sign` asks a person after showing what the signature
authorizes.) `maintenance on|off` creates and removes `WORK/MAINTENANCE`, the file the node's
hook looks at. `restart` opens a connection to the feed, kills the node's VM by its pid (SIGTERM,
so the VM shuts down in order), reads what the feed said on that connection, runs `mix run
--no-halt` again in the same checkout, which still holds v1 on disk, and then `mix hotcode.status
--json`.

## What you should see

```
up: v1 -> v2  the Counter struct in every channel gains a field (migrated in place); replies {v, count, ck, prev}
  patch 1796342120: 3 changed, 0 new, 0 removed (8010 bytes)
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Counter
    ~ Elixir.PulseWeb.RoomChannel
  16 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
  deployed: 16 process(es) migrated
  --json: exit 0, ok true, status deployed
  hook: deployed patch 1796342120: pulse v2
node now on v2 (1096 ms: build the patch, sign, send, apply)

up: v3 -> v4  REFUSED on purpose: the Ticker's state migration raises on the live state
  patch 1796342131: 1 changed, 0 new, 0 removed (6375 bytes)
    ~ Elixir.Pulse.Ticker
  1 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
  node: Pulse.Ticker.migrate(1, state) raised: invalid Unix time 1796342115715
  --json: exit 5, ok false, error.kind failed (exit_code 5)
REFUSED by the node, as intended (848 ms): everything was put back, it still runs v3. `up` now goes to v5.

up: v3 -> v5  REFUSED on purpose: the Ticker's migration is fixed but its downgrade clause is missing
  patch 1796342136: 1 changed, 0 new, 0 removed (6101 bytes)
    ~ Elixir.Pulse.Ticker
  1 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
  node: refused, it could not be rolled back: Pulse.Ticker has no downgrade(2, _) clause: add one so this deploy can be rolled back
  --json: exit 5, ok false, error.kind failed (exit_code 5)
REFUSED by the node, as intended (864 ms): everything was put back, it still runs v3. `up` now goes to v6.

up: v6 -> v8  a NEW supervisor child (Pulse.Census), started by the deploy; nothing uses it yet
  patch 1796342163: 2 changed, 1 new, 0 removed (8457 bytes)
    not shipped: 1 module(s) differ but are outside the node's allowed_prefixes (often a dependency built in another directory): Elixir.Mix.Tasks.Phx
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Workers
    ~ Elixir.Pulse.Census
  1 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
    [warn] Pulse.Workers is a Supervisor: its running children are reconciled after the deploy (added: started, removed: stopped, changed spec: replaced)
  --json: exit 4, ok false, error.kind refused (exit_code 4)
VETOED by the node's before_deploy hook (Pulse.Hooks: :maintenance_window) (851 ms): nothing was loaded, it still runs v6. `elixir ctl.exs maintenance off`, then `up` again.

up: v6 -> v8  a NEW supervisor child (Pulse.Census), started by the deploy; nothing uses it yet
  patch 1796342167: 2 changed, 1 new, 0 removed (8458 bytes)
    not shipped: 1 module(s) differ but are outside the node's allowed_prefixes (often a dependency built in another directory): Elixir.Mix.Tasks.Phx
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Workers
    ~ Elixir.Pulse.Census
  1 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
    [warn] Pulse.Workers is a Supervisor: its running children are reconciled after the deploy (added: started, removed: stopped, changed spec: replaced)
  deployed: 1 process(es) migrated
  --json: exit 0, ok true, status deployed
  hook: deployed patch 1796342167: pulse v8; Pulse.Workers: added Pulse.Census
node now on v8 (1010 ms: build the patch, sign, send, apply)

up: v8 -> v9  the Ticker uses the census; the TCP feed's child spec changes, so its process is REPLACED (sockets kept)
  patch 1796342172: 4 changed, 0 new, 0 removed (15865 bytes)
    not shipped: 1 module(s) differ but are outside the node's allowed_prefixes (often a dependency built in another directory): Elixir.Mix.Tasks.Phx
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Feed
    ~ Elixir.Pulse.Ticker
    ~ Elixir.Pulse.Workers
  3 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
    [warn] Pulse.Workers is a Supervisor: its running children are reconciled after the deploy (added: started, removed: stopped, changed spec: replaced)
  deployed: 3 process(es) migrated
  --json: exit 0, ok true, status deployed
  feed: terminate/2 while swapping: 4 connection(s) handed over, none closed
  hook: deployed patch 1796342172: pulse v9; Pulse.Workers: changed Pulse.Feed
node now on v9 (860 ms: build the patch, sign, send, apply)

down: v9 -> v8  (mix hotcode.rollback, signed by alice and bob)
  signed rollback accepted; processes killed: none
  feed: terminate/2 while swapping: 4 connection(s) handed over, none closed
  hook: rolled_back patch 1796342172: pulse v8; Pulse.Workers: changed Pulse.Feed
node now on v8 (646 ms)
```

The checker prints one line a second (which version and format the 16 long-lived clients are
on, throughput, latency, new clients, ticks, TCP feed lines, failures), and announces every move,
every hook notice and every replacement of the feed process as it sees them:

```
00:55:56  v6/f3x16    510 req/s  p50 0.2 p99 0.4 max 0.5 ms  new clients 48/s  ticks  160/s  feed  500 lines/s  failures 0 (+4397 expected)
-- v8/f3 is answering (first client at 00:55:56.633)
-- hook: deployed patch 1796259356, pulse v8 (00:55:56.638)
-- all 16 long-lived clients are on v8/f3, 30 ms after the first
00:55:57  v8/f3x16    509 req/s  p50 0.3 p99 0.6 max 0.9 ms  new clients 48/s  ticks  160/s  feed  508 lines/s  failures 0 (+4397 expected)
00:55:58  v8/f3x16    502 req/s  p50 0.4 p99 0.7 max 1.0 ms  new clients 46/s  ticks  159/s  feed  504 lines/s  failures 0 (+4397 expected)
00:55:59  v8/f3x16    503 req/s  p50 0.4 p99 0.8 max 1.3 ms  new clients 48/s  ticks  159/s  feed  508 lines/s  failures 0 (+4397 expected)
00:56:00  v8/f3x16    508 req/s  p50 0.3 p99 0.7 max 1.1 ms  new clients 48/s  ticks  148/s  feed  508 lines/s  failures 0 (+4397 expected)
00:56:01  v8/f3x16    512 req/s  p50 0.2 p99 0.5 max 0.5 ms  new clients 48/s  ticks  158/s  feed  508 lines/s  failures 0 (+4397 expected)
-- v9/f3 is answering (first client at 00:56:01.423)
-- hook: deployed patch 1796259361, pulse v9 (00:56:01.433)
-- feed: the process behind the TCP connections was replaced, <0.1008.0> -> <0.6830.0>; the connections stayed open
-- all 16 long-lived clients are on v9/f3, 27 ms after the first
00:56:02  v9/f3x16    513 req/s  p50 0.4 p99 0.8 max 1.0 ms  new clients 48/s  ticks  160/s  feed  504 lines/s  failures 0 (+4397 expected)
00:56:03  v9/f3x16    499 req/s  p50 0.4 p99 0.8 max 1.0 ms  new clients 46/s  ticks  160/s  feed  516 lines/s  failures 0 (+4397 expected)
00:56:04  v9/f3x16    506 req/s  p50 0.4 p99 0.8 max 1.4 ms  new clients 48/s  ticks  161/s  feed  508 lines/s  failures 0 (+4397 expected)
00:56:05  v9/f3x16    507 req/s  p50 0.3 p99 0.7 max 0.8 ms  new clients 48/s  ticks  160/s  feed  512 lines/s  failures 0 (+4397 expected)
00:56:06  v9/f3x16    519 req/s  p50 0.3 p99 0.5 max 0.6 ms  new clients 48/s  ticks  160/s  feed  516 lines/s  failures 0 (+4397 expected)
00:56:07  v9/f3x16    506 req/s  p50 0.2 p99 0.5 max 1.5 ms  new clients 48/s  ticks  160/s  feed  500 lines/s  failures 0 (+4397 expected)
00:56:08  v9/f3x16    504 req/s  p50 0.3 p99 0.5 max 0.8 ms  new clients 48/s  ticks  160/s  feed  504 lines/s  failures 0 (+4397 expected)
00:56:09  v9/f3x16    506 req/s  p50 0.2 p99 0.4 max 0.5 ms  new clients 48/s  ticks  157/s  feed  520 lines/s  failures 0 (+4397 expected)
-- hook: deployed patch 1796259368, pulse v10 (00:56:09.889)
-- v10/f3 is answering (first client at 00:56:09.889)
-- all 16 long-lived clients are on v10/f3, 20 ms after the first
-- stats: generation 2 of its start/2 is running (00:56:09.938), served 35099
00:56:10  v10/f3x16   507 req/s  p50 0.3 p99 5.6 max 12.1 ms  new clients 48/s  ticks  152/s  feed  488 lines/s  failures 0 (+4397 expected)
00:56:11  v10/f3x16   510 req/s  p50 0.4 p99 0.8 max 1.0 ms  new clients 48/s  ticks  155/s  feed  516 lines/s  failures 0 (+4397 expected)
00:56:12  v10/f3x16   505 req/s  p50 0.4 p99 1.4 max 8.4 ms  new clients 48/s  ticks  160/s  feed  500 lines/s  failures 0 (+4397 expected)
00:56:13  v10/f3x16   507 req/s  p50 0.4 p99 0.9 max 1.1 ms  new clients 48/s  ticks  160/s  feed  504 lines/s  failures 0 (+4397 expected)
-- v9/f3 is answering (first client at 00:56:13.875)
-- hook: rolled_back patch 1796259368, pulse v9 (00:56:13.876)
-- stats: generation 1 of its start/2 is running (00:56:13.884), served 37282
-- all 16 long-lived clients are on v9/f3, 25 ms after the first
00:56:14  v9/f3x16    507 req/s  p50 0.3 p99 0.7 max 5.5 ms  new clients 48/s  ticks  160/s  feed  500 lines/s  failures 0 (+4397 expected)
00:56:15  v9/f3x16    507 req/s  p50 0.4 p99 0.8 max 1.0 ms  new clients 46/s  ticks  160/s  feed  500 lines/s  failures 0 (+4397 expected)
00:56:16  v9/f3x16    505 req/s  p50 0.4 p99 1.2 max 1.4 ms  new clients 48/s  ticks  161/s  feed  512 lines/s  failures 0 (+4397 expected)
00:56:17  v9/f3x16    507 req/s  p50 0.3 p99 0.6 max 0.9 ms  new clients 48/s  ticks  160/s  feed  504 lines/s  failures 0 (+4397 expected)
-- v8/f3 is answering (first client at 00:56:17.865)
-- hook: rolled_back patch 1796259361, pulse v8 (00:56:17.867)
-- feed: the process behind the TCP connections was replaced, <0.6830.0> -> <0.8467.0>; the connections stayed open
-- all 16 long-lived clients are on v8/f3, 30 ms after the first
00:56:18  v8/f3x16    508 req/s  p50 0.3 p99 0.7 max 1.2 ms  new clients 46/s  ticks  160/s  feed  508 lines/s  failures 0 (+4397 expected)
00:56:19  v8/f3x16    503 req/s  p50 0.4 p99 0.7 max 0.9 ms  new clients 48/s  ticks  158/s  feed  500 lines/s  failures 0 (+4397 expected)
00:56:20  v8/f3x16    510 req/s  p50 0.4 p99 0.7 max 0.8 ms  new clients 48/s  ticks  159/s  feed  504 lines/s  failures 0 (+4397 expected)
00:56:21  v8/f3x16    508 req/s  p50 0.4 p99 0.7 max 1.5 ms  new clients 48/s  ticks  151/s  feed  520 lines/s  failures 0 (+4397 expected)
-- hook: rolled_back patch 1796259356, pulse v6 (00:56:21.884)
```

At the end, the tables and the verdict. This is the real end of a `demo.exs` run (the
per-client convergence table is cut):

```
Per version window (between two moves; latency of the long-lived clients)
   answering   from      secs  replies  req/s  p50 ms  p99 ms  max ms  nif  failures
   v1/f1       23:55:16    4.1     1942    475     0.3     1.1   279.9       0
   v2/f2       23:55:20    5.9     2824    481     0.3     1.0     6.8       0
   v3/f3       23:55:26   20.6    10427    507     0.3     0.8   314.2    2  0
   v6/f3       23:55:47    5.0     2534    507     0.3     0.7     6.7    2  0
   v7/f3       23:55:52    6.2     3149    507     0.3     0.6     5.6    2  0 (+4428 expected)  <- the regression
   v6/f3       23:55:58    9.5     4840    507     0.3     0.6     1.4    2  0 (+11 expected)
   v8/f3       23:56:07    4.8     2469    509     0.3     0.6     1.0    2  0
   v9/f3       23:56:12    8.6     4366    507     0.3     0.6     1.0    2  0
   v10/f3      23:56:21    5.9     3018    510     0.3     0.9    11.6    2  0
   v11/f3      23:56:27    8.8     4480    510     0.3     0.8     3.5    2  0
   v10/f3      23:56:36    4.1     2062    509     0.3     0.8     1.4    2  0
   v9/f3       23:56:40    4.0     2044    508     0.3     0.7     5.6    2  0
   v8/f3       23:56:44    4.0     2043    507     0.4     0.9     1.4    2  0
   v6/f3       23:56:48    4.1     2098    507     0.4     0.9     2.1    2  0
   v3/f3       23:56:52    3.2     1630    506     0.4     0.9     1.6    2  0

Convergence: after each move, how long until each long-lived client (never reconnected) got its first reply in the new version and format
   move                at            reached  p50 ms  max ms
   v1/f1 -> v2/f2      23:55:20.818    16/16       7      17
   v2/f2 -> v3/f3      23:55:26.686    16/16       0       0
   v3/f3 -> v6/f3      23:55:47.237    16/16      16      35
   v6/f3 -> v7/f3      23:55:52.235    16/16      14      24
   v7/f3 -> v6/f3      23:55:58.452    16/16      17      34
   v6/f3 -> v8/f3      23:56:07.997    16/16       9      27
   v8/f3 -> v9/f3      23:56:12.843    16/16       8      29
   v9/f3 -> v10/f3     23:56:21.462    16/16       3      26
   v10/f3 -> v11/f3    23:56:27.379    16/16      19      40
   v11/f3 -> v10/f3    23:56:36.171    16/16      13      37
   v10/f3 -> v9/f3     23:56:40.225    16/16      11      21
   v9/f3 -> v8/f3      23:56:44.251    16/16      17      39
   v8/f3 -> v6/f3      23:56:48.281    16/16      12      32
   v6/f3 -> v3/f3      23:56:52.417    16/16      12      29


Checks
  [ok]   no failure outside the regression: no error, timeout, closed socket or channel, rejoin, wrong answer or gap (0 found)
  [ok]   49926 replies on 16 long-lived channels and 4724 brand-new clients, every answer verified here
  [ok]   every long-lived client reached the newest version after each of the 14 moves, and none switched on its own (0 problems)
  [ok]   every brand-new client got the version that was live at that moment (0 did not)
  [ok]   the regression (v7) WAS visible from outside: 4439 wrong answers or gaps while it was live
  [ok]   v4, a release the node had to refuse, never answered anything
  [ok]   v5, a release the node had to refuse, never answered anything
  [ok]   v12, a release the node had to refuse, never answered anything
  [ok]   TCP feed: 50392 lines on 4 connections that stayed open, each answered once, in order and intact; the process behind them was replaced 2 time(s), every connection saw it
  [ok]   stats application: served 0 -> 54650, exactly one per answer (54650 counted, 54650 answers); generations of its start/2 seen: 1 -> 2 -> 1; never went backwards
  [ok]   hooks: 14 notice(s) from Pulse.Hooks (deployed v2, deployed v3, deployed v6, deployed v7, rolled_back v6, deployed v8, deployed v9, deployed v10, deployed v11, rolled_back v10, rolled_back v9, rolled_back v8, rolled_back v6, rolled_back v3), each reached all 16 long-lived clients
  [ok]   census: 311 ticks counted the joined clients (16..18), 0 implausible
  [ok]   Postgres: the 5 backends the app held at the start are the SAME processes at the end (5 kept)
  [ok]   Postgres: one row per answered request (54650 rows added, 54650 answers)

VERDICT: GREEN  v1/f1 -> v2/f2 -> v3/f3 -> v6/f3 -> v7/f3 -> v6/f3 -> v8/f3 -> v9/f3 -> v10/f3 -> v11/f3 -> v10/f3 -> v9/f3 -> v8/f3 -> v6/f3 -> v3/f3: no client saw anything it should not have.

(after the restart, the second checker)

Checks
  [ok]   no failure outside the regression: no error, timeout, closed socket or channel, rejoin, wrong answer or gap (0 found)
  [ok]   5249 replies on 16 long-lived channels and 494 brand-new clients, every answer verified here
  [ok]   every long-lived client reached the newest version after each of the 2 moves, and none switched on its own (0 problems)
  [ok]   every brand-new client got the version that was live at that moment (0 did not)
  [ok]   v4, a release the node had to refuse, never answered anything
  [ok]   v5, a release the node had to refuse, never answered anything
  [ok]   v12, a release the node had to refuse, never answered anything
  [ok]   TCP feed: 5352 lines on 4 connections that stayed open, each answered once, in order and intact; the process behind them was replaced 0 time(s), every connection saw it
  [ok]   stats application: served 0 -> 5743, exactly one per answer (5743 counted, 5743 answers); generations of its start/2 seen: 1; never went backwards
  [ok]   hooks: 2 notice(s) from Pulse.Hooks (rolled_back v2, rolled_back v1), each reached all 16 long-lived clients
  [ok]   Postgres: the 5 backends the app held at the start are the SAME processes at the end (5 kept)
  [ok]   Postgres: one row per answered request (5743 rows added, 5743 answers)

VERDICT: GREEN  v3/f3 -> v2/f2 -> v1/f1: no client saw anything it should not have.

Demo checks (the checkers' recordings against when each move happened)
  [ok]   the checker's own verdict is green (exit 0)
  [ok]   the long-lived clients went v1/f1 -> v2/f2 -> v3/f3 -> v6/f3 -> v7/f3 -> v6/f3 -> v8/f3 -> v9/f3 -> v10/f3 -> v11/f3 -> v10/f3 -> v9/f3 -> v8/f3 -> v6/f3 -> v3/f3
  [ok]   after each of the 14 moves EVERY long-lived client got the new format (slowest: 40 ms after the first)
  [ok]   the node refused v4 and said why: Pulse.Ticker.migrate(1, state) raised: invalid Unix time 1796342115715
  [ok]   the node refused v5 and said why: refused, it could not be rolled back: Pulse.Ticker has no downgrade(2, _) clause: add one so this deploy can be rolled back
  [ok]   every failure the checker saw (4439) happened while v7 was live, none outside it (0)
  [ok]   the regression showed both bugs: wrong checksums (3447) and skipped ticks (992)
  [ok]   every reply in format 3 was computed by the NEW Rust module (nif 2)
  [ok]   the column added before v3 (expand) was written: 49377 rows record their NIF
  [ok]   HOOK: during the maintenance window the node's before_deploy hook vetoed v8, and nothing answered as v8 before the flag was lifted
  [ok]   HOOK: after_deploy/after_rollback announced the 14 moves that changed code, and nothing else, to every client: 14 notices
  [ok]   TREE: v8 added Pulse.Census to the running tree, its rollback removed it again
  [ok]   TREE: only v9, the next deploy, used it: 311 ticks counted the joined clients (16..18), the first after v9 was pushed
  [ok]   SWAP: v9 changed the feed's child spec and its rollback changed it back: the process behind the 4 TCP connections was replaced twice (<0.1015.0> -> <0.7106.0>, <0.7106.0> -> <0.10252.0>), during those two moves, no connection reopened, 50392 lines answered once and in order (their counts are rows of the feed's table: the keeper held it while its owner was replaced)
  [ok]   SWAPPING?: the replaced feed process ran terminate/2 in both swaps with swapping?() true and closed none of its 4 connections; on the real shutdown before the restart it said bye: a connection open across the stop got "bye" and was closed by the node
  [ok]   TWO SIGNERS: v10 pushed with one signature was refused (insufficient_signatures), with two but without --restart-app it was refused (application_callback), then deployed
  [ok]   APP RESTART: the stats application's start/2 generations went 1 -> 2 -> 1 (restarted in place by v10 and by its rollback), its counter went 0 -> 54650: never back, one per answer
  [ok]   TABLE: v11 rewrote the feed table's rows v1 -> v2 through migrate/2 and its rollback took them back through downgrade/2, 4 rows each time, while their connections kept counting
  [ok]   TABLE: the node refused v12 and said why: table :pulse_feed could not be rolled back after this migration (table :pulse_feed: no downgrade(3, _) clause matches the row {#Port<0.33>, 9572, 4704, 0}): add the downgrade clause; the rows stayed on v2
  [ok]   REQUIRES: v11 signed with --requires naming v7's rolled-back patch was refused before anything was loaded (requires_not_applied, exit 4); naming v10's live patch it was deployed
  [ok]   CLI: every mix hotcode.deploy --json ended with a JSON line and the exit code CI reads: 7 deployed (["exit 0, ok true, status deployed"]), the vetoed one ["exit 4, ok false, error.kind refused (exit_code 4)"], the refused v4, v5 and v12 ["exit 5, ok false, error.kind failed (exit_code 5)"]
  [ok]   RESTART: the node booted from its v1 checkout and re-applied its stored patches by itself: re-applied pulse v2, pulse v3 (and none of the rolled-back ones); mix hotcode.status --json lists 2
  [ok]   RESTART: the second checker found it on v3/f3 from the first answer, then went v3/f3 -> v2/f2 -> v1/f1 with the two rollbacks; its verdict is green (exit 0)

DEMO: GREEN
```

How to read it:

* **`v6/f3`** means "version 6 answered, in reply format 3". The checker learns the version
  from the replies themselves; it knows nothing about Hotcode.
* **Convergence** is the point of the example. After every move, every one of the 16
  long-lived clients, each on ONE websocket it never reopened, gets its first reply in the new
  version and format within a few tens of milliseconds (that is its next request), and never
  flips back on its own. A rollback is a move like any other. Brand-new clients get the live
  version immediately.
* **Failures** appear only while v7 is live, and they are the regression: the checker
  recomputes every checksum and counts every tick. Wrong answers from the version named with
  `--expect-bad` (default 7) are expected, and the verdict demands that they were seen.
* **The TCP feed**: 4 connections that stayed open for the whole run, every line answered once,
  in order, with the right count; the pid that answered changed twice (v9 and its rollback).
  The counts are rows of an ETS table, so a right count after v9, v11, v12 and their rollbacks
  means the table survived its owner's replacement and its rows were migrated, put back and
  downgraded without losing a line.
* **The stats application**: its counter must count every answer exactly once (`served` went up
  by exactly the number of answers), never go backwards, and the generation of the
  `start/2` that ran went 1 -> 2 -> 1 (v10 and its rollback restarted it in place).
* **Postgres** is checked from outside with `psql`: the 5 backend processes the app's pool
  held at the start are the same 5 at the end (no deploy touched the pool), and the table gained
  exactly one row per answer the checker saw.
* The **Demo checks** compare both checkers' recordings with when each move really happened.

### Make it go red

The checker is only worth something if it can fail. Each of these turns the verdict RED (all
were run while building this example; the new ones with a copy of this directory, one change
each):

* `elixir check.exs --expect-bad 0` and go up to v7: the regression is no longer excused.
* Kill one channel process on the node (start it with
  `PULSE_NODE_ERL_OPTIONS="-sname pulse -setcookie c" elixir ctl.exs start` to attach a shell):
  the client sees `phx_error`, has to join again, and both are failures.
* Remove `retain_state: [Pulse.Feed]` from `config/runtime.exs`: v9 restarts the feed process
  without its state: the 4 connections close (`feed_closed`), and again at its rollback.
* Make the v9 ticker report five clients too many: every one of its ticks is a `census_wrong`
  failure.
* Remove `hooks: [Pulse.Hooks]` from `config/runtime.exs`: nothing vetoes v8 during the
  maintenance window, it is deployed at once, every later `up` lands one version early, and the
  demo stops when `up` has nothing left to deploy.
* Remove `store_dir:` from `config/runtime.exs`: after `ctl.exs restart` there is nothing to
  re-apply (`hotcode.status: history []`), and `down` finds nothing to roll back.
* Set `threshold: 1`: the push with alice's signature alone gets past the signature check (it
  is refused only for the missing `--restart-app`), and `ctl.exs` stops there: it expected
  `insufficient_signatures`.
* Set `supervision: :report`: v8 only reports the child it would add (the hook logs `NOT
  APPLIED`), the census is never started, v9's ticks carry no client count, and v9 does not
  replace the feed process.
* Widen the moment between the new `start/2` and the restore of the stats counter (a 30 ms
  sleep in `start/2`) and take out the counter's wait for its state: calls are answered from a
  fresh counter and the restore then overwrites what they counted. In that run 38 of 45770
  answers were never counted (`served 0 -> 45732`); no tick happened to fall in those 30 ms, so
  `served` was not caught going backwards, but it can be. With the wait left in, the same 30 ms
  are harmless (the checker's verdict is green).
* Make versions/v12 also change `Pulse.version/0` (to 12): the refused release is loaded while
  its rows are migrated and checked, and in that run 4 channel replies said v12
  (`refused_release_answered`, and a `STRAY` switch of 4 clients).
* Deploy a build that keeps some clients on the old reply format: the convergence table shows
  `HELD BACK: c13,c14,c15,c16`; a client that flips back to the old format on its own shows as
  `STRAY: c05 switched on its own`.

## What each version changes

Every `versions/vN` directory holds only the files that differ from the version before it, in
full. `ctl.exs` builds version N as the project plus every overlay up to N (skipping the
releases the node refuses, and v7 once it has been rolled back: v8 is built on v6), writes it
into the dev checkout, compiles, and deploys it. `down` is `mix hotcode.rollback`: the node keeps
what it needs to go back.

### v1: the app that is running

A channel process per client. It keeps a `%Pulse.Counter{}` in `socket.assigns` for as long
as the client stays, and every `"inc"` goes through the Rust NIF, Postgres and the stats
application:

```elixir
# lib/pulse_web/room_channel.ex
defmodule PulseWeb.RoomChannel do
  @moduledoc "One process per joined client, holding its `Pulse.Counter` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("room:lobby", %{"client" => client}, socket) do
    {:ok, %{v: Pulse.version()}, assign(socket, client: client, counter: %Pulse.Counter{})}
  end

  @impl true
  def handle_in("inc", _payload, socket) do
    {counter, ck} = Pulse.Counter.bump(socket.assigns.counter, socket.assigns.client)
    {:reply, {:ok, %{n: counter.n, ck: ck}}, assign(socket, :counter, counter)}
  end
end
```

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

The ticker broadcasts a numbered tick to every client ten times a second, with what the stats
application reports. It is a `Hotcode.Versioned` GenServer **from the first release**: that is
what lets a later release change what its state means (a plain GenServer has no version to
migrate from):

```elixir
# lib/pulse/ticker.ex
defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`).
  """
  # versioned from the first release, so that a later one can change what its state means
  use Hotcode.Versioned, vsn: 1

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    # `started` (unix milliseconds) is not used yet; versions/v4 and v5 try to use it
    {:ok, %{seq: 0, started: System.system_time(:millisecond)}}
  end

  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 1
    tick = %{seq: seq, v: Pulse.version(), stats: PulseStats.info()}
    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
```

The application starts the stats application first, then a supervisor whose children are the
ones versions change. Hotcode reconciles a supervisor's children only for a supervisor whose
module changes in a deploy, so they live in a module of their own:

```elixir
# lib/pulse/application.ex
defmodule Pulse.Application do
  @moduledoc false
  use Application

  # Never changes between versions: no deploy touches the database pool or the listener.
  @impl true
  def start(_type, _args) do
    # its own application, so that versions/v10 can restart it in place (see stats/mix.exs)
    {:ok, _} = Application.ensure_all_started(:pulse_stats)

    children = [
      Pulse.Repo,
      {Phoenix.PubSub, name: Pulse.PubSub},
      PulseWeb.Endpoint,
      # the workers a deploy may add to, remove from or change (Hotcode reconciles it)
      Pulse.Workers
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Pulse.Supervisor)
  end
end
```

```elixir
# lib/pulse/workers.ex
defmodule Pulse.Workers do
  @moduledoc """
  The supervisor whose children change between versions. When a deploy changes this module,
  Hotcode compares its child list before and after and applies the difference to the RUNNING
  tree: a child added is started (versions/v8), a child whose spec changed is replaced
  (versions/v9), a child removed is stopped. Rollbacks reconcile it back.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  # init/1 is called again by every deploy that changes this module: keep it free of side
  # effects (Hotcode runs it in a throwaway process to learn which children it wants)
  @impl true
  def init(nil) do
    children = [
      Pulse.Ticker,
      # owns every feed connection: config :hotcode, retain_state: [Pulse.Feed]
      Pulse.Feed,
      {Pulse.Feed.Acceptor, Application.fetch_env!(:pulse, :feed_port)}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
```

The **TCP feed**: one process owns every feed connection, and another owns the listening socket,
which is never handed off. The feed process keeps its sockets in its state and each
connection's count in an ETS table, a `Hotcode.Table`, so that a deploy can change what a row
holds (versions/v11) and the table survives its owner being replaced (versions/v9):

```elixir
# lib/pulse/feed/lines.ex
defmodule Pulse.Feed.Lines do
  @moduledoc """
  The feed's ETS table, `:pulse_feed`: one row per open connection, `{socket, lines}`, the
  number of lines that connection has sent. `Pulse.Feed` is its only writer.
  ...
  """
  use Hotcode.Table, vsn: 1, name: :pulse_feed
end
```

```elixir
# lib/pulse/feed.ex
defmodule Pulse.Feed do
  @moduledoc """
  A raw TCP feed beside the websocket (port 4044, line based). A client sends lines; each is
  answered with `"<n> <line> <pid>"`: `n` counts the lines this connection has sent, `pid` is
  the process that answered.
  ...
  """
  use GenServer
  alias Pulse.Feed.Lines

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Takes over a connected socket (the caller has made this process its owner)."
  def adopt(pid, socket), do: GenServer.call(pid, {:adopt, socket})

  @impl true
  def init(nil) do
    # terminate/2 runs on a supervisor's shutdown only in a process that traps exits
    Process.flag(:trap_exit, true)
    # a new table, or the one the keeper held since the previous owner stopped
    {:ok, _} = Lines.create()
    {:ok, %{conns: %{}}}
  end

  @impl true
  def handle_call({:adopt, socket}, _from, st) do
    :ok = :inet.setopts(socket, active: true)
    :ets.insert(:pulse_feed, {socket, 0})
    {:reply, :ok, put_in(st.conns[socket], true)}
  end

  @impl true
  def handle_info({:tcp, socket, line}, st) do
    n = :ets.update_counter(:pulse_feed, socket, {2, 1})
    me = self() |> :erlang.pid_to_list() |> to_string()
    :gen_tcp.send(socket, [Integer.to_string(n), " ", String.trim_trailing(line), " ", me, "\n"])
    {:noreply, st}
  end

  def handle_info({:tcp_closed, socket}, st), do: {:noreply, forget(st, socket)}
  def handle_info({:tcp_error, socket, _reason}, st), do: {:noreply, forget(st, socket)}
  # the exits of closed sockets (it traps exits) and the table handed over by the keeper
  def handle_info(_other, st), do: {:noreply, st}

  @impl true
  def terminate(reason, st) do
    if Hotcode.Swap.swapping?() do
      # the sockets were handed to the process that replaces this one: closing them here
      # would drop the clients
      Pulse.Hooks.log(
        "feed: terminate/2 while swapping: #{map_size(st.conns)} connection(s) handed over, none closed"
      )
    else
      for socket <- Map.keys(st.conns) do
        :gen_tcp.send(socket, "bye\n")
        :gen_tcp.close(socket)
      end

      Pulse.Hooks.log(
        "feed: terminate/2 on #{inspect(reason)}: said bye to #{map_size(st.conns)} connection(s) and closed them"
      )
    end
  end

  defp forget(st, socket) do
    :ets.delete(:pulse_feed, socket)
    %{st | conns: Map.delete(st.conns, socket)}
  end
end
```

`Hotcode.Swap` stops the process it replaces with the supervisor's own `:shutdown`, the same
reason a real shutdown gives, and by then its sockets belong to the replacement. Any process can
close a port, owner or not, so without the `swapping?/0` test this `terminate/2` would close the
connections the new process was about to receive.

```elixir
# lib/pulse/feed/acceptor.ex
defmodule Pulse.Feed.Acceptor do
  @moduledoc """
  Owns the feed's LISTENING socket and gives every accepted connection to `Pulse.Feed`.
  A listening socket is never handed off (the replacement's own init must bind the port),
  which is why it lives in this process and not in the one that is swapped.

  It accepts with a short timeout in a loop, so that it keeps answering system messages.
  A connection accepted during the few milliseconds in which `Pulse.Feed` is being replaced
  may be closed (the feed process it was given to is gone); clients reconnect.
  """
  use GenServer

  def start_link(port), do: GenServer.start_link(__MODULE__, port, name: __MODULE__)

  @impl true
  def init(port) do
    opts = [:binary, packet: :line, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(port, opts)
    send(self(), :accept)
    {:ok, listener}
  end

  @impl true
  def handle_info(:accept, listener) do
    case :gen_tcp.accept(listener, 50) do
      {:ok, socket} -> hand_over(socket)
      {:error, :timeout} -> :ok
    end

    send(self(), :accept)
    {:noreply, listener}
  end

  defp hand_over(socket) do
    with pid when is_pid(pid) <- Process.whereis(Pulse.Feed),
         :ok <- :gen_tcp.controlling_process(socket, pid),
         :ok <- Pulse.Feed.adopt(pid, socket) do
      :ok
    else
      _ -> :gen_tcp.close(socket)
    end
  catch
    :exit, _ -> :gen_tcp.close(socket)
  end
end
```

The **stats application** (`stats/`), a separate OTP application with one worker. `pulse` lists
it with `runtime: false` and starts it itself (above), because an application another running
application depends on is never restarted in place:

```elixir
# stats/mix.exs
defmodule PulseStats.MixProject do
  use Mix.Project

  # A separate OTP application so that it can be restarted IN PLACE (versions/v10) without
  # touching the main one. pulse lists it with `runtime: false` and starts it itself: an
  # application that another running application depends on is never restarted.
  def project do
    [app: :pulse_stats, version: "0.1.0", elixir: "~> 1.18", deps: []]
  end

  def application do
    [extra_applications: [:logger], mod: {PulseStats.Application, []}]
  end
end
```

```elixir
# stats/lib/pulse_stats.ex
defmodule PulseStats do
  @moduledoc """
  How many requests pulse has answered, kept by `PulseStats.Counter` in its own OTP
  application. Every tick carries `%{served: n, app: generation}`: `served` must never go
  backwards (the checker verifies it, and that it counted every answer exactly once), and
  `app` says which `PulseStats.Application.start/2` ran last.

  While the application is restarted in place (versions/v10) the counter does not exist for a
  few milliseconds, and a counter that has just been started again answers `:not_ready` until
  it has its old state back: both calls tolerate that with a short bounded retry.
  """

  @doc "Counts one answered request; returns the new total."
  def count, do: call(:count)

  @doc "`%{served: n, app: generation}`"
  def info, do: call(:info)

  defp call(msg, tries \\ 400) do
    case GenServer.call(PulseStats.Counter, msg) do
      :not_ready when tries > 0 -> retry(msg, tries)
      :not_ready -> exit(:stats_not_ready)
      reply -> reply
    end
  catch
    :exit, _ when tries > 0 -> retry(msg, tries)
  end

  defp retry(msg, tries) do
    Process.sleep(5)
    call(msg, tries - 1)
  end
end
```

```elixir
# stats/lib/pulse_stats/application.ex
defmodule PulseStats.Application do
  @moduledoc false
  use Application

  # start/2 runs only when the application starts. A deploy that changes it (versions/v10)
  # is refused unless the application is restarted in place.
  @impl true
  def start(_type, _args) do
    # Started before in this VM: this is an in-place restart (Hotcode.AppSwap), and the
    # counter is given its old state right after start/2 returns. Until then it must not
    # count from zero (see PulseStats.Counter).
    restart? = :persistent_term.get(PulseStats, nil) != nil
    # which start/2 ran: ticks report it as `stats.app`
    :persistent_term.put(PulseStats, 1)

    Supervisor.start_link([{PulseStats.Counter, await_state: restart?}],
      strategy: :one_for_one,
      name: PulseStats.Sup
    )
  end
end
```

```elixir
# stats/lib/pulse_stats/counter.ex
defmodule PulseStats.Counter do
  @moduledoc """
  Holds the number of answered requests. Its state must survive an in-place restart.

  When the application is restarted in place, the NEW process starts with a fresh state and
  is given the old one a moment later (Hotcode.AppSwap restores it right after start/2
  returns). A call answered in between would count from zero, and the
  restore would then overwrite that count. So a counter started by a restart answers
  `:not_ready` (callers retry) until its old state arrives, or for at most 2 s.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    await? = Keyword.get(opts, :await_state, false)
    if await?, do: Process.send_after(self(), :stop_waiting, 2_000)
    {:ok, %{served: 0, ready: not await?}}
  end

  @impl true
  def handle_call(_msg, _from, %{ready: false} = s), do: {:reply, :not_ready, s}

  def handle_call(:count, _from, s) do
    served = s.served + 1
    {:reply, served, %{s | served: served}}
  end

  def handle_call(:info, _from, s),
    do: {:reply, %{served: s.served, app: :persistent_term.get(PulseStats, 0)}, s}

  @impl true
  def handle_info(:stop_waiting, s), do: {:noreply, %{s | ready: true}}
end
```

The **hooks**, configured on the node:

```elixir
# lib/pulse/hooks.ex
defmodule Pulse.Hooks do
  @moduledoc """
  `Hotcode.Hook`s, configured in config/runtime.exs (`hooks: [Pulse.Hooks]`).

    * `before_deploy/1` VETOES every deploy while the maintenance flag file exists
      (`elixir ctl.exs maintenance on`): nothing is loaded, nothing changes.
    * `after_deploy/1` and `after_rollback/1` write a line to the hook log (what changed in
      the supervision tree, which application was restarted in place, which table's rows
      changed version) and announce the move
      to every client in `room:lobby` (a `"notice"` event the checker counts).

  They run inside the deploy, on the node, so they are quick and never raise.
  """
  @behaviour Hotcode.Hook

  @impl true
  def before_deploy(_plan) do
    flag = Application.get_env(:pulse, :maintenance_flag)
    if flag && File.exists?(flag), do: {:error, :maintenance_window}, else: :ok
  end

  @impl true
  def after_deploy(report), do: announce("deployed", report.version, report)

  @impl true
  def after_rollback(report), do: announce("rolled_back", report.rolled_back, report)

  defp announce(event, patch, report) do
    # at boot (stored patches re-applied) the endpoint is not running yet
    live? = Process.whereis(PulseWeb.Endpoint) != nil

    if log = Application.get_env(:pulse, :hook_log) do
      line =
        Enum.join(
          ["#{System.os_time(:millisecond)} #{event} patch #{patch}: pulse v#{Pulse.version()}"] ++
            effects(report),
          "; "
        )

      File.write!(log, line <> if(live?, do: "\n", else: " (while booting)\n"), [:append])
    end

    if live? do
      PulseWeb.Endpoint.broadcast("room:lobby", "notice", %{
        event: event,
        v: Pulse.version(),
        patch: patch,
        id: System.unique_integer([:positive])
      })
    end

    :ok
  end

  # what the deploy did besides loading code
  defp effects(report) do
    tree =
      for {sup, plan} <- Map.get(report, :supervision, %{}),
          kind <- [:added, :changed, :removed],
          (ids = Map.get(plan, kind, [])) != [] do
        ids = Enum.map_join(ids, ", ", &inspect/1)

        # `supervision: :report` only reports what it would do
        if Map.get(plan, :applied, true),
          do: "#{name(sup)}: #{kind} #{ids}",
          else: "#{name(sup)}: NOT APPLIED (supervision: :report): #{kind} #{ids}"
      end

    apps =
      for %{app: app} = r <- Map.get(report, :app_restart, []) do
        restored = r |> Map.get(:restored, []) |> Enum.map_join(", ", &inspect(List.last(&1)))
        lost = Map.get(r, :lost, [])
        "#{app} restarted in place, state restored: #{restored}, lost: #{length(lost)}"
      end

    tree ++ apps ++ tables()
  end

  # Hotcode.Table versions that moved since the last deploy or rollback (the report does not
  # list tables, so the hook compares what the keeper says now with what it said last time)
  defp tables do
    now = Map.new(Hotcode.Table.versions(), fn {name, t} -> {name, {t.vsn, t.size}} end)
    before = :persistent_term.get({__MODULE__, :tables}, %{})
    if now != before, do: :persistent_term.put({__MODULE__, :tables}, now)

    for {name, {vsn, size}} <- now,
        {old, _} <- [Map.get(before, name)],
        old != vsn,
        do: "table #{inspect(name)} rows v#{old} -> v#{vsn} (#{size} rows)"
  end

  @doc "Appends a line to the hook log (also used by Pulse.Feed.terminate/2)."
  def log(text) do
    if log = Application.get_env(:pulse, :hook_log),
      do: File.write(log, "#{System.os_time(:millisecond)} #{text}\n", [:append])

    :ok
  end

  defp name(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> inspect(name)
      _ -> inspect(pid)
    end
  end
end
```

The rest is ordinary: `lib/pulse.ex` (`def version, do: 1`), the endpoint (a websocket at
`/socket`), the socket, the Ecto repo and `Pulse.Hit` schema (one row per request), the NIF
facade `Pulse.Native` and `Pulse.Native.V1` with its crate in `native/crates/v1`, and
`config/runtime.exs`, where the node is told which public keys to trust, how many must sign,
what a patch may touch, and the rest of its Hotcode configuration:

```elixir
# config/runtime.exs
import Config

port = fn name, default -> String.to_integer(System.get_env(name, default)) end

# ctl.exs and demo.exs point this at their own throwaway Postgres; there is no default on
# purpose, so the example can never write to a database you already run
config :pulse, Pulse.Repo,
  url: System.get_env("DATABASE_URL") || raise("set DATABASE_URL (elixir ctl.exs start does)"),
  pool_size: 5

config :pulse, PulseWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: port.("WEB_PORT", "4043")],
  server: true,
  check_origin: false,
  secret_key_base: String.duplicate("pulse-demo-secret-", 5),
  pubsub_server: Pulse.PubSub

config :pulse,
  # the raw TCP feed (Pulse.Feed)
  feed_port: port.("FEED_PORT", "4044"),
  # Pulse.Hooks: deploys are vetoed while this file exists; moves are logged here
  maintenance_flag: System.get_env("PULSE_MAINTENANCE"),
  hook_log: System.get_env("PULSE_HOOK_LOG")

if alice = System.get_env("PULSE_ALICE_PUB") do
  config :hotcode,
    # the node holds only PUBLIC keys; the private ones stay with the people who deploy
    trusted_keys: [
      %{name: "alice", public: alice},
      %{name: "bob", public: System.fetch_env!("PULSE_BOB_PUB")}
    ],
    # every deploy and every rollback needs BOTH of them
    threshold: 2,
    audience: "demo",
    # what a patch may touch: our code, the stats application, and the two dependencies
    # versions/v6 bumps. A channel process runs our code (PulseWeb.RoomChannel) and holds our
    # structs, so Hotcode finds it whenever a struct changes: no `carriers:` needed
    allowed_prefixes: ["Pulse", "PulseWeb", "PulseStats", "Phoenix", "Jason"],
    # the operator's half of an in-place application restart (the signers' half is
    # `--restart-app pulse_stats`, inside the signed statement)
    allow_app_restart: [:pulse_stats],
    # a child whose spec changes is replaced; this one keeps its state and sockets
    retain_state: [Pulse.Feed],
    hooks: [Pulse.Hooks],
    # every applied patch is stored here and re-applied when the node boots
    store_dir: System.get_env("PULSE_STORE"),
    server: [port: port.("DEPLOY_PORT", "4752")]
end
```

Nothing tells Hotcode about channels. A channel process runs inside `Phoenix.Channel.Server`
but reports `{PulseWeb.RoomChannel, :join, 3}` as its initial call (checked on a running node),
which is under `allowed_prefixes`, so Hotcode finds it whenever a struct it holds changes.

A client's view of v1 (the raw frames, without the ticks):

```
-> ["1","1","room:lobby","phx_join",{"client":"alice"}]
<- ["1","1","room:lobby","phx_reply",{"status":"ok","response":{"v":1}}]
-> ["1","2","room:lobby","inc",{}]
<- ["1","2","room:lobby","phx_reply",{"status":"ok","response":{"n":1,"ck":1471352680}}]
```

A tick is `{"seq": N, "v": 1, "stats": {"served": S, "app": 1}}`. On the feed, a client sends
lines and gets back `"<n> <line> <pid>"`, `n` counting the lines of that connection.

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

```elixir
# versions/v2/lib/pulse_web/room_channel.ex
defmodule PulseWeb.RoomChannel do
  @moduledoc "One process per joined client, holding its `Pulse.Counter` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("room:lobby", %{"client" => client}, socket) do
    {:ok, %{v: Pulse.version()}, assign(socket, client: client, counter: %Pulse.Counter{})}
  end

  # v2 reply: tagged with the version, `n` renamed `count`, and `prev`, the checksum this
  # client got last time (read from the field the deploy added to the live counter)
  @impl true
  def handle_in("inc", _payload, socket) do
    prev = socket.assigns.counter.last
    {counter, ck} = Pulse.Counter.bump(socket.assigns.counter, socket.assigns.client)
    reply = %{v: Pulse.version(), count: counter.n, ck: ck, prev: prev}
    {:reply, {:ok, reply}, assign(socket, :counter, counter)}
  end
end
```

```elixir
# versions/v2/lib/pulse.ex: the only line that differs
  def version, do: 2
```

The same connection, across the deploy (`prev` is `null` once: the field was just added):

```
<- ["1","5","room:lobby","phx_reply",{"status":"ok","response":{"n":4,"ck":1555240775}}]
<- ["1","6","room:lobby","phx_reply",{"status":"ok","response":{"count":5,"prev":null,"v":2,"ck":1538463156}}]
<- ["1","7","room:lobby","phx_reply",{"status":"ok","response":{"count":6,"prev":1538463156,"v":2,"ck":1588796013}}]
```

### v3: a new Rust NIF beside the old one, a Postgres column added first, a nested reply

A NIF library cannot be replaced inside a module that already loaded one, so the new library
ships as a NEW module, `Pulse.Native.V2`, and the facade switches to it. The library is embedded
in the module's beam, so the patch carries it. `ctl.exs` builds each crate with cargo once
(cached by a hash of its source) and gives the node and the dev checkout the same bytes: linking
is not reproducible, and separate builds would make every deploy look like a NIF change.

```rust
// versions/v3/native/crates/v2/src/lib.rs
// The same FNV-1a, rewritten as a fold: a new library, so a new module.
#[rustler::nif]
fn checksum(data: rustler::Binary) -> u32 {
    data.as_slice()
        .iter()
        .fold(0x811c9dc5, |h, b| (h ^ *b as u32).wrapping_mul(0x01000193))
}

#[rustler::nif]
fn version() -> u32 {
    2
}

rustler::init!("Elixir.Pulse.Native.V2");
```

```toml
# versions/v3/native/crates/v2/Cargo.toml
[package]
name = "pulse_nif_v2"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib"]

[dependencies]
rustler = "0.37"
```

```elixir
# versions/v3/lib/pulse/native/v2.ex
defmodule Pulse.Native.V2 do
  @moduledoc """
  The Rust library (crate `native/crates/v2`) is embedded in this module's beam when it is
  compiled, and written to a fresh temporary file when the module loads. A patch carries only
  beams, so this is how a NIF travels in one.
  """
  @on_load :load_nif

  @so_path Path.expand("../../../native/priv/nif_v2.so", __DIR__)
  @external_resource @so_path
  @so File.read!(@so_path)

  def load_nif do
    # a fresh file every time (OS pid + counter): never overwrite a library that may be mapped
    path =
      Path.join(
        System.tmp_dir!(),
        "pulse_nif_v2_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.write!(path <> ".so", @so)
    result = :erlang.load_nif(String.to_charlist(path), 0)
    File.rm(path <> ".so")
    result
  end

  def checksum(_binary), do: :erlang.nif_error(:nif_not_loaded)
  def version, do: :erlang.nif_error(:nif_not_loaded)
end
```

```elixir
# versions/v3/lib/pulse/native.ex: only the @nif line differs from v1
  @nif Pulse.Native.V2
```

The schema change is **expand first**: `ctl.exs` runs this migration with `mix ecto.migrate`
BEFORE the deploy. The column is nullable, so the running v2 code ignores it; a rollback leaves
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

```elixir
# versions/v3/lib/pulse/hit.ex
defmodule Pulse.Hit do
  @moduledoc "One row per counted request."
  use Ecto.Schema

  schema "hits" do
    field(:client, :string)
    field(:n, :integer)
    field(:ck, :integer)
    # v3: which Rust library computed the checksum (the column was added before this deploy)
    field(:nif, :integer)
    timestamps(updated_at: false)
  end

  def record(client, n, ck) do
    Pulse.Repo.insert!(%__MODULE__{client: client, n: n, ck: ck, nif: Pulse.Native.version()})
    :ok
  end
end
```

```elixir
# versions/v3/lib/pulse_web/room_channel.ex
defmodule PulseWeb.RoomChannel do
  @moduledoc "One process per joined client, holding its `Pulse.Counter` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("room:lobby", %{"client" => client}, socket) do
    {:ok, %{v: Pulse.version()}, assign(socket, client: client, counter: %Pulse.Counter{})}
  end

  # v3 reply: the checksum becomes an object that also says which Rust library computed it
  @impl true
  def handle_in("inc", _payload, socket) do
    prev = socket.assigns.counter.last
    {counter, ck} = Pulse.Counter.bump(socket.assigns.counter, socket.assigns.client)

    reply = %{
      v: Pulse.version(),
      count: counter.n,
      checksum: %{value: ck, nif: Pulse.Native.version()},
      prev: prev
    }

    {:reply, {:ok, reply}, assign(socket, :counter, counter)}
  end
end
```

```elixir
# versions/v3/lib/pulse.ex: the only line that differs
  def version, do: 3
```

```
<- ["1","10","room:lobby","phx_reply",{"status":"ok","response":{"count":9,"prev":1353909347,"v":2,"ck":1337131728}}]
<- ["1","11","room:lobby","phx_reply",{"status":"ok","response":{"count":10,"prev":1337131728,"checksum":{"value":1726031752,"nif":2},"v":3}}]
```

### v4: a bad release, refused

The ticker's `started` (unix milliseconds) becomes `since` (a `DateTime`). The migration uses
`DateTime.from_unix!/1`, which takes seconds, so it raises on the live ticker. The node runs the
migration with the new code loaded and the ticker suspended, sees it fail, puts the old code
back and resumes the ticker as it was. Nothing was committed, and the checker sees no tick
missing.

```elixir
# versions/v4/lib/pulse/ticker.ex
defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`).
  """
  use Hotcode.Versioned, vsn: 2

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    {:ok, %{seq: 0, since: DateTime.utc_now()}}
  end

  # v4: `started` (unix milliseconds) becomes `since` (a DateTime), and ticks report uptime.
  # THE BUG: from_unix!/1 takes SECONDS, so on the live ticker this raises "invalid Unix
  # time". The node must refuse the release and put everything back.
  @impl true
  def migrate(1, s),
    do: s |> Map.delete(:started) |> Map.put(:since, DateTime.from_unix!(s.started))

  @impl true
  def downgrade(2, s),
    do: s |> Map.delete(:since) |> Map.put(:started, DateTime.to_unix(s.since, :millisecond))

  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 1
    up = DateTime.diff(DateTime.utc_now(), s.since)
    tick = %{seq: seq, v: Pulse.version(), up: up, stats: PulseStats.info()}
    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
```

### v5: a release that could not be rolled back, refused

The migration is fixed, but the `downgrade(2, state)` clause was forgotten. Deployed, it would
work, and the day you needed to roll it back the rollback would fail and the ticker would have
to be killed. The node finds out at deploy time instead: before it migrates a process it runs
the migrate chain and then the downgrade chain on a copy of the state, and refuses the release
when a step is missing or raises.

```elixir
# versions/v5/lib/pulse/ticker.ex
defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`).
  """
  use Hotcode.Versioned, vsn: 2

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    {:ok, %{seq: 0, since: DateTime.utc_now()}}
  end

  # v5: the migration is fixed (the unit is milliseconds) ...
  @impl true
  def migrate(1, s),
    do:
      s
      |> Map.delete(:started)
      |> Map.put(:since, DateTime.from_unix!(s.started, :millisecond))

  # ... but THE downgrade(2, state) CLAUSE WAS FORGOTTEN: once deployed, this release could
  # not be rolled back. The node finds out at deploy time and refuses it.

  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 1
    up = DateTime.diff(DateTime.utc_now(), s.since)
    tick = %{seq: seq, v: Pulse.version(), up: up, stats: PulseStats.info()}
    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
```

### v6: a dependency bump

Two patch releases, deployed like any other change. The `mix.lock` is part of every version,
so the node and the dev checkout build exactly the same dependencies.

```elixir
# versions/v6/mix.exs: the two lines that differ from v1's
      # v6: two patch bumps, shipped like any other change
      {:phoenix, "== 1.8.17"},
      {:jason, "== 1.4.5"},
```

```
# versions/v6/mix.lock: the two lines that differ from v1's
  "jason": {:hex, :jason, "1.4.5", "2e3a008590b0b8d7388c20293e9dcc9cf3e5d642fd2a114e4cbbb52e595d940a", ...},
  "phoenix": {:hex, :phoenix, "1.8.17", "2047c3b0a093f0e6c25b3f18970fbb8410219be739877c82433687e5d8cfbd2e", ...},
```

```elixir
# versions/v6/lib/pulse.ex: the only line that differs
  def version, do: 6
```

The patch: 16 modules, among them `Phoenix.Channel.Server`, the code every live channel
process runs, replaced under them (`Mix.Tasks.Phx` is a mix task: not allowed by the node, not
needed there):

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

Two bugs that crash nothing: the checksum is taken before the count is incremented (every
answer carries the previous request's checksum), and the ticker counts in steps of two. The
ticker also gets the uptime v4 and v5 tried to add, this time with both directions, so the
rollback runs a real `downgrade/2` on the live ticker. It is rolled back right away, and the
versions after it are built without it.

```elixir
# versions/v7/lib/pulse/counter.ex
defmodule Pulse.Counter do
  @moduledoc "Kept in each channel's `socket.assigns.counter` for as long as the client stays."
  defstruct n: 0, last: nil

  @doc "Counts one request: a checksum from the Rust NIF, a row in Postgres, one more served."
  def bump(%__MODULE__{} = c, client) do
    # THE REGRESSION, a "harmless reordering": the checksum is now taken BEFORE the count is
    # incremented, so every answer carries the checksum of the previous request
    ck = Pulse.Native.checksum("pulse-#{c.n}")
    n = c.n + 1
    :ok = Pulse.Hit.record(client, n, ck)
    PulseStats.count()
    {%{c | n: n, last: ck}, ck}
  end
end
```

```elixir
# versions/v7/lib/pulse/ticker.ex
defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`).
  """
  use Hotcode.Versioned, vsn: 2

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    {:ok, %{seq: 0, since: DateTime.utc_now()}}
  end

  # v7: the uptime of v4/v5, done right: both directions
  @impl true
  def migrate(1, s),
    do:
      s
      |> Map.delete(:started)
      |> Map.put(:since, DateTime.from_unix!(s.started, :millisecond))

  @impl true
  def downgrade(2, s),
    do: s |> Map.delete(:since) |> Map.put(:started, DateTime.to_unix(s.since, :millisecond))

  # THE REGRESSION: "seq counts 50 ms steps now" but it still ticks every 100 ms, so every
  # client misses every other number
  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 2
    up = DateTime.diff(DateTime.utc_now(), s.since)
    tick = %{seq: seq, v: Pulse.version(), up: up, stats: PulseStats.info()}
    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
```

```elixir
# versions/v7/lib/pulse.ex: the only line that differs
  def version, do: 7
```

Seen from a client: count 31's checksum is count 30's.

```
<- ["1","31","room:lobby","phx_reply",{"status":"ok","response":{"count":30,"prev":3756564936,"checksum":{"value":4075192602,"nif":2},"v":6}}]
<- ["1","32","room:lobby","phx_reply",{"status":"ok","response":{"count":31,"prev":4075192602,"checksum":{"value":4075192602,"nif":2},"v":7}}]
```

### v8: a hook vetoes it, then a supervisor child is added

`elixir ctl.exs maintenance on` creates the file `Pulse.Hooks.before_deploy/1` looks at, and
the first `up` to v8 is refused by the node before anything is loaded:

```
up: v6 -> v8  a NEW supervisor child (Pulse.Census), started by the deploy; nothing uses it yet
  patch 1796257867: 2 changed, 1 new, 0 removed (8456 bytes)
  ...
VETOED by the node's before_deploy hook (Pulse.Hooks: :maintenance_window) (815 ms): nothing was loaded, it still runs v6.
```

After `maintenance off` the same release goes through. It adds `Pulse.Census` to
`Pulse.Workers`; Hotcode sees the supervisor's child list change and starts the new child in
the running tree. Nothing calls it yet: children are started *after* the deploy's processes
resume, so code in the same deploy could call it before it exists. Add the child first, use it
in the next deploy.

```elixir
# versions/v8/lib/pulse/census.ex
defmodule Pulse.Census do
  @moduledoc """
  How many clients are joined to `room:lobby`, recounted ten times a second so that nobody
  else has to scan the PubSub registry.

  NEW in versions/v8, which only ADDS it to the supervision tree; nothing calls it yet. The
  first caller (the Ticker) ships in versions/v9. Children are started after the deploy's
  processes resume, so code in the same deploy could call it before it exists: add the
  child first, use it in the next deploy (expand, then contract).
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The last count, or nil while there is no census (callers tolerate the gap)."
  def count do
    GenServer.call(__MODULE__, :count, 1_000)
  catch
    :exit, _ -> nil
  end

  @impl true
  def init(nil), do: {:ok, recount(%{clients: 0})}

  @impl true
  def handle_call(:count, _from, s), do: {:reply, s.clients, s}

  @impl true
  def handle_info(:recount, s), do: {:noreply, recount(s)}

  defp recount(s) do
    Process.send_after(self(), :recount, 100)
    %{s | clients: Registry.count_match(Pulse.PubSub, "room:lobby", :_)}
  end
end
```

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

```elixir
# versions/v8/lib/pulse.ex: the only line that differs
  def version, do: 8
```

### v9: the child is used, and the TCP feed's process is replaced

The ticker asks the census how many clients are joined (and tolerates its absence). The feed's
child spec changes (a 10 s shutdown) and so does its `init/1`, which now sets a process flag that
only a new process can have. A changed spec means the running process must be replaced; because
`Pulse.Feed` is listed in `retain_state`, Hotcode swaps it through the holder: the old process is
suspended, its state and its 4 sockets move to `Hotcode.Holder`, a new process starts from the
new code, gets them back, and the bytes that arrived in between are replayed to it in order.

The counts are not in the state: they are rows of the feed's table. When the old process stops,
the table passes to Hotcode's table keeper (its ETS heir), and `Lines.create()` in the new
process's `init/1` takes it over with its rows. The old process runs its `terminate/2` with
`swapping?/0` true and closes nothing; the hook log shows it:

```
  feed: terminate/2 while swapping: 4 connection(s) handed over, none closed
  hook: deployed patch 1796259361: pulse v9; Pulse.Workers: changed Pulse.Feed
```

```elixir
# versions/v9/lib/pulse/ticker.ex
defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`).
  """
  use Hotcode.Versioned, vsn: 1

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    {:ok, %{seq: 0, started: System.system_time(:millisecond)}}
  end

  # v9: ticks say how many clients are joined, asked of Pulse.Census, the child versions/v8
  # added. `Census.count/0` returns nil if the census is not there (yet, or any more).
  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 1
    tick = %{seq: seq, v: Pulse.version(), stats: PulseStats.info()}

    tick =
      case Pulse.Census.count() do
        n when is_integer(n) -> Map.put(tick, :clients, n)
        nil -> tick
      end

    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
```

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

```elixir
# versions/v9/lib/pulse.ex: the only line that differs
  def version, do: 9
```

What the checker reports at that moment (its feed connections keep counting; only the pid in
the answers changes):

```
-- feed: the process behind the TCP connections was replaced, <0.1008.0> -> <0.6830.0>; the connections stayed open
-- feed: the process behind the TCP connections was replaced, <0.6830.0> -> <0.8467.0>; the connections stayed open
```

### v10: a new `Application.start/2`, two signers, an application restarted in place

`start/2` runs only when an application starts, so a patch that changes one is refused unless
the application may be restarted in place. That needs two yeses: the signers put
`--restart-app pulse_stats` in the signed statement, and the node's operator lists it in
`allow_app_restart` (config above). Hotcode then stops `pulse_stats` (its counter's state is held
by `Hotcode.Holder`), loads the new code, starts it with the new `start/2`, and gives the counter
its state back. The channels, the feed and the ticker, in the other application, keep running;
their calls to the counter wait for it, with a short bounded retry.

```elixir
# versions/v10/stats/lib/pulse_stats/application.ex
defmodule PulseStats.Application do
  @moduledoc false
  use Application

  # start/2 runs only when the application starts. A deploy that changes it (versions/v10)
  # is refused unless the application is restarted in place.
  @impl true
  def start(_type, _args) do
    # Started before in this VM: this is an in-place restart (Hotcode.AppSwap), and the
    # counter is given its old state right after start/2 returns. Until then it must not
    # count from zero (see PulseStats.Counter).
    restart? = :persistent_term.get(PulseStats, nil) != nil
    # v10: a new start/2 (it says so: ticks report `stats.app` 2). It only runs when the
    # application starts, so this deploy restarts :pulse_stats IN PLACE: signed with
    # `--restart-app pulse_stats`, allowed by `allow_app_restart: [:pulse_stats]`. The
    # counter keeps its state through the restart (Hotcode.AppSwap).
    :persistent_term.put(PulseStats, 2)

    Supervisor.start_link([{PulseStats.Counter, await_state: restart?}],
      strategy: :one_for_one,
      name: PulseStats.Sup
    )
  end
end
```

```elixir
# versions/v10/lib/pulse.ex: the only line that differs
  def version, do: 10
```

`ctl.exs` deploys it the long way (see [The commands behind
`ctl.exs`](#the-commands-behind-ctlexs)):

```
up: v9 -> v10  a new Application.start/2 in the stats app: restarted IN PLACE; two signers, build/sign/sign/push
  alice builds the patch: mix hotcode.build http://127.0.0.1:4752 --out WORK/v10.hcp --key WORK/keys/alice.key
    patch 1796259366: 2 changed, 0 new, 0 removed (3563 bytes)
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
    patch 1796259368: 2 changed, 0 new, 0 removed (3562 bytes)
  alice signs: mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/alice.key
    RESTARTS:    pulse_stats (in place)
    WORK/v10.hcp: 1 signature(s)
  bob signs (and sees RESTARTS: pulse_stats): mix hotcode.sign WORK/v10.hcp --yes --key WORK/keys/bob.key
    RESTARTS:    pulse_stats (in place)
    WORK/v10.hcp: 2 signature(s)
  pushed: mix hotcode.push WORK/v10.hcp http://127.0.0.1:4752 --key WORK/keys/alice.key
    0 process(es) will be suspended and migrated
    [warn] PulseStats.Application is an Application callback; start/2 will not run again; application pulse_stats will be restarted in place
  hook: deployed patch 1796259368: pulse v10; pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0
node now on v10 (4529 ms: build the patch, sign, send, apply)
```

### v11: an ETS table changes what it stores, signed with `--requires`

The feed's table gains a byte count per connection: rows go from `{socket, lines}` to
`{socket, lines, bytes}`. The feed process reads and writes the new shape, so both modules change
in the same patch:

```elixir
# versions/v11/lib/pulse/feed/lines.ex
defmodule Pulse.Feed.Lines do
  @moduledoc """
  The feed's ETS table, `:pulse_feed`: one row per open connection. `Pulse.Feed` is its only
  writer.

  v11: a row also counts the bytes the connection has sent, `{socket, lines, bytes}`. The
  deploy rewrites every row through `migrate/2` while `Pulse.Feed` (changed in the same patch)
  is suspended; a rollback runs `downgrade/2` first, then loads the old code.
  """
  use Hotcode.Table, vsn: 2, name: :pulse_feed

  # the bytes sent before this release were not counted: they start at 0
  @impl true
  def migrate(1, {socket, lines}), do: {socket, lines, 0}

  @impl true
  def downgrade(2, {socket, lines, _bytes}), do: {socket, lines}
end
```

```elixir
# versions/v11/lib/pulse/feed.ex: the two lines that use the new rows
    # v11: rows are {socket, lines, bytes} (Pulse.Feed.Lines, vsn 2)
    :ets.insert(:pulse_feed, {socket, 0, 0})
    ...
    [n, _bytes] = :ets.update_counter(:pulse_feed, socket, [{2, 1}, {3, byte_size(line)}])
```

```elixir
# versions/v11/lib/pulse.ex: the only line that differs
  def version, do: 11
```

The node loads the new code with the feed process suspended (its module changed), copies the
rows, runs each through `migrate(1, row)`, runs a sample of the results back through
`downgrade(2, row)` to prove the deploy can be undone, then replaces the rows. The feed resumes on
the new shape and its 4 connections keep counting from where they were. The rollback runs
`downgrade(2, row)` from the v11 module before the old code is loaded. The deploy report does not
list tables, so `Pulse.Hooks` compares `Hotcode.Table.versions/0` before and after each move.

`ctl.exs` signs v11 with `--requires`, which puts release names in the signed statement; the
node refuses the release unless each one is live. The first attempt names v7's patch, which was
rolled back, so it is refused before anything is loaded. The second names v10's patch:

```
up: v10 -> v11  the feed's ETS table gains a byte count: its rows are rewritten (Hotcode.Table); signed with --requires v10
  requires 1796341994 (v7's patch, rolled back: not live)
    --json: exit 4, ok false, error.kind refused (exit_code 4)
    refused, as intended (requires_not_applied)
  requires 1796342023 (v10's patch, live)
  patch 1796342030: 3 changed, 0 new, 0 removed (11442 bytes)
    not shipped: 1 module(s) differ but are outside the node's allowed_prefixes (often a dependency built in another directory): Elixir.Mix.Tasks.Phx
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Feed
    ~ Elixir.Pulse.Feed.Lines
  1 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
  deployed: 1 process(es) migrated
  --json: exit 0, ok true, status deployed
  hook: deployed patch 1796342030: pulse v11; table :pulse_feed rows v1 -> v2 (4 rows)
node now on v11 (1790 ms: build the patch, sign, send, apply)
```

### v12: a table change that could not be rolled back, refused

v12 adds a last-seen time to each row, `{socket, lines, bytes, last_at}`, with `migrate(2, row)`
but no `downgrade(3, row)`:

```elixir
# versions/v12/lib/pulse/feed/lines.ex
defmodule Pulse.Feed.Lines do
  @moduledoc """
  The feed's ETS table, `:pulse_feed`: one row per open connection. `Pulse.Feed` is its only
  writer.

  v12: a row also says when the connection last sent a line, `{socket, lines, bytes, last_at}`.
  """
  use Hotcode.Table, vsn: 3, name: :pulse_feed

  @impl true
  def migrate(1, {socket, lines}), do: {socket, lines, 0}
  def migrate(2, {socket, lines, bytes}), do: {socket, lines, bytes, 0}

  # THE MISTAKE: downgrade(3, _) was forgotten, so this release could not be rolled back. The
  # node migrates the rows, runs a sample back down the chain, finds no clause, puts the rows
  # back as they were and refuses the release.
  @impl true
  def downgrade(2, {socket, lines, _bytes}), do: {socket, lines}
end
```

The node migrates the rows on a copy, runs a sample back down the chain, finds no clause, and
refuses the release: the rows are put back as they were and the old code is loaded again. The
feed process was suspended the whole time, so no client saw the new shape. v12 does not change
`Pulse.version/0`, for the reason v4 and v5 do not: the new code is loaded while the rows are
migrated, and channel processes, which the deploy does not suspend, call it. A first v12 that
did change it was answered as v12 by 4 replies before the refusal, and the checker went red. This is the table
version of v5. The check runs on a sample of up to 200 rows; on an empty table there is nothing
to run, and the missing clause would only show at rollback.

```
up: v11 -> v12  REFUSED on purpose: the feed's table changes again but has no downgrade clause (no way back)
  patch 1796342035: 2 changed, 0 new, 0 removed (10519 bytes)
    not shipped: 1 module(s) differ but are outside the node's allowed_prefixes (often a dependency built in another directory): Elixir.Mix.Tasks.Phx
    ~ Elixir.Pulse.Feed
    ~ Elixir.Pulse.Feed.Lines
  1 process(es) will be suspended and migrated
    [warn] compiled with MIX_ENV=dev: build patches with MIX_ENV=prod, the environment of the release
  node: table :pulse_feed could not be rolled back after this migration (table :pulse_feed: no downgrade(3, _) clause matches the row {#Port<0.33>, 9648, 4832, 0}): add the downgrade clause
  --json: exit 5, ok false, error.kind failed (exit_code 5)
REFUSED by the node, as intended (848 ms): everything was put back, it still runs v11. `up` has nothing left.

down: v11 -> v10  (mix hotcode.rollback, signed by alice and bob)
  signed rollback accepted; processes killed: none
  hook: rolled_back patch 1796342030: pulse v10; table :pulse_feed rows v2 -> v1 (4 rows)
node now on v10 (659 ms)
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
hook: rolled_back patch 1796257883: pulse v9; pulse_stats restarted in place, state restored: PulseStats.Counter, lost: 0
hook: rolled_back patch 1796257876: pulse v8; Pulse.Workers: changed Pulse.Feed
hook: rolled_back patch 1796257871: pulse v6; Pulse.Workers: removed Pulse.Census
```

`elixir ctl.exs restart` stops the node's VM and starts it again in the same checkout, which
holds v1 on disk. Before the stop it opens a feed connection: this is a real shutdown, so the
feed's `terminate/2` (with `swapping?/0` false) says `bye` on it and closes it. Every patch the node applied and did not roll back was stored in its
`store_dir` as the signed envelope; at boot Hotcode verifies each one again and re-applies it
before the application starts. Rolled-back patches are not among them:

```
restart: the node's VM is stopped and started again (its checkout on disk is still v1)
  feed: a connection open across the stop got "bye" and was closed by the node
  stopped os pid 58509
  store: 2 signed patch(es) on disk, re-verified at boot

the node: mix run --no-halt (log: WORK/node.log)
  feed: terminate/2 on :shutdown: said bye to 1 connection(s) and closed them
  hook: deployed patch 1796341963: pulse v2 (while booting)
  hook: deployed patch 1796341969: pulse v3 (while booting)
  hotcode.status --json (exit 0): history ["1796341969","1796341963"]
node restarted (os pid 62547, 1568 ms); it should answer as v3 without any deploy
```

The second checker run starts on the restarted node and sees `v3/f3` from its first answer,
then follows the last two rollbacks down to v1.

## The checker

`check.exs` is an Elixir script with no dependencies: a websocket client written on
`:gen_tcp` and the Phoenix V2 serializer (`[join_ref, ref, topic, event, payload]`, `phx_join`,
events, the heartbeat), and a line client for the feed. It runs 16 long-lived clients
(`--clients`), each joined once and sending `"inc"` every 20-40 ms, 2 loops of brand-new clients
(`--fresh`) that connect, join, ask once and leave, and 4 long-lived TCP feed connections
(`--feeds`, port `--feed-port 4044`) that keep 4 lines in flight. It checks:

* every reply, whichever format it is (v1 `{n, ck}`, v2 `{v, count, ck, prev}`, v3
  `{v, count, checksum: {value, nif}, prev}`): the count rose by exactly one, the FNV-1a
  checksum of `"pulse-N"` (recomputed here), `prev` is the checksum it got last time;
* every tick: its number follows the last one; `stats.served` never goes backwards; from v9,
  `clients` is plausible (between the 16 long-lived clients and 16 plus two per loop of new ones);
* every feed line: answered once, in order, with the right count and echo; and which process
  answered, so a replacement shows;
* every `notice` the node's hook broadcasts: each must reach all 16 long-lived clients;
* every move: all long-lived clients must follow within `--converge-ms` (2000), none may switch
  on its own, and a brand-new client must get the version that is live at that moment;
* from outside, before and after: Postgres (`psql`: the same backends, one row per answer) and
  the stats application (a client that joins and reads a tick: `served` went up by exactly one
  per answer).

Any error, timeout, closed socket or channel, rejoin, reconnection, wrong answer, gap, a refused
release answering anything (`--refused 4,5,12`), a client held back or a stray switch is a failure,
printed when it happens. `--out FILE` records every failure, every second and the summary as
JSON lines (this is how `demo.exs` and `tui.exs` read it). `--stop FILE`, `--duration S`,
SIGTERM, `q` and Ctrl-C all stop it the same way: clients finish what is in flight, then the
report.

## What is and is not shown

* Everything above runs against one node, on one machine, with the real mix tasks over HTTP.
  **Clustered rollouts are not shown** (a rollout across nodes with a health gate and the undo
  of the nodes already done): `test/cluster_test.exs` runs them on real `:peer` nodes.
  `--requires` is shown on one node, where "live on every node" means live on this one.
* The refused releases v4, v5 and v12 change only modules whose processes the node suspends
  while it migrates (the ticker; the feed and its table), so no client can see their code. A
  refused release that changes a module other processes call (say, `Pulse.version/0`) is loaded
  for the moment the node takes to try the migration and put the old code back, because the
  loader loads new code before it migrates state, as OTP does; processes it does not suspend can
  run it in that moment. In three attempts of a scratch v4 that also changed `Pulse.version/0`,
  the checker saw no reply from it (the window is about a millisecond there). A first v12 that
  changed it was answered as v12 by 4 replies: a table migration and its rollback check take
  longer than one process's state.
* Channel processes are suspended whenever their channel module changes (they report
  `{PulseWeb.RoomChannel, :join, 3}` as their initial call). A brand-new channel created in the
  instant between Hotcode listing the processes to suspend and the switch is not, so in
  principle its first request could still run half on the old code and half on the new; the
  checker would report it (`new_client_not_on_newest`). It has not been seen.
* The feed's table has one writer, the feed process, and every release that changes the table
  changes the feed too, so the deploy suspends it while the rows are rewritten. A table written
  by processes the deploy does not suspend can lose writes made during the migration (see
  `Hotcode.Table`, "Writers"); pulse does not have one.
* Casts and calls waiting in a swapped process's mailbox are re-sent to the new process, but
  pulse does not check that: the feed's clients talk over TCP, and what the checker verifies is
  that no byte was lost. A cast sent by name in the moment between the old process's mailbox
  being read and the new one registering is dropped (see the restart-free guide); a check for
  lost casts would fail at random.
* Clusters, convergence between nodes and the deadman rollback (`--auto-rollback-after`) need
  several nodes: see the [clusters guide](../../docs/guides/clusters.md) and `test/`. The Credo
  rules (`mix hotcode.check`) are not run: pulse does not depend on Credo.
* The ticker is the only `Hotcode.Versioned` process. The channels' counter changes shape
  automatically (a struct gaining or losing a field), which covers additive changes only.
* The feed's acceptor hands a new connection to `Pulse.Feed`; a connection accepted in the few
  milliseconds of a swap may be closed. The checker opens its feed connections once, so this is
  not exercised.
* The in-place restart restarts `pulse_stats`, a purpose-built application with one static
  worker. A restarted worker runs on fresh state for a moment before its old state is restored,
  which is why its counter waits for it (`stats/lib/pulse_stats/counter.ex`); dynamic children,
  listeners and `:ssl` connections in a restarted application are covered by the test suite
  only. Phoenix and Bandit themselves are never restarted.
* A node restart drops every connection: that is why the checker is stopped before it and a
  second one started after. What is shown is that the node comes back on the deployed code with
  no deploy, not that a restart is invisible.
* Latencies are measured on one machine with the checker beside the node; they show that
  nothing stalls, not what a network would add.
* Hotcode is experimental. This example is a demonstration, not a load test.

## Files

```
examples/pulse/
  README.md          this file
  ctl.exs            start | up | down | goto N | maintenance on|off | restart | status | stop
  check.exs          the bench and liveness checker (no dependencies)
  demo.exs           ctl.exs + check.exs, all the moves, a node restart, a verdict
  tui.exs            the same as a terminal dashboard (Breeze); --replay, --frame
  mix.exs, mix.lock, config/, lib/, priv/, native/crates/v1/    version 1
  stats/                                                        the stats application (v1)
  versions/v2 ... v12                                           what each version changes
```
