# Examples

Five runnable examples (plus one in `ten_versions/`), smallest first. Each one runs the real library, not a mock, and
prints what it is doing. Run them from the repository root.

| example | shows | run | time |
|---|---|---|---|
| `in_vm_upgrade.exs` | the whole API in one VM: signed deploy, `Hotcode.Versioned` migration, a version-chain jump, signed rollback, refusals, the audit trail | `elixir examples/in_vm_upgrade.exs` | ~3 s |
| `socket_handoff.exs` | the holder: replace a process without closing its TCP connection or losing state, under load, and a refusal of an unsafe state | `elixir examples/socket_handoff.exs` | ~2 s |
| `tcp_counter/` | the real workflow with the real mix tasks, against a real node over HTTP | `elixir examples/tcp_counter/demo.exs` | ~10 s (about a minute the first time, for dependencies) |

All three need `elixir` on the `PATH`. The scripts use `Mix.install`, so the first run
compiles Hotcode into a cache; later runs start immediately. `tcp_counter` also needs `mix`
and network access for `mix deps.get`, and the ports 4040 and 4750 to be free.

## `in_vm_upgrade.exs`: one process, three versions

A `Cart` GenServer is started on version 1 as if from a release. The script then:

1. configures a node that trusts exactly one key;
2. builds a patch with `Hotcode.Patch` against what the node reports (what `mix hotcode.build`
   does), signs it and deploys it with `Hotcode.Loader.deploy_binary/2`;
3. shows the *same pid* now running v2, with its state reshaped: items went from names to
   `{name, cents}`, a change of meaning that `c:Hotcode.Versioned.migrate/2` handles;
4. performs a signed rollback, which migrates the state back;
5. deploys v3 directly, running `migrate(1)` then `migrate(2)`;
6. shows an unsigned patch and a patch signed by a stranger being refused;
7. prints the audit log.

Read it first if you want to see the building blocks the mix tasks are made of.

## `socket_handoff.exs`: replacing a process, keeping its connection

A supervised worker owns a live client socket. The script replaces it with
`Hotcode.Swap.child/3`:

* the client keeps talking on the same socket and the counter carries over;
* a second swap happens while 300 lines are pipelined at the connection: all 300 replies come
  back, none lost, none repeated, in order;
* a worker whose state points at a linked helper process is **refused**, and the script shows
  nothing was touched.

## `tcp_counter`: the real thing

A small TCP server: one `Session` GenServer per connection, counting `inc` commands.

```
examples/tcp_counter/
  lib/tcp_counter/session.ex        version 1 (an ordinary GenServer, no Hotcode macros)
  versions/v2/session.ex            version 2: one new field in the state struct
  config/runtime.exs                the node trusts a public key and allows only TcpCounter.*
  demo.exs                          drives everything below
```

`demo.exs` runs the workflow you would run in production:

1. copies the project twice, into a **node** directory (what runs in production) and a **dev**
   directory (your checkout), with separate `_build`s. This matters: deploying from the
   directory the node runs from would be refused, because the code on disk would no longer be
   what is loaded;
2. generates a signing key with `mix hotcode.gen_key`; the node is told only the *public* half;
3. starts the node and connects a TCP client, which sends `inc` twice;
4. shows that a stranger gets `401` and learns nothing;
5. applies version 2 and runs `mix hotcode.deploy` over HTTP. The patch contains two modules
   and is 8 KB;
6. shows the **same connection**, never reconnected, now reporting `v2` with the count intact:
   the new struct field was added to the live state without a line of migration code;
7. runs `mix hotcode.rollback` and shows `v1` again;
8. prints the node's audit log, with the signer's name.

Pass `--keep` to keep the working directories and look around.

### Try it by hand

```
cd examples/tcp_counter
export HOTCODE_PATH=$(cd ../.. && pwd)
mix deps.get
mix hotcode.gen_key alice --dir /tmp/keys

# the node
DEMO_PUBKEY=$(cat /tmp/keys/alice.pub) DEMO_STORE=/tmp/store mix run --no-halt

# in another terminal: talk to it
nc 127.0.0.1 4040          # type: inc, inc, get, version

# in a third, from a COPY of the project with versions/v2/session.ex in place of
# lib/tcp_counter/session.ex (see the note above about separate build directories):
mix hotcode.deploy http://127.0.0.1:4750 --key /tmp/keys/alice.key --dry-run
mix hotcode.deploy http://127.0.0.1:4750 --key /tmp/keys/alice.key
```

## `ten_versions`: ten versions, watched from the outside

The strongest demonstration: one application goes through **ten versions and a rollback**
while an **external observer**, a separate OS process that knows nothing about Hotcode,
holds a single TCP connection open the whole time.

```
elixir examples/ten_versions/demo.exs          # about 30 s; --keep keeps the working directories
```

The observer sends `inc` every 20 ms on its one long-lived connection and opens a fresh
connection every 100 ms. Each version changes a different kind of thing:

