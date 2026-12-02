#!/usr/bin/env elixir
#
# An EXTERNAL OBSERVER: a separate OS process that knows nothing about Hotcode.
#
#   elixir observer.exs PORT OUT_FILE STOP_FILE
#
# It watches a TCP service from the outside, the way a real client would, and writes every
# observation as a JSON line to OUT_FILE until STOP_FILE exists:
#
#   * "long":  ONE connection kept open the whole time, sending `inc` every 20 ms.
#              This is the one that proves state and socket continuity.
#   * "fresh": a brand new connection every 100 ms sending one `inc`.
#              This shows what version NEW connections get.
#
# Everything is parsed from the replies alone ("v3 n=12 hist=3 cents=1200 tick=40 born=v10").

[port, out, stop] = System.argv()
port = String.to_integer(port)

defmodule Observer do
  def now_us, do: System.monotonic_time(:microsecond)
  def wall_ms, do: System.os_time(:millisecond)

  def parse(line) do
    kv = Regex.scan(~r/(\w+)=(\S+)/, line) |> Map.new(fn [_, k, v] -> {k, v} end)
    [_, v] = Regex.run(~r/^v(\d+)/, line)
    Map.put(kv, "v", String.to_integer(v))
  end

  def log(file, event), do: IO.write(file, JSON.encode!(event) <> "\n")

  # one persistent connection, the same socket for the whole run
  def long(file, port, stop) do
    opts = [:binary, packet: :line, active: false, nodelay: true]
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, opts)

    log(file, %{
      kind: "long_open",
      t: wall_ms(),
      local_port: sock |> :inet.sockname() |> elem(1) |> elem(1)
    })

    loop(file, sock, stop, nil)
  end

  defp loop(file, sock, stop, last_n) do
    if File.exists?(stop) do
      :gen_tcp.close(sock)
      log(file, %{kind: "long_close", t: wall_ms()})
    else
      t0 = now_us()
      :ok = :gen_tcp.send(sock, "inc\n")

      case :gen_tcp.recv(sock, 0, 3_000) do
        {:ok, line} ->
          lat = now_us() - t0
          p = parse(String.trim(line))
          n = String.to_integer(p["n"])
          # the invariant an outside client can check: every inc is applied exactly once
          gap = if last_n && n != last_n + 1, do: %{expected: last_n + 1, got: n}, else: nil

          log(file, %{
            kind: "long",
            t: wall_ms(),
            v: p["v"],
            n: n,
            lat_us: lat,
            cents: p["cents"] && String.to_integer(p["cents"]),
            tick: p["tick"] && String.to_integer(p["tick"]),
            born: p["born"],
            gap: gap
          })

          Process.sleep(20)
          loop(file, sock, stop, n)

        {:error, reason} ->
          # a dropped connection would be recorded here; the run would then be a failure
          log(file, %{kind: "long_error", t: wall_ms(), reason: inspect(reason)})
          :gen_tcp.close(sock)
      end
    end
  end

  def fresh(file, port, stop) do
    unless File.exists?(stop) do
      with {:ok, sock} <-
             :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false], 1_000),
           :ok <- :gen_tcp.send(sock, "inc\n"),
           {:ok, line} <- :gen_tcp.recv(sock, 0, 1_000) do
        p = parse(String.trim(line))
        log(file, %{kind: "fresh", t: wall_ms(), v: p["v"], born: p["born"]})
        :gen_tcp.close(sock)
      else
        {:error, reason} ->
          log(file, %{kind: "fresh_error", t: wall_ms(), reason: inspect(reason)})
      end

      Process.sleep(100)
      fresh(file, port, stop)
    end
  end
end

{:ok, file} = File.open(out, [:write, :delayed_write])
parent = self()

long =
  spawn_link(fn ->
    Observer.long(file, port, stop)
    send(parent, :long_done)
  end)

fresh =
  spawn_link(fn ->
    Observer.fresh(file, port, stop)
    send(parent, :fresh_done)
  end)

for _ <- [long, fresh] do
  receive do
    :long_done -> :ok
    :fresh_done -> :ok
  end
end

File.close(file)
