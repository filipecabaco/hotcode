defmodule Demo.Inbox do
  @moduledoc "wx: the careless one-release change. Reads and sends only the new format."
  use GenServer

  def init(_), do: {:ok, %{got: []}}

  def handle_call(:got, _from, st), do: {:reply, Enum.reverse(st.got), st}

  def handle_cast({:ping, %{n: n, v: 2}}, st), do: {:noreply, %{st | got: [{n, :new} | st.got]}}
end

defmodule Demo.Wire do
  def send_ping(node, n), do: GenServer.cast({Demo.Inbox, node}, {:ping, %{n: n, v: 2}})
end
