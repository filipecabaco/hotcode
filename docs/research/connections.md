# Holding connections while deploying a new version (Elixir/Erlang)

Research done before Hotcode was built. Its recommendation is not a description of what Hotcode does.

Legend: **[V]** verified from a fetched source (URL in Sources); **[I]** inference or general knowledge, not verified here.

## Comparison

| Strategy | Keeps TCP/WS open across deploy? | DB connections | Complexity | Main limits |
|---|---|---|---|---|
| 1. Hot code load, same BEAM | Yes, sockets never leave the VM | Untouched | High (tooling, state migration) | Only changed modules; supervision-tree/dep/ERTS changes need a restart; 2 code versions max; stuck processes killed on purge |
| 2. Listener handoff between OS processes (SO_REUSEPORT, fd, systemd) | No for already-open connections; only the *listening* socket moves | New process opens its own pool | Medium | Accepted connections stay bound to the old OS process, which must live until they finish |
| 3. Graceful drain + client reconnect/resume | No, connections are closed or told to reconnect, but user impact is small | New pool per node | Low | Needs idempotent clients, backoff, resumable state; thundering herd |
| 4. Cluster node-to-node handoff (Horde, :pg, etc.) | No, a socket cannot move between nodes; only *state* moves | Per node | Medium-high | Socket owner dies with its node; state handoff only helps reconnect |

A socket cannot survive a VM restart **[V/I]**: the socket is closed when its owner process ends (Thousand Island docs say so for handlers), and the VM owns the fd; an OS process exit closes its fds. Only fd inheritance by a *different still-running OS process* (strategy 2) keeps a listening fd alive.

## 1. True hot code load (same BEAM)

- **Mechanics [V]**: code is replaced per module. Fully qualified calls (`Mod:fun()`) always hit current code; a process in a loop on old code stays on old code until it makes one. Loading a new version makes the previous one "old"; both run concurrently. Loading a *third* version purges old code and **terminates processes still lingering in it**.
- **Socket ownership [V]**: Thousand Island runs one handler process per connection and the socket closes when that process ends. Handlers trap exits. So as long as the handler process survives, the connection survives; module reload does not touch the process or its socket.
- **Handler picking up new code [V/I]**: a GenServer handler's loop calls `:gen_server.loop` fully qualified each iteration, so it hops to new callback code on the next message. `code_change/3` is only invoked by the release handler / `:sys.change_code` after `:sys.suspend` **[I from OTP design principles; FlyDeploy post confirms suspend -> code_change -> resume flow]**. Without it, state shape must stay compatible.
- **Acceptors/listener [I]**: acceptors are long-lived loops; they pick up new code on their next fully qualified call. Listener sockets are unaffected.
- **Phoenix [V partial]**: FlyDeploy (hot upgrades) reports keeping websocket connections and processes alive, suspending changed processes, running `code_change`, and for LiveView sending messages so affected LiveViews re-render without state reset. Limits stated: changes to dependencies, supervision tree structure, or Elixir version require a regular deploy. After a cold restart the upgraded beams are lost unless `FlyDeploy.startup_reapply_current/1` is called in `Application.start/2`.
- **mix release [V via forum summary]**: `mix release` does not generate appups/relups; the community must hand-write them or use tooling like FlyDeploy. Forum consensus: hot upgrades are fragile and overkill for most apps; rolling deploys with draining are mainstream.
- **DB layer [V partial]**: `DBConnection.Connection` is a `:gen_statem` with `format_status` but **no `code_change`**; it opens the adapter connection inside its own process and stores adapter state as opaque state, closing it in `terminate/3`. So reloading Postgrex/DBConnection modules keeps the process and socket alive as long as the state shape is compatible (typically true for a patch change, not guaranteed across versions). **[I]** Dependency upgrades are the risky case; avoid hot-upgrading deps with state changes.

## 2. Listener socket handoff across OS processes

