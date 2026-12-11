# Examples

Two examples, both demonstrations rather than load tests:

* [`pulse/`](https://github.com/filipecabaco/hotcode/blob/main/examples/pulse/README.md) runs the features together on three nodes, on your machine. A separate
  checker watches from outside and gives a verdict.
* [`k8s/`](https://github.com/filipecabaco/hotcode/blob/main/examples/k8s/README.md) runs a clustered Phoenix LiveView dashboard as a StatefulSet on a local
  Kubernetes (OrbStack). Twelve versions move forward and back with `k8s://` targets, driven from a
  control panel. Its clients hold HTTP/1.1, HTTP/2, HTTP/3 and UDP traffic and websockets from outside
  the cluster. One version has a regression that the health-gated roll catches, and new pods catch up
  before they are Ready. See the guide [Containers and Kubernetes](../docs/guides/containers.md).

## `pulse/`: the project, its versions, and a checker

A small Phoenix Channels app with Ecto/Postgres, a Rust NIF, a raw TCP feed and a second OTP
application. It runs as three nodes connected by Erlang distribution. You move the cluster forward
and back with the real `mix hotcode.*` tasks, while the checker, a separate OS process that knows
nothing about Hotcode, holds websockets and TCP connections open to all three nodes and verifies
every answer. From the repository root:

```
elixir examples/pulse/demo.exs        # everything, automated, with a verdict (about 4 minutes warm)
elixir examples/pulse/tui.exs         # the same, as a live terminal dashboard
```

It needs `elixir`, `mix`, `cargo`, `epmd` (it comes with Erlang), PostgreSQL's command-line
tools (`initdb`, `pg_ctl`, `createdb`, `psql`) and nine ports: 4043, 4044 and 4752 for
`pulse_a`, 4053, 4054 and 4762 for `pulse_b`, 4063, 4064 and 4772 for `pulse_c`.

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

To go one move at a time, run `elixir ctl.exs start` in `examples/pulse`, start the checker
(`elixir check.exs`) in a second terminal, then `elixir ctl.exs up` and `elixir ctl.exs down` as
often as you like. The details and real output are in [pulse/README.md](https://github.com/filipecabaco/hotcode/blob/main/examples/pulse/README.md).

### What it shows, and what it does not

Every row is checked, by the checker from outside or by `demo.exs`, and turns the verdict red when
it does not hold.

| v | change | what it shows |
|---|---|---|
| 2 | a struct in every channel process's assigns gains a field; the reply format changes | rolled across the three nodes, one after another; the state of live channel processes is migrated with no migration code |
| 3 | a **new Rust NIF module** beside the old one; a Postgres column added first (expand); the reply nests the checksum | pushed to a and b only: c answers v2 meanwhile, then **pulls v3 from a peer** by itself; no restart, no socket touched |
| 4 | a state migration that raises on the live ticker; signed with `--requires` v3 | first **refused at `:plan` by c**, which lacks v3; then **refused** by the migration check; no client sees it |
| 5 | a state migration with its `downgrade/2` clause missing | **refused at deploy time**: it could not have been rolled back |
| 6 | **dependency bump**: phoenix 1.8.16 -> 1.8.17, jason 1.4.4 -> 1.4.5 | first **undone** when c's health gate fails; then `Phoenix.Channel.Server` replaced under 18 live channels on three nodes |
| 7 | a **regression**: wrong checksums, skipped tick numbers | seen from outside, only while it is live; rolled back, and later versions are built without it |
| 8 | a **new supervisor child** (`Pulse.Census`); first tried during c's maintenance window | **vetoed** at `:plan` by c's `before_deploy` hook; pushed to a and b with a 10 s **deadman** policy and **undone** by it; then deployed: the child is started in each running tree, nothing uses it yet |
| 9 | the ticker uses the census (ticks count the clients); the TCP feed's **child spec changes** | expand then contract; each node's feed process is **replaced through the holder**, its 2 connections and their counts kept |
| 10 | a new `Application.start/2` in the **stats application** | pushed with one signature: refused; with two but no `--restart-app`: refused; then **restarted in place**, its counter's state kept, no channel touched |
| 11 | the feed's **ETS table** gains a byte count per row (`Hotcode.Table`, vsn 2) | the rows are rewritten by `upgrade/2` while the feed process is suspended; signed with `--requires` v7 first (refused, exit 4: v7 was rolled back), then v10 |
| 12 | the table changes again, with no `downgrade/2` for the new shape | **refused** (exit 5): the rows are untouched, the feed keeps counting |
| down | v11 -> v10 -> v9 -> v8 -> v6 -> v3 | the rows downgraded, the stats app restarted again, the feed process swapped back, the census removed, the bump undone |
| restart | the three VMs stopped and started again | the feed says `bye` to a connection open across the stop; each node comes back on v3 from its store with no deploy; a second checker run then goes down to v1 |

A full `up` runs `mix hotcode.deploy --json`, which exits 0 when deployed, 4 when refused before any
node ran the release, and 5 when the roll failed and was undone. Every deploy and rollback needs two
signatures.

Not in `pulse`, so covered only by the test suite and the guides:

* A partition (a node cut off and healed). `test/support/test_cluster.ex` turns off Erlang's
  auto-connect to do it reliably.
* A fork: two releases that are not in each other's history.
* The deadman's other checks: a minority, an unreachable node on the head, a release another
  requires, never twice, a failed undo not retried (`test/cluster_autorollback_test.exs`).
* A message between nodes whose format changes, and the `Hotcode.Cluster.applied?/1` gate in its
  sender. See the [clusters guide](../docs/guides/clusters.md).
* Dynamic children re-adopted after an application restart
  (`c:Hotcode.Hook.after_app_restart/1`, `test/app_swap_test.exs`).
* A NIF replaced in place. Rustler libraries cannot be upgraded in place, so pulse ships a new NIF
  module instead (v3).
* Casts and calls waiting in a swapped process's mailbox, which are re-sent to the new process.
* The Credo rules (`mix hotcode.check`). pulse does not depend on Credo, and the rules would flag its
  NIF modules.

## What the examples found

Rules that came out of running these, for your own releases:

* Do not ship code that depends on something the same deploy creates. Children start after processes
  resume, so add a child in one deploy and use it in the next (pulse v8 and v9).
* Callers of a process that may be swapped must tolerate a gap: while a child is swapped its
  registered name briefly does not exist. See
  [Restart-free replacement](../docs/guides/restart-free.md#when-others-call-the-process-you-swap).
* After an in-place application restart the new workers run on fresh state for a moment before their
  old state is restored. pulse's stats counter answers `:not_ready` until it arrives. See
  [Between start and restore](../docs/guides/restart-free.md#between-start-and-restore).
* A brand-new channel that joins while a deploy replaces modules one by one is not suspended, and its
  first request can run half on each release. pulse's checker saw this on three nodes, and tolerates
  exactly that mix.
* `allowed_prefixes` match whole module segments: `["Edge"]` does not match `EdgeWeb`.

## Tests double as examples

`test/` has scenarios that go further than these demos: nodes rolled with a failing health check,
applications restarted in place with a live socket, dynamic children re-adopted by a hook, a
rolled-back patch trying to return from the store, and hostile envelopes. Their fixtures live in
`test/fixtures/`.
