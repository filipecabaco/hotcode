defmodule Demo.Udp do
  @moduledoc """
  A UDP server: one process, one socket on a fixed port, and every device's count in its state.

  With TCP a client has a socket of its own. Here they all share this one, so replacing this
  process (v12) concerns every device at once. `Hotcode.UDP.open/2` is what lets the replacement
  take over the socket its predecessor still has open; with `:gen_udp.open/2` it would fail with
  `:eaddrinuse`.

  No timers in here: the replacement's `init/1` would start a second one beside a tick the old
  process had not handled yet, which a swap re-sends.
  """
  use Hotcode.Versioned, vsn: 1

  @port 4001
  @forget_ms 10_000

  def port, do: @port

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, nil, Keyword.put(opts, :name, __MODULE__))

  @impl true
  def init(nil) do
    {:ok, socket} = Hotcode.UDP.open(@port, [:binary, active: true, recbuf: 512 * 1024])
    {:ok, %{socket: socket, opened_at: now(), devices: %{}, seen: 0}}
  end

  @impl true
  def handle_info({:udp, _, ip, port, datagram}, st) do
    case JSON.decode(datagram) do
      {:ok, %{"id" => id, "seq" => seq} = device} ->
        {:noreply, answer(st, ip, port, id, seq, device)}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  defp answer(st, ip, port, id, seq, device) do
    {n, _} = Map.get(st.devices, id, {0, 0})
    n = n + 1

    reply = %{seq: seq, n: n, v: Demo.version(), node: node(), epoch: Demo.Tables.epoch()}
    :gen_udp.send(st.socket, ip, port, JSON.encode!(reply))
    Demo.Tables.udp(id, n, device, {inspect(self()), st.opened_at})

    forget(%{st | devices: Map.put(st.devices, id, {n, now()}), seen: st.seen + 1})
  end

  # devices that went quiet, looked for now and then
  defp forget(%{seen: seen} = st) when rem(seen, 256) == 0,
    do: %{st | devices: Map.reject(st.devices, fn {_, {_, at}} -> now() - at > @forget_ms end)}

  defp forget(st), do: st

  defp now, do: System.system_time(:millisecond)
end
