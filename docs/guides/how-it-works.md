# How it works

This guide explains what happens inside a deploy, why each step is there, and what the
library does when a step fails. You do not need it to use Hotcode, but you need it to trust
it.

## The three ideas

1. **The live node is the baseline.** There is no stored release manifest to drift. To
   build a patch, the tooling asks the running node what it has and diffs against that.
2. **Switch code atomically, around suspended processes.** The BEAM already knows how to
   hold two versions of a module; the hard part is state and timing, which is what
   Hotcode manages.
3. **Everything is undoable, or the node says it is not.** Every step has a defined
   reverse, and when a reverse cannot be completed the node refuses further deploys rather
   than carry on in a state nobody can describe.

## Building a patch

`mix hotcode.build` (and `deploy`) does this on your machine:

```
compile  ──▶  GET /manifest  ──▶  diff  ──▶  pack  ──▶  envelope
```

* **Manifest** (`Hotcode.Manifest`): the node's list of modules, each with its MD5, its
  owning application and a SHA-256 code digest.
* **Diff** (`Hotcode.Patch`): a module ships when its digest differs from the node's, or
  when the node does not have it but a running application owns it. A module is removed when
  its application is part of your build and the module is gone. Hotcode itself and
  applications the node is not running are never shipped.
* **Pack** (`Hotcode.Bundle`): a `.tar.gz` of the changed beams plus a manifest of their
  digests.
* **Envelope** (`Hotcode.Envelope`): the patch plus a *statement* about it (audience, expiry,
  the code it replaces, flags) plus signatures over that statement.

Because the diff covers the whole build, everything the compiler rebuilt is included:
callers that inlined a changed macro or attribute, changed dependencies, re-consolidated
protocols. You never list modules by hand.

### Two digests, two jobs

| digest | covers | used for |
|---|---|---|
| **code digest** | the chunks that define behaviour (atoms, code, literals, imports, exports, funs, attributes) and nothing else | deciding *what changed*. The same source built in another directory gets the same digest |
| **file digest** | the exact bytes | the signature, so the signed patch cannot change by a single byte |

Debug info, line tables and `@external_resource` paths are excluded from the code digest
because they record *where* a module was built, not what it does. The VM only exposes MD5
for loaded modules, so MD5 appears where a loaded module is compared with a beam; it is
never used to authenticate anything.

## The node side: a deploy, step by step

Everything below runs inside one process, `Hotcode.Loader`, so deploys on a node are
serialized.

### 1. Verify (`Hotcode.Trust`)

In order, and stopping at the first failure: the node is not locked; enough distinct
trusted keys signed; the statement is a deploy for this audience, inside its window, with a
sequence number above the last accepted; the patch hashes to what was signed; it unpacks;
every module touched is allowed by policy. Then the patch's `base` (the MD5 of every module
it replaces) must equal what the node runs *right now*.

### 2. Plan and analyze (`Hotcode.Analyzer`)

