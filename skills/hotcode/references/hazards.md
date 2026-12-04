# Hazard catalogue

Each section matches a hazard id printed by `scripts/audit.exs`. For each: how to find it, why a
hot deploy trips on it, the fix, and whether the code stays restart-only after the fix.

Searches below are `grep -rnE` patterns. Run them from the project root over `lib/` (and
`apps/*/lib` in an umbrella, and every path dependency's `lib/`). Exclude `deps/`, `_build/`,
`test/`. A match is a lead: read the code before you change it.

Terms used here:

* **displaced code**: the previous version of a module. Hotcode keeps one displaced version
  until the next deploy of that module, then purges it.
* **lingering**: a process that still runs displaced code. The next deploy of that module is
  refused with `{:lingering_old_code, %{module => pids}}`. Nothing is killed.
* **restart-only**: the change cannot be applied by a hot deploy. Ship it as a normal release.

## application_callback

* Find: `use Application|@behaviour Application`.
* Why: the analyzer blocks any changed module that has the `Application` behaviour
  (`:application_callback`, a block), because `start/2` never runs again. This is per module:
  a change to any function in that module is blocked, not only a change to `start/2`.
* Fix: keep the Application module tiny. Move helpers, config parsing and the child list into
  other modules. The child list belongs in a `Supervisor` module with `init/1` (see
  `inline_root_supervisor`).
* The block can be lifted only with an in-place application restart: the signers build with
  `--restart-app APP` and the node lists the app in `allow_app_restart`. Never do this for the
  application that owns your listeners or sockets: it stops and starts that whole application.
  An application that another running application depends on is never restartable.
* Stays restart-only: changes to `start/2`, `stop/1`, `prep_stop/1`, `config_change/3`.
* A library macro that expands to `use Application` makes the module using it an Application
  callback too: check what a framework's `use` adds (`mix compile` then
  `MyApp.Mod.module_info(:attributes)[:behaviour]`). Every edit to such a module is blocked
  the same way; keep its body to one-line delegations to other modules.

## app_start_side_effect

* Find: inside `def start(_type, _args)`: `:ets.new`, `:persistent_term.put`,
  `:telemetry.attach`, `:logger.add_*`, `Logger.add_backend`, `Application.put_env`,
  `:syn.set_event_handler`, `X.init()`, `X.warm!()`.
* Why: `start/2` runs once at boot. A hot deploy never runs it again, so a change to what it sets
  up does not apply. A table owned by the start process has an owner that can never be replaced.
* Fix: move each side effect into a supervised process (an owner `GenServer`), or redo it in
  `Hotcode.Hook.after_deploy/1` when it must follow code changes (a registry, a cache warm).
* Stays restart-only: anything that must change in `start/2` itself.
* Credo `HC0017` finds `:ets.new`, `:persistent_term.put`, telemetry and logger handlers in
  `start/2`.

## inline_root_supervisor

* Find: `Supervisor.start_link(children` or `Supervisor.start_link([` in `start/2`.
* Why: the root supervisor then reports `{:supervisor, Supervisor.Default, 1}`. There is no
  module of yours to reconcile, so adding or removing a top-level child needs a restart.
* Fix: create `MyApp.Supervisor` with `use Supervisor` and `init/1` that returns the children,
  and start it from `start/2`. Ship that refactor as a normal release. After it, supervision
  reconciliation can add, remove and restart children (`config :hotcode, supervision: :auto`).
  Add a child in one deploy and use it in the next (children start after processes resume).
* Children computed from `Application.get_env` at start time stay data-dependent: the new
  `init/1` computes the list on the node, so read the same config there.

## closure_kept

* Find: `key: fn`, `key: &local/1`, `=> fn`, `Keyword.get(opts, :x, fn`, `& &1` defaults,
  `{Task, fn` and `{Agent, fn` child specs, `fn` passed to `:ets.insert`,
  `:persistent_term.put`, `Process.put`, `send`, `GenServer.cast/call`.
  Also check by reading: closures built in one module and stored by another (a `log_fn:` passed
  to a counter process), `configure: fn` given to `Postgrex.start_link` (Postgrex calls it on
  every reconnect), `Telemetry.Metrics` `tag_values:`/`keep:`/`measurement:` closures (kept by the
  reporter), handler `fn`s given to a web or socket library that keeps them per connection
  (see `handler_closure`).
* Why: an `fn` and a local capture (`&helper/1`) point at the exact module version that built
  them. After the second deploy that replaces that module, calling one raises `:badfun`. A
  process holding a fun does not keep old code alive, so the purge does not see it.
