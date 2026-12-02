defmodule Demo.Plain.State do
  defstruct count: 0, unused: nil
end

defmodule Demo.Plain do
  @moduledoc "A completely ordinary GenServer: no Hotcode macros, no code_change."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  def bump(pid), do: GenServer.cast(pid, :bump)
  def state(pid), do: GenServer.call(pid, :state)
  def version(pid), do: GenServer.call(pid, :version)

  @impl true
  def init(_), do: {:ok, %{main: %Demo.Plain.State{}, log: [%Demo.Plain.State{count: 7}]}}

  @impl true
  def handle_cast(:bump, s), do: {:noreply, %{s | main: %{s.main | count: s.main.count + 1}}}

  @impl true
  def handle_call(:state, _, s), do: {:reply, s, s}
  def handle_call(:version, _, s), do: {:reply, "plain-v1", s}
end
