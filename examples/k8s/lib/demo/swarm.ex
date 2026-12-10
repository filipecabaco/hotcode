defmodule Demo.Swarm do
  @moduledoc """
  The clients (ROLE=swarm): Docker containers outside the cluster, which come in through its
  LoadBalancer. Each client holds ONE websocket to the `demo` Service, joins
  its own channel once and streams a random walk, four readings a second. It checks every reply
  itself: `n` must rise by exactly one. A closed socket is a reconnect, a wrong `n` is an error;
  both are sent along with the next reading so the dashboard can show them.

  A few more per pod speak HTTP/1.1 and HTTP/2 (`Demo.Swarm.Http`), HTTP/3 (`Demo.Swarm.H3`)
  and plain UDP (`Demo.Swarm.Udp`).

  This code is never hot-upgraded: it plays the part of users' browsers and devices.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    cfg = Application.fetch_env!(:demo, __MODULE__)
    pod = Application.get_env(:demo, :pod)

    children =
      for {kind, run, count} <- [
            {:ws, &__MODULE__.client/2, cfg[:clients]},
            {:h1, &Demo.Swarm.Http.client(:http1, &1, &2), cfg[:h1]},
            {:h2, &Demo.Swarm.Http.client(:http2, &1, &2), cfg[:h2]},
            {:h3, &Demo.Swarm.H3.client/2, cfg[:h3]},
            {:udp, &Demo.Swarm.Udp.client/2, cfg[:udp]}
          ],
          i <- 1..count//1 do
        id = "#{pod |> String.split("-") |> List.last()}-#{i}"

        Supervisor.child_spec({Task, fn -> run.(cfg, id) end},
          id: {kind, i},
          restart: :permanent
        )
      end

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 1_000)
  end

  def client(cfg, id) do
    Process.put(:demo_topic, "stream:" <> id)
    Process.sleep(:rand.uniform(2_000))
    loop(cfg, %{id: id, reconnects: 0, errors: 0, epoch: nil, value: :rand.uniform() * 100})
  end

  defp loop(cfg, st) do
    case session(cfg, st) do
      # an established session dropped: that is what a deploy must never cause
      {:dropped, st} ->
        Process.sleep(500)
        loop(cfg, %{st | reconnects: st.reconnects + 1})

      # never got in (the server is not up yet): try again, it is not a reconnect
      {:closed, st} ->
        Process.sleep(1_000)
        loop(cfg, st)
    end
  end

  defp session(cfg, st) do
    with {:ok, ws} <- WS.connect(cfg[:host], cfg[:port], "/socket/websocket?vsn=2.0.0"),
         :ok <- push(ws, "1", "phx_join", stats(st)),
         {:ok, joined, ws} <- await(ws, "1", 5_000) do
      st = epoch(st, joined["epoch"])
      stream(ws, st, 0, 2, System.monotonic_time(:millisecond))
    else
      _ -> {:closed, st}
    end
  end

  defp stream(ws, st, n, ref, hb) do
    Process.sleep(200 + :rand.uniform(100))
    value = st.value |> Kernel.+((:rand.uniform() - 0.5) * 8) |> max(0.0) |> min(100.0)
    st = %{st | value: value}
    hb = heartbeat(ws, hb)

    with :ok <- push(ws, "#{ref}", "reading", Map.put(stats(st), :value, value)),
         {:ok, %{"n" => got} = reply, ws} <- await(ws, "#{ref}", 5_000) do
      st = if got == n + 1, do: st, else: %{st | errors: st.errors + 1}
      st = epoch(st, reply["epoch"])
      stream(ws, st, got, ref + 1, hb)
    else
      _ ->
        WS.close(ws)
        {:dropped, st}
    end
  end

  # The first epoch a client sees is where it starts; a newer one means the demo's counters were
  # reset: zero ours, keep the connection and the sequence.
  defp epoch(st, nil), do: st
  defp epoch(%{epoch: nil} = st, e), do: %{st | epoch: e}
  defp epoch(%{epoch: e} = st, e), do: st
  defp epoch(st, e) when e > st.epoch, do: %{st | epoch: e, errors: 0, reconnects: 0}
  defp epoch(st, _), do: st

  defp stats(st), do: %{reconnects: st.reconnects, errors: st.errors}

  defp heartbeat(ws, hb) do
    now = System.monotonic_time(:millisecond)

    if now - hb > 20_000 do
      WS.send_text(ws, JSON.encode!([nil, "hb", "phoenix", "heartbeat", %{}]))
      now
    else
      hb
    end
  end

  # every client joins its own topic, "stream:<id>" (set once in client/2)
  defp push(ws, ref, event, payload),
    do: WS.send_text(ws, JSON.encode!(["1", ref, Process.get(:demo_topic), event, payload]))

  # waits for the reply to `ref`, ignoring broadcasts and heartbeat replies
  defp await(ws, ref, timeout) do
    case WS.recv(ws, timeout) do
      {:ok, frame, ws} ->
        case JSON.decode!(frame) do
          [_, ^ref, _, "phx_reply", %{"status" => "ok", "response" => resp}] -> {:ok, resp, ws}
          [_, ^ref, _, "phx_reply", _] -> {:error, :reply}
          [_, _, _, "phx_error", _] -> {:error, :channel}
          [_, _, _, "phx_close", _] -> {:error, :channel}
          _ -> await(ws, ref, timeout)
        end

      error ->
        error
    end
  end
end

defmodule WS do
  @moduledoc "A minimal dependency-free websocket client (from examples/pulse/check.exs)."
  import Bitwise

  def connect(host, port, path) do
    opts = [:binary, active: false, packet: :raw, nodelay: true]

    with {:ok, s} <- :gen_tcp.connect(String.to_charlist(host), port, opts, 3_000) do
      key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      :gen_tcp.send(
        s,
        "GET #{path} HTTP/1.1\r\nHost: #{host}:#{port}\r\nUpgrade: websocket\r\n" <>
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
      [h, rest] -> {:ok, h, rest}
      _ -> with {:ok, more} <- :gen_tcp.recv(s, 0, 3_000), do: head(s, acc <> more)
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
