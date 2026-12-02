defmodule TenVersions.Session.State do
  @moduledoc false
  defstruct socket: nil, n: 0, history: [], cents: 0
end

defmodule TenVersions.Session do
  @moduledoc """
  Version 9: the Ticker's child spec changes (50 ms, was 200): swapped, its tick count kept.
  """
  use Hotcode.Versioned, vsn: 9

  alias TenVersions.Session.State

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %State{socket: socket}}

  # --- state migration: one step per version, run in order on every live connection ---
  @impl true
  # v1 -> v2: shape only; Hotcode already reshaped the struct
  def migrate(1, s), do: s

  # v2 -> v3: shape only; Hotcode already reshaped the struct
  def migrate(2, s), do: s

  # v3 -> v4: the count in cents (a change of meaning)
  def migrate(3, s), do: %{s | cents: s.n * 100}

  # v4 -> v5: shape only; Hotcode already reshaped the struct
  def migrate(4, s), do: s

  # v5 -> v6: shape only; Hotcode already reshaped the struct
  def migrate(5, s), do: s

  # v6 -> v7: shape only; Hotcode already reshaped the struct
  def migrate(6, s), do: s

  # v7 -> v8: shape only; Hotcode already reshaped the struct
  def migrate(7, s), do: s

  # v8 -> v9: shape only; Hotcode already reshaped the struct
  def migrate(8, s), do: s

  # --- and back, for rollback ---
  @impl true
  def downgrade(9, s), do: s
  def downgrade(8, s), do: s
  def downgrade(7, s), do: s
  def downgrade(6, s), do: s
  def downgrade(5, s), do: s
  def downgrade(4, s), do: s
  def downgrade(3, s), do: s
  def downgrade(2, s), do: s

  @impl true
  def handle_info(:go, s) do
    :ok = :inet.setopts(s.socket, active: true)
    {:noreply, s}
  end

  def handle_info({:tcp, _socket, line}, s), do: command(String.trim(line), s)
  def handle_info({:tcp_closed, _socket}, s), do: {:stop, :normal, s}

  defp command("inc", s) do
    s = %{s | n: s.n + 1, history: Enum.take([s.n + 1 | s.history], 5), cents: s.cents + 100}

    reply(
      s,
      "v9 n=#{s.n} hist=#{length(s.history)} cents=#{s.cents} tick=#{TenVersions.Ticker.count()}"
    )
  end

  defp command("ver", s), do: reply(s, "v9")

  defp command("get", s),
    do:
      reply(
        s,
        "v9 n=#{s.n} hist=#{length(s.history)} cents=#{s.cents} tick=#{TenVersions.Ticker.count()}"
      )

  defp command(other, s), do: reply(s, "error unknown #{inspect(other)}")

  defp reply(s, text) do
    :gen_tcp.send(s.socket, text <> "\n")
    {:noreply, s}
  end
end
