defmodule PulseWeb.RoomChannel do
  @moduledoc "One process per joined client, holding its `Pulse.Counter` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("room:lobby", %{"client" => client}, socket) do
    {:ok, %{v: Pulse.version()}, assign(socket, client: client, counter: %Pulse.Counter{})}
  end

  @impl true
  def handle_in("inc", _payload, socket) do
    {counter, ck} = Pulse.Counter.bump(socket.assigns.counter, socket.assigns.client)
    {:reply, {:ok, %{n: counter.n, ck: ck}}, assign(socket, :counter, counter)}
  end
end
