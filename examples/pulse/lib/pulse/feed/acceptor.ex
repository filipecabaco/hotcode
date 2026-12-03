defmodule Pulse.Feed.Acceptor do
  @moduledoc """
  Owns the feed's LISTENING socket and gives every accepted connection to `Pulse.Feed`.
  A listening socket is never handed off (the replacement's own init must bind the port),
  which is why it lives in this process and not in the one that is swapped.

  It accepts with a short timeout in a loop, so that it keeps answering system messages.
  A connection accepted during the few milliseconds in which `Pulse.Feed` is being replaced
  may be closed (the feed process it was given to is gone); clients reconnect.
  """
  use GenServer

  def start_link(port), do: GenServer.start_link(__MODULE__, port, name: __MODULE__)

  @impl true
  def init(port) do
    opts = [:binary, packet: :line, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(port, opts)
    send(self(), :accept)
    {:ok, listener}
  end

  @impl true
  def handle_info(:accept, listener) do
    case :gen_tcp.accept(listener, 50) do
      {:ok, socket} -> hand_over(socket)
      {:error, :timeout} -> :ok
    end

    send(self(), :accept)
    {:noreply, listener}
  end

  defp hand_over(socket) do
    with pid when is_pid(pid) <- Process.whereis(Pulse.Feed),
         :ok <- :gen_tcp.controlling_process(socket, pid),
         :ok <- Pulse.Feed.adopt(pid, socket) do
      :ok
    else
      _ -> :gen_tcp.close(socket)
    end
  catch
    :exit, _ -> :gen_tcp.close(socket)
  end
end
