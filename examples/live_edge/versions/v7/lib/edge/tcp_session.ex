defmodule Edge.TcpSession.State do
  @moduledoc false
  defstruct socket: nil, c: nil
end

defmodule Edge.TcpSession do
  @moduledoc """
  One process per TCP connection (version 7 of this module).

      inc    -> one counted request: a NIF checksum and a Postgres row
      stats  -> checksums computed by the NIF, rows in Postgres
  """
  use Hotcode.Versioned, vsn: 7

  alias Edge.TcpSession.State

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %State{socket: socket, c: Edge.Counter.new()}}

  # --- state migration, one step per version, run on every live connection ---
  @impl true
  # vsn 1 -> 2: shape only (Hotcode already reshaped the structs)
  def migrate(1, s), do: s

  # vsn 2 -> 3: shape only (Hotcode already reshaped the structs)
  def migrate(2, s), do: s

  # vsn 3 -> 4: shape only (Hotcode already reshaped the structs)
  def migrate(3, s), do: s

  # vsn 4 -> 5: shape only (Hotcode already reshaped the structs)
  def migrate(4, s), do: s

  # vsn 5 -> 6: shape only (Hotcode already reshaped the structs)
  def migrate(5, s), do: s

  # vsn 6 -> 7: shape only (Hotcode already reshaped the structs)
  def migrate(6, s), do: s

  # --- and back, for rollback ---
  @impl true
  def downgrade(7, s), do: s
  def downgrade(6, s), do: s
  def downgrade(5, s), do: s
  def downgrade(4, s), do: s
  def downgrade(3, s), do: s
  def downgrade(2, s), do: s

  @impl true
  def handle_info(:go, s) do
    :ok = :inet.setopts(s.socket, active: true)
    Edge.Hub.subscribe(self())
    {:noreply, s}
  end

  def handle_info({:push, seq}, s), do: reply(s, "push seq=#{seq}")
  def handle_info({:tcp, _socket, line}, s), do: command(String.trim(line), s)
  def handle_info({:tcp_closed, _socket}, s), do: {:stop, :normal, s}

  defp command("inc", s) do
    {c, r} = Edge.Counter.bump(s.c, inspect(self()))
    reply(%{s | c: c}, text(r))
  end

  defp command("stats", s),
    do: reply(s, "calls=#{Native.Stats.count()} events=#{Edge.Events.count()}")

  defp command(other, s), do: reply(s, "error unknown #{inspect(other)}")

  # "v3 ck=... n=... nif=..." : the version tag first, then every other field
  defp text(%{v: v} = r),
    do:
      "v#{v} " <>
        (r |> Map.delete(:v) |> Enum.sort() |> Enum.map_join(" ", fn {k, x} -> "#{k}=#{x}" end))

  defp reply(s, text) do
    :gen_tcp.send(s.socket, text <> "\n")
    {:noreply, s}
  end
end
