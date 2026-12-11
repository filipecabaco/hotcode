# Conversion templates

Before and after code for each conversion. Ship every conversion that changes how a process is
built (a new owner process, a new supervisor module) as a **normal release** first, before any hot
deploy that relies on it. Adopting `use Hotcode.Versioned, vsn: 1` can itself be a hot deploy.

## Choose the level for a state change

| state change | what to write |
|---|---|
| a struct gains or loses a field | nothing: struct migration fills defaults and drops removed fields |
| a field changes meaning, or a plain map gains a key | `Hotcode.Versioned` with one `upgrade/2` and one `downgrade/2` per step |
| anything `Versioned` does not fit (gen_statem, hosted state) | a hand-written `code_change` |
| code changes, state does not | nothing (same `vsn`, no step) |

## `use Hotcode.Versioned`

Before:

```elixir
defmodule MyApp.Cart do
  use GenServer

  def init(_), do: {:ok, %{items: []}}
  # ...
end
```

After (can be a hot deploy: the running state is taken as version 1 and kept as it is):

```elixir
defmodule MyApp.Cart do
  use Hotcode.Versioned, vsn: 1      # replaces `use GenServer`; it calls `use GenServer` itself

  def init(_), do: {:ok, %{items: []}}
  # ...
end
```

Start at `vsn: 1` and keep the state shape in that release. A hot deploy that turns a running
module without `Hotcode.Versioned` straight into `vsn: 2` or higher is refused before loading with
`{:unsupported_transition, old, new}` (the old version is the compiler's MD5, so no step can be
chosen). Rolling `vsn: 1` back to the unversioned release leaves the state alone.

Later release, when the state changes meaning:

```elixir
defmodule MyApp.Cart do
  use Hotcode.Versioned, vsn: 3

  # upgrade(k, state) takes the state from vk to vk+1
  def upgrade(1, s), do: %{items: Enum.map(s.items, &{&1, 0}), total: 0}
  def upgrade(2, s), do: Map.put(s, :currency, "EUR")

  # downgrade(k, state) takes the state from vk back to vk-1; it lives in the NEWER module
  def downgrade(3, s), do: Map.delete(s, :currency)
  def downgrade(2, s), do: %{items: Enum.map(s.items, &elem(&1, 0))}
end
```

Numbering rules:

* `vsn: N` is the version of the state this code writes. Bump it only when the state changes.
* Deploying v1 to v3 runs `upgrade(1)` then `upgrade(2)`. Rolling back v3 to v1 runs
  `downgrade(3)` then `downgrade(2)`.
* Keep every old step. A node still on v1 needs `upgrade(1, _)`.
* A missing step refuses the deploy (`{:no_step, :upgrade, 2}`), and so does a missing downgrade
  (`{:cannot_roll_back, {:no_step, :downgrade, 3}}`), before anything is loaded.
* Steps must be pure functions of the state: the loader runs the chain once more on a copy and
  throws the result away. No process calls, no ETS writes, no `send`.
* A downgrade can only keep what the old shape can hold. Say what it drops.

GenServer options go through `use Hotcode.Versioned`:

```elixir
use Hotcode.Versioned, vsn: 2, restart: :temporary, shutdown: 10_000
```

A Phoenix channel or LiveView (its process runs Phoenix's server, which forwards `code_change/3`
with the socket as the state):

```elixir
defmodule MyAppWeb.RoomChannel do
  use MyAppWeb, :channel
  use Hotcode.Versioned, vsn: 2, gen_server: false

  def upgrade(1, socket), do: %{socket | assigns: Map.put(socket.assigns, :history, [])}
  def downgrade(2, socket), do: %{socket | assigns: Map.delete(socket.assigns, :history)}
end
```

A module that must keep its own `use GenServer` and `code_change/3`:

```elixir
defmodule MyApp.Session do
  use GenServer, restart: :temporary
  @behaviour Hotcode.Versioned
  @vsn 2

  @impl GenServer
  def code_change(old, state, extra),
    do: Hotcode.Versioned.code_change(__MODULE__, 2, old, state, extra)

  def upgrade(1, s), do: Map.put(s, :seen, 0)
  def downgrade(2, s), do: Map.delete(s, :seen)
end
```

A plain map with many keys: `def upgrade(1, s), do: Map.merge(%{new_a: nil, new_b: 0}, s)`.

Test it:

