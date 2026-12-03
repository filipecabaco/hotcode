defmodule Pulse.Census do
  @moduledoc """
  How many clients are joined to `room:lobby`, recounted ten times a second so that nobody
  else has to scan the PubSub registry.

  NEW in versions/v8, which only ADDS it to the supervision tree; nothing calls it yet. The
  first caller (the Ticker) ships in versions/v9. Children are started after the deploy's
  processes resume, so code in the same deploy could call it before it exists: add the
  child first, use it in the next deploy (expand, then contract).
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The last count, or nil while there is no census (callers tolerate the gap)."
  def count do
    GenServer.call(__MODULE__, :count, 1_000)
  catch
    :exit, _ -> nil
  end

  @impl true
  def init(nil), do: {:ok, recount(%{clients: 0})}

  @impl true
  def handle_call(:count, _from, s), do: {:reply, s.clients, s}

  @impl true
  def handle_info(:recount, s), do: {:noreply, recount(s)}

  defp recount(s) do
    Process.send_after(self(), :recount, 100)
    %{s | clients: Registry.count_match(Pulse.PubSub, "room:lobby", :_)}
  end
end
