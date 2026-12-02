defmodule Hotcode.Demo.Listen do
  @moduledoc "Owns a LISTENING socket on a fixed port, as every network server does."
  use GenServer

  def start_link(port), do: GenServer.start_link(__MODULE__, port)

  @impl true
  def init(port) do
    {:ok, listen} =
      :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, %{listen: listen, port: port}}
  end
end
