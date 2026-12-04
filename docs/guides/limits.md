# Limits

What Hotcode cannot do, what it does not detect, and where the implementation stops. The short
list is in [Features and support](features.md#what-it-does-not-do). The pitfalls to design
around, with code, are in [How it works](how-it-works.md#pitfalls-it-does-not-solve).

## Needs a restart

* OTP or Elixir upgrades.
* Changes to Hotcode itself.
* Replacing a loaded NIF or `@on_load` module, and `Application.start/2` changes, unless the
  application may be restarted in place (never a core application, or one that others depend
  on). See [In-place application restart](restart-free.md#in-place-application-restart). A new
  NIF module needs no restart
  ([NIFs](restart-free.md#nifs-ship-a-new-module-beside-the-old-one)).
* A dependency bump cannot change an application's `.app` file or `priv/`. The node keeps
  reporting the version it booted with (Hotcode tracks the deployed one), and a rolling restart
  brings it onto the new `mix.lock`. See [Dependency bumps](operations.md#dependency-bumps).

## Not detected

* Funs stored in state, ETS or `persistent_term` that point at replaced code fail with `badfun`
  after the second deploy that replaces their module. Hotcode keeps one displaced version until
  the next deploy.
* Plain ETS tables are not migrated. A `Hotcode.Table` is (see
  [state migration](state-migration.md#ets-tables)).
* A plain `spawn` loop never leaves the code it started on.
* Messages between nodes must be compatible across two versions during a roll. A message format
  change takes three releases (see [Clusters](clusters.md)).

## Implementation limits

* Only `gen_server`, `gen_statem` and supervisors started with `proc_lib` are migrated. `Agent`
  and `Task` are skipped on purpose.
* Rollback needs the old binary, which the VM does not keep. If Hotcode cannot prove that the
  binary it has is what is loaded, the deploy is blocked.
* An in-place application restart keeps statically supervised `gen_*` workers with safe state.
  Plain processes, `Agent` and `Task` children, listening sockets and `:ssl` connections are lost
  and reported. Between the new `start/2` and the restore, a restarted worker runs on the state
  its own `init/1` built, so a call answered in that moment sees fresh state
  ([what to do about it](restart-free.md#between-start-and-restore)).
* If the old code cannot be put back after a failed migration, the processes not yet migrated are
  killed so their supervisors restart them. Many kills in one supervisor can exceed its restart
  intensity.
* Keep `allow_app_restart` empty until you have tried an in-place restart against your real
  application tree. It is the one mechanism that interrupts running code. It has been tested with
  purpose-built applications (`examples/pulse` restarts one inside a live Phoenix node), never by
  restarting Bandit or Phoenix themselves.

## What has been demonstrated, and how

`examples/pulse` demonstrates the features together on three nodes (Phoenix Channels, Postgres, a
Rust NIF, a dependency bump, hooks, supervision changes, a swap, an in-place application restart,
rolls, convergence, the deadman rollback and a node restart, watched by an external checker). It
is not part of `mix test`. What it does not show is listed in
[the examples README](../../examples/README.md#what-it-shows-and-what-it-does-not).

LiveView and Bandit WebSocket handlers were demonstrated by an earlier example that is now only
in the git history. The test suite covers each mechanism on its own (see
[How it is tested](features.md#how-it-is-tested)).
