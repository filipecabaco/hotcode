#!/usr/bin/env elixir
#
# An EXTERNAL OBSERVER: a separate OS process that knows nothing about Hotcode.
#
#   elixir observer.exs TCP_PORT WEB_PORT OUT_FILE STOP_FILE [CONNECTIONS_PER_KIND]
#
# It behaves like a crowd of real clients and writes every observation as a JSON line:
#
#   * N long-lived TCP connections and N long-lived LIVEVIEW sessions, each sending `inc`
#     every ~50 ms on the SAME connection for the whole run. A LiveView session is the real
#     thing: GET the page, read the CSRF token, session and static tokens, open the websocket
#     with the cookie, join the channel with `phx_join`, then send `event` messages and
#     answer the heartbeat. Pushes arrive as `push_event`s inside diffs.
#   * a prober that opens a brand new TCP connection and a brand new LiveView every 250 ms
#   * one more connection asking the native app how many checksums it has computed
#
# And it CHECKS what it receives, independently of the server, using only the replies:
#
#   * count:    each reply's count must be the previous count + 1 (every request applied once)
#   * checksum: each reply carries a checksum computed by the server's NIF; the observer
#               recomputes it (FNV-1a over "edge-N") and compares
#   * push:     the hub pushes "push seq=N"; N must advance by exactly 1 on every connection
#
# Replies look like:  v5 n=12 ck=3008955126 nif=2 hist=4 cents=1200

[tcp_port, web_port, out, stop | rest] = System.argv()
tcp_port = String.to_integer(tcp_port)
web_port = String.to_integer(web_port)
per_kind = (rest |> List.first() || "12") |> String.to_integer()