* At deploy time the plan (and `--dry-run`) reads the states of the processes the deploy touches
  and reports each closure defined in a patched module as `:closure_in_state` (warn; a block
  with `config :hotcode, block_on_closure_in_state: true`), with the process, the module and a
  path into the state (`state.callbacks.0`). It does not look in processes the deploy does not
  touch, ETS or `persistent_term`: the text search above is still needed.
* Fix: store an external capture (`&MyApp.Mod.fun/2`, also `&__MODULE__.fun/2`) or an MFA tuple
  (`{MyApp.Mod, :fun, extra_args}` called with `apply/3`). `& &1` becomes `&Function.identity/1`.
  A closure used on the spot (`Enum.map(xs, fn ...)`, `Repo.transaction(fn ...)`) is fine.
* Credo `HC0003` finds closures in a GenServer callback's returned state and in `:ets.insert`,
  `:persistent_term.put`, `Process.put`, `send`, `GenServer.cast/call`. `HC0012` finds them in
  `{Task, fn}`/`{Agent, fn}` child specs, `start: {M, F, [fn]}`, and the options `configure:`,
  `after_connect:`, `measurement:`, `tag_values:`, `keep:`, `drop:`, `sni_fun:`, `verify_fun:`.
  Neither sees closures created in another module or `Keyword.get(opts, :x, fn ...)` defaults.
* Test: `assert_survives_redeploy(pid, release, times: 2, probe: ...)` turns it into a failure.

## telemetry_closure

* Find: `:telemetry.attach(` or `:telemetry.attach_many(` with `fn` or `&local/4`.
* Why: telemetry detaches a handler that raises. After the second deploy of its module the
  handler raises `:badfun` and is detached silently: metrics stop.
* Fix: `:telemetry.attach("id", event, &__MODULE__.handle_event/4, config)` and make
  `handle_event/4` public. Credo `HC0005` finds it.

## logger_closure

* Find: `:logger.add_primary_filter(`, `:logger.add_handler_filter(`, `:logger.add_handler(`,
  `Logger.add_translator(` with `fn` or `&local/2`. Also `sni_fun:`, `verify_fun:` in `:ssl`
  options held by a listener.
* Why: same as telemetry: the filter is a fun kept by `:logger` for good.
* Fix: `{&__MODULE__.filter/2, extra}`. Credo `HC0013` finds the `:logger` calls; `HC0012`
  finds `sni_fun:`/`verify_fun:` closures.

## handler_closure

* Find: `ws("/path", fn`, `sse("/path", fn`, `socket("/path", fn`, `on("event", fn`,
  `subscribe("topic", fn`, `register("name", fn`.
* Why: a library that registers a handler often keeps the function: in each connection
  process's state (a websocket or SSE handler), or in a registry process. A `fn` there goes stale
  after the second deploy of the module that wrote it, and every open connection crashes on its
  next event. Read the library's code for where the handler ends up (`handler:` in a connection
  state, a registry table).
* Fix: pass an external capture: `ws("/live", &MyApp.LiveSocket.handle/2)`.
* At deploy time, `:closure_in_state` reports it if the process keeping it is one the deploy
  touches (its module changes, or it holds a changed struct).

## local_loop

* Find: a function that contains `receive` (or `:gen_tcp.accept`, `:ssl.transport_accept`,
  `:socket.accept`, `recv`) and calls itself without the module name: `loop(state)`.
* Why: a local call stays in the module version the process started on. After a deploy the
  process runs displaced code; the next deploy of that module is refused
  (`:lingering_old_code`) until the process exits. A `receive ... after 0` drain helper is not a
  loop and is fine.
* Fix: call `__MODULE__.loop(state)` (make it `def`), or turn the process into a `GenServer`.
  For a listener, use an acceptor `GenServer` that accepts with a short timeout and re-sends
  itself a message, so it keeps answering system messages.
* Credo `HC0006` finds `receive` loops; `HC0014` finds accept and `recv` loops.

## plain_process

* Find: `spawn(fn`, `spawn_link(fn`, `Task.start(fn`, `Task.Supervisor.start_child(`.
* Why: Hotcode migrates `gen_server`, `gen_statem` and supervisor processes. `Task`, `Agent` and
  plain processes are skipped. A short task is harmless. A long one (minutes to hours) runs
  displaced code and blocks the next deploy of its module (`:lingering_old_code`).
* Fix: keep long work in a `GenServer`, or veto deploys while it runs
  (`Hotcode.Hook.before_deploy/1` returning `{:error, :tasks_running}` when
  `Task.Supervisor.children(MyApp.TaskSup) != []`). Retry the deploy later.

