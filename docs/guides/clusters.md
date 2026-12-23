# Clusters: rolling a deploy, and changing what nodes say to each other

A deploy to a cluster is a roll: one node after another. While it runs, and for as long as a
failed roll or a partition leaves it, **the cluster is mixed**: some nodes run release N, some
N+1. Everything that crosses a node boundary has to work between the two.

This guide covers what the library guarantees about the roll, and how to change a message format
between nodes, which the library cannot do for you.

## What a roll does

```elixir
Hotcode.Rollout.deploy_cluster(signed_envelope)
```

`mix hotcode.deploy` calls this on the node it talks to. The targets are that node and every
connected node that runs Hotcode. Tooling nodes, such as a remote shell or an observer, are not
targets.

0. **Wait for old code** (only with `--wait-for-old-code` or `config :hotcode, wait_for_old_code:`).
   Every node verifies the envelope and then waits for the processes still running code it replaces
   to end. An envelope that does not verify makes no node wait. This happens before the roll lock
   is taken.
1. **Preflight.** Every node is asked whether it would accept the patch right now
   (`Hotcode.Loader.preflight_binary/1`). That runs every check a deploy runs: the signature
   threshold, audience, expiry, replay counter, base code, `requires`, module policy, the
   analyzer's blocks, the `before_deploy` hook and lingering old code. It changes nothing. If any
   node would refuse, the roll stops with
   `{:error, %{node: n, stage: :plan, reason: r, rolled_back: []}}` and no node has run the new
   code.
   The nodes must also run the **same code** in every module their live patches touched. A patch to
   other modules would fit a node that missed an earlier one, which would then carry the new name
   without the earlier code. Such a roll stops with `reason: {:nodes_differ, %{versions: ...,
   modules: ...}}`. Let the node catch up and roll again; `--allow-uneven` rolls anyway.
2. **Deploy, node by node.** Each node verifies the signed envelope itself and does not trust the
   coordinator.
3. **Health check** after each node. If it fails, or the deploy fails in a way the dry run cannot
   predict (a crash while loading), the nodes already done are put back and the error says
   `stage: :health` or `:deploy`. The undo only touches **this roll's patch** (its version and
   signed `seq`). A node where something else is on top by then is left alone and listed under
   `needs_attention`. A node that was not a target but got the patch from a peer meanwhile is put
   back too.

A roll holds a cluster-wide lock (`:global`, on the coordinator and every connected target) from
its preflight to its last health check or undo. A second roll, started from any node meanwhile,
touches nothing and returns:

```elixir
{:error, %{node: coordinator, stage: :plan, reason: :roll_in_progress, rolled_back: []}}
```

Run it again when the first one has returned. It does not queue, because its preflight answers
would be stale by then. The lock goes when the roll returns or its process dies. Every target watches
that process: if it, or its node, dies in the middle of a roll, the others record
`:cluster_roll_interrupted` (telemetry `[:hotcode, :cluster, :roll_interrupted]`) and judge the
cluster as after any roll. Nobody undoes such a roll, so some nodes have the patch and others do not:
with `mode: :converge` the others move forward to it. A signed rollback
does not take it, so undoing an incident never waits for a roll.

A roll is not a transaction:

* A node that dies between preflight and its turn fails the roll at `:deploy`, and the nodes
  before it are rolled back.
* A node that does not finish within `node_timeout` (10 minutes by default) fails the roll at
  `:timeout`. It may still finish, so it is not rolled back and is listed under `needs_attention`.
* A connected but slow node (its loader busy, or the whole VM stalled) stays a target. The roll
  fails at `:plan` on it after `node_timeout`, and the gate below counts it as "not applied".
