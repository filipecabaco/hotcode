defmodule PulseWeb.RoomChannel do
  @moduledoc "One process per joined client, holding its `Pulse.Counter` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("room:lobby", %{"client" => client}, socket) do
    {:ok, %{v: Pulse.version()}, assign(socket, client: client, counter: %Pulse.Counter{})}
  end

  # v3 reply: the checksum becomes an object that also says which Rust library computed it
  @impl true
  def handle_in("inc", _payload, socket) do
    prev = socket.assigns.counter.last
    {counter, ck} = Pulse.Counter.bump(socket.assigns.counter, socket.assigns.client)

    reply = %{
      v: Pulse.version(),
      count: counter.n,
      checksum: %{value: ck, nif: Pulse.Native.version()},
      prev: prev
    }

    {:reply, {:ok, reply}, assign(socket, :counter, counter)}
  end
end