## supervisor_init_side_effect

* Find: in a `use Supervisor` module's `init/1`: `:ets.new`, `:persistent_term.put`,
  `:telemetry.attach`, `Application.put_env`, `:logger.add_*`, `:syn.*`.
* Why: a deploy that changes a supervisor runs its `init/1` again to compare children. A named
  `:ets.new` then raises (table exists), an unnamed one gives new tids, which changes the child
  specs and restarts the children.
* Fix: move the side effect into a worker started first under that supervisor (an owner
  process), and keep `init/1` a pure function of its arguments. Credo `HC0009` finds it.
* Until fixed: treat that supervisor module (and every macro it `use`s) as restart-only.

## terminate_closes

* Find: `def terminate` that calls `:gen_tcp.close`, `:ssl.close`, `Port.close`, `:exec.stop`,
  `ThousandIsland.Socket.close` without `Hotcode.Swap.swapping?()`.
* Why: `Hotcode.Swap` hands sockets to the replacement before the old process's `terminate/2`
  runs. Any process can close a port, so the close drops the client. The swap returns
  `{:error, {:closed_in_terminate, ports}}`.
* Fix: `unless Hotcode.Swap.swapping?(), do: :gen_tcp.close(state.socket)`. Credo `HC0011`
  reads the body of `terminate` only, not helpers it calls.

## nif

* Find: `@on_load`, `:erlang.load_nif`, `use Rustler`, `use Zig`.
* Why: replacing a loaded NIF or `@on_load` module is blocked (`:nif`, `:on_load`). Rustler NIFs
  cannot be upgraded in place at all. A NIF module that does not change is simply not shipped.
* Fix: ship a new version as a new module (`MyApp.Native.V2`) beside the old one, and change
  only a facade module that callers use. The shared library must be embedded in the beam and
  built reproducibly (see `docs/guides/restart-free.md`). Or ship NIF changes with a release.

## port_or_os_process

* Find: `Port.open(`, `:erlang.open_port(`, `:exec.run`, `MuonTrap.Daemon`.
* Why: the OS process dies with its owner. `Hotcode.Handoff` refuses to move foreign ports, and a
  supervision reconcile that restarts the owner kills the OS process.
* Fix: never change the owner's child spec or `init/1` in a hot deploy. Upgrade it in place
  (`code_change`, `Hotcode.Versioned`). Treat spec changes as restart-only.

## ets_plain

* Find: `:ets.new(` not inside a `Hotcode.Table` module.
* Why: rows are not migrated. New code reads rows the old code wrote. The table dies with its
  owner if the owner is replaced.
* Fix, pick one:
  * the table is a cache: leave it, and in `after_deploy/1` flush it (`:ets.delete_all_objects/1`)
    when a deploy changes the row shape;
  * rows must survive and change shape: `use Hotcode.Table` (template in
    `conversion-templates.md`), created with `create/0` in the owner process. An existing table
    is registered with `Hotcode.Table.adopt(table, MyApp.Table, vsn)`;
  * rows never change shape: leave it plain.

## ets_restricted

* Find: `:ets.new(... :protected ...)` or `:private`.
* Why: `use Hotcode.Table` raises at compile time on `:protected` or `:private`: the loader
  rewrites rows from its own process.
* Fix: keep it plain and flush or rebuild it in `after_deploy/1`, or make it `:public` (ask the
  human: that removes a write guard).

## persistent_term

* Find: `:persistent_term.put(`.
* Why: not migrated. A term written at boot keeps its old shape and value after a deploy. A
  `:counters`/`:atomics` ref stored there keeps its old size.
* Fix: version the key (`{MyApp.Config, 2}`) when the shape changes, or re-put it in
  `after_deploy/1`. Never store a fun there.

## protocol_impl

* Find: `defimpl P, for:` where `P` is a standard library protocol or outside your prefixes, and
  `@derive` of such a protocol (`@derive Jason.Encoder`).
* Why: `defimpl String.Chars, for: MyApp.Money` compiles to `String.Chars.MyApp.Money`, outside
  `allowed_prefixes`, and it only dispatches after the consolidated protocol is replaced, which
  no patch may do for the standard library. The build prints `warning: ... is NOT shipped` and
  reports `:protocol_impl_not_shipped`. For a dependency's protocol (`Jason.Encoder`) it ships
  only if that dependency's prefix is allowed. Credo `HC0007` finds `defimpl`, `HC0015` finds
  `@derive` (standard-library protocols by default; add `Jason.Encoder` to its `protocols:`).
