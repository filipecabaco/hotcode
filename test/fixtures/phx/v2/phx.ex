defmodule Demo.Phx.Room do
  @moduledoc "v2: assigns gain :history, through `Hotcode.Versioned` on the socket."
  @behaviour Phoenix.Channel
  use Hotcode.Versioned, vsn: 2, gen_server: false

  def join(topic, _params, socket), do: {:ok, %{socket | assigns: %{topic: topic, history: []}}}
  def handle_call(:version, _from, socket), do: {:reply, "room-v2", socket}

  def upgrade(1, socket), do: %{socket | assigns: Map.put(socket.assigns, :history, [:migrated])}
  def downgrade(2, socket), do: %{socket | assigns: Map.delete(socket.assigns, :history)}
end

defmodule Demo.Phx.Page do
  @moduledoc "v2: assigns gain :theme, through a hand-written code_change/3."
  @behaviour Phoenix.LiveView

  def mount(_params, _session, socket), do: {:ok, %{socket | assigns: %{count: 0, theme: :light}}}
  def handle_call(:version, _from, socket), do: {:reply, "page-v2", socket}

  def code_change({:down, _}, socket, _extra),
    do: {:ok, %{socket | assigns: Map.delete(socket.assigns, :theme)}}

  def code_change(_old, socket, _extra),
    do: {:ok, %{socket | assigns: Map.put(socket.assigns, :theme, :migrated)}}
end