| v | change | mechanism |
|---|---|---|
| 1 | baseline | |
| 2 | the state struct gains a field | automatic struct migration |
| 3 | a new command and reply format | code only |
| 4 | the count's *meaning* changes (cents) | `Hotcode.Versioned` migration |
| 5 | a new module appears | a patch that adds a module |
| 6 | that module is removed | a patch that removes one |
| 7 | the supervisor gains a child (`Ticker`) | tree reconciled in place |
| 8 | sessions start using the Ticker | code that uses what v7 added |
| 9 | the Ticker's child spec changes | swapped, its count kept (`retain_state`) |
| 10 | a field dropped, a field added | automatic, plus `migrate(9, _)` |
| | a signed rollback of v10 | downgrade |

At the end the recording is checked against what an outside client can verify: the
connection was opened once and never dropped; every `inc` was applied exactly once (the count
rose by 1 per reply, 950 replies, 0 gaps); `cents == 100 x count` on every reply that carries
it; versions went `1 -> ... -> 10 -> 9`; the tick count never went backwards; old connections
report `born=unknown` and new ones `born=v10`; and no reply took longer than 100 ms (the
worst in a real run was 1.6 ms).

**The observer found two real problems while this example was being built**, and both are now
rules in the docs:

1. *Do not ship code that depends on something the same deploy creates.* A first version added
   the `Ticker` child and the session code that calls it in one deploy. Children are started
   after processes resume, so for a moment sessions called a process that did not exist yet,
   crashed, and dropped the connection. The fix is the one the example now follows: add the
   child (v7), *then* use it (v8).
2. *Callers of a process that may be swapped must tolerate a gap.* When the Ticker's child spec
   changed (v9) it was swapped, and for a few milliseconds its registered name did not exist,
   so a plain `GenServer.call` exited and dropped the session. `TenVersions.Ticker.count/1` now
   retries briefly. See [Restart-free replacement](../docs/guides/restart-free.md#when-others-call-the-process-you-swap).

The same build also found a library gap: a module that an earlier patch *added* was not
attributed to its application on the node, so a later patch could not remove it (v6 reported
`0 removed`). Patches now carry the owner of every module they ship; the node remembers it.

## `live_edge`: Phoenix LiveView, Ecto/Postgres and Rust NIFs, a failed release, a dependency bump, a regression, heavy rollbacks

The most complete demonstration, and the closest to a real application. A node runs a
**Phoenix endpoint serving LiveView**, a TCP server and an **Ecto pool on Postgres**, with a hub
pushing to every connection and a **Rustler NIF** computing a checksum for each request. An
external observer keeps **12 TCP connections and 12 real LiveView sessions** open for the whole
run, sending requests continuously and *verifying every reply itself*: the count must rise by
one, the Rust checksum is recomputed independently, and the hub's push sequence must not skip.
The observer speaks the real LiveView protocol: it fetches the page, reads the CSRF, session
and static tokens, opens the websocket with the cookie, joins the channel with `phx_join`, sends
`event` messages, answers the heartbeat and reads pushes out of diffs.

```
elixir examples/live_edge/demo.exs [--keep]     # about 4 minutes the first time (deps, Rust)
```

Needs `cargo`, PostgreSQL's `initdb`/`pg_ctl`/`psql`/`createdb`, `mix`, network, and ports
4042, 4043 and 4752. It starts **its own throwaway Postgres cluster** on a free port and removes
it afterwards; it never touches an existing database.

| step | what is deployed | what it shows |
|---|---|---|
| v2 | a struct shared by TCP sessions and LiveViews gains a field | migrated in TCP processes **and inside the LiveView processes**, which are found by inspecting their state |
| v3 | a **new Rust NIF module** (`Native.Nif.V2`) beside the old one, a new Postgres column | no restart, no socket touched. The column was added *before* the deploy (expand), by `mix ecto.migrate` |
| v4 | a **bad release**: a migration that fails on some live sessions | refused and undone automatically; no client ever sees it |
| v5 | the fixed release | deploys |
| v6 | a **dependency bump**: `phoenix_live_view` 1.2.12 -> 1.2.15, `jason` 1.4.3 -> 1.4.4 | 14 modules, semver-classified as patch bumps, loaded under open LiveViews |
| v7 | a **big regression**: a buggy Rust NIF (wrong checksums), a counting bug, a broken hub, reshaped state | the observer sees it plainly from outside on both transports: ~3,000 bad replies |
| rollback 1 | undo v7 | state downgraded, the buggy NIF module unloaded, the facade back on the good one |
| rollback 2 | undo v6 | **the dependency bump is undone**: LiveView and Jason go back down |
| rollback 3 | undo v5 | the state shape returns to v3's |

The analysis demands **zero anomalies in every window except v7's**. In a recorded run: 24
connections opened once each and never dropped, 0 connection errors, 14,505 replies and 7,450
pushes checked with no anomaly outside the regression window, the NIF version went
`1 -> 2 -> 3 -> 2`, the native app's call counter went `0 -> 18682` and never backwards (it was
never restarted), **the 10 Postgres backends opened at the start were still the same 10 at the
end**, and the table held exactly one row per request the observer saw (18,728 and 18,728).