```elixir
assert assert_upgrades(MyApp.Cart, %{items: ["a"]}, from: 1) == %{items: [{"a", 0}], total: 0, currency: "EUR"}
assert_roundtrip(MyApp.Cart, %{items: ["a"]}, from: 1)
```

## `gen_statem`: `code_change/4` by hand

```elixir
@vsn 2
@impl :gen_statem
def code_change(1, state_name, data, _extra), do: {:ok, state_name, Map.put(data, :retries, 0)}
def code_change({:down, 1}, state_name, data, _extra), do: {:ok, state_name, Map.delete(data, :retries)}
def code_change(_old, state_name, data, _extra), do: {:ok, state_name, data}
```

This is not checked before loading. Test it with `assert_survives_deploy/3` and `rollback: true`.

## Hosted behaviours (`GenStage`)

```elixir
# config/runtime.exs
config :hotcode, hosts: [GenStage]

defmodule MyApp.Consumer do
  use GenStage
  @behaviour Hotcode.Versioned
  @vsn 2

  def upgrade(1, s), do: Map.put(s, :last, nil)
  def downgrade(2, s), do: Map.delete(s, :last)

  # GenStage.code_change/3 calls this with your state, not GenStage's
  def code_change(old, s, extra), do: Hotcode.Versioned.code_change(__MODULE__, 2, old, s, extra)
end
```

## `Hotcode.Table`

Before:

```elixir
def init(_) do
  :ets.new(:sessions, [:named_table, :public, :set])
  {:ok, %{}}
end
```

After (first release, shipped with a restart):

```elixir
defmodule MyApp.Sessions do
  use Hotcode.Table, vsn: 1, name: :sessions   # default options: [:set, :public, :named_table]
end

def init(_) do
  {:ok, :sessions} = MyApp.Sessions.create()   # in the process that owns the table
  {:ok, %{}}
end
```

Later, when rows change:

```elixir
defmodule MyApp.Sessions do
  use Hotcode.Table, vsn: 2, name: :sessions

  def upgrade(1, {id, user}), do: {id, user, %{}}       # a row, :delete, or a list of rows
  def downgrade(2, {id, user, _meta}), do: {id, user}
end
```

Rules:

* The table must be `:public` (`:protected` and `:private` raise at compile time). Other options go
  in `options:` (for example `options: [:ordered_set, :public, :named_table, read_concurrency: true]`).
* `create/0` makes Hotcode's keeper the heir: the table survives its owner being replaced, and the
  next `create/0` takes it over with its rows.
* A table that already exists is registered with `Hotcode.Table.adopt(table, MyApp.Sessions, 1)`.
* Writers that the deploy does not suspend can lose a write during the rewrite. Write from one
  process, or give rows a version and define `row_vsn/1`.
* The rewrite holds every row in memory twice. For a very large table keep a version in each row
  and upgrade rows when read.
* For a cache, prefer a flush in `after_deploy/1` over a conversion.

Test it:

```elixir
assert assert_table_upgrade(MyApp.Sessions, [{"s1", "ann"}], from: 1) == [{"s1", "ann", %{}}]
```

## `Hotcode.Swap` and `terminate/2`

Replace a static child with a fresh process from current code, keeping state and sockets:

```elixir
{:ok, new_pid} = Hotcode.Swap.child(MyApp.Supervisor, :feed)
```

Every process that may be swapped and closes sockets in `terminate/2`:

```elixir
# before
def terminate(_reason, state), do: :gen_tcp.close(state.socket)

# after
def terminate(_reason, state) do
  unless Hotcode.Swap.swapping?(), do: :gen_tcp.close(state.socket)
  flush_metrics(state)
end
```

Callers of a process that may be swapped must tolerate a short gap. Retry only requests that are
safe to run twice:

```elixir
def count(tries \\ 50) do
  GenServer.call(__MODULE__, :count)
catch
  :exit, _ when tries > 0 ->
    Process.sleep(5)
    count(tries - 1)
end
```

Swap does not work for `DynamicSupervisor` or `:temporary` children, or for a state that holds
linked pids, foreign ports, listening sockets, TLS or DTLS sockets, QUIC connections or raw `:socket`
sockets.

A UDP server on a fixed port binds it with `Hotcode.UDP.open/2`, or its replacement fails with
`:eaddrinuse` and starts fresh:

```elixir
# before
{:ok, socket} = :gen_udp.open(port, [:binary, active: true])

# after
{:ok, socket} = Hotcode.UDP.open(port, [:binary, active: true])
```

