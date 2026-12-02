defmodule TenVersions.Session.State do
  @moduledoc false
  defstruct socket: nil, n: 0
end

defmodule TenVersions.Session do
  @moduledoc """
  Version 1: baseline: a counter, replying `v1 n=N`.
  """
  use Hotcode.Versioned, vsn: 1

  alias TenVersions.Session.State

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %State{socket: socket}}

  # --- state migration: one step per version, run in order on every live connection ---
  @impl true
  # (nothing to migrate from: this is version 1)
  def migrate(_, s), do: s

  # --- and back, for rollback ---
  @impl true
  def downgrade(_, s), do: s

  @impl true
  def handle_info(:go, s) do
    :ok = :inet.setopts(s.socket, active: true)
    {:noreply, s}
  end

  def handle_info({:tcp, _socket, line}, s), do: command(String.trim(line), s)
  def handle_info({:tcp_closed, _socket}, s), do: {:stop, :normal, s}

  defp command("inc", s) do
    s = %{s | n: s.n + 1}
    reply(s, "v1 n=#{s.n}")
  end

  defp command("ver", s), do: reply(s, "v1")
  defp command(other, s), do: reply(s, "error unknown #{inspect(other)}")

  defp reply(s, text) do
    :gen_tcp.send(s.socket, text <> "\n")
    {:noreply, s}
  end
end