The node works out what changes and what is risky, and may refuse (see
[Troubleshooting](troubleshooting.md#analyzer-findings) for each finding). `--dry-run` stops
here.

### 3. Snapshot

To roll back, the node needs the beam it is about to replace. The VM keeps no copy of a
loaded module, so it uses the one it loaded earlier through Hotcode, or re-reads it from disk
*only if its MD5 equals the loaded module's*. If neither is available the deploy is blocked
rather than made un-rollbackable.

### 4. Purge old code

The BEAM keeps at most two versions of a module. Loading a third kills any process still
running the oldest. Hotcode uses a soft purge, garbage-collects processes that merely hold
stale references, and if any process still runs old code it **aborts** instead of letting a
hard purge kill it.

### 5. Suspend

The processes whose behaviour module changed (found through `gen_server`, `gen_statem` and
supervisor initial calls) are suspended with `:sys.suspend/2`. Messages queue in their
mailboxes; sockets they own stay open. Nothing is lost.

### 6. Load, atomically

All new modules switch at once (`:code.prepare_loading` + `:code.finish_loading`). There is
no window in which half the modules are new. (`@on_load` modules cannot join an atomic load.
A *new* one is loaded first, before the batch, so nothing that the batch switches on can call a
module that is not there yet, and it is unloaded again if the batch fails. *Replacing* a loaded
one is blocked: it would unload its library under running processes.)

```elixir
# what step 6 does for one process, in order (simplified from Hotcode.Loader):
:sys.suspend(pid)                                   # messages queue, sockets stay open
:code.prepare_loading(binaries)                     # all or nothing
:code.finish_loading(prepared)                      # every module switches at once
:sys.replace_state(pid, &Hotcode.StructMigrator.migrate(&1, changed_structs))
:sys.change_code(pid, mod, old_vsn, extra)          # your code_change/3, or Hotcode.Versioned
:sys.resume(pid)
```

### 7. Migrate, per process

For each suspended process, in a fixed order: structs in its state that changed shape are
rebuilt (`Hotcode.StructMigrator`), then `:sys.change_code/4` runs the module's
`code_change/3` (or `Hotcode.Versioned`'s generated one).

### 8. Resume, reconcile, persist

Processes resume. If a supervisor's module changed, its children are reconciled (added,
removed or restarted, see the [restart-free guide](restart-free.md)). The patch is written to
`store_dir`, the replay counter advances, hooks and telemetry fire, and the audit log is
written.

## When something fails

The design rule is that every failure leaves the node either exactly as it was or loudly
broken, never quietly half-upgraded.

| failure | what happens |
|---|---|
| a process cannot migrate | processes already migrated are downgraded **by the new code** (the only code that knows its own state), then the old code is reloaded. A process that cannot be downgraded is killed so its supervisor restarts it clean |
| the old code cannot be put back (a process still runs a displaced version) | processes not yet migrated would crash on their next message, so exactly those are recycled; the rest keep the new code consistently. Reported, not hidden |
| an exception mid-deploy | the loader survives it, tries to put the old code back, and **locks the node** if it cannot confirm that |
| an application will not start on the new code | the whole deploy is undone, including state shapes; every application comes back on the old code |
| writing the store fails | the code is already live, so the deploy still succeeds, reported as not persisted |
| a rollout step times out | the node is reported as `needs_attention`, not rolled back blindly, because it may still finish |

A locked node refuses every deploy until an operator has looked and called
`Hotcode.unlock/0`. See the [runbook](operations.md#runbook).

## Rollback

A rollback is a signed statement that names the version it undoes. The node downgrades state
first (while the new code is still loaded), then reloads the old binaries, then reconciles
supervisors. It first checks that the old code *can* be put back, so it never downgrades
state it cannot then match with code.

## After a restart

A hot-loaded module lives only in memory, so a node that restarts from the old release would
silently boot the old code. With `store_dir` set, each applied patch is stored as the raw
signed envelope and **re-verified at boot**, before your application starts, in order and
only while it still fits:

* a patch whose modules are already at its version (a newer release contains it) is a no-op;
* one whose modules are at neither its base nor its version (the release moved on) is
  discarded, along with every later patch;
* a rolled-back patch is recorded in a revoked set and never replayed;
* a node started locked replays nothing.

The store directory is treated as untrusted input; see [Security](security.md).

## Clusters

`Hotcode.Rollout` deploys node by node. After each node it waits (`settle`), runs the health
check, and only then moves on. A failure undoes the nodes already done. Each node verifies the
signed patch itself, so a compromised coordinator cannot make a node accept anything the
signers did not sign. Tooling nodes that merely joined the cluster (your `mix` task, a remote
shell) are not deploy targets.

## Map of the code

| module | role |
|---|---|
| `Hotcode.Loader` | the deploy/rollback state machine |
| `Hotcode.Trust`, `Envelope`, `Guard`, `Audit` | authorization, brakes, trail |
| `Hotcode.Patch`, `Manifest`, `Bundle`, `Hash` | building and diffing |
| `Hotcode.Analyzer` | preflight findings |
| `Hotcode.StructMigrator`, `Versioned` | state migration |
| `Hotcode.Holder`, `Handoff`, `Swap`, `Supervision`, `AppSwap` | replacing processes without losing state or sockets |
| `Hotcode.Rollout`, `Health`, `Store`, `Server`, `Client` | cluster, boot replay, transport |