The code that matters, from the example. The facade, which is the only thing a deploy changes
to switch NIFs (v1 calls `V1`; v3 ships `V2` and this one line changes):

```elixir
defmodule Native do
  @nif Native.Nif.V2          # was Native.Nif.V1

  def hash(binary), do: (Native.Stats.record(); @nif.checksum(binary))
  def version, do: @nif.version()
end
```

The new NIF module, with its Rust library embedded in the beam so the patch carries it:

```elixir
defmodule Native.Nif.V2 do
  @on_load :load_nif
  @so_path Path.expand("../../priv/nif_v2.so", __DIR__)
  @external_resource @so_path
  @so File.read!(@so_path)

  def load_nif do                                   # a fresh file every time
    base = Path.join(System.tmp_dir!(), "edge_nif_v2_#{System.os_time(:microsecond)}")
    File.write!(base <> ".so", @so)
    :erlang.load_nif(String.to_charlist(base), 0)
  end

  def checksum(_binary), do: :erlang.nif_error(:nif_not_loaded)
  def version, do: :erlang.nif_error(:nif_not_loaded)
end
```

```rust
// native/crates/v2/src/lib.rs
#[rustler::nif]
fn checksum(data: rustler::Binary) -> u32 {
    data.as_slice().iter().fold(0x811c9dc5, |h, b| (h ^ *b as u32).wrapping_mul(0x01000193))
}
rustler::init!("Elixir.Native.Nif.V2");
```

A LiveView holding the shared struct in its assigns, which Hotcode reshapes on every deploy
without any configuration:

```elixir
def handle_event("inc", _params, socket) do
  {counter, reply} = Edge.Counter.bump(socket.assigns.counter, inspect(self()))
  {:reply, reply, assign(socket, counter: counter)}      # reply arrives in the diff under "r"
end
```

And the node's configuration, which is all the demo needs:

```elixir
config :hotcode,
  trusted_keys: [%{name: "alice", public: public_key}],
  audience: "demo",
  allowed_prefixes: ["Edge", "EdgeWeb", "Native", "Phoenix.LiveView", "Jason"],
  store_dir: store, server: [port: 4752]
```

How the pieces fit together:

* **A Rustler NIF cannot be upgraded in place**, so a new version ships as a **new module**
  (`Native.Nif.V2`, crate in `native/crates/v2`) and the deploy changes only the `Native` facade
  that callers use. Hotcode loads the new module first, then switches the facade atomically; a
  rollback restores the facade and unloads the module. No application restarts. See
  [NIFs](../docs/guides/restart-free.md#nifs-ship-a-new-module-beside-the-old-one).
* **The library travels in the patch.** Each NIF module embeds its shared library in its beam and
  writes it to a fresh temporary file on load. The demo builds each crate with cargo **once**
  (cached by the hash of its source) and puts the same library in the node's and the dev
  checkout's tree: linking is not reproducible, so separate builds would make every deploy look
  like a NIF change.
* **LiveViews need no configuration.** A LiveView process holds your structs in its assigns and
  runs your code, so Hotcode finds it by looking at its state whenever a struct changes.
  `carriers` is only for code *outside* `allowed_prefixes` (Bandit's WebSocket handlers, say).
* **Postgres is untouched by design.** The Ecto pool lives in a supervisor no deploy changes.
  Schema changes follow *expand, then contract*: v3's migration only adds a nullable column and
  runs before the deploy, so the old code keeps working and a rollback leaves the column in
  place. A deploy ships beams, never migrations.
* **The dependency bump** is an ordinary deploy: `mix deps.update`, `mix hotcode.deploy`. The
  node lists `Phoenix.LiveView` and `Jason` in `allowed_prefixes` and the patch carries the
  semver classification of each bump (see
  [dependency bumps](../docs/guides/operations.md#dependency-bumps)).

**What this example found while it was being built** (all fixed, with regression tests):

1. **A struct that changes inside a process the patch does not touch** (a LiveView, a session
   holding a dependency's struct) was not migrated, and the process crashed on its next event.
   Hotcode now reaches any process running code under `allowed_prefixes` that holds a changed
   struct, found by inspecting state rather than by suspending everything. A first version that
   suspended every such process deadlocked two processes that call each other.
2. **LiveView processes report `{MyView, :mount, 3}` as their initial call**, not
   `{Phoenix.LiveView.Channel, :init, 1}`, so listing `Phoenix.LiveView.Channel` in `carriers`
   matched nothing.
3. **`allowed_prefixes: ["Edge"]` does not match `EdgeWeb`**: prefixes match whole module
   segments. (The observer found this the hard way: every LiveView crashed on the first deploy.)
4. **A supervisor of short-lived sessions took itself down** when its children were restarted
   after a normal exit: connection processes must be `restart: :temporary`.

## Tests double as examples

`test/` contains scenarios that go further than these demos: two nodes rolled with a failing
health check, applications restarted in place with a live socket, two applications where the
second fails to start, a rolled-back patch trying to return from the store, and hostile
envelopes. Their fixtures live in `test/fixtures/`.
