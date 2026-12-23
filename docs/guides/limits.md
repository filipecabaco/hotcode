# Limits

What Hotcode cannot do, and what it does not detect. The short list is in
[Features and support](features.md#what-it-does-not-do). The pitfalls to design around, with code,
are in [How it works](how-it-works.md#pitfalls-it-does-not-solve).

## Needs a restart

* OTP or Elixir upgrades.
* Changes to Hotcode itself.
* Replacing a loaded NIF or `@on_load` module, and any change to a module with the
  `Application` behaviour, whichever function changed (`:application_callback`). The exception is
  [an application that may be restarted in place](restart-free.md#in-place-application-restart),
  which is never a core application or one that others depend on. A new NIF module needs no restart
  ([NIFs](restart-free.md#nifs-ship-a-new-module-beside-the-old-one)).
* An application's `.app` file does not change. `Application.spec(app, :modules)` keeps the list from
  boot, without the modules a patch added. `Hotcode.Loader.modules/1` gives the list with them, and
  the `after_deploy/1` report lists `new` and `removed` modules (see [Hooks](operations.md#hooks)).
  Hotcode does not replace the list, because the call release upgrades use
  (`change_application_data` of `:application_controller`) also drops environment values set at
  runtime.
* A patch adds an application only when you agree (the build asks; `--sync-deps`, `--add-app`) and allowed by the node
  (`sync_deps: :signed` or `allow_new_apps`), and never one with `priv/`, a NIF, `@on_load` or included applications,
  or one that depends on Hotcode. Without that the build refuses a new dependency
  (see [Adding an application](operations.md#adding-an-application)).
* A patch removes a dependency only when nothing on the node is seen to use it; otherwise it is kept
  and the deploy says why. A function of it held in a process's state is not seen
  (see [Removing](how-it-works.md#removing)).
* A dependency bump does not change that dependency's `.app` file or `priv/`. The node keeps
  reporting the version it booted with (Hotcode tracks the deployed one), and a rolling restart
  brings it onto the new `mix.lock`. See [Dependency bumps](operations.md#dependency-bumps).
* Your own `priv/` is not shipped either, since a patch carries `.beam` files only.
  Static assets (`priv/static`, digested bundles and `cache_manifest.json`), templates or data
  files read at runtime (`:code.priv_dir/1`, `Application.app_dir/2`), gettext `.po` files and
  `priv/repo/migrations` change on a node only with a release. Route a change that touches
  `priv/` or `assets/` to the normal release pipeline. Templates compiled into a module (HEEx,
  `EEx.function_from_file/3`) are code and are shipped. Assets that change more often than the code
  can be served from a CDN, or from a directory outside the release that your deploy step writes
  (`Plug.Static, from: "/srv/my_app/static"`). Upload a new asset before the patch that uses it.

## Database migrations

A hot deploy runs no Ecto migration: `release_command`, `bin/my_app eval "MyApp.Release.migrate()"`
and Kubernetes or Fly release jobs run when an image is deployed, not when a patch is. A node running
the old release does not have the new migration file either.

Use expand and contract, so that the running code always works with the schema:

1. Expand, before the patch. Add what the new code needs (a nullable column or one with a
   default, a new table, a new index) and run it while the old code still serves. Either ship the
   migration in a normal release, or run `mix ecto.migrate` from the same checkout the patch is
   built from (CI with database credentials), before the push.
2. Deploy the code hot. The patch reads and writes the new column. A rollback puts back code
   that ignores it, so the expanded schema must stay valid for the old code too: no renames, no
   `NOT NULL` without a default.
3. Contract, later. Drop the old column in a release once no running code, and no version a
   rollback could return to, reads it.

A `before_deploy/1` hook is the wrong place to migrate: it runs the hook module the node already
has (the patch is not loaded yet), on every node of a roll, and it cannot see migration files the
release does not contain. Use it to veto, for example while a long backfill is still running.

## Where it does not fit

* Nothing to keep across a restart: a stateless node with no long-lived connections and no
  costly state restarts faster than a patch is built and signed.
* Machines that stop and start on the image (scale to zero, serverless, no durable disk): a restarted
  machine runs the image without the patch, unless it
  [fetches its patches at boot](operations.md#ephemeral-disks-and-immutable-images) or
  [catches up from its cluster](containers.md#catch-up-and-only-then-take-traffic).
* Desktop apps and packed runtimes (Burrito, Tauri sidecars), CLIs, escripts and libraries.
  Hotcode pushes a patch built against the code a node runs; there is no documented flow for
  a client that pulls patches, nor for patches that apply to several base builds
  (`Hotcode.Loader.deploy_binary/2` loads a signed envelope, but fetching, choosing and
  verifying the base is left to you).

## Not detected

* Funs stored in ETS, `persistent_term`, messages, timers, or in the state of a process the
  deploy does not touch, that point at replaced code fail with `badfun` after the second deploy
  that replaces their module. Hotcode keeps one displaced version until the next deploy. In the
  states of the processes a deploy does touch (their module changes, or they hold a changed
  struct), the plan finds them and reports `:closure_in_state`; the walk of one state stops after
  24 levels or 20 000 terms, and the scan after 50 000 processes (`struct_scan: [max_processes: n]`).
* Plain ETS tables are not migrated. A `Hotcode.Table` is (see
  [state migration](state-migration.md#ets-tables)).
* A plain `spawn` loop never leaves the code it started on.
* A connection held by a NIF (QUIC through `quicer`) in the state of a process that is swapped: it
  closes. A closure given to an HTTP/3 server as its handler, which a library process keeps. See
  [UDP and HTTP/3](udp.md#http3-and-quic).
* The assigns of a Phoenix channel or LiveView beyond its structs, unless its module has a
  `code_change/3` (see [state migration](state-migration.md#phoenix-channels-and-liveviews)), and
  the assigns of a LiveComponent.
* Messages between nodes must be compatible across two versions during a roll. A message format
  change takes three releases (see [Clusters](clusters.md)). The plan reports remote calls to a
  function the patch removes or adds only when the module and function are literal atoms
  (`:cross_node_contract`); not MFAs in variables, config or job args, and not message shapes.

## Implementation limits

* Only `gen_server`, `gen_statem` and supervisors started with `proc_lib` are migrated. `Agent`
  and `Task` are skipped.
* A struct change reads the state of every process under `allowed_prefixes` (16 at a time) to
  find its holders, and the deploy is refused if there are more than 50 000. With tens of thousands of
  processes, or saturated schedulers, reading and suspending take seconds to minutes. Numbers and
  settings are in [Operations](operations.md#struct-scan-at-scale).
* Rollback needs the old binary, which the VM does not keep. If Hotcode cannot prove that the
  binary it has is what is loaded, the deploy is blocked.
* An in-place application restart keeps statically supervised `gen_*` workers with safe state.
  Plain processes, `Agent` and `Task` children, listening sockets, `:ssl` and QUIC connections are
  lost and reported, and so is a UDP server on a fixed port that does not use
  [`Hotcode.UDP.open/2`](udp.md). Between the new `start/2` and the restore, a restarted worker runs
  on the state its own `init/1` built, so a call answered in that moment sees fresh state
  ([what to do about it](restart-free.md#between-start-and-restore)).
* If the old code cannot be put back after a failed migration, the processes not yet migrated are
  killed so their supervisors restart them. Many kills in one supervisor can exceed its restart
  intensity.
* Keep `allow_app_restart` empty until you have tried an in-place restart against your real
  application tree. It interrupts running code, and has been tested with purpose-built applications
  (`examples/pulse` restarts one inside a live Phoenix node), never by
  restarting Bandit or Phoenix themselves.

## Archive format

Envelopes (`.hcp`) and bundles are gzip-compressed ustar archives, read by `Hotcode.Archive`
before any signature is checked. What it accepts:

* at most 64 MB per envelope (`config :hotcode, max_envelope_bytes:`), 128 MB once inflated;
* regular files only: no pax or GNU extension headers, links or directories;
* at most 4096 entries, each name at most 255 bytes, made of `A-Z a-z 0-9 . _ - + @ /`, no
  absolute path, no `.` or `..` component, no name twice. A beam file name
  (`Elixir.MyApp.Name.beam`) is at most 100 bytes. `mix hotcode.build` fails with
  `{:cannot_pack, _}` for a module whose name is longer or has other characters;
* beams uncompressed (`FOR1`); a gzip-compressed beam is refused.

A beam's attributes are hashed without creating atoms. The checks that run before loading are not
possible for a beam whose literal table inflates past 16 MB, so they run after it.

## What has been demonstrated, and how

`examples/pulse` runs the features together on three nodes: Phoenix Channels, Postgres, a Rust NIF, a
dependency bump, hooks, supervision changes, a swap, an in-place application restart, rolls,
convergence, the deadman rollback and a node restart. A checker outside the cluster watches it.
[The examples README](../../examples/README.md#what-it-shows-and-what-it-does-not) lists what it does
not show. `examples/k8s` deploys a Phoenix LiveView dashboard on local Kubernetes.

Neither is part of `mix test`, which covers each mechanism on its own (see
[How it is tested](features.md#how-it-is-tested)).