- **SO_REUSEPORT [V]**: `{reuseport, true}` / `{reuseport_lb, true}` were added to `inet`/`gen_tcp` in OTP 26.0. On Linux both map to SO_REUSEPORT; other OSes differ. There were bugs when `inet_backend` is `socket` (issue #7764, options rejected; PR #11968 says options were silently dropped before OTP 29). Default inet backend is fine. Windows needs `reuseaddr` too.
- **Pattern [I]**: old and new OS processes both listen on the same port; the kernel splits new connections; old stops accepting (Ranch `suspend_listener`, Thousand Island `suspend/1`) and drains. Caveat: with reuseport, in-flight not-yet-accepted connections in the old listener's queue can be reset when it closes.
- **fd passing [V partial]**: `gen_tcp:listen` accepts `{fd, Fd}` for a socket created outside gen_tcp. systemd socket activation or Einhorn-style parents hold the listening fd across restarts **[I]**, so the listen queue is never dropped. Established connections still die with the process that owns them.
- **Bandit/Thousand Island [I]**: pass `thousand_island_options: [transport_options: [...]]` to supply `reuseport` or `fd`; not verified here.

## 3. Graceful drain and reconnect

- **Ranch [V]**: `stop_listener` kills all connection processes. `suspend_listener` closes the listening socket and keeps existing connections. Recommended drain: `ranch:suspend_listener(Ref)`, `ranch:wait_for_connections(Ref, '==', 0)`, `ranch:stop_listener(Ref)`; do it in `prep_stop/1`. Suspend all listeners before waiting.
- **Thousand Island / Bandit [V]**: `shutdown_timeout` default 15 000 ms ("how long to wait for existing client connections to complete before forcibly shutting those connections down"; also `:infinity`/`:brutal_kill`). `stop/2` closes the listener then waits for connections. `suspend/1` leaves existing connections running. Handlers trap exit and `handle_shutdown/2` runs with the socket still open.
- **Phoenix drainer [V]**: during shutdown, `Phoenix.Endpoint.Drainer` notifies channel and LiveView clients to reconnect, in batches. Defaults: `batch_size` 10 000, `batch_interval` 2 000 ms, `shutdown` 30 000 ms. It does not close connections itself. The 150k-connection example fits 15 batches in 30 s.
- **Client side [I]**: exponential backoff with jitter, resume tokens/last-event ids, idempotent replays. Phoenix JS client and LiveView already reconnect and rejoin; LiveView remounts and loses assigns unless state is persisted.
- Rolling deploys need old and new versions running together **[I]**, hence schema changes must be backward compatible. An article summary notes SIGKILL on the old node drops all sockets at once, which is why draining matters.

## 4. Cluster node-to-node handoff

- **[I, not verified in this pass]** Horde (distributed supervisor/registry) restarts processes on another node when one leaves and supports state handoff through `handoff` options/CRDT; `:pg` and `:global` provide discovery. libcluster only forms the cluster. None can move a socket: an fd belongs to one OS process. So the connection-owning process cannot migrate; the client must reconnect to a new node, and the new process rehydrates state from handoff, ETS replication, or the database.
- Useful for session resumption: keep session state in a replicated or external store keyed by a resume token.

## gen_tcp controlling_process [V]

`controlling_process(Socket, Pid)` makes Pid the recipient of the socket's messages; only the current owner may call it (`{error, not_owner}`); Pid must be a local pid; in active mode queued messages are moved to the new owner, though races are possible if other processes touch the socket during transfer. Ranch and Thousand Island use this to hand an accepted socket from acceptor to handler. **[I]** The docs fetched don't state what happens when the owner dies; Thousand Island docs and OTP behaviour: the socket is closed. This is also why a restart of the owner (not just a reload) drops the connection.

## Recommendation

Simplest approach that keeps connections open: **hot code upgrade of the running BEAM for code-only changes** (e.g. FlyDeploy-style: load changed modules, suspend/`code_change`/resume, no supervision-tree change), with **drain + client reconnect as the fallback** for anything else (deps, supervision tree, ERTS, schema). Every pipeline needs the fallback, so build it first: Ranch/Thousand Island `suspend`, Phoenix `drainer`, client backoff, resumable state; add hot loading only where connection state is expensive to rebuild.

Limits: processes still on old code after a second reload are killed on the third load **[V]**; state shape changes need `code_change` **[V/I]**; hot upgrades are hard to test and do not survive VM restart unless re-applied **[V]**; no technique keeps a socket open across a VM or node restart.

## Sources

- Erlang code loading: https://www.erlang.org/doc/system/code_loading.html
- gen_tcp: https://www.erlang.org/doc/apps/kernel/gen_tcp.html
- inet options / OTP 26 reuseport: https://www.erlang.org/doc/apps/kernel/inet.html, https://beta.erlang.org/patches/otp-26.0, https://github.com/erlang/otp/issues/7764, https://github.com/erlang/otp/pull/11968
- Thousand Island handler: https://raw.githubusercontent.com/mtrudel/thousand_island/main/lib/thousand_island/handler.ex
- Thousand Island API: https://thousand-island.hexdocs.pm/ThousandIsland.html
- Ranch listeners: https://ninenines.eu/docs/en/ranch/2.1/guide/listeners/; connection draining: https://ninenines.eu/docs/en/ranch/2.2/guide/connection_draining/; issue: https://github.com/ninenines/ranch/issues/83
- Phoenix.Endpoint drainer: https://phoenix.hexdocs.pm/Phoenix.Endpoint.html
- FlyDeploy: https://community.fly.io/t/hot-code-upgrades-for-elixir-and-phoenix-apps/26389
- Forum: https://elixirforum.com/t/where-can-one-learn-about-zero-downtime-deployment-strategies-with-elixir-and-phoenix/58714, https://elixirforum.com/t/what-is-the-current-approach-to-doing-hot-code-reloading/65109
- DBConnection source: https://github.com/elixir-ecto/db_connection/blob/master/lib/db_connection/connection.ex

Note: Several fetches were summarised by an intermediary model, and the Ranch/Thousand Island fetch summaries disagreed slightly with docs in one spot (handle_shutdown reason). Horde and Bandit specifics were not fetched and are marked [I].