* Fix: ship new or changed implementations with a release. A struct with `@derive Jason.Encoder`
  whose fields change needs a release too, unless `"Jason"` is in `allowed_prefixes`.

## compile_time_config

* Find: `Application.compile_env`, `@attr Application.get_env(...)`, `@attr System.get_env(...)`,
  `Mix.env()`, `Mix.Project.config()` in module bodies.
* Why: read when the patch is compiled. A patch carries the build machine's value.
* Fix: read at runtime, or build patches in exactly the release's environment: same
  `MIX_ENV`, same `config/*.exs`, same toolchain. Credo `HC0010` finds module attribute reads.

## external_resource

* Find: `@external_resource`, `@attr File.read!(...)`.
* Why: the file's content is compiled into the beam. A patch built without the file, or with
  another copy, ships different content.
* Fix: build patches from the same checkout layout the release uses (same build context).

## priv_runtime

* Find: `:code.priv_dir(`, `Application.app_dir(_, "priv...")`, `Plug.Static`,
  `cache_static_manifest`; `ls priv/static priv/repo/migrations priv/gettext`.
* Why: a patch carries beams only. Files in `priv/` (SPA bundles, digested assets, templates read
  at runtime, Ecto migrations, gettext) change only with a release. The `.app` file does not change
  either.
* Fix: route changes that touch `priv/` or `assets/` to a normal release. Run Ecto migrations
  before a hot deploy that needs them (expand, then contract): hot deploys do not run
  `release_command` or `bin/migrate`.

## process_dictionary

* Find: `Process.put(` in long-lived processes.
* Why: struct migration and `code_change` never see the process dictionary.
* Fix: keep long-lived data in the callback state.
* Credo `HC0016` finds `Process.put` in a GenServer's `init/1` and `handle_*` callbacks.

## agent

* Find: `use Agent`, `Agent.start_link(`.
* Why: `Agent` overwrites its initial call; Hotcode skips it on purpose. Its state is never
  migrated.
* Fix: keep the state shape fixed, or convert it to a `GenServer` (then `Hotcode.Versioned`).

## hosted_behaviour

* Find: `use GenStage`, `use Broadway`, `@behaviour :gen_event`, `use Postgrex.ReplicationConnection`,
  `:ranch_protocol`, `ThousandIsland.Handler`, `:gen_smtp_server_session`, `:gen_server.enter_loop`.
* Why: the process runs the library's loop and reports the library's initial call, so a deploy
  that changes your module does not find it: no `code_change`, no struct migration.
* Fix: `config :hotcode, hosts: [GenStage, :gen_event]` (built in). For another `gen_server`
  host with a map state: `{Host, :mod_key, :state_key}`. Otherwise `{Host, {MyApp.Hosts, :read}}`
  where `read/1` gets the host's state and returns the user module, `{module, state}` or `nil`.
  Hosts are matched on the initial call `{Host, :init, 1}`.