* A node that is partitioned away is not a target, and coordinators on two sides of a partition do
  not share the lock. Use `expected_nodes` ([below](#3-expected_nodes-the-partition-case)) to keep
  the gate closed meanwhile.

Known limits of `requires` and `Hotcode.Cluster.applied?/2`:

* **Releases a node got cold.** They count the hot patches live on a node (applied and not rolled
  back, since boot or restored from its store) plus the releases the node's image *contains*: those
  it declares, and those it recognised by comparing its code with a peer that runs them hot. Once
  no peer does, there is nothing to compare with, so a release folded into a new image without the
  declaration may never be "applied", and a later `--requires` on it is refused. Declare it in the
  image's config:

  ```elixir
  # this image was built from a tree that includes r1 and r2
  config :hotcode, releases: ["r1", "r2"]
  ```

  `Hotcode.Loader.status/0` reports both as `releases`. The node takes the list on trust, so list
  only what the image contains.
* **Names, not contents.** They match the **name** of a release (the bundle version), which by
  default is the git short SHA, and two builds of one dirty commit share it. Build any release
  you will require with `--version NAME`. There is no content binding (`NAME@sha256`), because a
  node that took a release cold, or restored it from its store, has no patch hash to compare.

## The mixed cluster, and why the receiver cannot translate

Suppose release 2 changes a message from `{:ping, n}` to `{:ping, %{n: n, v: 2}}`. During the
roll, a node on release 1 receives it, has no clause for it, and crashes.

Release 2 can learn to read the old format, because its code is new. Release 1 is already running,
so it can never learn the new one. Messages from a new node to an old node therefore break, and
old nodes stay around for as long as the roll, a failed roll or a partition lasts.

The only order that works is **expand, then contract**, in three releases:

| release | receivers | senders | safe to roll back? |
|---|---|---|---|
| R1 | read the old **and** the new format | still send the old | yes |
| R2 | unchanged | send the new, **only where every node has R1** | yes, back to R1 |
| R3 | drop the old-format clause | | not below R2 |

A Postgres migration that you expand before the code that needs it follows the same order.

### Calls whose target a patch changes

A remote call is a contract too. Nodes on the old release still call a function that the patch
removes (or whose arity it changes), and they do not have a function it adds. The plan
(`--dry-run`, the preflight of a roll, every deploy) looks for this. It reads the compiled code of
the app (the modules loaded under `allowed_prefixes`, and the patch) for calls to other nodes with
a literal module and function, and reports each one whose target changes as
`:cross_node_contract`, a warning:

```elixir
# release 1, still running on the nodes not yet upgraded
def total(node, id), do: :erpc.call(node, MyApp.Cart, :total, [id])

# the patch changes MyApp.Cart.total/1 to total/2: the plan says
# [warn] MyApp.Remote calls MyApp.Cart.total/1 on other nodes (erpc:call/4) and this patch
#        removes it: while the roll runs, a node on the old release calling an upgraded one
#        gets :undef. Change a cross-node contract in three releases: ...
```

It recognises `:erpc.call/cast/multicall/multicast/send_request`, `:rpc.call/cast/multicall/
async_call/block_call/eval_everywhere`, `Node.spawn` and `:erlang.spawn*` with a node, and
`:gen_rpc.call/cast/async_call/multicall/eval_everywhere`. The arity is known when the argument
list is a literal or built in place.

It does not see an MFA held in a variable or in config (Quantum jobs, `{M, F, A}` options), job
arguments, `GenServer.call({name, node}, msg)` (where the message shape is the contract) or
`Phoenix.PubSub` payloads. Check those yourself.

The fix is the same three releases: add the new function beside the old one (R1), switch the
callers gated by `Hotcode.Cluster.applied?/1` (R2), remove the old function (R3).

## What the library provides

### 1. `requires`: the order, signed

```
mix hotcode.build https://node-a:4747 --out r2.hcp --key alice.key --requires r1 --version r2
```

`--requires r1` puts `"requires": ["r1"]` in the signed statement. A node accepts the patch only
if release `r1` is live on it (applied and not rolled back). Because the preflight asks every node,
**the roll does not start unless every node has `r1`**:

```elixir
{:error, %{node: n, stage: :plan, reason: {:requires_not_applied, ["r1"]}, rolled_back: []}}
```

The requirement is under the signature, so nobody can strip it.

### 2. `Hotcode.Cluster.applied?/1`: the gate for the sender

Release R2 writes the new format only when it is safe:

```elixir
defmodule MyApp.Wire do
  def send_ping(node, n) do
    if Hotcode.Cluster.applied?("r1"),
      do: GenServer.cast({MyApp.Inbox, node}, {:ping, %{n: n, v: 2}}),
      else: GenServer.cast({MyApp.Inbox, node}, {:ping, n})
  end
end
```

`requires` guarantees that R1 was everywhere when R2 was applied. The gate covers what happens
after: a node that joins later on the bare release, or one that came back from a restart without
its patches. It can be wrong for up to one cache period (`config :hotcode, cluster_cache_ms: 1_000`).
The cache makes it cheap enough for a hot path. A node that does not answer, or answers too
slowly, counts as "not applied", so the old format keeps flowing.

When the cache expires, one refresh runs per release and every caller shares its answer. An
expired "no" is returned at once while that refresh runs, since "no" is always safe. An expired
"yes" is never served: callers wait for the refresh. A slow refresh that finishes after a newer
one cannot overwrite its answer.

### 3. `expected_nodes`: the partition case

The gate cannot see a node that is cut off, so it would open while the hidden node lacks R1. Name
every node that must be heard from:

```elixir
config :hotcode, expected_nodes: [:"app@10.0.0.1", :"app@10.0.0.2", :"app@10.0.0.3"]
```

An expected node that does not answer closes the gate.

## Every node watches the cluster

Every node keeps a table of every node of the cluster and the release it runs. It shows what
whoever ran a roll may miss: a node that never got the patch, a coordinator that died half way, a
node that restarted on the old release.

```elixir
Hotcode.Cluster.members()
#=> [%{node: :"app@10.0.0.1", status: :up, version: "r2", releases: ["r2", "r1"],
#=>    seen_ms_ago: 3_100, on_version_ms: 41_000, diverged_ms: nil, ...},
#=>   %{node: :"app@10.0.0.2", status: :up, version: "r1", ..., diverged_ms: 38_000}]
```

It is kept fresh three ways. A node that deploys or rolls back announces it to its peers at once,
`:net_kernel.monitor_nodes/1` notices a node that goes away, and every `interval_ms` (10 s) each
node probes all of them again.

The convergence check reads that table. Its default is **report mode**, which changes nothing:

```elixir
config :hotcode, convergence: [mode: :report, after_ms: 60_000, interval_ms: 10_000]
```

A cluster still on more than one release `after_ms` after the last roll ended is reported with a
warning in the log, the audit event `:cluster_diverged`, and telemetry
`[:hotcode, :cluster, :diverged]`. The event has the release of every node, the one most nodes run
and the nodes off it. `[:hotcode, :cluster, :converged]` follows when it is one release again.
`Hotcode.Cluster.Members.report/0` gives the current verdict. `mode: :off` turns the check off.

Two things are **not** judged:

* A roll in progress. The coordinator tells every node when a roll starts and ends, and the clock
  starts when it ends.
* A node that cannot be reached. It may be dead, slow or cut off, and the others cannot tell which.
  It is reported once (`[:hotcode, :cluster, :node_down]`, audit `:cluster_node_down`) and left
  alone, so that two halves of a partition never undo each other.

### Converging forward

In `mode: :converge` a node that is reachable but **behind** catches up by itself:

```elixir
config :hotcode,
  convergence: [mode: :converge, after_ms: 60_000, attempts: 3, backoff_ms: 5_000]
```

**Who is ahead.** Versions are names without an order, so direction comes from history: a node
whose `releases` contain another node's release is ahead of it. A node pulls only when exactly one
release is ahead of all the others and every other reachable node runs a release in its history.
Two releases that are not in each other's history (two patches built on the same base and applied
to different nodes) are a fork, and Hotcode never resolves one. After `after_ms` every node reports
it once, with `[:hotcode, :cluster, :cannot_converge]` and the audit event
`:cluster_cannot_converge`, and an operator decides.

**Who acts.** Each lagging node acts for itself, once it has been behind for `after_ms`. It does
one pull at a time, from a random node that is ahead and `:up`, after a random wait so that many
lagging nodes do not ask at the same instant. It does not pull while a roll is in progress (the
pull takes the roll lock on its own node), while it is locked or in failure lockout
(`Hotcode.Guard`), or while its loader is busy.

**What is pulled.** The node pulls the **signed envelopes** of the releases it lacks, in order,
from the source's `store_dir`. A node without a `store_dir` keeps no envelope after a deploy and
cannot be a source (`:no_stored_envelope`). If the source is in the middle of a roll, the node waits
for the end: what it would take may be about to be undone. Each envelope goes through the lagging node's own
`Hotcode.Loader.deploy_binary/2`, with every check an upload gets, so a node configured for two
signatures refuses a one-signature envelope that its peer accepted.

**After the deadline.** An envelope expires (`mix hotcode.build --ttl-minutes`, 15 by default),
which limits how long a signed patch can be deployed. A node may still catch up after that, with a
patch that the source runs at that moment: the source's loader must name that exact statement
(version and `seq`) among its live patches. A patch that was rolled back there is not taken. With
`convergence: [expired: :refuse]` the deadline holds for catching up too: the pull is refused as
`:expired`, at once and not retried, and a node that starts later than that needs a new envelope or a
new image. A release spreading by its signed policy (`mode: :spread`) always keeps to its deadline.

**What the image already contains.** When a peer runs a patch this node does not list, the node
compares the modules it touched with its own. If they are the same code, the image was built with it,
and it counts as one of the node's `releases` (audit `:cluster_code_contained`). An image with newer
code than the patch does not match, so it must declare what it contains.

**A gap.** A node can be on the head release and lack an earlier one, if it was away for that roll
and the next patch touched other modules. Rolls refuse to do that, but `--allow-uneven` or a deploy
to single nodes can. Such a node is in `lineage().partial` and is not ready. It does not catch up,
because its replay counter is past the missing patch: after `after_ms` every node reports it once,
with `[:hotcode, :cluster, :release_missing]` and the audit event `:cluster_release_missing`. Restart
it without its `store_dir`, or roll the head back.

**Bounded.** A node makes at most `attempts` pulls, `backoff_ms` apart and doubling each time. Then
it stops and alerts with `[:hotcode, :cluster, :converge_failed]` and the audit event
`:cluster_converge_failed`, which carry the reason (`:expired`, `{:base_mismatch, _}`,
`{:blocked, _}`, `{:requires_not_applied, _}`, `{:insufficient_signatures, _}`,
`:no_stored_envelope`). Each attempt is audited as `:cluster_converge_attempt`. The count starts
over when the cluster is on one release again or a new roll starts. A refusal that could be an
attack, such as a missing signature, also counts toward the failure lockout (five in a minute). A
roll that targets a node while it pulls is refused with `:roll_in_progress`; start it again a
moment later.

```elixir
Hotcode.Cluster.Members.report().converge
#=> %{state: :failed, attempts: 3, last_error: {:base_mismatch, ["Elixir.MyApp.Cart"]}, auto_rollback: nil}
```

`state` is `:idle`, `:pulling`, `:done` (caught up by pulling), `:failed` (gave up until
convergence or the next roll), or one of the deadman's two states below.
`Hotcode.Cluster.Members.lineage/0` shows how the reachable releases relate (`:converged`,
`:behind`, `:forked`), which nodes are ahead and behind, and how many of the known nodes are
reachable.

### Deadman rollback

A cluster that cannot converge forward stays on two releases until someone looks. With the
deadman, the **signers** of a release say in the statement they sign that it should be taken back
if the cluster has not followed it within a deadline.

```sh
mix hotcode.build app@10.0.0.1 --out patch.hcp --auto-rollback-after 120s
```

The statement gains one field, `"auto_rollback": {"after_ms": 120000}` (and `"attempts": N` with
`--auto-rollback-attempts N`). `mix hotcode.deploy` takes the same flags. The duration is a whole
number of seconds or minutes (`90s`, `5m`) from 10 s to 24 h. A co-signer running
`mix hotcode.sign` sees it before signing:

```text
  type:        deploy
  audience:    prod-eu
  version:     r7
  ...
  AUTO-ROLLBACK: undone cluster-wide if a reachable node has not progressed after 120 s
  replaces:    MyApp.Billing
  signatures:  1 so far
```

Changing, adding or removing the field breaks the signatures (`:insufficient_signatures`), and a
malformed one is refused as `:bad_statement`. Without the flag the statement has no such field and
**nothing is ever undone automatically**, whatever the mode.

Every node that applies the release keeps the policy in its stack entry, with the signed `seq`
and when it applied it. `Hotcode.Loader.status/0` shows it as `head`:

```elixir
Hotcode.Loader.status().head
#=> %{version: "r7", seq: 1_767_225_600_000, requires: [], rollout: nil,
#=>   auto_rollback: %{after_ms: 120_000, attempts: nil},
#=>   applied_at: -576_460_741_208, applied_at_wall: 1_767_225_612_345}
```

It acts only in `mode: :auto`:

| `convergence: [mode: ...]` | watches and reports | pulls forward | deadman rollback |
|---|---|---|---|
| `:off` | no | no | no |
| `:report` (default) | yes | no | no |
| `:converge` | yes | yes | no |
| `:auto` | yes | yes | yes, for releases whose statement carries `auto_rollback` |
| `:spread` | yes | yes, releases without a rollout policy | no deadman; only the undo of a halted spread, for a release whose statement carries both a rollout policy and `auto_rollback` |

```elixir
config :hotcode,
  convergence: [mode: :auto, after_ms: 60_000, attempts: 3, backoff_ms: 5_000]
```

**When.** One node coordinates the undo: the lowest node name among those on the head release. It
acts only when all of this holds:

1. the reachable nodes form one line (`lineage/0` is `:behind`): never on a fork, never when they
   all run one release;
2. the head's stack entry on the coordinator carries the signed policy;
3. the head was applied after the last automatic rollback, and this `{version, seq}` was not acted
   on already;
4. `after_ms` of the policy has passed since the coordinator applied it, and every lagging node has
   been on its release at least that long;
5. a **strict majority** of the nodes the table knows (`expected_nodes` included) is reachable;
6. no node that cannot be reached was last seen running the head (it could not be undone there);
7. no node, reachable or not, runs a patch that `requires` the head;
8. every lagging node answers that it gave up pulling (its `converge` state is `:failed`, or it
   made the policy's `attempts`);
9. the roll lock can be taken on every node involved, at once, without waiting. The deadman
   therefore never runs during a roll, and no roll starts during it.

**What.** The head release is undone on the nodes that run it, each through
`Hotcode.Loader.auto_rollback(version, seq)`. That function checks again, locally, the node's
`convergence` mode, that this exact entry is on top of its stack and carries the signed policy,
that no newer entry `requires` it, and that the node is not locked. A node where it is already gone
answers `{:ok, :not_applied}`. No new signature is needed: the statement that deployed the release
authorized its undo, and inside the cluster the cookie is the trust boundary, as for a roll.

**Afterwards.** The coordinator records the audit event `:cluster_auto_rollback` (coordinator,
release and `seq`, nodes undone, lagging nodes, elapsed time, nodes up and known) and emits
telemetry `[:hotcode, :cluster, :auto_rollback]`. Every node's `report().converge` says
`state: :rolled_back` with the same details under `auto_rollback:`. Each undo is also an ordinary
`:rolled_back` event on its node, with `via: :auto_rollback`.

**Never twice, never further.** A release is acted on once. An automatic rollback also disarms the
deadman for every release applied before it, so if the release now on top carries a policy too, it
is not undone in turn. The next release applied re-arms it.

**A failure is not retried.** If any node refuses or fails its undo, the coordinator records
`:cluster_auto_rollback_failed` with every node's answer, the telemetry event carries
`result: :error`, every node reports `state: :rollback_failed`, and an operator has to look.

**On a partition, nothing is undone.** A side with half or less of the cluster has no majority, a
node on the head that cannot be reached blocks the undo, and unreachable nodes do not count as
lagging. The nodes alert (`:cluster_node_down`, `:cluster_diverged`) and judge the whole cluster
again when the partition heals.

### Spreading a release (`mode: :spread`)

For a large cluster, a roll driven by one node is slow and needs someone watching. With
`convergence: [mode: :spread]` on every node and a rollout policy in the signed statement
(`--rollout-soak 10m --rollout-max-unavailable 10% ...`), the operator deploys to a few canaries
only (`hotcode push r.hcp TARGET --canary 2`). The canaries soak and promote themselves, and every
other node pulls the release from a node that has it and verifies it. Only a capped share of the
cluster, or of a group of nodes, upgrades at a time, and too many failures halt the spread.
[Rolling out to a large cluster](epidemic-rollout.md) has the details.

The mixed window lasts the whole spread, so everything above about message formats matters more.

## Rolling back

Rolling R2 back is always safe: R1 reads both formats. Rolling R1 back is not, once anything
wrote the new format, because those nodes cannot read what is already in flight. If you follow the
order above you only ever roll back the newest release. The node does not enforce this: a signed
rollback is accepted on any node whose top release it names, so do not roll R1 back while R2 is
anywhere.

Every rollback undoes the **top** of a node's stack and only that. A signed rollback names the
release it undoes and is refused where another one is on top (`:rollback_target_mismatch`). The
undo of a failed roll must also match the exact signed deploy (`seq`) it made. Where another patch
landed on top during the roll, it is refused with `{:not_top, version, top}` and the node is
listed under `needs_attention`. Look at that node (`mix hotcode.status`), then roll back by hand,
newest first. `requires` and the gate stop counting a rolled-back release at once.

## What was tested

All of these run on real nodes:

* `test/cluster_wire_test.exs`: a `Demo.Inbox` process on each of three nodes and a pinger on each
  that sends messages to all of them. The readers' release, then the writers' release, then a
  rollback of the writers' release, with no message lost; the writers' release refused while a node
  lacks the readers'; the gate holding back the new format; the one-release change that crashes the
  old nodes; a partition with and without `expected_nodes`.
* `test/cluster_e2e_test.exs`: the roll itself, with refusing nodes, the kill switch, a stale base,
  a replayed envelope, a dead node, a partition and its repair, a late joiner, a restart with the
  store, and two operators at once.
* `test/cluster_gaps_test.exs`: the limits above, such as a second roll refused, fifty gate callers
  sharing one refresh, and a frozen node kept as a target.
* `test/cluster_converge_test.exs`: catching up from a peer's store, and refusing a tampered and an
  under-signed envelope, and an expired one under `expired: :refuse`.
* `test/cluster_catch_up_test.exs`: catching up after the deadline, an image that contains the
  patch, nodes on different code, a coordinator that dies in the middle of a roll, and nodes that
  join while a roll fails.
* `test/cluster_autorollback_test.exs`: the deadman under client traffic, and one test per rail.
* `test/e2e/cluster_e2e_test.exs`: two `mix run` nodes driven by the `mix hotcode.*` tasks over
  HTTP and distribution.
