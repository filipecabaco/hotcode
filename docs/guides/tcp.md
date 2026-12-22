# TCP servers and clients

A TCP server has two kinds of socket: one that listens, and one per client. Hotcode treats them
differently. A connection can move to another process; a listening socket never does. This guide
covers both, plus TLS and clients. For datagrams see [UDP and HTTP/3](udp.md).

## Deploying: nothing to do

A hot deploy changes code under running processes and does not touch their sockets. The process
that owns a connection is suspended, migrated and resumed. Bytes that arrive meanwhile wait in its
mailbox or in the kernel's buffer, and the client notices at most a short pause.

| server | who owns a connection | what a deploy of your code does |
|---|---|---|
| Phoenix channels, LiveView | a process of Phoenix, holding your state | migrated, no setup |
| a raw WebSocket on Bandit | Bandit.DelegatingHandler, holding your state | list it in [`carriers`](restart-free.md#websockets-and-bandit) |
| plain HTTP on Bandit or Cowboy | the library | the next request runs the new code |
| [Thousand Island](https://hex.pm/packages/thousand_island) with `use ThousandIsland.Handler` | a GenServer of **your** module | migrated, no setup |
| your own `:gen_tcp` server | your process | migrated, if it follows the rules below |

[A change, step by step](walkthrough.md) follows one TCP session through two upgrades and a
rollback.

## Rules for your own server

1. **Own each connection in a GenServer or `:gen_statem`**, in active mode (`active: :once` or
   `active: N` gives you back pressure). A process waiting inside `:gen_tcp.recv/2` cannot be
   suspended: a deploy that needs to is refused after 5 seconds with `{:suspend_failed, pid, _}`.

   ```elixir
   def handle_info({:tcp, socket, data}, state) do
     state = handle(data, state)
     :inet.setopts(socket, active: :once)
     {:noreply, state}
   end
   ```

2. **Keep the listening socket in a process of its own**, one that rarely changes. Accept with a
   short timeout and send yourself a message to go round again, so that the process keeps answering
   system messages:

   ```elixir
   def handle_info(:accept, listener) do
     case :gen_tcp.accept(listener, 50) do
       {:ok, socket} -> hand_over(socket)
       {:error, :timeout} -> :ok
     end

     send(self(), :accept)
     {:noreply, listener}
   end
   ```

   `examples/pulse/lib/pulse/feed/acceptor.ex` is a complete one. A bare
   `accept_loop(listener)` function stays on the code it started with and blocks a later deploy:
   Credo rule [`HC0014`](static-analysis.md#hc0014-hotcode-credo-check-localacceptloop) finds it.
3. **Do not close a socket in `terminate/2` during a swap.** It already belongs to the new process:

   ```elixir
   def terminate(_reason, state) do
     unless Hotcode.Swap.swapping?(), do: :gen_tcp.close(state.socket)
   end
   ```

## When a process is replaced

Most deploys never replace a process. These do: `Hotcode.Swap`, a changed child spec, and an
application restarted in place.

| socket | swap, or a changed spec listed in `retain_state` | application restarted in place |
|---|---|---|
| a connection of a static child | moves with the state, in order, nothing lost | the same |
| a connection of a `DynamicSupervisor` child | cannot be swapped: upgrade it in place | held, and offered to [your hook](restart-free.md#dynamic-children) |
| a listening socket | refused: `{:listening_sockets, _}` | bound again by the new process |
| a TLS connection (`:ssl`) | refused: `{:tls_sockets, n}` | lost |
| a socket of the `:socket` module | refused: `{:socket_backend_sockets, n}` | lost |

A child whose spec changes and is **not** in `retain_state` starts fresh, and its connections
close.

While a listener is being replaced its port is closed, so new clients are refused for that moment.
Open it with `reuseaddr: true`, or binding the port again can fail. Connections already accepted by
other processes stay open.

One process per client under a `DynamicSupervisor` is the usual design, and a good one: those
processes are upgraded in place. One process that owns every connection is what a swap can
replace, and `examples/pulse` does that with its line-based feed (v9).

## TLS

An `:ssl` connection is a process tied to its owner, so it cannot move. Upgrading the owner in place
works like plain TCP. Keep such a process out of `retain_state`, or end TLS at a proxy.

## Clients

A process that connects out is upgraded in place like any other, and its connection stays open.

If it connects in `init/1` and is swapped, the replacement's `init/1` opens a second connection
before it receives the old state and the old socket. Hotcode closes that second one, so the server
sees one short extra connection. Ignore messages from a socket that is not the one in your state:
some may arrive before the swap is over.

## What is tested

A swap with 300 pipelined requests in flight answers each once, in order
(`test/handoff_test.exs`). Connections kept across an in-place restart, and a listener bound again on
its port, are in `test/app_swap_test.exs`. `examples/pulse` checks both designs end to end. Ranch
protocols are not tested: if yours does not report your module as its initial call, list it in
[`hosts`](state-migration.md#behaviours-hosted-by-a-library).
