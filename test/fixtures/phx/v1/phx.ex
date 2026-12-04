defmodule Demo.Phx.Room do
  @moduledoc """
  v1: a Phoenix channel module (stand-in: `Phoenix.Channel` is not loaded in these tests, only
  declared). Its process runs a host and reports `{Demo.Phx.Room, :join, 3}`.
  """
  @behaviour Phoenix.Channel
  use Hotcode.Versioned, vsn: 1, gen_server: false

  def join(topic, _params, socket), do: {:ok, %{socket | assigns: %{topic: topic}}}
  def handle_call(:version, _from, socket), do: {:reply, "room-v1", socket}
end

defmodule Demo.Phx.Page do
  @moduledoc "v1: a LiveView module (stand-in), reporting `{Demo.Phx.Page, :mount, 3}`."
  @behaviour Phoenix.LiveView

  def mount(_params, _session, socket), do: {:ok, %{socket | assigns: %{count: 0}}}
  def handle_call(:version, _from, socket), do: {:reply, "page-v1", socket}
end
