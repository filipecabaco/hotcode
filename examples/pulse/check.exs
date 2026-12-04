#!/usr/bin/env elixir
#
# The BENCH AND LIVENESS CHECKER. A separate OS process that knows nothing about Hotcode: a
# crowd of ordinary Phoenix Channels clients and raw TCP clients, spread over the three nodes of
# the cluster, that check every answer they get by themselves.
#
#   elixir check.exs                  run until Ctrl-C (or q), then print the tables and a verdict
#   elixir check.exs --duration 60    stop by itself after 60 s
#
# Options: --node a:4043:4044 (TAG:WEBSOCKET:FEED, repeat it; default: the nodes `ctl.exs start`
#          started, or a single node on 4043/4044)
#          --clients 6 (long-lived, per node)  --fresh 1 (loops of brand-new clients, per node)
#          --feeds 2 (long-lived TCP feed connections, per node, 0: none)
#          --pg-port P (default: the one `ctl.exs start` chose)  --no-pg
#          --expect-bad 7 (the deliberate regression)  --refused 4,5,12 (releases the nodes refuse)
#          --converge-ms 2000  --stop FILE  --out FILE (JSON lines)  --quiet
#
# The whole time it:
#
#   * holds --clients websockets open to EACH node, each joined ONCE to room:lobby, each sending
#     "inc" every 20-40 ms on that same channel (and the Phoenix heartbeat);
#   * opens brand-new clients on each node continuously: connect, join, one "inc", leave;
#   * reads every reply in whatever FORMAT it comes (the format changes between versions:
#       v1  {"n": 7, "ck": 123}
#       v2  {"v": 2, "count": 7, "ck": 123, "prev": 456}
#       v3  {"v": 3, "count": 7, "checksum": {"value": 123, "nif": 2}, "prev": 456}
#     ) and verifies it: the count rose by exactly one, the checksum is FNV-1a of "pulse-N"
#     (recomputed here), `prev` is the checksum this client got last time;
#   * verifies every broadcast tick. The nodes share one PubSub, so every client gets the ticks of
#     ALL three nodes: per sending node, its sequence number advances by exactly one, its stats
#     application's `served` never goes backwards, and (v9 on) the number of clients joined to
#     it is plausible. A tick a node on one release sends to a client of a node on another is a
#     cross-node message in a mixed cluster: they are counted;
#   * holds --feeds TCP connections to each node's feed, ONCE each, with 4 lines in flight: every
#     line must come back once, in order, with the right count, and the pid that answered tells
#     when the process behind the connections is replaced;
#   * counts every `notice` a node's hooks broadcast: each must reach every long-lived client, on
#     every node;
#   * per node, watches every long-lived client move to the newest version and format ("time to
#     newest"), checks that ALL of a node's clients get there, and that none ever flips back on
#     its own;
#   * checks that a brand-new client always gets the version that is live on its node right then;
#   * measures throughput and latency (p50/p99/max) per second and per version window;
#   * checks Postgres from outside (psql): the backends the nodes held at the start are the same
#     processes at the end, and the table gained exactly one row per reply seen; and each node's
#     stats application, read from a tick before and after: `served` rose by exactly one per
#     reply that node gave.
#
# Any error, timeout, closed socket or channel, rejoin, reconnection, wrong answer or gap is a
# FAILURE, printed the moment it happens with the time and the version that answered. Wrong
# answers from an --expect-bad version are expected (they are the point of that release); the
# verdict demands that they were seen, and that nothing else failed anywhere.

