defmodule DemoWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:put_root_layout, html: {DemoWeb.Layouts, :root})
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser)
    live("/", DemoWeb.DashboardLive)
  end
end

defmodule DemoWeb.UserSocket do
  use Phoenix.Socket

  channel("stream:*", DemoWeb.StreamChannel)

  @impl true
  def connect(_params, socket, _connect_info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil
end

defmodule DemoWeb.StreamChannel do
  @moduledoc "One process per connected client, holding its `Demo.Stream` for as long as it stays."
  use Phoenix.Channel

  @impl true
  def join("stream:" <> id, client, socket) do
    stream = %Demo.Stream{id: id}
    Registry.register(Demo.Streams, id, Demo.Stream.summary(stream, client))

    {:ok, %{v: Demo.version(), node: node(), epoch: Demo.Tables.epoch()},
     assign(socket, stream: stream)}
  end

  @impl true
  def handle_in("reading", %{"value" => value} = client, socket) do
    stream = Demo.Stream.add(socket.assigns.stream, value * 1.0)
    :ok = Demo.Stream.record(stream)
    Demo.Tables.reading(stream.id, stream.n, stream.last)

    Registry.update_value(Demo.Streams, stream.id, fn _ -> Demo.Stream.summary(stream, client) end)

    # epoch: the demo's "reset metrics" (Demo.Tables.reset_cluster/0) reaches the clients here
    reply = Demo.Stream.reply(stream) |> Map.put(:epoch, Demo.Tables.epoch())
    {:reply, {:ok, reply}, assign(socket, :stream, stream)}
  end

  @impl true
  def terminate(_reason, socket), do: Demo.Tables.forget(socket.assigns.stream.id)
end
