defmodule Demo.StatemUser do
  @moduledoc false
  def init_state, do: %{count: 0}
  def bump(state), do: %{state | count: state.count + 1}
  def code_change(_old, state, _extra), do: {:ok, state}
end