defmodule WS do
  @moduledoc "A minimal dependency-free websocket client: text frames, client-side masking."
  import Bitwise

  def connect(port, path) do
    opts = [:binary, active: false, packet: :raw, nodelay: true]

    with {:ok, s} <- :gen_tcp.connect(~c"127.0.0.1", port, opts, 2_000) do
      key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      :gen_tcp.send(
        s,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\n" <>
          "Connection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
      )

      case head(s, "") do
        {:ok, "HTTP/1.1 101" <> _, rest} ->
          {:ok, %{sock: s, buf: rest}}

        other ->
          :gen_tcp.close(s)
          {:error, {:handshake, other}}
      end
    end
  end

  defp head(s, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [h, rest] ->
        {:ok, h, rest}

      _ ->
        with {:ok, more} <- :gen_tcp.recv(s, 0, 3_000), do: head(s, acc <> more)
    end
  end

  def send_text(%{sock: s}, text) do
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(text)
    hdr = if len < 126, do: <<0x81, 0x80 ||| len>>, else: <<0x81, 0x80 ||| 126, len::16>>
    :gen_tcp.send(s, [hdr, mask, masked(text, mask)])
  end

  defp masked(data, mask) do
    pad = :binary.copy(mask, div(byte_size(data), 4) + 1) |> binary_part(0, byte_size(data))
    :crypto.exor(data, pad)
  end

  @doc "The next text frame, or {:error, :closed | :timeout | ...}."
  def recv(conn, timeout) do
    with {:ok, <<_fin::1, _::3, op::4, _mask::1, len::7>>, conn} <- take(conn, 2, timeout),
         {:ok, len, conn} <- ext(len, conn, timeout),
         {:ok, payload, conn} <- take(conn, len, timeout) do
      case op do
        1 -> {:ok, payload, conn}
        8 -> {:error, :closed}
        _ -> recv(conn, timeout)
      end
    end
  end

  defp ext(126, conn, t), do: with({:ok, <<l::16>>, conn} <- take(conn, 2, t), do: {:ok, l, conn})
  defp ext(127, conn, t), do: with({:ok, <<l::64>>, conn} <- take(conn, 8, t), do: {:ok, l, conn})
  defp ext(l, conn, _), do: {:ok, l, conn}

  defp take(%{buf: buf} = conn, n, _) when byte_size(buf) >= n do
    <<got::binary-size(^n), rest::binary>> = buf
    {:ok, got, %{conn | buf: rest}}
  end

  defp take(%{sock: s, buf: buf} = conn, n, t) do
    case :gen_tcp.recv(s, 0, t) do
      {:ok, more} -> take(%{conn | buf: buf <> more}, n, t)
      {:error, _} = e -> e
    end
  end

  def close(%{sock: s}), do: :gen_tcp.close(s)
end

defmodule Chan do
  @moduledoc "A Phoenix Channels client over `WS`, V2 serializer: `[join_ref, ref, topic, event, payload]`."
  @topic "room:lobby"

  def join(port, client) do
    with {:ok, ws} <- WS.connect(port, "/socket/websocket?vsn=2.0.0"),
         :ok <- WS.send_text(ws, JSON.encode!(["1", "1", @topic, "phx_join", %{client: client}])) do
      await_join(%{ws: ws, ref: 1, beat: now()}, now() + 3_000)
    end
  end

  # a tick may overtake the join reply: the channel subscribes before it answers
  defp await_join(c, deadline) do
    case next(c, max(deadline - now(), 1)) do
      {:reply, "1", "ok", resp, c} -> {:ok, c, resp}
      {:reply, "1", status, resp, _} -> {:error, {:join_refused, status, resp}}
      {:tick, _, _, _, c} -> await_join(c, deadline)
      {:notice, _, c} -> await_join(c, deadline)
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_before_join, other}}
    end
  end

  def push(c, event) do
    ref = c.ref + 1
    ws_send(%{c | ref: ref}, ["1", "#{ref}", @topic, event, %{}])
  end

  # Phoenix closes a websocket that stays silent for 60 s; a real client sends the heartbeat
  def heartbeat(c) do
    if now() - c.beat > 20_000 do
      ref = c.ref + 1
      ws_send(%{c | ref: ref, beat: now()}, [nil, "#{ref}", "phoenix", "heartbeat", %{}])
    else
      {:ok, c}
    end
  end

  defp ws_send(c, msg) do
    case WS.send_text(c.ws, JSON.encode!(msg)) do
      :ok -> {:ok, c}
      {:error, reason} -> {:error, {:send, reason}}
    end
  end

  @doc "The next message that matters: a reply, a tick, or the channel going away."
  def next(c, timeout) do
    case WS.recv(c.ws, timeout) do
      {:ok, text, ws} ->
        c = %{c | ws: ws}

        case JSON.decode!(text) do
          [_, _, "phoenix", "phx_reply", _] ->
            next(c, timeout)

          [_, ref, @topic, "phx_reply", %{"status" => st, "response" => r}] ->
            {:reply, ref, st, r, c}

          [_, _, @topic, "tick", %{"seq" => seq, "v" => v} = payload] ->
            {:tick, seq, v, payload, c}

          # Pulse.Hooks announces every deploy and rollback
          [_, _, @topic, "notice", payload] ->
            {:notice, payload, c}

          [_, _, @topic, ev, _] when ev in ["phx_error", "phx_close"] ->
            {:error, {:channel, ev}}

          other ->
            {:error, {:unexpected, other}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def leave(c), do: WS.close(c.ws)
  def now, do: System.monotonic_time(:millisecond)
end

defmodule Fmt do
  @moduledoc """
  Every reply format this app has ever had. A key is `{version, format}`: the version that
  answered (v1 replies carry none: they are version 1) and the shape of the payload.
  """
  def parse(%{"n" => n, "ck" => ck} = r) when map_size(r) == 2,
    do: {:ok, %{key: {1, 1}, n: n, ck: ck, prev: :none, nif: nil}}

  def parse(%{"v" => v, "count" => n, "ck" => ck, "prev" => prev} = r) when map_size(r) == 4,
    do: {:ok, %{key: {v, 2}, n: n, ck: ck, prev: prev, nif: nil}}

  def parse(
        %{"v" => v, "count" => n, "checksum" => %{"value" => ck, "nif" => nif}, "prev" => prev} =
          r
      )
      when map_size(r) == 4,
      do: {:ok, %{key: {v, 3}, n: n, ck: ck, prev: prev, nif: nif}}

  def parse(_), do: :error

  def show({v, nil}), do: "v#{v}"
  def show({v, f}), do: "v#{v}/f#{f}"
  def show(nil), do: "?"
end

defmodule Client do
  import Bitwise

  # FNV-1a, 32 bit: what the server's Rust NIF is supposed to compute
  def fnv(bin),
    do: for(<<b <- bin>>, reduce: 0x811C9DC5, do: (h -> bxor(h, b) * 0x01000193 &&& 0xFFFFFFFF))

  def wall, do: System.os_time(:millisecond)
  def stopping?, do: :persistent_term.get({__MODULE__, :stop}, false)
  def stop!, do: :persistent_term.put({__MODULE__, :stop}, true)

  @doc "The node a client talks to: its name starts with the node's tag (`b-c03` is on b)."
  def tag(name) when is_binary(name), do: name |> String.split("-", parts: 2) |> hd()
  def tag(_), do: nil

  @doc "The node that sent a tick or a notice (`pulse_b@127.0.0.1` is b)."
  def origin(%{"from" => "pulse_" <> rest}), do: rest |> String.split("@") |> hd()
  def origin(%{"from" => other}) when is_binary(other), do: other
  def origin(_), do: "?"

  # -- a long-lived client: ONE channel for the whole run --------------------------------

  def long(col, port, name, rejoin? \\ false) do
    case Chan.join(port, name) do
      {:ok, c, _} ->
        if rejoin?, do: failure(col, :rejoin, name, nil, "had to join again")
        loop(col, name, c, %{n: nil, ck: nil, key: nil, seqs: %{}, served: %{}})

      {:error, reason} ->
        failure(col, :join_failed, name, nil, inspect(reason))
        Process.sleep(500)
        unless stopping?(), do: long(col, port, name, true)
    end
    |> case do
      {:gone, _} -> unless stopping?(), do: long(col, port, name, true)
      _ -> :ok
    end
  end

  defp loop(col, name, c, st) do
    if stopping?() do
      Chan.leave(c)
    else
      t0 = System.monotonic_time(:microsecond)

      with {:ok, c} <- Chan.heartbeat(c),
           {:ok, c} <- Chan.push(c, "inc"),
           {:ok, resp, c, st} <- await(col, name, c, "#{c.ref}", st, Chan.now() + 3_000) do
        st = verify(col, name, resp, System.monotonic_time(:microsecond) - t0, st)
        Process.sleep(20 + :rand.uniform(20))
        loop(col, name, c, st)
      else
        {:error, reason} ->
          # the channel is gone: say so loudly; `long/4` joins again (and counts the rejoin)
          failure(col, kind_of(reason), name, st.key, inspect(reason))
          Chan.leave(c)
          {:gone, reason}
      end
    end
  end

  defp kind_of(:timeout), do: :timeout
  defp kind_of(:closed), do: :closed
  defp kind_of({:send, _}), do: :closed
  defp kind_of({:channel, _}), do: :channel_crashed
  defp kind_of({:reply_status, _}), do: :error_reply
  defp kind_of(_), do: :error

  # ticks and notices arrive between replies: they are checked on the way. Ticks come from
  # every node (one shared PubSub): each node's sequence is checked on its own.
  defp await(col, name, c, ref, st, deadline) do
    case Chan.next(c, max(deadline - Chan.now(), 1)) do
      {:tick, seq, v, payload, c} ->
        from = origin(payload)
        send(col, {:tick, from, v, seq, payload, name, st.key})
        last = st.seqs[from]

        if last && seq != last + 1,
          do: failure(col, :tick_gap, name, {v, nil}, "tick #{seq} from #{from} after #{last}")

        # each node's stats application counts every answer that node gives: its total never
        # goes backwards, not even across an in-place restart of that application
        served = get_in(payload, ["stats", "served"])
        before = st.served[from]

        if is_integer(served) and is_integer(before) and served < before,
          do:
            failure(
              col,
              :stats_went_back,
              name,
              {v, nil},
              "#{from}: served #{served} after #{before}"
            )

        st = %{
          st
          | seqs: Map.put(st.seqs, from, seq),
            served: if(is_integer(served), do: Map.put(st.served, from, served), else: st.served)
        }

        await(col, name, c, ref, st, deadline)

      {:notice, payload, c} ->
        send(col, {:notice, name, payload, wall()})
        await(col, name, c, ref, st, deadline)

      {:reply, ^ref, "ok", resp, c} ->
        {:ok, resp, c, st}

      {:reply, ^ref, status, resp, _} ->
        {:error, {:reply_status, "#{status} #{inspect(resp)}"}}

      {:reply, _other, _, _, c} ->
        await(col, name, c, ref, st, deadline)

      {:error, _} = e ->
        e
    end
  end

  defp verify(col, name, resp, lat, st) do
    case Fmt.parse(resp) do
      {:ok, r} ->
        send(col, {:reply, name, r.key, lat, wall(), r.nif})
        expected = (st.n || r.n - 1) + 1
        want = fnv("pulse-#{r.n}")

        if r.n != expected,
          do: failure(col, :count_gap, name, r.key, "count #{r.n}, expected #{expected}")

        if r.ck != want,
          do:
            failure(col, :wrong_checksum, name, r.key, "count #{r.n}: #{r.ck}, expected #{want}")

        # `prev` exists from format 2 on: the checksum this client got last time. It is null on
        # the first reply after the deploy that added the field (the live counter had none).
        want_prev = if st.key && elem(st.key, 1) >= 2, do: st.ck, else: nil

        if r.prev != :none and st.n != nil and r.prev != want_prev,
          do:
            failure(
              col,
              :wrong_prev,
              name,
              r.key,
              "prev #{inspect(r.prev)}, expected #{inspect(want_prev)}"
            )

        %{st | n: r.n, ck: r.ck, key: r.key}

      :error ->
        failure(col, :unknown_format, name, nil, inspect(resp))
        st
    end
  end

  # -- brand-new clients: connect, join, one request, leave ------------------------------

  def fresh(col, port, tag, id, i \\ 0) do
    unless stopping?() do
      name = "#{tag}-new#{id}-#{i}"
      st = %{key: nil, seqs: %{}, served: %{}}

      with {:ok, c, _} <- Chan.join(port, name),
           {:ok, c} <- Chan.push(c, "inc"),
           {:ok, resp, c, _} <- await(col, name, c, "#{c.ref}", st, Chan.now() + 3_000) do
        Chan.leave(c)

        case Fmt.parse(resp) do
          {:ok, r} ->
            send(col, {:fresh, r.key, wall(), tag})

            cond do
              r.n != 1 -> failure(col, :count_gap, name, r.key, "a new client got count #{r.n}")
              r.ck != fnv("pulse-1") -> failure(col, :wrong_checksum, name, r.key, "#{r.ck}")
              true -> :ok
            end

          :error ->
            failure(col, :unknown_format, name, nil, inspect(resp))
        end
      else
        {:error, reason} -> failure(col, :new_client_failed, name, nil, inspect(reason))
      end

      Process.sleep(40)
      fresh(col, port, tag, id, i + 1)
    end
  end

  def failure(col, kind, who, key, detail),
    do: send(col, {:failure, kind, who, key, detail, wall()})
end

defmodule Feed do
  @moduledoc """
  A long-lived client of a node's raw TCP feed (Pulse.Feed): ONE connection for the whole run.
  It keeps 4 lines in flight, each `"<name>:<k>"`, and every answer must be
  `"<k> <name>:<k> <pid>"`. `k` counts the lines this connection has sent, so a line lost or
  answered twice shows as a wrong count and a damaged one as a wrong echo. `pid` is the server
  process that answered: when it changes, the process behind the connection was replaced
  while the connection stayed open.
  """
  @batch 4

  def run(col, port, name) do
    opts = [:binary, packet: :line, active: false, nodelay: true]

    case :gen_tcp.connect(~c"127.0.0.1", port, opts, 2_000) do
      {:ok, s} ->
        loop(%{col: col, port: port, name: name, s: s}, 0, nil)

      {:error, reason} ->
        Client.failure(col, :feed_connect_failed, name, nil, inspect(reason))
        Process.sleep(500)
        unless Client.stopping?(), do: run(col, port, name)
    end
  end

  defp loop(c, k, pid) do
    if Client.stopping?() do
      :gen_tcp.close(c.s)
    else
      t0 = System.monotonic_time(:microsecond)
      lines = for i <- (k + 1)..(k + @batch), do: "#{c.name}:#{i}\n"

      with :ok <- :gen_tcp.send(c.s, lines),
           {:ok, pid} <- read(c, k + 1, k + @batch, pid) do
        send(c.col, {:feed_lines, @batch, System.monotonic_time(:microsecond) - t0})
        Process.sleep(20 + :rand.uniform(20))
        loop(c, k + @batch, pid)
      else
        {:error, reason} ->
          kind = if reason == :timeout, do: :feed_timeout, else: :feed_closed
          Client.failure(c.col, kind, c.name, nil, "after line #{k}: #{inspect(reason)}")
          :gen_tcp.close(c.s)
          # a new connection counts from 1 again: the checker calls that a reconnect
          unless Client.stopping?(), do: Process.sleep(200) && run(c.col, c.port, c.name)
      end
    end
  end

  defp read(_c, i, last, pid) when i > last, do: {:ok, pid}

  defp read(c, i, last, pid) do
    case :gen_tcp.recv(c.s, 0, 3_000) do
      {:ok, line} ->
        case String.split(String.trim_trailing(line), " ") do
          [n, echo, who] ->
            if n != "#{i}",
              do: Client.failure(c.col, :feed_count, c.name, nil, "line #{i} answered as #{n}")

            if echo != "#{c.name}:#{i}",
              do: Client.failure(c.col, :feed_corrupt, c.name, nil, "line #{i} echoed #{echo}")

            if who != pid, do: send(c.col, {:feed_pid, c.name, pid, who, Client.wall()})
            read(c, i + 1, last, who)

          _ ->
            Client.failure(c.col, :feed_corrupt, c.name, nil, inspect(line))
            read(c, i + 1, last, pid)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end

defmodule Probe do
  @moduledoc """
  Reads what a node's stats application reports, from one of that node's ticks, as a client
  that joins and leaves (the ticks of the other nodes arrive too, and are skipped).
  """
  def served(port, tag) do
    case Chan.join(port, "#{tag}-probe") do
      {:ok, c, _} ->
        served = wait(c, tag, 2, nil, Chan.now() + 3_000)
        Chan.leave(c)
        served

      _ ->
        nil
    end
  end

  # the second tick of that node after joining: computed after everything before the probe
  defp wait(_c, _tag, 0, served, _deadline), do: served

  defp wait(c, tag, n, served, deadline) do
    case Chan.next(c, max(deadline - Chan.now(), 1)) do
      {:tick, _, _, p, c} ->
        if Client.origin(p) == tag,
          do: wait(c, tag, n - 1, get_in(p, ["stats", "served"]), deadline),
          else: wait(c, tag, n, served, deadline)

      {:notice, _, c} ->
        wait(c, tag, n, served, deadline)

      _ ->
        nil
    end
  end
end

defmodule Pg do
  @moduledoc "Postgres, from outside, with psql."
  def query(port, sql) do
    {out, 0} =
      System.cmd("psql", ~w(-h 127.0.0.1 -p #{port} -U postgres -d pulse -At -c) ++ [sql],
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}]
      )

    String.split(out, "\n", trim: true)
  end

  def rows(port), do: port |> query("select count(*) from hits") |> hd() |> String.to_integer()

  # the server processes behind the nodes' connection pools
  def backends(port) do
    port
    |> query(
      "select pid from pg_stat_activity where datname = 'pulse' " <>
        "and backend_type = 'client backend' and pid <> pg_backend_pid()"
    )
    |> MapSet.new(&String.to_integer/1)
  end
