# UDP, HTTP/3 and other datagram protocols

TCP gives each client its own socket. UDP usually gives *all* clients one: a server binds a port
and everything arrives there. So replacing the process that owns it concerns every client at
once. This guide covers that process, then HTTP/3, then which other protocols it matters for.

## Deploying: nothing to do

A hot deploy changes code under running processes. It does not touch their sockets, UDP or TCP. A
GenServer that owns a UDP socket is suspended, migrated and resumed, and datagrams wait in its
mailbox. The rest of this guide matters only when a process is *replaced*: `Hotcode.Swap`, a
changed child spec listed in `retain_state`, or an application restarted in place.

## Bind a fixed port with `Hotcode.UDP.open/2`

```elixir
def init(port) do
  {:ok, socket} = Hotcode.UDP.open(port, [:binary, active: true])
  {:ok, %{socket: socket}}
end
```

It is `:gen_udp.open/2`, except while the process is being replaced. Then the old socket is still
open, in the [holder](restart-free.md#the-holder), and `:gen_udp.open/2` fails with `:eaddrinuse`;
`Hotcode.UDP.open/2` returns that socket instead. The state, the socket and the datagrams that
were waiting all reach the new process.

* Read in `handle_info/2`, not in `init/1`: the socket becomes the process's when `init/1` is over.
* The socket keeps the options it was first opened with. Set new ones with `:inet.setopts/2`.
* The port does not change: the old state comes with the old socket. To move a server to another port,
  let it start fresh (leave it out of `retain_state`).
* Port 0 (a client) does not need it.
* A `reuseport` pool works: each process gets its own socket back.

A server that calls `:gen_udp.open/2` itself is started again with a new socket and a **fresh
state**. Both are logged as an error: a swap returns `{:error, {:restarted_fresh, _}}`, and an
application restart lists the worker in `dropped`.

## HTTP/3 and QUIC

| stack | what runs the connection | hot deploy | replacing the process that owns a connection |
|---|---|---|---|
| [`quic`](https://hex.pm/packages/quic) (pure Erlang, has HTTP/3) | a process per connection, in the `:quic` application | works, tested | refused: `{:quic_connections, pids}` |
| [`quicer`](https://hex.pm/packages/quicer) (msquic NIF; Cowboy's experimental HTTP/3) | a native library | your Erlang and Elixir code yes, the NIF never | **not detected**: the connection closes |

`test/e2e/http3_e2e_test.exs` runs a client and a server of the `quic` package: one connection is
answered by three releases and a rollback, with state migrated each time.

Three rules:

1. **Give the server a module or `&MyApp.Web.handle/5`, never a closure.** The library keeps the
   handler for as long as a connection lives, and a closure fails with `badfun` after the second
   deploy. The dry run does not find it: it is in the process dictionary of a library process.

   ```elixir
   :quic_h3.start_server(:web, 4433, %{cert: cert, key: key, handler: MyApp.Web})
   ```

2. **Do not restart the application that runs the listener.** A QUIC connection holds keys, packet
   numbers and streams in its own process, and does not survive it. `:quic_h3.start_server/3`
   runs the listener in the `:quic` application, so restarting *yours* in place leaves it alone.
   A listener you supervise yourself goes down with your application.
3. **Upgrade a process that owns a connection in place** (`code_change/3`, `Hotcode.Versioned`)
   rather than swapping it. With `quicer` keep it out of `retain_state`, since nothing warns you.

Bandit serves HTTP/1.1 and HTTP/2 over TCP. With HTTP/3 in front at a proxy or a CDN, the app sees
ordinary TCP and none of this applies.

### On Kubernetes

A port without a protocol is TCP, in the Pod, the Service and the NetworkPolicy alike. Open the
UDP port in all three:

```
mix hotcode.gen.k8s --udp-port 4433
```

The probes stay on the TCP port. A Service routes by address and port, so a client that changes
network (QUIC connection migration) can land on another pod, which does not know its connection,
and has to connect again. A load balancer that routes by connection ID avoids it.

## Which other protocols it matters for

What decides is where the state is: the more a server remembers about a client between datagrams,
the more a restart costs.

| protocol | state lost on a restart | what to do |
|---|---|---|
| **HTTP/3, WebTransport, MQTT over QUIC, DNS over QUIC** | connections and their streams | the rules above |
| **WebRTC** (ICE, DTLS-SRTP: `ex_webrtc`) | the call: ICE pair, SRTP keys, jitter buffers | in place only. A peer connection is linked to its owner, so a swap is refused |
| **RTP, SRTP** | sequence numbers, jitter buffer, keys | `Hotcode.UDP.open/2`, and swap. The gap is inaudible if the jitter buffer is longer than it |
| **SIP** | dialogs and transactions: the calls in progress | `Hotcode.UDP.open/2` on 5060, and swap. Clients retransmit after 500 ms, so a gap costs nothing |
| **STUN, TURN** | STUN none; TURN one relay socket per client | TURN: one process per allocation, upgraded in place |
| **game servers** (custom, ENet) | the session: position, acks, sequence numbers | `Hotcode.UDP.open/2`, and swap. The strongest case after HTTP/3 |
| **CoAP, LwM2M, MQTT-SN** | observe subscriptions, block transfers, sleeping clients | `Hotcode.UDP.open/2`, and swap. A battery device may not come back for hours |
| **WireGuard and other tunnels** | session keys, peer endpoints | `Hotcode.UDP.open/2`, and swap. Rekeying hides a loss |
| **DNS** | the cache and the queries in flight | `Hotcode.UDP.open/2` on 53, and swap. The point is the warm cache |
| **RADIUS, DHCP, SNMP** | leases, accounting, request ids | `Hotcode.UDP.open/2`. Clients retry |
| **StatsD, syslog, NetFlow** | counters not yet flushed; what arrives while the port is closed is gone | `Hotcode.UDP.open/2`, and swap. Nobody retries, so a closed port loses data silently |
| **DTLS** (`:ssl`, `protocol: :dtls`) | the handshake and its keys | in place only. A swap is refused: `{:tls_sockets, n}` |
| **SCTP** (`:gen_sctp`), SS7, Diameter | associations | in place only. A swap is refused: `{:unsupported_ports, _}` |
| **mDNS, SSDP, libcluster gossip** | none worth keeping | `reuseaddr: true`, and any restart will do |

Only HTTP/3 and the UDP handoff itself are tested here. The other rows follow from how each
protocol works.

## What a swap does to datagrams

Between the two processes the kernel keeps receiving, into the socket's buffer. Those that had
reached the old mailbox are replayed first, in order, ancillary data (`recvtos`, `recvttl`)
included. A long gap under load can fill the buffer and then the kernel drops datagrams without a
word: raise `recbuf` for a busy server. Linux caps what you ask for at `net.core.rmem_max`.