* `gen_statem` hosts (Postgrex replication connections, protocol libraries) are listed the same
  way: `{Host, mod_key, state_key}` reads the keys from `data` of the `{state_name, data}` state,
  a `{Host, {M, F}}` reader receives the whole tuple. The processes are suspended and their
  structs migrated; your code change runs only if the host's `code_change/4` calls it
  (Hotcode's test uses such a forwarding host). `Postgrex.ReplicationConnection` has no
  `code_change/4`: no code change of yours runs there. Say so to the human.
* Limits: Broadway has no built-in entry and runs no `code_change/3` of yours.

## gen_statem

* Find: `@behaviour :gen_statem`, `use GenStateMachine`.
* Why: `use Hotcode.Versioned` does `use GenServer` and generates `code_change/3`. A `gen_statem`
  needs `code_change/4`.
* Fix: write `code_change/4` by hand (template in `conversion-templates.md`). The rollback
  pre-flight of `Hotcode.Versioned` does not apply.

## phoenix_process

* Find: `use Phoenix.Channel`, `use Phoenix.LiveView`, `use MyAppWeb, :live_view`, `:channel`.
* Why: a deploy that changes a channel or LiveView module suspends its processes (found by
  their initial call, `{Module, :join, 3}` or `{Module, :mount, 3}`, and the module's
  `@behaviour Phoenix.Channel` or `Phoenix.LiveView`), migrates the structs in their state, then
  runs `:sys.change_code`: Phoenix forwards it to the module's `code_change/3` with the socket.
  Without a `code_change/3` nothing else changes: assigns are a plain map, so a new assign key is
  not added to live sockets. A LiveComponent's assigns are kept beside the socket, so no
  `code_change/3` reaches them (structs in them are migrated). A process only reached because it
  holds a changed struct (its own module did not change) gets struct migration only.
* Fix: `use Hotcode.Versioned, vsn: N, gen_server: false` in the channel or LiveView module, with
  `upgrade/2` and `downgrade/2` taking and returning the socket
  (`%{socket | assigns: Map.put(socket.assigns, :theme, :light)}`); adopt it at `vsn: 1` first.
  Or read new assigns with a default (`Map.get(socket.assigns, :new_key, default)`). A LiveView
  `code_change/3` must return `{:ok, socket}`: `Phoenix.LiveView.Channel` matches on it, so an
  `{:error, _}` shows as a crash of the change (the deploy is still reverted). HEEx template
  changes apply on the next render.
* Cowboy: the transport process of a Cowboy websocket reports
  `{:cowboy_clear, :connection_process, 4}`; `carriers` match `{Module, :init, 1}` only, so state
  held at the transport level (UserSocket assigns, raw WebSock handlers) is not migrated on Cowboy.
  On Bandit use `config :hotcode, carriers: [Bandit.DelegatingHandler]`.

## module_registry

* Find: `:application.get_key(app, :modules)`, `Application.spec(app, :modules)`, and caches of
  "every module implementing X" in `persistent_term` or ETS built from them.
* Why: a hot deploy does not change the `.app` file (the application controller keeps the list
  read at boot, and replacing it would reset the application's env). A module added by a patch is
  not in that list, so a registry built from it misses the new module.
* Fix: build the list from `Hotcode.Loader.modules(:my_app)` (the `.app` modules plus those
  patches added, minus those they removed) and rebuild the registry in `after_deploy/1` when
  `report.new` or `report.removed` is not empty, and in `after_rollback/1` (`report.unloaded`).
  Without Hotcode running (tests), fall back to `Application.spec/2`.

## dynamic_children

* Find: `DynamicSupervisor.start_child(`, `restart: :temporary`.
* Why: `Hotcode.Swap.child/3` works for static children only. Dynamic and `:temporary` children
  can only be upgraded in place. A `:temporary` child killed by a failed migration does not come
  back.
* Fix: none needed for in-place upgrades. Do not plan changes that need a new process (a changed
  `init/1`) for these: ship them with a release.

## cross_node

* Find: `:erpc.`, `:rpc.`, `GenRpc.`, `Node.spawn`, `GenServer.call({name, node}`, `:global.`,
  `FLAME.call`, plus `Phoenix.PubSub.broadcast` payloads and job args read by other nodes.
* Why: during a roll or a spread, nodes run two releases. A new function called remotely is
  `:undef` on old nodes; a new message shape crashes old receivers.
* Fix: three releases. R1: receivers accept old and new. R2: senders switch, gated by
  `Hotcode.Cluster.applied?("r1")` and built with `--requires r1 --version r2`. R3: drop the old
  clause. `applied?/1` needs Erlang distribution; without it, gate on a capability your nodes
  advertise, or deploy readers everywhere before writers.
* At deploy time the plan reports `:cross_node_contract` (warn) for each function the patch
  removes or adds that the app's code calls on other nodes with a literal module and function
  (`:erpc`, `:rpc`, `Node.spawn`, `:gen_rpc`). Calls through variables, MFAs in config and
  message shapes are not seen.

## jobs

* Find: `use Oban.Worker`, `use Quantum`, scheduler jobs in `config/*.exs` as MFAs.
* Why: a running job executes displaced code and can block the next deploy of its module. A
  scheduled MFA that a patch removes fails with `:undef` at the next tick (the analyzer only warns,
  `:removed_exports`).
* Fix: keep job entry points stable (add new functions, remove old ones a release later). Veto
  deploys while long jobs run (`before_deploy/1`), or pause queues first.

## existing_code_change

* Find: `def code_change(`.
* Why: existing migrations already run through `:sys.change_code`. A `code_change/3` that is not
  `Hotcode.Versioned` is not checked before loading; if it fails, the deploy is undone after load.
* Fix: keep it, or port the steps to `upgrade/2` and `downgrade/2` so the pre-flight checks them.

## hotcode_in_use

* The project already uses `Hotcode.Versioned`, `Hotcode.Table`, `Hotcode.Swap` or hooks. Check
  each has a `Hotcode.Test` test and that its migration chain is complete (`mix hotcode.check`).
