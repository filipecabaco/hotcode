defmodule Hotcode.PhoenixHostedTest do
  @moduledoc """
  Phoenix channel and LiveView processes: Phoenix runs them in its own gen_servers
  (`Phoenix.Channel.Server`, `Phoenix.LiveView.Channel`) and sets their initial call to the
  user module (`{Room, :join, 3}`, `{Page, :mount, 3}`). A deploy changing that module runs the
  module's `code_change/3` on the socket, through the host's `code_change/3`.

  Phoenix is not a dependency of Hotcode: `Host.Channel` and `Host.LiveView` below copy what
  Phoenix 1.8 / LiveView 1.2 do (initial call, state shape, `code_change/3` forwarding).
  """
  use ExUnit.Case, async: false

  alias Hotcode.Loader

  defmodule Host.Channel do
    @moduledoc false
    # Phoenix.Channel.Server: the state IS the socket, `channel:` names the user module
    use GenServer

    def start(channel), do: GenServer.start(__MODULE__, channel)

    @impl true
    def init(channel) do
      Process.put(:"$initial_call", {channel, :join, 3})
      channel.join("room:1", %{}, %{channel: channel, assigns: %{}, topic: nil})
    end

    @impl true
    def handle_call(:socket, _from, socket), do: {:reply, socket, socket}
    def handle_call(msg, from, socket), do: socket.channel.handle_call(msg, from, socket)

    # the same as Phoenix.Channel.Server.code_change/3
    @impl true
    def code_change(old, %{channel: channel} = socket, extra) do
      if function_exported?(channel, :code_change, 3) do
        channel.code_change(old, socket, extra)
      else
        {:ok, socket}
      end
    end
  end

  defmodule Host.LiveView do
    @moduledoc false
    # Phoenix.LiveView.Channel: the socket (with `view:`) is under `:socket` of a map state
    use GenServer

    def start(view), do: GenServer.start(__MODULE__, view)

    @impl true
    def init(view) do
      Process.put(:"$initial_call", {view, :mount, 3})
      {:ok, socket} = view.mount(%{}, %{}, %{view: view, assigns: %{}})
      {:ok, %{socket: socket, components: %{}}}
    end

    @impl true
    def handle_call(:socket, _from, state), do: {:reply, state.socket, state}

    def handle_call(msg, from, %{socket: socket} = state) do
      {:reply, reply, socket} = socket.view.handle_call(msg, from, socket)
      {:reply, reply, %{state | socket: socket}}
    end

    # the same as Phoenix.LiveView.Channel.code_change/3
    @impl true
    def code_change(old, %{socket: socket} = state, extra) do
      %{view: view} = socket

      if function_exported?(view, :code_change, 3) do
        {:ok, socket} = view.code_change(old, socket, extra)
        {:ok, %{state | socket: socket}}
      else
        {:ok, state}
      end
    end
  end

  @sources %{
    v1: "test/fixtures/phx/v1",
    v2: "test/fixtures/phx/v2",
    v2_nodown: "test/fixtures/phx/v2_nodown"
  }

  @modules [Demo.Phx.Room, Demo.Phx.Page]

  setup_all do
    {:ok,
     bundles:
       Map.new(@sources, fn {k, src} ->
         {k, Hotcode.Test.build(src, version: "phx-#{k}").binary}
       end)}
  end

  setup do
    reset()
    on_exit(&reset/0)
    :ok
  end

  defp reset do
    Loader.reset()

    for m <- @modules do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  defp deploy(bundles, key) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bundles[key])
    Loader.deploy(bundle)
  end

  defp plan(bundles, key) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bundles[key])
    Loader.plan(bundle)
  end

  defp started!(bundles) do
    {:ok, _} = deploy(bundles, :v1)
    {:ok, room} = Host.Channel.start(Demo.Phx.Room)
    {:ok, page} = Host.LiveView.start(Demo.Phx.Page)
    on_exit(fn -> for pid <- [room, page], do: Process.exit(pid, :kill) end)

    assert {:dictionary, dict} = Process.info(room, :dictionary)
    assert dict[:"$initial_call"] == {Demo.Phx.Room, :join, 3}
    {room, page}
  end

  defp socket(pid), do: GenServer.call(pid, :socket)

  test "a deploy runs the channel's and the LiveView's code_change/3 on their sockets",
       %{bundles: bundles} do
    {room, page} = started!(bundles)

    {:ok, plan} = plan(bundles, :v2)
    assert plan.processes >= 2

    assert {:ok, _} = deploy(bundles, :v2)

    assert GenServer.call(room, :version) == "room-v2"
    # Hotcode.Versioned, gen_server: false: upgrade(1, socket)
    assert %{channel: Demo.Phx.Room, assigns: %{topic: "room:1", history: [:migrated]}} =
             socket(room)

    assert GenServer.call(page, :version) == "page-v2"
    # a hand-written code_change/3
    assert %{view: Demo.Phx.Page, assigns: %{count: 0, theme: :migrated}} = socket(page)
  end

  test "rollback runs the downgrade with the newer module", %{bundles: bundles} do
    {room, page} = started!(bundles)
    {:ok, _} = deploy(bundles, :v2)

    assert {:ok, _} = Loader.rollback()

    assert GenServer.call(room, :version) == "room-v1"
    assert socket(room).assigns == %{topic: "room:1"}
    assert GenServer.call(page, :version) == "page-v1"
    assert socket(page).assigns == %{count: 0}
  end

  test "the rollback pre-flight reads the channel socket: no downgrade, refused before loading",
       %{bundles: bundles} do
    {room, _page} = started!(bundles)
    before = socket(room)

    assert {:error, {:migration_failed, info}} = deploy(bundles, :v2_nodown)
    assert info.reason == {:cannot_roll_back, {:no_step, :downgrade, 2}}
    assert info.code_restored

    assert GenServer.call(room, :version) == "room-v1"
    assert socket(room) == before
  end

  test "a process reporting {Mod, :join, 3} whose module is not a Phoenix.Channel is left as it was",
       %{bundles: bundles} do
    {:ok, _} = deploy(bundles, :v1)
    # same initial call shape, but Demo.Phx.Page is a LiveView, so `:join` does not match it
    {:ok, odd} =
      Agent.start(fn ->
        Process.put(:"$initial_call", {Demo.Phx.Page, :join, 3})
        :odd
      end)

    on_exit(fn -> Process.exit(odd, :kill) end)

    refute {odd, Demo.Phx.Page, :hosted} in Hotcode.Hosted.merge([], [Demo.Phx.Page], fn _ ->
             false
           end)
  end
end