HTTP/3: pass the server a module or an external capture as its handler, never a closure.

## Closures to external captures

```elixir
# before                                   # after
{:ok, %{on_done: fn r -> notify(r) end}}   {:ok, %{on_done: &MyApp.Notifier.notify/1}}
log_fn: fn -> Logger.error(msg) end         log_fn: {MyApp.Limits, :log_limit, [tenant_id]}
                                            # caller: {m, f, a} = s.log_fn; apply(m, f, a)
Keyword.get(opts, :redactor, & &1)          Keyword.get(opts, :redactor, &Function.identity/1)
configure: fn args -> ... end               configure: {MyApp.Database, :configure, [meta]}
:telemetry.attach(id, ev, &handle/4, nil)   :telemetry.attach(id, ev, &__MODULE__.handle/4, nil)
:logger.add_primary_filter(:f, {&f/2, []})  :logger.add_primary_filter(:f, {&__MODULE__.f/2, []})
{Task, fn -> MyApp.Images.resume() end}     {Task, {MyApp.Images, :resume, []}}
ws("/live", fn event, s -> ... end)         ws("/live", &MyApp.LiveSocket.handle/2)
```

Check what the receiving library accepts before switching to an MFA: Postgrex's `configure:`
accepts `{m, f, a}` and a 1-arity fun (an external capture works for both), `Task` child specs
accept `{m, f, a}`.

A local loop:

```elixir
# before
defp loop(s) do
  receive do
    msg -> loop(handle(msg, s))
  end
end

# after
def loop(s) do
  receive do
    msg -> __MODULE__.loop(handle(msg, s))
  end
end
```

## Supervisor children and the root supervisor

```elixir
# before: lib/my_app/application.ex
def start(_type, _args) do
  :ets.new(:rate_limit, [:named_table, :public])
  children = [MyApp.Repo, MyAppWeb.Endpoint]
  Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
end

# after: lib/my_app/application.ex (keep it tiny: every change to it is blocked)
def start(_type, _args), do: MyApp.Supervisor.start_link([])

# lib/my_app/supervisor.ex
defmodule MyApp.Supervisor do
  use Supervisor
  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init(_arg) do
    # no side effects here: a deploy may run init/1 again
    Supervisor.init([MyApp.RateLimit, MyApp.Repo, MyAppWeb.Endpoint], strategy: :one_for_one)
  end
end

# lib/my_app/rate_limit.ex: the table now has a replaceable owner
defmodule MyApp.RateLimit.Table do
  use Hotcode.Table, vsn: 1, name: :rate_limit
end

defmodule MyApp.RateLimit do
  use GenServer
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def init(nil) do
    {:ok, _} = MyApp.RateLimit.Table.create()
    {:ok, nil}
  end
end
```

Ship this as a normal release. After it, a deploy that adds a child starts it, one that removes a
child stops it, and one that changes a child spec restarts it (`retain_state: [:id]` keeps its
state through the holder). Add a child in one deploy and call it from the next.

## Hooks and health check

```elixir
defmodule MyApp.HotHooks do
  @behaviour Hotcode.Hook

  @impl true
  def before_deploy(%{changed: changed}) do
    cond do
      Task.Supervisor.children(MyApp.TaskSup) != [] -> {:error, :tasks_running}
      MyApp.Billing in changed and MyApp.Billing.run_active?() -> {:error, :billing_run_active}
      true -> :ok
    end
  end

  @impl true
  def after_deploy(_report) do
    MyApp.Registry.rebuild()            # registries built from module lists
    :persistent_term.put(MyApp.Limits, MyApp.Limits.read_config())
    :ok
  end
end

defmodule MyApp.HotHealth do
  def check do
    case Ecto.Adapters.SQL.query(MyApp.Repo, "SELECT 1", []) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  end
end

# config/runtime.exs
config :hotcode,
  hooks: [MyApp.HotHooks],
  health_check: {MyApp.HotHealth, :check, []},
  settle: 2_000
```

`before_deploy/1` must return `:ok` or `{:error, reason}`. An error vetoes the deploy, and so does
a raise. `after_deploy/1`, `after_rollback/1` and `after_app_restart/1` are notifications. When
stored patches are re-applied at boot, before your application has started, `before_deploy/1` is
skipped and `after_deploy/1` runs: check there that what it uses is running. The health check must
prove that the node serves requests.
