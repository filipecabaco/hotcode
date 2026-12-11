# A change, step by step

A TCP server with one process per connection counts what a client sends. The code is a sketch: for
something you can run, see [`examples/pulse`](../../examples/pulse/README.md). To set up a
node and keys first, see [Getting started](getting-started.md).

## Step 1: the running app

An ordinary GenServer. It knows nothing about Hotcode.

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

## Step 2: change the code

Version 2 remembers what it was asked. The new lines are marked:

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

There is no migration code and no Hotcode macro.

## Step 3: deploy

The task compiles, asks the node what it runs, ships only what differs and signs it:

```
$ mix hotcode.deploy https://prod.example.com:4747 --key alice.key
patch 8f2c1d0: 2 changed, 0 new, 0 removed (8185 bytes)
  ~ Elixir.TcpCounter.Session
  ~ Elixir.TcpCounter.Session.State
1 process(es) will be suspended and migrated
deployed: ...  "migrated" => 1, "ms" => 8, "ok" => true
```

## Step 4: the same client, on the same connection

The count is intact and the reply comes from the new code:

```
inc
v2 count=3
```

Hotcode suspended the session, loaded the new modules, rebuilt its state with `history: []` and
resumed it.

## Step 5: a change of meaning

A new field needs no help from you. A field whose meaning changes does. Here `count` will change
from units to cents, which takes two deploys.

The first gives the state a version number. Change one line and deploy:

```elixir
  use Hotcode.Versioned, vsn: 1                         # was: use GenServer
```

The state the process already has becomes version 1, unchanged. Hotcode refuses a first version of 2
or higher, because it cannot know which steps that state needs.

The second deploy raises the version and adds one step each way:

```elixir
defmodule TcpCounter.Session.State do
  defstruct socket: nil, count: 0, history: []
end

defmodule TcpCounter.Session do
  use Hotcode.Versioned, vsn: 2

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %TcpCounter.Session.State{socket: socket}}

  # new: state version 1 -> 2, units -> cents
  @impl true
  def upgrade(1, state), do: %{state | count: state.count * 100}

  # new: and back, for rollback. It runs in THIS module, before the old code returns
  @impl true
  def downgrade(2, state), do: %{state | count: div(state.count, 100)}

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

A client at `count=3` is now at `cents=300`, and its next `inc` answers `v3 cents=400`. The rules
for version steps are in [State migration](state-migration.md).

## Step 6: roll back

Rollback needs the same signers as a deploy, and runs `downgrade/2`:

```
$ mix hotcode.rollback https://prod.example.com:4747 --key alice.key
```

## Where next

* [How it works](how-it-works.md): what the node did in step 3, in order, and what happens when
  a step fails.
* [Restart-free replacement](restart-free.md): when a process has to be replaced and its
  sockets kept.
* [Testing your hot deploys](testing.md): run steps 3 to 6 in a test before a node sees them.