defmodule WS do
  @moduledoc "Minimal dependency-free WebSocket client (text frames only)."
  import Bitwise

  def connect(port, path, headers \\ []) do
    with {:ok, s} <-
           :gen_tcp.connect(
             ~c"127.0.0.1",
             port,
             [:binary, active: false, packet: :raw, nodelay: true],
             2_000
           ) do
      key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      :ok =
        :gen_tcp.send(
          s,
          "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n#{Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)}\r\n"
        )

      case read_head(s, "") do
        {:ok, "HTTP/1.1 101" <> _, rest} -> {:ok, %{sock: s, buf: rest}}
        other -> {:error, {:handshake, other}}
      end
    end
  end

  defp read_head(s, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      _ ->
        case :gen_tcp.recv(s, 0, 3_000) do
          {:ok, more} -> read_head(s, acc <> more)
          {:error, _} = e -> e
        end
    end
  end

  def close(%{sock: s}), do: :gen_tcp.close(s)

  def send_text(%{sock: s}, text) do
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(text)
    hdr = if len < 126, do: <<0x81, 0x80 ||| len>>, else: <<0x81, 0x80 ||| 126, len::16>>
    :gen_tcp.send(s, [hdr, mask, mask_payload(text, mask)])
  end

  defp mask_payload(data, key) do
    for {byte, i} <- Enum.with_index(:binary.bin_to_list(data)),
        into: <<>>,
        do: <<bxor(byte, :binary.at(key, rem(i, 4)))>>
  end

  def recv_text(conn, timeout \\ 3_000) do
    case frame(conn, timeout) do
      {:ok, 1, payload, conn} -> {:ok, payload, conn}
      {:ok, 9, _payload, conn} -> recv_text(conn, timeout)
      {:ok, 8, _, _} -> {:error, :closed}
      {:ok, _other, _, conn} -> recv_text(conn, timeout)
      {:error, _} = e -> e
    end
  end

  defp frame(conn, timeout) do
    with {:ok, <<b0, b1>>, conn} <- take(conn, 2, timeout),
         {:ok, len, conn} <- ext_len(b1 &&& 0x7F, conn, timeout),
         {:ok, payload, conn} <- take(conn, len, timeout) do
      {:ok, b0 &&& 0x0F, payload, conn}
    end
  end

  defp ext_len(126, conn, t),
    do: with({:ok, <<l::16>>, conn} <- take(conn, 2, t), do: {:ok, l, conn})

  defp ext_len(127, conn, t),
    do: with({:ok, <<l::64>>, conn} <- take(conn, 8, t), do: {:ok, l, conn})

  defp ext_len(l, conn, _), do: {:ok, l, conn}

  defp take(%{buf: buf} = conn, n, _t) when byte_size(buf) >= n do
    <<got::binary-size(^n), rest::binary>> = buf
    {:ok, got, %{conn | buf: rest}}
  end

  defp take(%{sock: s, buf: buf} = conn, n, t) do
    case :gen_tcp.recv(s, 0, t) do
      {:ok, more} -> take(%{conn | buf: buf <> more}, n, t)
      {:error, _} = e -> e
    end
  end
end

defmodule LV do
  @moduledoc """
  A LiveView client speaking the real protocol, behind the same two calls as a TCP socket:
  `send_line/2` and `recv_line/2` (replies come back as the text lines the TCP side uses).
  """

  def open(port) do
    with {:ok, page} <- http_get(port, "/"),
         {:ok, token} <- capture(page, ~r/name="csrf-token" content="([^"]+)"/),
         {:ok, id} <-
           capture(page, ~r/data-phx-main[^>]*?id="([^"]+)"|id="([^"]+)"[^>]*?data-phx-main/),
         {:ok, session} <- capture(page, ~r/data-phx-session="([^"]+)"/),
         {:ok, static} <- capture(page, ~r/data-phx-static="([^"]+)"/),
         {:ok, cookie} <- capture(page, ~r/set-cookie: ([^;]+);/i),
         {:ok, ws} <-
           WS.connect(
             port,
             "/live/websocket?_csrf_token=#{URI.encode_www_form(token)}&vsn=2.0.0",
             [
               {"Cookie", cookie}
             ]
           ) do
      topic = "lv:" <> id
      conn = %{ws: ws, topic: topic, ref: 1, beat: System.monotonic_time(:second)}

      join = [
        "1",
        "1",
        topic,
        "phx_join",
        %{
          "url" => "http://127.0.0.1:#{port}/",
          "params" => %{"_csrf_token" => token, "_mounts" => 0},
          "session" => session,
          "static" => static
        }
      ]

      WS.send_text(ws, JSON.encode!(join))
      await_join(conn)
    end
  end

  defp await_join(conn) do
    case WS.recv_text(conn.ws, 5_000) do
      {:ok, text, ws} ->
        case JSON.decode!(text) do
          [_, _, _, "phx_reply", %{"status" => "ok"}] -> {:ok, %{conn | ws: ws}}
          [_, _, _, "phx_reply", other] -> {:error, {:join_refused, other}}
          _ -> await_join(%{conn | ws: ws})
        end

      {:error, _} = e ->
        e
    end
  end

  def send_event(conn, event) do
    ref = conn.ref + 1

    msg = [
      "1",
      Integer.to_string(ref),
      conn.topic,
      "event",
      %{"type" => "click", "event" => event, "value" => %{}}
    ]

    with :ok <- WS.send_text(conn.ws, JSON.encode!(msg)), do: {:ok, %{conn | ref: ref}}
  end

  @doc "Next meaningful line: a reply (as `v3 n=1 ...`), a `push seq=N`, or an error."
  def recv(conn, timeout) do
    conn = heartbeat(conn)

    case WS.recv_text(conn.ws, timeout) do
      {:ok, text, ws} ->
        conn = %{conn | ws: ws}

        case JSON.decode!(text) do
          [_, _, _, "phx_reply", %{"status" => "ok", "response" => resp}] ->
            case reply_map(resp) do
              nil ->
                if path = System.get_env("LV_DEBUG"),
                  do:
                    File.write(
                      path,
                      "NILREPLY " <> inspect(resp, limit: 12, printable_limit: 200) <> "\n",
                      [:append]
                    )

                recv(conn, timeout)

              map ->
                {:ok, line(map), conn}
            end

          [_, _, _, "diff", %{"e" => events}] ->
            case Enum.find(events, &match?(["push", _], &1)) do
              ["push", %{"seq" => seq}] -> {:ok, "push seq=#{seq}", conn}
              _ -> recv(conn, timeout)
            end

          [_, _, _, event, _] when event in ["phx_error", "phx_close"] ->
            {:error, {:channel, event}}

          [_, _, _, "phx_reply", %{"status" => status}] when status != "ok" ->
            {:error, {:reply, status}}

          other ->
            if path = System.get_env("LV_DEBUG"),
              do:
                File.write(path, inspect(other, limit: 12, printable_limit: 200) <> "\n", [
                  :append
                ])

            recv(conn, timeout)
        end

      {:error, _} = e ->
        e
    end
  end

  # `{:reply, map, socket}` arrives inside the diff, under "r"; ignore the other replies
  defp reply_map(%{"diff" => %{"r" => %{} = map}}), do: map
  defp reply_map(_), do: nil

  defp line(%{"v" => v} = m) do
    "v#{v} " <>
      (m |> Map.delete("v") |> Enum.sort() |> Enum.map_join(" ", fn {k, x} -> "#{k}=#{x}" end))
  end

  defp line(m), do: m |> Enum.sort() |> Enum.map_join(" ", fn {k, x} -> "#{k}=#{x}" end)

  defp heartbeat(conn) do
    now = System.monotonic_time(:second)

    if now - conn.beat >= 20 do
      ref = conn.ref + 1

      WS.send_text(
        conn.ws,
        JSON.encode!([nil, Integer.to_string(ref), "phoenix", "heartbeat", %{}])
      )

      %{conn | ref: ref, beat: now}
    else
      conn
    end
  end

  defp http_get(port, path) do
    with {:ok, s} <- :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
      :gen_tcp.send(
        s,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nAccept: text/html\r\nConnection: close\r\n\r\n"
      )

      body = read_all(s, "")
      :gen_tcp.close(s)
      if body =~ "200 OK", do: {:ok, body}, else: {:error, {:http, String.slice(body, 0, 60)}}
    end
  end

  defp read_all(s, acc) do
    case :gen_tcp.recv(s, 0, 3_000) do
      {:ok, d} -> read_all(s, acc <> d)
      {:error, _} -> acc
    end
  end

  defp capture(text, re) do
    case Regex.run(re, text) do
      nil -> {:error, {:missing, Regex.source(re)}}
      [_ | groups] -> {:ok, groups |> Enum.find(&(&1 != "")) |> String.replace("&amp;", "&")}
    end
  end
