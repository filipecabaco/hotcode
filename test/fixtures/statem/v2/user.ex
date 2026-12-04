defmodule Demo.StatemUser do
  @moduledoc false
  def init_state, do: %{count: 0, step: 10}
  def bump(state), do: %{state | count: state.count + state.step}

  def code_change({:down, _}, state, _extra), do: {:ok, Map.delete(state, :step)}
  def code_change(_old, state, _extra), do: {:ok, Map.put_new(state, :step, 10)}
end
