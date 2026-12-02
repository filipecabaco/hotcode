defmodule EdgeWeb.CounterLive do
  @moduledoc """
  One LiveView per browser tab. Its process (`Phoenix.LiveView.Channel`) holds an
  `Edge.Counter` in its assigns for as long as the tab is open: that is the state a deploy
  must carry across versions. Hotcode reaches it through the `carriers` setting.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Edge.Hub.subscribe(self())
    {:ok, assign(socket, counter: Edge.Counter.new(), seq: 0, last: nil)}
  end

  @impl true
  def handle_event("inc", _params, socket) do
    {c, r} = Edge.Counter.bump(socket.assigns.counter, inspect(self()))
    {:reply, r, assign(socket, counter: c, last: r)}
  end

  def handle_event("stats", _params, socket),
    do: {:reply, %{calls: Native.Stats.count(), events: Edge.Events.count()}, socket}

  @impl true
  def handle_info({:push, seq}, socket),
    do: {:noreply, socket |> assign(:seq, seq) |> push_event("push", %{seq: seq})}

  @impl true
  def render(assigns) do
    ~H"""
    <main id="main" phx-hook="Push">
      <h1>count {@counter.n}</h1>
      <p>hub seq {@seq}</p>
      <button phx-click="inc">inc</button>
      <pre :if={@last}>{inspect(@last)}</pre>
    </main>
    """
  end
end
