# Hotcode

**Hot code upgrades for any Elixir application.** No restart, open sockets kept, process
state migrated, rollback built in, and **no standing way in for anyone who does not hold a
signing key**.

```
$ elixir ctl.exs up
up: v1 -> v2  the Counter struct in every channel gains a field (migrated in place)
  patch 1796254271: 3 changed, 0 new, 0 removed (7946 bytes)
    ~ Elixir.Pulse
    ~ Elixir.Pulse.Counter
    ~ Elixir.PulseWeb.RoomChannel
  16 process(es) will be suspended and migrated
  deployed: 16 process(es) migrated
node now on v2 (973 ms: build the patch, sign, send, apply)
```

That is real output from [`examples/pulse`](examples/pulse/README.md) (`ctl.exs up` runs the real
`mix hotcode.deploy`): 16 open Phoenix channels stayed connected through the deploy, kept their
counts, and started answering in the new reply format on the same websocket.

> **Status: experimental.** Not published to Hex, and not yet run against a production
> fleet. It has over 470 tests (about 40 of them end to end, driving real OS processes and the real mix
> tasks; dozens more run real multi-node clusters), runnable demos with an external observer, and three independent adversarial reviews. Read [Limits](#limits) first. Developed on Elixir 1.20 /
> OTP 29 and tested on eight Elixir / OTP pairs from 1.17 / 26 to 1.20 / 29 (the CI matrix, see
> [Deploying from CI](docs/guides/ci.md)). Elixir 1.17 needs `{:jason, "~> 1.4"}` in your deps.

## What a change looks like

A TCP server: one process per connection, counting the lines a client sends. This walkthrough is
a minimal sketch written for this page (not a runnable project); the real, runnable version of
the same ideas, with a checker that proves nothing broke, is [`examples/pulse`](examples/pulse/README.md).

**Step 1: the app that is already running in production.** An ordinary GenServer. It knows
nothing about Hotcode.

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0
end

defmodule TcpCounter.Session do
  use GenServer

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  @impl true
  def handle_info({:tcp, _socket, line}, state) do
    case String.trim(line) do
      "inc" ->
        state = %{state | count: state.count + 1}
        :gen_tcp.send(state.socket, "count=#{state.count}\n")
        {:noreply, state}

      "version" ->
        :gen_tcp.send(state.socket, "v1\n")
        {:noreply, state}
    end
  end
end
```

A client is connected and has counted twice:

```
$ nc 127.0.0.1 4040
inc
count=1
inc
count=2
```

**Step 2: change the code.** Version 2 remembers what it was asked. This is the whole file
after the change; the new lines are marked:

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0, history: []          # new: history
end

defmodule TcpCounter.Session do
  use GenServer

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  @impl true
  def handle_info({:tcp, _socket, line}, state) do
    case String.trim(line) do
      "inc" ->
        state = %{state | count: state.count + 1, history: [:inc | state.history]}   # new
        :gen_tcp.send(state.socket, "v2 count=#{state.count}\n")                    # new: "v2"
        {:noreply, state}

      "version" ->
        :gen_tcp.send(state.socket, "v2\n")                                         # new: "v2"
        {:noreply, state}
    end
  end
end
```

There is no `code_change/3`, no migration function and no Hotcode macro. You changed a struct.

**Step 3: deploy it.** One command compiles, asks the node what it runs, ships only what
differs, and signs it with your key:

```
$ mix hotcode.deploy https://prod.example.com:4747 --key alice.key
patch 8f2c1d0: 2 changed, 0 new, 0 removed (8185 bytes)
  ~ Elixir.TcpCounter.Session
  ~ Elixir.TcpCounter.Session.State
1 process(es) will be suspended and migrated
deployed: "migrated" => 1, "ms" => 8, "ok" => true
```

**Step 4: the client that was connected before the deploy.** Same connection, never
reconnected, count intact, now running the new code:

```
inc
v2 count=3
```

Hotcode suspended the session, loaded the new modules, rebuilt its state with `history: []`
(your socket and count untouched) and resumed it. 8 ms.

**Step 5: a change of *meaning*.** Adding a field is automatic. Reinterpreting one is not, so
you say how, one version step at a time. Say `count` now has to hold cents instead of units.
The whole file for version 3:

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0, history: []
end

defmodule TcpCounter.Session do
  use Hotcode.Versioned, vsn: 3                         # new: a GenServer with a version number

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  # new: upgrade, one clause per version step. Deploying from 1 runs migrate(1), then migrate(2)
  @impl true
  def migrate(1, state), do: state                      # v1 -> v2 only added a field: automatic
  def migrate(2, state), do: %{state | count: state.count * 100}     # v2 -> v3: units -> cents

  # new: and back, for rollback. It runs in THIS module, before the old code returns
  @impl true
  def downgrade(3, state), do: %{state | count: div(state.count, 100)}   # v3 -> v2: cents -> units
  def downgrade(2, state), do: state

  @impl true
  def handle_info({:tcp, _socket, line}, state) do
    case String.trim(line) do
      "inc" ->
        state = %{state | count: state.count + 100, history: [:inc | state.history]}   # cents
        :gen_tcp.send(state.socket, "v3 cents=#{state.count}\n")
        {:noreply, state}

      "version" ->
        :gen_tcp.send(state.socket, "v3\n")
        {:noreply, state}
    end
  end
end
```

Once the running release declares its version (the requirement below), deploying it moves every
live session from 2 to 3: a client at `count=3` is at `cents=300` and its next `inc` answers
`v3 cents=400`. The requirement: the release **being upgraded** must already declare its version. A plain GenServer (steps 1 and 2) has none, and Hotcode refuses to
guess a transition from it. Put `use Hotcode.Versioned, vsn: 1` in your next ordinary release
and every later change of meaning is a clause like the ones above.

**Step 6: take it back.** `downgrade/2` is what makes this safe. Rollback needs the same
signers as a deploy:

```
$ mix hotcode.rollback https://prod.example.com:4747 --key alice.key
```

The client's next reply comes from the previous version, with its state converted back.

## Why

Rolling restarts drop every connection and rebuild every cache. OTP's hot upgrades
(appup/relup) avoid that but are hand-written, easy to get wrong, and Mix releases do not
generate them. Hotcode replaces them with one command that ships only the beams that
changed, loads them atomically and migrates state.

It also takes seriously that **hot loading is remote code execution by design**. The library
is organised around one question: *who can make a node load code?* Answer: only people whose
private key the node was told to trust, for one specific patch, once, for this environment,
within 15 minutes. Everything else is refused, rate-limited and audited.

## What it does

| change | how it is applied, without a restart |
|---|---|
| module code | loaded atomically; processes of changed modules suspended around the switch |
| a `defstruct` gained or lost fields | migrated wherever it appears in live process state, and back on rollback |
| state changed *meaning* | `Hotcode.Versioned`: one `migrate/2` and `downgrade/2` per version |
| supervisor children added, removed or changed | applied in place; state and sockets kept where you ask |
| a process that must be replaced | `Hotcode.Swap`: its state and open sockets pass through `Hotcode.Holder` |
| a new NIF version (Rustler) | a new module beside the old one; the facade switches atomically. No restart |
| a dependency bump | shipped like your own code, classified by semver; a major bump needs the signers' explicit acceptance |
| `Application.start/2` or replacing a loaded `@on_load`/NIF | the one application (not the node) restarts in place, behind two independent opt-ins |
| the node restarts anyway | signed patches are re-verified and re-applied at boot |

Everything is undoable: a failure at any step reverts the node, and if a revert cannot
complete the node locks itself instead of carrying on in a state nobody can describe.

## Quick start

```elixir
# mix.exs: not on Hex yet, use a path or git dependency (`mix igniter.install hotcode` and
# `{:hotcode, "~> 0.1"}` in the guides are for once it is)
{:hotcode, path: "../hotcode"},
{:plug, "~> 1.20"}, {:bandit, "~> 1.12"}      # only for the HTTP endpoint
```

```
$ mix hotcode.gen_key alice          # once per person; the private key never goes on a server
```

```elixir
# config/runtime.exs: until these three are set, EVERY deploy is refused
config :hotcode,
  trusted_keys: [%{name: "alice", public: "QwsIC7hunlG7..."}],   # PUBLIC keys only
  audience: "prod",                                              # a patch for "staging" is useless here
  allowed_prefixes: ["MyApp"],                                   # modules a patch may touch
  store_dir: "/var/lib/my_app/hotcode",                          # keep patches across restarts
  server: [port: 4747, ip: {0, 0, 0, 0}, tls: [certfile: "...", keyfile: "..."]]
```

Ship one normal release, then, built with the same OTP and Elixir:

```
mix hotcode.deploy https://host:4747 --key alice.key --dry-run   # what changes, what is risky
mix hotcode.deploy https://host:4747 --key alice.key             # roll it out, node by node
mix hotcode.rollback https://host:4747 --key alice.key           # needs the same signers as a deploy
```

For a two-person rule set `threshold: 2`; each person then reviews and signs for themselves
(`mix hotcode.build` → `mix hotcode.sign` ×2 → `mix hotcode.push`). The full walkthrough is in
[Getting started](docs/guides/getting-started.md).

## See it run

```
elixir examples/pulse/demo.exs     # about 2 minutes (warm): Phoenix Channels, Ecto/Postgres, a Rust NIF, a TCP feed
elixir examples/pulse/tui.exs      # the same, as a live terminal dashboard
```

A node that needs two signatures for every deploy is moved through ten versions while an
external checker holds 16 websockets and 4 raw TCP connections open and verifies every answer:
a struct migrated in live channels, a new Rust NIF, two releases refused, a dependency bump, a
regression caught, a deploy vetoed by a hook, a supervisor child added then used, the process
behind the TCP connections replaced without closing them, a second OTP application restarted in
place, rollbacks of all of it, and a node restart that comes back on the deployed version by
itself. Every one of those is a check that can turn the verdict red. Clusters are the one
feature it does not show (the test suite runs them on real nodes, see
[Clusters](docs/guides/clusters.md)). It needs `cargo` and
PostgreSQL's command-line tools. Details in [examples/README.md](examples/README.md).

## Security in one screen

The node is **default-deny and holds no secret**, only public keys, so a compromised server
cannot mint deploys. A deploy is an Ed25519-signed envelope binding the patch's hash, the
environment, a 15-minute window, a replay counter, the exact code it replaces and whether it
may override safety checks, restart applications or accept a major version change. Beyond the signature:

* **`threshold: 2`** requires two distinct signers; **signing is informed consent**: the CLI
  shows what a signature authorizes, and refuses to sign a statement that does not match the
  code inside the envelope.
* **A module policy** keeps even a signed patch away from OTP, the standard library and
  Hotcode itself.
* **Rollback is authorized like a deploy.**
* **The HTTP endpoint** authenticates every request, including reads, before it reads a byte
  of body, using single-use challenges only that node can issue. Strangers learn nothing.
* **Brakes and trail:** a kill switch, a failure lockout that strangers cannot trigger, and an
  audit log of every attempt.
* **Persisted patches are untrusted input:** stored as signed envelopes and re-verified at boot.

**Not protected:** the Erlang distribution cookie (it already means full access), a
compromised signer's machine, a malicious patch its signers approved. Read what you sign.

→ [Security guide](docs/guides/security.md): threat model, every check in order, key
management, a deployment checklist. Reporting: [SECURITY.md](SECURITY.md).

## Documentation

| guide | read it to |
|---|---|
| [Getting started](docs/guides/getting-started.md) | install (`mix igniter.install hotcode`), configure, deploy, add a second signer |
| [How it works](docs/guides/how-it-works.md) | understand each step of a deploy and what happens when one fails |
| [Security](docs/guides/security.md) | the threat model, what is bound, key management, the checklist |
| [State migration](docs/guides/state-migration.md) | structs, `Hotcode.Versioned`, `code_change/3`, habits that make upgrades safe |
| [Restart-free replacement](docs/guides/restart-free.md) | the holder, swap, supervision changes, in-place application restart |
| [Clusters](docs/guides/clusters.md) | rolling a deploy, mixed versions, changing a message format between nodes safely |
| [Deploying from CI](docs/guides/ci.md) | a toolchain image, `--json` and exit codes, GitHub Actions, Argo, Tailscale, the key in a secret manager |
| [Credo rules](docs/guides/static-analysis.md) | `mix hotcode.check` and a Credo plugin: ten checks that find hot-deploy mistakes (`@on_load`, NIFs, closures kept in state, missing migration steps, local receive loops, compile-time env) while you write the code |
| [Operations](docs/guides/operations.md) | configuration reference, audit events, telemetry, hooks, clusters, runbook |
| [Troubleshooting](docs/guides/troubleshooting.md) | every refusal and failure, what it means, what to do |
| [Examples](examples/README.md) | runnable demos |
| [Changelog](CHANGELOG.md), [Contributing](CONTRIBUTING.md) | |

API reference: `mix docs`.

## Limits

Honest list. Read it before relying on this.

**Still needs a restart:** OTP or Elixir upgrades; anything inside Hotcode itself; *replacing* a
loaded NIF or `@on_load` module, and `Application.start/2` changes, unless the application may
be restarted in place (never for a core app, or one with dependents). A *new* NIF module needs
none. Dependency bumps cannot change an application's `.app` file or `priv/`: the node keeps
reporting the version it booted with (Hotcode tracks the deployed one), and a rolling restart
brings it onto the new `mix.lock`.

**Cannot be detected, so be aware:** funs stored in state, ETS or `persistent_term` that
point at replaced code go `badfun` after the second deploy that replaces their module (Hotcode
keeps one displaced version until the next deploy); plain ETS tables are not migrated (a
`Hotcode.Table` is, see [state migration](docs/guides/state-migration.md)); a plain `spawn` loop never leaves the code
it started on; messages between nodes must be compatible across two versions during a rollout.

**Implementation limits:**

* Only `gen_server`, `gen_statem` and supervisors started with `proc_lib` are migrated.
  `Agent` and `Task` are skipped on purpose.
* Rollback needs the old binary, which the VM does not keep; if it cannot be proven to be what
  is loaded, the deploy is blocked.
* In-place application restart keeps statically supervised `gen_*` workers with safe state.
  Anything else (plain processes, `Agent`/`Task` children, listening sockets, `:ssl`
  connections) is lost and reported. A restarted worker runs on the state its own `init/1`
  built for a moment (from the new `start/2` to the restore) before its old state is put back;
  a call answered in that moment is answered from fresh state ([what to do about
  it](docs/guides/restart-free.md#between-start-and-restore)).
* If the old code cannot be put back after a failed migration, the processes not yet migrated
  are killed so their supervisors restart them clean. Rare and loud, but not graceful, and
  many kills in one supervisor can exceed its restart intensity.
* **Demonstrated end to end** (`examples/pulse`: Phoenix Channels, Postgres, a Rust NIF, a
  dependency bump, hooks, supervision changes, a swap, an in-place application restart and a
  node restart, watched by an external checker) but not part of `mix test`: that demo.
  LiveView and Bandit WebSocket handlers were demonstrated by an earlier example that is now in
  the git history only. The in-process suite and the end-to-end and cluster tests cover the
  mechanisms; the demo covers the combination.
* **`allow_app_restart` should stay empty until you have tried an in-place restart against
  your real application tree.** It is the one mechanism here that interrupts running code. It
  has been tested with purpose-built applications (`examples/pulse` restarts one inside a live
  Phoenix node), never by restarting Bandit or Phoenix themselves. A new NIF module does not
  need it.

## Verification

`mix test` runs over 470 tests plus doctests (`--exclude e2e` skips the roughly 40 end-to-end
ones, a few minutes of setup), including connections surviving a deploy with no lost
or duplicated bytes, migration chains, failed migrations, supervision changes, a live TCP
connection surviving an application restart, two applications where the second fails to start,
signed rollouts across real `:peer` nodes, HTTP and TLS, and a security suite covering forged,
replayed, expired, mis-audienced and under-signed envelopes, policy, lockout and hostile input.
The end-to-end tests start a real node with `mix run`, deploy a bumped dependency with the
real `mix hotcode.*` tasks over HTTP while a TCP client stays connected, and cover strangers'
keys, a two-signer threshold and a patch surviving a node restart.

Three independent adversarial reviews (two by Opus), and later a multi-agent Opus review of the CI, Credo, ETS and cluster additions, found real problems, including blind
co-signing, memory exhaustion by anonymous clients, a rolled-back patch returning from the
store, and bugs *introduced by the fixes themselves*. All were fixed, and each fix has a
regression test that was checked to fail without it. None of the reviews found a way to run
code without a trusted key. That is evidence, not a guarantee; see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE).
