defmodule Demo.Inbox do
  @moduledoc "w1: reads one message format, `{:ping, n}`. Anything else crashes it, as in real code."
  use GenServer

  def init(_), do: {:ok, %{got: []}}

  def handle_call(:got, _from, st), do: {:reply, Enum.reverse(st.got), st}

  def handle_cast({:ping, n}, st) when is_integer(n),
    do: {:noreply, %{st | got: [{n, :old} | st.got]}}
end

defmodule Demo.Wire do
  @moduledoc "w1: sends the old format."
  def send_ping(node, n), do: GenServer.cast({Demo.Inbox, node}, {:ping, n})
end