end

defmodule Collector do
  @moduledoc "Receives every observation, prints one line a second, keeps what the report needs."

  # answer-level failures are what a regression looks like: EXPECTED from an --expect-bad
  # version. Liveness failures (timeouts, closed sockets, crashed channels, rejoins) never are.
  @answers [:wrong_checksum, :count_gap, :tick_gap, :wrong_prev]

  def run(opts, workers, clients) do
    Process.send_after(self(), :second, 1_000)

    loop(%{
      opts: opts,
      clients: clients,
      workers: MapSet.new(workers),
      sec: new_sec(),
      failures: [],
      printed: %{},
      # long-lived: where each client is now, and every switch it made {t, client, from, to}
      at: %{},
      switches: [],
      announced: MapSet.new(),
      # {t, latency, node}
      replies: [],
      # {t, key, node}
      fresh: [],
      ticks: %{},
      nifs: %{},
      # {node, tick seq} => what it said: the stats application generation, the census count
      tick_apps: %{},
      census: %{},
      app_now: %{},
      # ticks a node sent to the clients of another node: {from, to} => n; and those that crossed
      # releases (the sender on one, the receiving client's node on another) {from, v, to, key} => n
      cross: %{},
      mixed: %{},
      # hook notices by id: %{event, v, patch, from, first, seen}
      notices: %{},
      # the TCP feed: lines answered, and every change of the process behind a connection
      feed_lines: 0,
      feed_switches: [],
      started: Client.wall()
    })
  end

  defp loop(st) do
    receive do
      msg ->
        case handle(msg, st) do
          {:done, st} -> st
          st -> loop(st)
        end
    end
  end

  defp handle({:reply, who, key, lat, t, nif}, st) do
    from = st.at[who]

    st =
      if from != key do
        st = %{st | at: Map.put(st.at, who, key), switches: [{t, who, from, key} | st.switches]}
        if from, do: announce(st, who, key, t), else: st
      else
        st
      end

    refused(st, key, who, t)

    %{
      st
      | replies: [{t, lat, Client.tag(who)} | st.replies],
        nifs: Map.update(st.nifs, key, MapSet.new([nif]), &MapSet.put(&1, nif))
    }
    |> sec(&%{&1 | replies: &1.replies + 1, lat: [lat | &1.lat]})
  end

  defp handle({:fresh, key, t, tag}, st) do
    refused(st, key, "a new client", t)
    %{st | fresh: [{t, key, tag} | st.fresh]} |> sec(&%{&1 | fresh: &1.fresh + 1})
  end

  defp handle({:tick, from, v, seq, payload, who, my_key}, st) do
    t = Client.wall()
    refused(st, {v, nil}, "a tick", t)
    app = get_in(payload, ["stats", "app"])
    st = if app, do: %{st | tick_apps: Map.put_new(st.tick_apps, {from, seq}, app)}, else: st
    st = stats_app(st, from, seq, app, get_in(payload, ["stats", "served"]), t)

    st =
      case payload["clients"] do
        n when is_integer(n) and not is_map_key(st.census, {from, seq}) ->
          census(st, from, seq, n, {v, nil}, t)

        _ ->
          st
      end

    # only long-lived clients know which release their own node runs
    to = Client.tag(who)

    st =
      if my_key && to != from do
        st = %{st | cross: Map.update(st.cross, {from, to}, 1, &(&1 + 1))}

        if elem(my_key, 0) != v,
          do: %{st | mixed: Map.update(st.mixed, {from, v, to, my_key}, 1, &(&1 + 1))},
          else: st
      else
        st
      end

    %{st | ticks: Map.update(st.ticks, v, 1, &(&1 + 1))} |> sec(&%{&1 | ticks: &1.ticks + 1})
  end

  defp handle({:notice, who, p, t}, st) do
    id = p["id"]

    unless Map.has_key?(st.notices, id),
      do:
        say(
          st,
          "\e[1m-- hook on #{Client.origin(p)}: #{p["event"]} patch #{p["patch"]}, pulse v#{p["v"]} (#{clock(t, true)})\e[0m"
        )

    notice =
      Map.get(st.notices, id, %{
        event: p["event"],
        v: p["v"],
        patch: p["patch"],
        from: Client.origin(p),
        first: t,
        seen: MapSet.new()
      })

    %{st | notices: Map.put(st.notices, id, %{notice | seen: MapSet.put(notice.seen, who)})}
  end

  defp handle({:feed_lines, n, lat}, st),
    do:
      %{st | feed_lines: st.feed_lines + n}
      |> sec(&%{&1 | feed: &1.feed + n, feed_lat: [lat | &1.feed_lat]})

  # the first answer on a connection names its server process: not a switch
  defp handle({:feed_pid, _name, nil, _to, _t}, st), do: st

  defp handle({:feed_pid, name, from, to, t}, st) do
    tag = Client.tag(name)

    unless Enum.any?(st.feed_switches, fn {_, n, _, x} -> x == to and Client.tag(n) == tag end),
      do:
        say(
          st,
          "\e[1m-- feed on #{tag}: the process behind its TCP connections was replaced, #{from} -> #{to}; the connections stayed open\e[0m"
        )

    %{st | feed_switches: [{t, name, from, to} | st.feed_switches]}
  end

  defp handle({:failure, kind, who, key, detail, t}, st) do
    # a failure that carries no version (a timeout, a closed socket) belongs to what answers now
    key = key || Map.get(st.at, who) || majority(st)
    v = key && elem(key, 0)

    f = %{
      kind: kind,
      who: who,
      key: key,
      detail: detail,
      t: t,
      expected: v in st.opts.expect_bad and kind in @answers
    }

    st = report(st, f)
    %{st | failures: [f | st.failures]} |> sec(&%{&1 | failures: &1.failures + 1})
  end

  defp handle(:second, st) do
    Process.send_after(self(), :second, 1_000)
    st |> print_second() |> done?()
  end

  defp handle({:DOWN, _, :process, pid, _}, st),
    do: done?(%{st | workers: MapSet.delete(st.workers, pid)})

  # a node's stats application answers from another start/2: it was restarted (in place, or not)
  defp stats_app(st, _from, _seq, nil, _served, _t), do: st

  defp stats_app(st, from, seq, app, served, t) do
    case st.app_now[from] do
      {s, a} when seq <= s or a == app ->
        st

      now ->
        if now,
          do:
            say(
              st,
              "\e[1m-- stats on #{from}: generation #{app} of its start/2 is running (#{clock(t, true)}), served #{served}\e[0m"
            )

        %{st | app_now: Map.put(st.app_now, from, {seq, app})}
    end
  end

  # A tick that counted the clients joined to its node (v9 on): every long-lived client of that
  # node is joined once they all answered, plus at most one brand-new client per loop (two, for
  # one that has just left and is still counted).
  defp census(st, from, seq, n, key, t) do
    mine = st.clients |> Map.keys() |> Enum.filter(&(Client.tag(&1) == from))
    all? = Enum.all?(mine, &Map.has_key?(st.at, &1))
    lo = if all?, do: length(mine), else: 0
    hi = length(mine) + 2 * st.opts.fresh

    if n < lo or n > hi,
      do:
        send(
          self(),
          {:failure, :census_wrong, "a tick", key,
           "#{from}: #{n} clients counted, expected #{lo}..#{hi}", t}
        )

    %{st | census: Map.put(st.census, {from, seq}, {n, t})}
  end

  # a release the nodes refused must never answer anything
  defp refused(st, {v, _}, who, t) do
    if v in st.opts.refused,
      do: send(self(), {:failure, :refused_release_answered, who, nil, "v#{v} answered", t})
  end

  # stopping: every client finishes the request it has in flight, then the run is over
  defp done?(st) do
    cond do
      not Client.stopping?() -> st
      MapSet.size(st.workers) == 0 -> {:done, st}
      Map.get(st, :stop_wait, 0) > 10 -> {:done, st}
      true -> Map.update(st, :stop_wait, 1, &(&1 + 1))
    end
  end

  # live: say when a new version starts answering on a node, and when all its clients are on it
  defp announce(st, who, key, t) do
    tag = Client.tag(who)
    mine = Enum.filter(st.at, fn {c, _} -> Client.tag(c) == tag end)
    on = Enum.count(mine, fn {_, k} -> k == key end)
    n = st.clients |> Map.keys() |> Enum.count(&(Client.tag(&1) == tag))
    first = Map.get(st, :first_on, %{})

    cond do
      on == 1 ->
        say(
          st,
          "\e[1m-- #{tag}: #{Fmt.show(key)} is answering (first client at #{clock(t, true)})\e[0m"
        )

        Map.put(st, :first_on, Map.put(first, tag, {key, t}))

      on == n ->
        {_, t0} = Map.get(first, tag, {key, t})

        say(
          st,
          "\e[1m-- #{tag}: all #{on} long-lived clients are on #{Fmt.show(key)}, #{t - t0} ms after the first\e[0m"
        )

        st

      true ->
        st
    end
  end

  def majority(st) do
    case Enum.frequencies(Map.values(st.at)) |> Enum.max_by(&elem(&1, 1), fn -> nil end) do
      {key, _} -> key
      nil -> nil
    end
  end

  defp report(st, f) do
    record(st, %{
      event: "failure",
      kind: f.kind,
      who: f.who,
      key: Fmt.show(f.key),
      detail: f.detail,
      t: f.t,
      expected: f.expected
    })

    # loud, but a flood (a bad release answers wrong hundreds of times a second) is cut short
    k = {div(f.t, 1000), f.kind}
    n = Map.get(st.printed, k, 0)

    cond do
      n < 3 ->
        {color, note} =
          if f.expected,
            do: {"\e[33m", " (expected: this release is the regression)"},
            else: {"\e[31;1m", ""}

        say(
          st,
          "#{color}FAILURE#{note}\e[0m #{clock(f.t, true)} #{Fmt.show(f.key)} #{f.kind} #{f.who}: #{f.detail}"
        )

      n == 3 ->
        say(st, "        ... more #{f.kind} this second")

      true ->
        :ok
    end

    %{st | printed: Map.put(st.printed, k, n + 1)}
  end

  defp sec(st, fun), do: %{st | sec: fun.(st.sec)}
  defp new_sec, do: %{replies: 0, lat: [], fresh: 0, ticks: 0, failures: 0, feed: 0, feed_lat: []}

  defp print_second(st) do
    s = st.sec
    {p50, p99, max} = pct(s.lat)
    bad = Enum.count(st.failures, &(not &1.expected))
    exp = length(st.failures) - bad
    fails = if bad > 0, do: "\e[31;1mFAILURES #{bad}\e[0m", else: "failures 0"
    exp = if exp > 0, do: " \e[33m(+#{exp} expected)\e[0m", else: ""
    # where the long-lived clients of each node are: "a v3/f3" => 6
    spread =
      st.at |> Enum.map(fn {c, k} -> "#{Client.tag(c)} #{Fmt.show(k)}" end) |> Enum.frequencies()

    on = spread |> Enum.sort() |> Enum.map_join(" ", fn {k, n} -> "#{k}x#{n}" end)

    say(
      st,
      "#{clock(Client.wall())}  #{String.pad_trailing(on, 30)} #{lpad(s.replies, 5)} req/s  " <>
        "p50 #{ms(p50)} p99 #{ms(p99)} max #{ms(max)} ms  new #{lpad(s.fresh, 2)}/s  " <>
        "ticks #{lpad(s.ticks, 4)}/s  feed #{lpad(s.feed, 4)}/s  #{fails}#{exp}"
    )

    record(st, %{
      event: "second",
      t: Client.wall(),
      replies: s.replies,
      p50_us: p50,
      p99_us: p99,
      max_us: max,
      fresh: s.fresh,
      ticks: s.ticks,
      feed: s.feed,
      failures: s.failures,
      on: spread
    })

    old = div(Client.wall(), 1000) - 2
    %{st | sec: new_sec(), printed: Map.reject(st.printed, fn {{t, _}, _} -> t < old end)}
  end

  # on a terminal in raw mode a newline does not return the carriage: write both
  def say(%{opts: %{quiet: true}}, _), do: :ok
  def say(%{opts: %{tty: true}}, text), do: IO.write("\r" <> text <> "\e[K\r\n")
  def say(_, text), do: IO.puts(text)

  def record(%{opts: %{out: nil}}, _), do: :ok
  def record(%{opts: %{out: io}}, event), do: IO.write(io, JSON.encode!(event) <> "\n")

  def pct([]), do: {0, 0, 0}

  def pct(lat) do
    s = Enum.sort(lat)
    n = length(s)
    {Enum.at(s, div(n, 2)), Enum.at(s, min(n - 1, round(n * 0.99))), List.last(s)}
  end

  def ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 1)
  def lpad(x, n), do: String.pad_leading(to_string(x), n)
  def rpad(x, n), do: String.pad_trailing(to_string(x), n)

  def clock(ms, millis? \\ false) do
    {_, {h, m, s}} = :calendar.system_time_to_local_time(ms, :millisecond)
    base = :io_lib.format("~2..0B:~2..0B:~2..0B", [h, m, s]) |> to_string()

    if millis?,
      do: base <> "." <> String.pad_leading("#{rem(ms, 1000)}", 3, "0"),
      else: base
  end
