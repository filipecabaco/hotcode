# State migration

Replacing a module's code is the easy half of a hot upgrade. The hard half is that
processes already running it hold **state shaped by the old code**. This guide covers the
three levels at which Hotcode deals with that, from "do nothing" to "write the migration
yourself", and when to use each.

| level | you write | handles |
|---|---|---|
| 1. automatic struct migration | nothing | a `defstruct` gained or lost fields |
| 2. `Hotcode.Versioned` | one function per version step | state that changed *meaning* |
| 3. `code_change/3` | the callback by hand | anything, and anything `Versioned` does not fit |

Use the lowest level that is enough.

## Level 1: structs migrate by themselves

If your GenServer keeps its state in structs, adding or removing a field needs no code at
all. A real example (`examples/tcp_counter`):

```elixir
# v1
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0
end

# v2: one new field
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0, history: []
end
```

Deploying v2 rebuilds every live `%State{}` in every affected process with the new field
set. Fields that still exist keep their values, new fields get the struct's defaults,
removed fields are dropped. It walks the whole state (nested maps, lists, tuples, structs
inside structs), and the same function runs *backwards* on rollback.

`Hotcode.StructMigrator` is pure map manipulation:

```elixir
iex> old = %{__struct__: Acct, balance: 10, legacy: :x}
iex> defaults = %{__struct__: Acct, balance: 0, currency: "EUR"}
iex> Hotcode.StructMigrator.migrate(%{acct: old}, %{Acct => defaults})
%{acct: %{__struct__: Acct, balance: 10, currency: "EUR"}}
```

**What it does not do:** it cannot reach into ETS, `:persistent_term` or the process
dictionary, and it cannot guess the *meaning* of a changed field. If `balance` used to hold
euros and now holds cents, that is level 2.

**Which processes:**

* those whose callback module changed;
* when a struct changes shape, **any process running code under `allowed_prefixes` that holds
  it in its state**, even though its own module did not change. A LiveView is the typical case:
  it runs `Phoenix.LiveView.Channel` but reports `{MyAppWeb.PageLive, :mount, 3}`, holds your
  structs in its assigns, and is found by inspecting its state. Nothing is suspended unless the
  state really holds the struct, so processes that call each other are not frozen together;
* processes of modules you list in `config :hotcode, carriers: [...]`: for code **outside**
  `allowed_prefixes` that holds your structs, for example Bandit.DelegatingHandler holding a
  WebSocket handler's state.

## Level 2: `Hotcode.Versioned`

When state changes meaning rather than shape, say so, one version step at a time:

```elixir
defmodule Cart do
  use Hotcode.Versioned, vsn: 3

  # upgrade: vN -> vN+1
  def migrate(1, s), do: %{items: Enum.map(s.items, &{&1, 0}), total: 0}   # names become {name, cents}
  def migrate(2, s), do: Map.put(s, :currency, "EUR")

  # downgrade: vN -> vN-1, needed for rollback
  def downgrade(3, s), do: Map.delete(s, :currency)
  def downgrade(2, s), do: %{items: Enum.map(s.items, &elem(&1, 0))}
end
```

`code_change/3` is generated. Deploying v1 → v3 runs `migrate(1)` then `migrate(2)`.
Rolling back v3 → v1 runs `downgrade(3)` then `downgrade(2)`. The runnable version is
`elixir examples/in_vm_upgrade.exs`.

Rules the macro enforces:

* **A missing step is an error.** If `migrate(2, _)` does not exist and a process is at v2,
  the deploy aborts and everything is undone, instead of running new code on a state it does
  not understand.
* **A step that raises is an error**, reported as `{:step_failed, :migrate, 2, message}`.
* **Only forward jumps and explicit downgrades.** Deploying an older version over a newer one
  by plain deploy is refused; use rollback.

### Why `downgrade` lives in the *newer* module

On rollback the processes hold new-shaped state while the new code is still loaded. Only the
new code knows how to reshape its own state back. So Hotcode downgrades first, *then* reloads
the old code. A `downgrade` also cannot invent information the old shape has no room for:
in the example above, rolling back drops the prices. A downgrade can only keep what the old
shape can hold, so be deliberate about what you promise.

## Level 3: write `code_change/3`

For anything else, use the standard OTP callback. Hotcode calls it through
`:sys.change_code/4`, in the process, while it is suspended:

```elixir
def code_change(old_vsn, state, _extra) do
  {:ok, transform(old_vsn, state)}
end
```

`old_vsn` is the module's `@vsn` (an integer if you set one, otherwise a list with the
module's MD5). On rollback it is `{:down, vsn}` where `vsn` is the version being returned to.
Struct migration has already run by the time `code_change/3` is called, so it sees structs in
the new shape.

## Habits that make upgrades safe

* **Expand, then contract.** Release N adds the new field and reads both shapes; release N+1
  removes the old. Any two adjacent versions then stay compatible, which matters for
  rollbacks and for messages sent between nodes during a rollout.
* **Keep messages compatible across two versions.** Hotcode migrates *state*; it cannot
  rewrite messages already in flight or arriving from nodes still on the old version.
* **Do not store anonymous functions in state, ETS or timers.** A fun is bound to the module
  version that created it and goes stale after the next reload. Store `{module, function,
  args}` or an exported capture (`&Mod.fun/1`). Hotcode reports funs that keep old code alive
  as *lingering*.
* **Test your migrations.** A `migrate/2` is a pure function. Test each step and the chain,
  including `downgrade`, with ordinary unit tests or property tests.

## What is not migrated

* ETS tables, `:persistent_term`, the process dictionary.
* State of processes that are not `gen_server`, `gen_statem` or supervisors started through
  `proc_lib`. A plain `spawn` loop never leaves the code version it started in; it shows up as
  *lingering* and blocks the next deploy until it exits.
* `Agent` and `Task` processes, which overwrite their initial call with the user's function
  and are skipped on purpose.

## Hooks for what only you know

`Hotcode.Hook` lets your application run its own steps (reload configuration, warm a cache,
refuse a deploy while a billing run is active). See the
[operations guide](operations.md#hooks).
