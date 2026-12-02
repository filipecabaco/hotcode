defmodule TenVersions.Session.State do
  @moduledoc false
  defstruct socket: nil, n: 0, history: []
end

defmodule TenVersions.Session do
  @moduledoc """
  Version 2: the State struct gains `history`: migrated by Hotcode with no code.
  """
  use Hotcode.Versioned, vsn: 2

  alias TenVersions.Session.State

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %State{socket: socket}}

  # --- state migration: one step per version, run in order on every live connection ---
  @impl true
  # v1 -> v2: shape only; Hotcode already reshaped the struct
  def migrate(1, s), do: s

  # --- and back, for rollback ---
  @impl true
  def downgrade(2, s), do: s

  @impl true
  def handle_info(:go, s) do
    :ok = :inet.setopts(s.socket, active: true)
    {:noreply, s}
  end

  def handle_info({:tcp, _socket, line}, s), do: command(String.trim(line), s)
  def handle_info({:tcp_closed, _socket}, s), do: {:stop, :normal, s}

  defp command("inc", s) do
    s = %{s | n: s.n + 1, history: Enum.take([s.n + 1 | s.history], 5)}
    reply(s, "v2 n=#{s.n}")
  end

  defp command("ver", s), do: reply(s, "v2")
  defp command(other, s), do: reply(s, "error unknown #{inspect(other)}")

  defp reply(s, text) do
    :gen_tcp.send(s.socket, text <> "\n")
    {:noreply, s}
  end
end
