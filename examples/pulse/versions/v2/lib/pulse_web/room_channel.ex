defmodule PulseWeb.RoomChannel do
  @moduledoc "One process per joined client, holding its `Pulse.Counter` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("room:lobby", %{"client" => client}, socket) do
    {:ok, %{v: Pulse.version()}, assign(socket, client: client, counter: %Pulse.Counter{})}
  end

  # v2 reply: tagged with the version, `n` renamed `count`, and `prev`, the checksum this
  # client got last time (read from the field the deploy added to the live counter)
  @impl true
  def handle_in("inc", _payload, socket) do
    prev = socket.assigns.counter.last
    {counter, ck} = Pulse.Counter.bump(socket.assigns.counter, socket.assigns.client)
    reply = %{v: Pulse.version(), count: counter.n, ck: ck, prev: prev}
    {:reply, {:ok, reply}, assign(socket, :counter, counter)}
  end
end
