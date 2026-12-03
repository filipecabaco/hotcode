defmodule Demo.Inbox do
  @moduledoc "w2 (readers first): reads BOTH formats. Nothing sends the new one yet."
  use GenServer

  def init(_), do: {:ok, %{got: []}}

  def handle_call(:got, _from, st), do: {:reply, Enum.reverse(st.got), st}

  def handle_cast({:ping, n}, st) when is_integer(n),
    do: {:noreply, %{st | got: [{n, :old} | st.got]}}

  def handle_cast({:ping, %{n: n, v: 2}}, st), do: {:noreply, %{st | got: [{n, :new} | st.got]}}
end