end

defmodule Obs do
  import Bitwise

  def now_us, do: System.monotonic_time(:microsecond)
  def wall_ms, do: System.os_time(:millisecond)

  # The server's NIF computes FNV-1a/32 of "edge-N". The observer recomputes it independently.
  def fnv(bin),
    do:
      for(<<b <- bin>>,
        reduce: 2_166_136_261,
        do: (h -> rem(bxor(h, b) * 16_777_619, 4_294_967_296))
      )

  def log(file, event), do: IO.write(file, JSON.encode!(event) <> "\n")

  def parse(text) do
    kv = Regex.scan(~r/(\w+)=(\S+)/, text) |> Map.new(fn [_, k, v] -> {k, v} end)

    v =
      case Regex.run(~r/^v(\d+)/, text),
        do: (
          nil -> nil
          [_, v] -> String.to_integer(v)
        )

    {v, kv}
  end

  # --- one connection, either kind, behind the same four functions ---------------------------
  def open(:tcp, port) do
    with {:ok, s} <-
           :gen_tcp.connect(
             ~c"127.0.0.1",
             port,
             [:binary, packet: :line, active: false, nodelay: true],
             2_000
           ),
         do: {:ok, {:tcp, s}}
  end

  def open(:lv, port) do
    with {:ok, c} <- LV.open(port), do: {:ok, {:lv, c}}
  end

  def send_line({:tcp, s} = conn, text) do
    with :ok <- :gen_tcp.send(s, text <> "\n"), do: {:ok, conn}
  end

  def send_line({:lv, c} = conn, text) do
    with {:ok, c} <- LV.send_event(c, text), do: {:ok, put_elem(conn, 1, c)}
  end

  def recv_line({:tcp, s} = conn, t) do
    case :gen_tcp.recv(s, 0, t) do
      {:ok, line} -> {:ok, String.trim(line), conn}
      {:error, _} = e -> e
    end
  end

  def recv_line({:lv, c}, t) do
    case LV.recv(c, t) do
      {:ok, text, c} -> {:ok, text, {:lv, c}}
      {:error, _} = e -> e
    end
  end

  def close({:tcp, s}), do: :gen_tcp.close(s)
  def close({:lv, c}), do: WS.close(c.ws)

  # --- a long-lived connection ------------------------------------------------------------
  def long(file, kind, id, port, stop) do
    name = "#{kind}-#{id}"

    case open(kind, port) do
      {:ok, conn} ->
        log(file, %{kind: "open", conn: name, proto: kind, t: wall_ms()})
        loop(file, name, kind, conn, stop, %{n: nil, seq: nil})

      {:error, reason} ->
        log(file, %{kind: "error", conn: name, proto: kind, t: wall_ms(), reason: inspect(reason)})
    end
  end

  defp loop(file, name, kind, conn, stop, st) do
    if File.exists?(stop) do
      close(conn)
      log(file, %{kind: "close", conn: name, proto: kind, t: wall_ms()})
    else
      t0 = now_us()

      result =
        with {:ok, conn} <- send_line(conn, "inc"),
             do: await_reply(file, name, kind, conn, st, 3_000)

      case result do
        {:ok, text, conn, st} ->
          st = record_reply(file, name, kind, text, now_us() - t0, st)
          Process.sleep(40 + :rand.uniform(20))
          loop(file, name, kind, conn, stop, st)

        {:error, reason} ->
          log(file, %{
            kind: "error",
            conn: name,
            proto: kind,
            t: wall_ms(),
            reason: inspect(reason)
          })

          close(conn)
      end
    end
  end

  # pushes may arrive before the reply: record them, keep waiting for the reply line
  defp await_reply(file, name, kind, conn, st, timeout, deadline \\ nil) do
    deadline = deadline || now_us() + timeout * 1000
    remaining = div(deadline - now_us(), 1000)

    if remaining <= 0 do
      {:error, :reply_timeout}
    else
      case recv_line(conn, remaining) do
        {:ok, "push seq=" <> seq, conn} ->
          seq = String.to_integer(seq)
          gap? = st.seq != nil and seq != st.seq + 1
          log(file, %{kind: "push", conn: name, proto: kind, t: wall_ms(), seq: seq, gap: gap?})
          await_reply(file, name, kind, conn, %{st | seq: seq}, timeout, deadline)

        {:ok, text, conn} ->
          {:ok, text, conn, st}

        {:error, _} = e ->
          e
      end
    end
  end

  defp record_reply(file, name, kind, text, lat, st) do
    {v, kv} = parse(text)
    n = kv["n"] && String.to_integer(kv["n"])
    ck = kv["ck"] && String.to_integer(kv["ck"])

    ck_ok = ck != nil and n != nil and ck == fnv("edge-#{n}")
    gap = if st.n && n && n != st.n + 1, do: %{expected: st.n + 1, got: n}, else: nil

    log(file, %{
      kind: "reply",
      conn: name,
      proto: kind,
      t: wall_ms(),
      v: v,
      n: n,
      nif: kv["nif"] && String.to_integer(kv["nif"]),
      ck_ok: ck_ok,
      gap: gap,
      lat_us: lat,
      cents: kv["cents"],
      hist: kv["hist"],
      streak: kv["streak"]
    })

    %{st | n: n || st.n}
  end

  # --- brand new connections, one request each --------------------------------------------
  def fresh(file, tcp_port, web_port, stop) do
    unless File.exists?(stop) do
      for {kind, port} <- [tcp: tcp_port, lv: web_port] do
        with {:ok, conn} <- open(kind, port),
             {:ok, conn} <- send_line(conn, "inc"),
             {:ok, text, conn, _} <-
               await_reply(file, "fresh-#{kind}", kind, conn, %{n: nil, seq: nil}, 2_000) do
          {v, kv} = parse(text)
          n = kv["n"] && String.to_integer(kv["n"])
          ck_ok = kv["ck"] != nil and n != nil and String.to_integer(kv["ck"]) == fnv("edge-#{n}")

          log(file, %{
            kind: "fresh",
            proto: kind,
            t: wall_ms(),
            v: v,
            nif: kv["nif"] && String.to_integer(kv["nif"]),
            ck_ok: ck_ok
          })

          close(conn)
        else
          {:error, reason} ->
            log(file, %{kind: "fresh_error", proto: kind, t: wall_ms(), reason: inspect(reason)})
        end
      end

      Process.sleep(250)
      fresh(file, tcp_port, web_port, stop)
    end
  end

  # --- the native app's call counter, to see its state survive its own restart --------------
  def stats(file, port, stop) do
    {:ok, {:tcp, s} = conn} = open(:tcp, port)
    stats_loop(file, conn, s, stop)
  end

  defp stats_loop(file, conn, s, stop) do
    if File.exists?(stop) do
      close(conn)
    else
      :gen_tcp.send(s, "stats\n")
      read_stats(file, s)
      Process.sleep(300)
      stats_loop(file, conn, s, stop)
    end
  end

  defp read_stats(file, s) do
    case :gen_tcp.recv(s, 0, 3_000) do
      {:ok, "push seq=" <> _} ->
        read_stats(file, s)

      {:ok, "calls=" <> rest} ->
        [n | _] = String.split(rest)
        log(file, %{kind: "stats", t: wall_ms(), calls: String.to_integer(n)})

      _ ->
        :ok
    end
  end
end

{:ok, file} = File.open(out, [:write, :delayed_write])
parent = self()

workers =
  for kind <- [:tcp, :lv], id <- 1..per_kind do
    port = if kind == :tcp, do: tcp_port, else: web_port

    spawn_link(fn ->
      Obs.long(file, kind, id, port, stop)
      send(parent, :done)
    end)
  end ++
    [
      spawn_link(fn ->
        Obs.fresh(file, tcp_port, web_port, stop)
        send(parent, :done)
      end),
      spawn_link(fn ->
        Obs.stats(file, tcp_port, stop)
        send(parent, :done)
      end)
    ]

for _ <- workers,
    do:
      (receive do
         :done -> :ok
       end)

File.close(file)
