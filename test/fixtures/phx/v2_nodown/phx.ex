defmodule Demo.Phx.Room do
  @moduledoc "v2_nodown: vsn 2 without a downgrade(2, _): the rollback pre-flight refuses it."
  @behaviour Phoenix.Channel
  use Hotcode.Versioned, vsn: 2, gen_server: false

  def join(topic, _params, socket), do: {:ok, %{socket | assigns: %{topic: topic, history: []}}}
  def handle_call(:version, _from, socket), do: {:reply, "room-v2-nodown", socket}

  def upgrade(1, socket), do: %{socket | assigns: Map.put(socket.assigns, :history, [:migrated])}
end

defmodule Demo.Phx.Page do
  @moduledoc "v2_nodown: unchanged from v1."
  @behaviour Phoenix.LiveView

  def mount(_params, _session, socket), do: {:ok, %{socket | assigns: %{count: 0}}}
  def handle_call(:version, _from, socket), do: {:reply, "page-v1", socket}
end