end

defmodule Report do
  @moduledoc """
  The analysis at the end, node by node. A MOVE is a version change seen by a node's long-lived
  clients: the first client that switches to a new key opens it, and every other long-lived
  client of that node must make the same switch within --converge-ms. A switch nobody else
  makes is a client that strayed on its own (a flip-flop); a client that never makes a switch
  the others made is held on an old version. Both are failures. Nodes move at different times
  (a roll goes node by node, a node can be left behind): each is judged on its own.
  """
  import Collector, only: [pct: 1, ms: 1, lpad: 2, rpad: 2, clock: 1, clock: 2, record: 2]

  def run(st, pg, served, finished) do
    w = st.opts.converge_ms
    all_switches = Enum.reverse(st.switches)

    nodes =
      for tag <- st.opts.tags, into: %{} do
        clients = st.clients |> Map.keys() |> Enum.filter(&(Client.tag(&1) == tag)) |> Enum.sort()
        switches = Enum.filter(all_switches, fn {_, who, _, _} -> Client.tag(who) == tag end)
        initial = initial_key(switches)
        {judged, conv_failures} = judge(moves(switches, w), clients, switches, finished, w)
        # only real moves change what is live; strays are listed with them, returns are not
        moves = Enum.filter(judged, &(&1.kind == :move))
        fresh = for {t, key, ^tag} <- Enum.reverse(st.fresh), do: {t, key}

        {tag,
         %{
           clients: clients,
           initial: initial,
           moves: moves,
           listed: Enum.filter(judged, &(&1.kind != :return)),
           conv_failures: conv_failures,
           fresh: fresh_check(fresh, initial, moves, tag),
           windows: windows(st, tag, initial, moves, finished)
         }}
      end

    for {tag, n} <- Enum.sort(nodes) do
      print_windows(tag, n.windows, st)
      print_moves(tag, n.listed, n.clients)
    end

    clients = st.clients |> Map.keys() |> Enum.sort()
    notices = notices(st, clients)
    notice_failures = Enum.flat_map(notices, & &1.failures)
    conv_failures = Enum.flat_map(nodes, fn {_, n} -> n.conv_failures end)
    fresh_failures = Enum.flat_map(nodes, fn {_, n} -> elem(n.fresh, 0) end)
    fresh_mixed = Enum.flat_map(nodes, fn {_, n} -> elem(n.fresh, 1) end)

    unexpected =
      (Enum.reject(st.failures, & &1.expected) |> Enum.reverse()) ++
        conv_failures ++ fresh_failures ++ notice_failures

    expected = Enum.filter(st.failures, & &1.expected)

    seen_tags =
      for {_, n} <- nodes,
          k <- [n.initial | Enum.map(n.moves, & &1.key)],
          k,
          uniq: true,
          do: elem(k, 0)

    n_replies = length(st.replies)
    n_fresh = length(st.fresh)

    moves_by_node =
      nodes |> Enum.sort() |> Enum.map_join(", ", fn {t, n} -> "#{t} #{length(n.moves)}" end)

    checks =
      [
        {"no failure outside the regression: no error, timeout, closed socket or channel, " <>
           "rejoin, wrong answer or gap (#{length(unexpected)} found)", unexpected == []},
        {"#{n_replies} replies on #{length(clients)} long-lived channels (#{st.opts.clients} per node) " <>
           "and #{n_fresh} brand-new clients, every answer verified here", n_replies > 0},
        {"on every node, every long-lived client reached the newest version after each move " <>
           "(moves: #{moves_by_node}), and none switched on its own (#{length(conv_failures)} problems)",
         conv_failures == []},
        {"every brand-new client got the version that was live on its node at that moment " <>
           "(#{length(fresh_failures)} did not; #{length(fresh_mixed)} that asked while their node " <>
           "switched got a reply mixing the two releases, tolerated: " <>
           "#{Enum.map_join(fresh_mixed, ", ", &"#{&1.node} #{&1.key} at #{clock(&1.t, true)}")})",
         fresh_failures == []}
      ] ++
        for v <- st.opts.expect_bad, v in seen_tags do
          n = Enum.count(expected, &(elem(&1.key, 0) == v))

          {"the regression (v#{v}) WAS visible from outside: #{n} wrong answers or gaps while it was live",
           n > 0}
        end ++
        for v <- st.opts.refused do
          {"v#{v}, a release the nodes had to refuse, never answered anything",
           not Enum.any?(
             st.failures,
             &(&1.kind == :refused_release_answered and &1.detail == "v#{v} answered")
           )}
        end ++
        cross_checks(st) ++
        feed_checks(st) ++
        stats_checks(st, served, n_replies + n_fresh) ++
        notice_checks(notices, clients, notice_failures) ++
        census_checks(st) ++ pg_checks(pg, n_replies + n_fresh)

    IO.puts("\n\e[1mChecks\e[0m")

    for {text, ok?} <- checks,
        do: IO.puts("  #{if ok?, do: "\e[32m[ok]\e[0m  ", else: "\e[31m[FAIL]\e[0m"} #{text}")

    if unexpected != [] do
      IO.puts("\n\e[31;1mFailures (first 20 of #{length(unexpected)}):\e[0m")

      for f <- Enum.take(unexpected, 20),
          do: IO.puts("  #{clock(f.t, true)} #{Fmt.show(f.key)} #{f.kind} #{f.who}: #{f.detail}")
    end

    ok? = Enum.all?(checks, &elem(&1, 1))

    paths =
      Map.new(nodes, fn {t, n} ->
        {t, Enum.map([n.initial | Enum.map(n.moves, & &1.key)], &Fmt.show/1)}
      end)

    path_text =
      paths
      |> Enum.sort()
      |> Enum.map_join("; ", fn {t, p} -> "#{t}: #{Enum.join(p, " -> ")}" end)

    IO.puts(
      if ok?,
        do:
          "\n\e[32;1mVERDICT: GREEN\e[0m  #{path_text}: no client saw anything it should not have.",
        else: "\n\e[31;1mVERDICT: RED\e[0m  #{path_text}: see the failures above."
    )

    record(st, %{
      event: "summary",
      ok: ok?,
      nodes:
        Map.new(nodes, fn {t, n} ->
          {t,
           %{
             path: paths[t],
             windows: n.windows,
             moves:
               Enum.map(n.moves, fn m ->
                 %{
                   from: Fmt.show(m.from),
                   to: Fmt.show(m.key),
                   at: m.start,
                   reached: map_size(m.members),
                   clients: length(n.clients),
                   missing: m.missing,
                   p50_ms: m.p50,
                   max_ms: m.max,
                   per_client: m.members |> Map.new(fn {c, t} -> {c, t - m.start} end)
                 }
               end)
           }}
        end),
      checks: Enum.map(checks, fn {t, ok} -> %{check: t, ok: ok} end),
      replies: n_replies,
      fresh: n_fresh,
      unexpected: length(unexpected),
      expected: length(expected),
      failures:
        Enum.map(unexpected, &%{kind: &1.kind, who: &1.who, key: Fmt.show(&1.key), t: &1.t}),
      pg:
        pg &&
          Map.new(pg, fn {k, v} -> {k, if(is_struct(v, MapSet), do: Enum.sort(v), else: v)} end),
      feed: feed_summary(st),
      stats: stats_summary(st, served),
      census: census_summary(st),
      cross: Map.new(st.cross, fn {{from, to}, n} -> {"#{from}->#{to}", n} end),
      mixed:
        Enum.map(st.mixed, fn {{from, v, to, key}, n} ->
          %{from: from, from_v: v, to: to, to_key: Fmt.show(key), ticks: n}
        end),
      notices: Enum.map(notices, &Map.drop(&1, [:failures])),
      fresh_mixed: fresh_mixed
    })

    ok?
  end

  defp initial_key(switches) do
    switches
    |> Enum.filter(fn {_, _, from, _} -> from == nil end)
    |> Enum.map(&elem(&1, 3))
    |> Enum.frequencies()
    |> Enum.max_by(&elem(&1, 1), fn -> {nil, 0} end)
    |> elem(0)
  end

  # every switch (after a client's first reply) belongs to the move to that key opened within
  # the last `w` ms, or opens a new one
  defp moves(switches, w) do
    switches
    |> Enum.reject(fn {_, _, from, _} -> from == nil end)
    |> Enum.reduce([], fn {t, who, from, key}, acc ->
      case Enum.find_index(acc, &(&1.key == key and t - &1.start <= w)) do
        nil -> [%{key: key, from: from, start: t, members: %{who => t}} | acc]
        i -> List.update_at(acc, i, &%{&1 | members: Map.put_new(&1.members, who, t)})
      end
    end)
    |> Enum.reverse()
  end

  # Each switch group is one of three things, decided by where the OTHER long-lived clients of
  # the node were just before it opened:
  #   :move   most clients that were not on the key yet followed it: a real version change.
  #           Any client that did not follow within `w` ms is HELD on an old version.
  #   :stray  most of them did not follow: the clients that switched did it on their own
  #           (a flip-flop). Reported once, here.
  #   :return the key is where most clients already were: stragglers or strays coming back.
  defp judge(moves, clients, switches, finished, w) do
    {judged, failures} =
      Enum.map_reduce(moves, [], fn m, fails ->
        before = Map.new(clients, &{&1, key_at(switches, &1, m.start - 1)})
        majority = before |> Map.values() |> Enum.frequencies() |> Enum.max_by(&elem(&1, 1))
        eligible = Enum.reject(clients, &(before[&1] == m.key))
        missing = Enum.reject(eligible, &Map.has_key?(m.members, &1))
        lat = m.members |> Map.values() |> Enum.map(&(&1 - m.start)) |> Enum.sort()
        pending? = finished - m.start < w

        kind =
          cond do
            elem(majority, 0) == m.key -> :return
            length(missing) * 2 > length(eligible) and not pending? -> :stray
            true -> :move
          end

        fails =
          case kind do
            :stray ->
              [
                fail(
                  :stray_switch,
                  m.members |> Map.keys() |> Enum.join(","),
                  m.key,
                  "switched #{Fmt.show(m.from)} -> #{Fmt.show(m.key)} on its own: " <>
                    "#{length(missing)} of the other clients did not follow (a flip-flop)",
                  m.start
                )
                | fails
              ]

            :move when missing != [] and not pending? ->
              Enum.map(missing, fn c ->
                stuck = key_at(switches, c, m.start + w)

                fail(
                  :held_on_old_version,
                  c,
                  stuck,
                  "still on #{Fmt.show(stuck)} #{w} ms after the others moved to #{Fmt.show(m.key)}",
                  m.start + w
                )
              end) ++ fails

            _ ->
              fails
          end

        {Map.merge(m, %{
           kind: kind,
           missing: if(pending? or kind != :move, do: [], else: missing),
           p50: Enum.at(lat, div(length(lat), 2)),
           max: List.last(lat)
         }), fails}
      end)

    {judged, Enum.reverse(failures)}
  end

  defp key_at(switches, client, t) do
    switches
    |> Enum.filter(fn {ts, who, _, _} -> who == client and ts <= t end)
    |> List.last()
    |> case do
      nil -> nil
      {_, _, _, key} -> key
    end
  end

  # A brand-new client must get the version that is live on its node when it asks. Within
  # 250 ms of a move either side of it is fine: the client's request and the switch race.
  defp fresh_check(fresh, initial, moves, tag) do
    results =
      Enum.map(fresh, fn {t, key} ->
        live = live_at(initial, moves, t)
        # the moves of this node whose switch overlaps this request: from 250 ms before its
        # first client switched to 250 ms after its last one did
        open = for m <- moves, t >= m.start - 250, t <= m.start + (m.max || 0) + 250, do: m
        either = for m <- open, k <- [m.from, m.key], do: k
        # a reply that mixes the two releases of such a move: one release's version number in
        # the other's reply format (see "What is and is not shown" in the README)
        mixed =
          for %{from: {fv, ff}, key: {tv, tf}} <- open, k <- [{fv, tf}, {tv, ff}], do: k

        cond do
          key == live or key in either ->
            :ok

          key in mixed ->
            {:mixed, %{node: tag, t: t, key: Fmt.show(key), live: Fmt.show(live)}}

          true ->
            {:fail,
             fail(
               :new_client_not_on_newest,
               "a new client on #{tag}",
               key,
               "got #{Fmt.show(key)} while #{Fmt.show(live)} was live",
               t
             )}
        end
      end)

    {for({:fail, f} <- results, do: f), for({:mixed, m} <- results, do: m)}
  end

  defp live_at(initial, moves, t),
    do:
      moves |> Enum.filter(&(&1.start <= t)) |> List.last() |> then(&((&1 && &1.key) || initial))

  defp fail(kind, who, key, detail, t),
    do: %{kind: kind, who: who, key: key, detail: detail, t: t, expected: false}

  # a window is the time between two moves of a node; its statistics come from that node's replies
  defp windows(st, tag, initial, moves, finished) do
    bounds =
      [{initial, st.started} | Enum.map(moves, &{&1.key, &1.start})]
      |> Enum.chunk_every(2, 1, [{nil, finished}])

    replies = for {t, lat, ^tag} <- Enum.reverse(st.replies), do: {t, lat}

    for [{key, from}, {_, to}] <- bounds do
      rs = for {t, lat} <- replies, t >= from and t < to, do: lat
      secs = max(to - from, 1) / 1000
      {p50, p99, max} = pct(rs)

      fails =
        Enum.filter(st.failures, &(&1.t >= from and &1.t < to and Client.tag(&1.who) == tag))

      %{
        key: Fmt.show(key),
        tag: key && elem(key, 0),
        from: from,
        to: to,
        secs: Float.round(secs, 1),
        replies: length(rs),
        per_sec: round(length(rs) / secs),
        p50_us: p50,
        p99_us: p99,
        max_us: max,
        nif: st.nifs |> Map.get(key, MapSet.new()) |> Enum.reject(&is_nil/1) |> Enum.join(","),
        unexpected: Enum.count(fails, &(not &1.expected)),
        expected: Enum.count(fails, & &1.expected)
      }
    end
  end

  defp print_windows(tag, windows, st) do
    IO.puts(
      "\n\e[1mPer version window on #{tag}\e[0m (between two moves; latency of #{tag}'s long-lived clients)"
    )

    IO.puts(
      "   answering   from      secs  replies  req/s  p50 ms  p99 ms  max ms  nif  failures"
    )

    for w <- windows do
      flag =
        if w.tag in st.opts.expect_bad,
          do: "  <- the regression",
          else: ""

      fails =
        "#{w.unexpected}" <> if(w.expected > 0, do: " (+#{w.expected} expected)", else: "")

      IO.puts(
        "   #{rpad(w.key, 10)}  #{clock(w.from)}  #{lpad(w.secs, 5)}  #{lpad(w.replies, 7)}  " <>
          "#{lpad(w.per_sec, 5)}  #{lpad(ms(w.p50_us), 6)}  #{lpad(ms(w.p99_us), 6)}  " <>
          "#{lpad(ms(w.max_us), 6)}  #{lpad(w.nif, 3)}  #{fails}#{flag}"
      )
    end
  end

  defp print_moves(tag, [], _), do: IO.puts("\n(no version change seen on #{tag})")

  defp print_moves(tag, moves, clients) do
    IO.puts(
      "\n\e[1mConvergence on #{tag}\e[0m: after each move, how long until each long-lived client " <>
        "(never reconnected) got its first reply in the new version and format"
    )

    IO.puts("   move                at            reached  p50 ms  max ms")

    for m <- moves do
      reached = "#{map_size(m.members)}/#{length(clients)}"

      bad =
        cond do
          m.kind == :stray ->
            "  \e[31mSTRAY: #{m.members |> Map.keys() |> Enum.join(",")} switched on its own\e[0m"

          m.missing != [] ->
            "  \e[31mHELD BACK: #{Enum.join(m.missing, ",")}\e[0m"

          true ->
            ""
        end

      IO.puts(
        "   #{rpad("#{Fmt.show(m.from)} -> #{Fmt.show(m.key)}", 18)}  #{clock(m.start, true)}  " <>
          "#{lpad(reached, 7)}  #{lpad(m.p50 || "-", 6)}  #{lpad(m.max || "-", 6)}#{bad}"
      )
    end
  end

  # -- across nodes: ticks, the TCP feed, the stats applications, the hooks, the census ------

  # every node's ticks reached the clients of the other nodes (one PubSub for the cluster)
  defp cross_checks(st) do
    pairs = for a <- st.opts.tags, b <- st.opts.tags, a != b, do: {a, b}

    if pairs == [] do
      []
    else
      counts = Enum.map(pairs, fn {a, b} -> "#{a}->#{b} #{Map.get(st.cross, {a, b}, 0)}" end)

      [
        {"cross-node: every node's ticks reached the long-lived clients of the other nodes, each " <>
           "node's sequence in order (#{Enum.join(counts, ", ")})",
         Enum.all?(pairs, &(Map.get(st.cross, &1, 0) > 0))}
      ]
    end
  end

  # one replacement of a node's feed process = one new server pid, seen by every connection
  defp feed_summary(st) do
    switches = Enum.reverse(st.feed_switches)

    replacements =
      switches
      |> Enum.group_by(fn {_, name, from, to} -> {Client.tag(name), from, to} end)
      |> Enum.map(fn {{tag, from, to}, list} ->
        %{
          node: tag,
          at: list |> Enum.map(&elem(&1, 0)) |> Enum.min(),
          from: from,
          to: to,
          conns: list |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length()
        }
      end)
      |> Enum.sort_by(& &1.at)

    %{
      conns: st.opts.feeds * length(st.opts.tags),
      per_node: st.opts.feeds,
      lines: st.feed_lines,
      replacements: replacements
    }
  end

  defp feed_checks(%{opts: %{feeds: 0}}), do: []

  defp feed_checks(st) do
    f = feed_summary(st)
    all? = Enum.all?(f.replacements, &(&1.conns == f.per_node))

    [
      {"TCP feed: #{f.lines} lines on #{f.conns} connections (#{f.per_node} per node) that stayed " <>
         "open, each answered once, in order and intact; a node's feed process was replaced " <>
         "#{length(f.replacements)} time(s), every connection to that node saw it",
       f.lines > 0 and all?}
    ]
  end

  # the generations of PulseStats.Application.start/2 a node's ticks reported, in tick order
  defp stats_apps(st, tag) do
    st.tick_apps
    |> Enum.filter(fn {{from, _}, _} -> from == tag end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
    |> Enum.dedup()
  end

  defp stats_summary(st, served) do
    known? = Enum.all?(Map.values(served.before) ++ Map.values(served.after), &is_integer/1)
    sum = fn m -> if known?, do: m |> Map.values() |> Enum.sum() end

    %{
      before: sum.(served.before),
      after: sum.(served.after),
      per_node:
        Map.new(st.opts.tags, &{&1, %{before: served.before[&1], after: served.after[&1]}}),
      apps: Map.new(st.opts.tags, &{&1, stats_apps(st, &1)})
    }
  end

  defp stats_checks(st, served, answered) do
    s = stats_summary(st, served)

    if is_integer(s.before) and is_integer(s.after) do
      gens = st.opts.tags |> Enum.map_join(", ", &"#{&1} #{Enum.join(s.apps[&1], " -> ")}")

      [
        {"stats applications: served #{s.before} -> #{s.after} over the nodes, exactly one per " <>
           "answer (#{s.after - s.before} counted, #{answered} answers); generations of their " <>
           "start/2 seen: #{gens}; never went backwards", s.after - s.before == answered}
      ]
    else
      [{"stats applications: could not be read (#{inspect(served)})", false}]
    end
  end

  # every notice any node's Pulse.Hooks broadcast must reach every long-lived client, on every node
  defp notices(st, clients) do
    st.notices
    |> Map.values()
    |> Enum.sort_by(& &1.first)
    |> Enum.map(fn n ->
      missing = Enum.reject(clients, &MapSet.member?(n.seen, &1))

      %{
        event: n.event,
        v: n.v,
        patch: n.patch,
        from: n.from,
        at: n.first,
        reached: length(clients) - length(missing),
        failures:
          for c <- missing do
            fail(
              :notice_missed,
              c,
              nil,
              "did not get #{n.from}'s notice #{n.event} #{n.patch}",
              n.first
            )
          end
      }
    end)
  end

  defp notice_checks(notices, clients, failures) do
    by_node =
      notices
      |> Enum.group_by(& &1.from)
      |> Enum.sort()
      |> Enum.map_join("; ", fn {from, ns} ->
        "#{from}: " <> Enum.map_join(ns, ", ", &"#{&1.event} v#{&1.v}")
      end)

    [
      {"hooks: #{length(notices)} notice(s) from the nodes' Pulse.Hooks (#{by_node}), each " <>
         "reached all #{length(clients)} long-lived clients on every node", failures == []}
    ]
  end

  defp census_summary(st) do
    counts = for {n, _} <- Map.values(st.census), do: n
    first = st.census |> Map.values() |> Enum.map(&elem(&1, 1)) |> Enum.min(fn -> nil end)

    %{
      ticks: length(counts),
      min: Enum.min(counts, fn -> nil end),
      max: Enum.max(counts, fn -> nil end),
      first_at: first
    }
  end

  defp census_checks(st) do
    case census_summary(st) do
      %{ticks: 0} ->
        []

      c ->
        bad = Enum.count(st.failures, &(&1.kind == :census_wrong))

        [
          {"census: #{c.ticks} ticks counted the clients joined to their node (#{c.min}..#{c.max}), " <>
             "#{bad} implausible", bad == 0}
        ]
    end
  end

  defp pg_checks(nil, _), do: [{"Postgres not checked (--no-pg, or no port known)", true}]

  defp pg_checks(pg, answered) do
    kept = MapSet.intersection(pg.backends_before, pg.backends_after)
    added = pg.rows_after - pg.rows_before

    [
      {"Postgres: the #{MapSet.size(pg.backends_before)} backends the nodes held at the start are the " <>
         "SAME processes at the end (#{MapSet.size(kept)} kept)",
       MapSet.size(pg.backends_before) > 0 and kept == pg.backends_before},
      {"Postgres: one row per answered request (#{added} rows added, #{answered} answers)",
       added == answered}
    ]
  end
end

defmodule Main do
  @switches [
    node: :keep,
    clients: :integer,
    fresh: :integer,
    pg_port: :integer,
    no_pg: :boolean,
    stop: :string,
    out: :string,
    expect_bad: :keep,
    refused: :keep,
    converge_ms: :integer,
    duration: :integer,
    quiet: :boolean,
    feeds: :integer
  ]

  def run(argv) do
    {o, _} = OptionParser.parse!(argv, strict: @switches)
    nodes = nodes(o)
    tags = Enum.map(nodes, &elem(&1, 0))
    n_clients = o[:clients] || 6
    fresh = o[:fresh] || 1
    feeds = o[:feeds] || 2
    pg_port = if o[:no_pg], do: nil, else: o[:pg_port] || from_ctl("pg_port")
    out = if o[:out], do: File.open!(o[:out], [:write, :utf8])

    opts = %{
      quiet: o[:quiet] || false,
      tty: tty() != nil,
      out: out,
      tags: tags,
      clients: n_clients,
      expect_bad: ints(o, :expect_bad, [7]),
      refused: ints(o, :refused, [4, 5, 12]),
      converge_ms: o[:converge_ms] || 2_000,
      fresh: fresh,
      feeds: feeds
    }

    # Postgres BEFORE the first request: every row added from now on must be one we see answered
    pg = pg_port && %{backends_before: Pg.backends(pg_port), rows_before: Pg.rows(pg_port)}
    # and each node's stats application: every answer from now on must be counted there once
    served = %{before: Map.new(nodes, fn {t, web, _} -> {t, Probe.served(web, t)} end)}

    IO.puts(
      "checking #{length(nodes)} node(s) (#{Enum.map_join(nodes, ", ", fn {t, w, f} -> "#{t}: ws #{w}, feed #{f}" end)}): " <>
        "#{n_clients} long-lived clients, #{fresh} loop(s) of brand-new ones and #{feeds} TCP feed " <>
        "connections per node; served #{inspect(served.before)}" <>
        if(pg,
          do:
            "; Postgres on #{pg_port}: #{MapSet.size(pg.backends_before)} backends, #{pg.rows_before} rows",
          else: ""
        )
    )

    stop_on(o[:stop], o[:duration])
    col = self()

    names =
      for {t, _, _} <- nodes,
          i <- 1..n_clients//1,
          do: {t, "#{t}-c#{String.pad_leading("#{i}", 2, "0")}"}

    port_of = Map.new(nodes, fn {t, web, feed} -> {t, {web, feed}} end)

    workers =
      for({t, name} <- names, do: spawn(fn -> Client.long(col, elem(port_of[t], 0), name) end)) ++
        for(
          {t, web, _} <- nodes,
          i <- 1..fresh//1,
          do: spawn(fn -> Client.fresh(col, web, t, i) end)
        ) ++
        for {t, _, feed} <- nodes,
            i <- 1..feeds//1,
            do: spawn(fn -> Feed.run(col, feed, "#{t}-f#{i}") end)

    Enum.each(workers, &Process.monitor/1)
    st = Collector.run(opts, workers, Map.new(names, &{elem(&1, 1), true}))
    finished = Client.wall()

    pg =
      pg && Map.merge(pg, %{backends_after: Pg.backends(pg_port), rows_after: Pg.rows(pg_port)})

    served =
      Map.put(served, :after, Map.new(nodes, fn {t, web, _} -> {t, Probe.served(web, t)} end))

    ok? = Report.run(st, pg, served, finished)
    if out, do: File.close(out)
    ok?
  end

  # --node a:4043:4044 (repeatable), else every node of the run `ctl.exs start` made, else one
  defp nodes(o) do
    case Keyword.get_values(o, :node) do
      [] ->
        case from_ctl("nodes") do
          %{} = ns ->
            for {t, n} <- Enum.sort(ns), do: {t, n["web"], n["feed"]}

          _ ->
            [{"a", 4043, 4044}]
        end

      specs ->
        for s <- specs do
          [t, web, feed] = String.split(s, ":")
          {t, String.to_integer(web), String.to_integer(feed)}
        end
    end
  end

  defp ints(o, key, default) do
    case Keyword.get_values(o, key) do
      [] ->
        default

      vs ->
        vs |> Enum.flat_map(&String.split(&1, ",", trim: true)) |> Enum.map(&String.to_integer/1)
    end
  end

  # a STOP file, --duration, SIGTERM, and on a terminal: q or Ctrl-C
  defp stop_on(file, duration) do
    if file, do: File.rm(file) && spawn(fn -> watch(file) end)
    if duration, do: spawn(fn -> Process.sleep(duration * 1000) && Client.stop!() end)
    # SIGTERM stops the run like Ctrl-C (and the verdict is still printed): replace the VM's
    # default handler, which would shut down at once
    System.trap_signal(:sigterm, fn -> Client.stop!() && :ok end)
    :gen_event.delete_handler(:erl_signal_server, :erl_signal_handler, :ok)

    case tty() do
      nil ->
        IO.puts("stops on #{if file, do: "#{file} appearing, or "}SIGTERM")

      {dev, flag} ->
        # Ctrl-C would open the VM's break menu: read the key ourselves instead
        {saved, 0} = System.cmd("stty", [flag, dev, "-g"])
        System.cmd("stty", [flag, dev, "-isig", "-icanon", "-echo", "min", "1"])
        :persistent_term.put(:saved_tty, {dev, flag, String.trim(saved)})
        IO.puts("press q or Ctrl-C to stop and get the verdict")
        spawn(&keys/0)
    end
  end

  defp watch(file),
    do: if(File.exists?(file), do: Client.stop!(), else: Process.sleep(200) && watch(file))

  defp keys do
    case IO.binread(:stdio, 1) do
      k when k in ["q", <<3>>] -> Client.stop!()
      :eof -> :ok
      _ -> keys()
    end
  end

  def restore_tty do
    with {dev, flag, saved} <- :persistent_term.get(:saved_tty, nil),
         do: System.cmd("stty", [flag, dev, saved])
  end

  defp tty do
    with {t, 0} <- System.cmd("ps", ["-o", "tty=", "-p", System.pid()]),
         t = String.trim(t),
         true <- t not in ["", "?", "??"] and File.exists?("/dev/" <> t) do
      {"/dev/" <> t, if(match?({:unix, :darwin}, :os.type()), do: "-f", else: "-F")}
    else
      _ -> nil
    end
  end

  defp from_ctl(key) do
    file = System.get_env("PULSE_RUN") || Path.join(System.tmp_dir!(), "hotcode_pulse.run.json")

    with {:ok, text} <- File.read(file),
         %{^key => v} <- JSON.decode!(text),
         do: v,
         else: (_ -> nil)
  end
end

ok? =
  try do
    Main.run(System.argv())
  after
    Main.restore_tty()
  end

System.halt(if ok?, do: 0, else: 1)
