defmodule Demo.ScanHolder do
  @moduledoc false
  # An idle holder: its state carries the struct and a payload of `size` integers.
  # A busy holder (`busy: ms`), once sent `:work`, keeps working on messages it sends itself,
  # `ms` at a time.
  use GenServer

  def start(opts), do: GenServer.start(__MODULE__, opts)

  @impl true
  def init(opts) do
    state = %{
      item: %Demo.ScanItem{id: opts[:id], payload: Enum.to_list(1..opts[:size])},
      busy: opts[:busy]
    }

    {:ok, state}
  end

  @impl true
  def handle_info(:work, state) do
    stop = System.monotonic_time(:millisecond) + state.busy
    spin(stop)
    send(self(), :work)
    {:noreply, state}
  end

  defp spin(stop) do
    if System.monotonic_time(:millisecond) < stop, do: spin(stop), else: :ok
  end
end
