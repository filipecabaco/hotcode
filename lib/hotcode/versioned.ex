defmodule Hotcode.Versioned do
  @moduledoc """
  A GenServer whose state shape is versioned, so hot upgrades are a chain of
  tiny, testable functions instead of one hand-written `code_change/3`.

      defmodule Counter do
        use Hotcode.Versioned, vsn: 3

        # upgrade: vN -> vN+1 (one step per clause)
        def migrate(1, state), do: Map.put(state, :history, [])
        def migrate(2, state), do: Map.put(state, :started_at, 0)

        # downgrade: vN -> vN-1 (needed for rollback)
        def downgrade(3, state), do: Map.delete(state, :started_at)
        def downgrade(2, state), do: Map.delete(state, :history)
      end

  `code_change/3` is generated. Deploying v1 -> v3 runs `migrate(1)` then
  `migrate(2)`. Rolling back v3 -> v1 runs `downgrade(3)` then `downgrade(2)`.
  A missing clause is an error, which makes `Hotcode.Loader` abort and roll back
  instead of leaving a process with a state its code does not understand.

  ## Why downgrade lives in the *newer* module

  A rollback must reshape state *before* the old code runs again, and the old
  code cannot know about shapes invented after it was written. So rollback is
  `change_code({:down, old_vsn})` executed by the new code, followed by loading
  the old code back. `Hotcode.Loader` does that ordering for you.
  """

  @callback migrate(from :: pos_integer(), state :: term()) :: term()
  @callback downgrade(from :: pos_integer(), state :: term()) :: term()
  @optional_callbacks migrate: 2, downgrade: 2

  defmacro __using__(opts) do
    vsn = Keyword.fetch!(opts, :vsn)

    quote do
      use GenServer
      @behaviour Hotcode.Versioned
      @vsn unquote(vsn)

      @impl GenServer
      def code_change(old, state, extra) do
        Hotcode.Versioned.code_change(__MODULE__, unquote(vsn), old, state, extra)
      end

      defoverridable code_change: 3
    end
  end

  @doc false
  def code_change(_mod, vsn, vsn, state, _extra), do: {:ok, state}

  def code_change(mod, new, old, state, _extra)
      when is_integer(old) and old < new do
    run(mod, :migrate, Enum.to_list(old..(new - 1)//1), state)
  end

  def code_change(mod, new, {:down, target}, state, _extra)
      when is_integer(target) and target < new do
    run(mod, :downgrade, Enum.to_list(new..(target + 1)//-1), state)
  end

  def code_change(_mod, new, old, _state, _extra) do
    {:error, {:unsupported_transition, old, new}}
  end

  defp run(mod, fun, steps, state) do
    Enum.reduce_while(steps, {:ok, state}, fn step, {:ok, acc} ->
      if function_exported?(mod, fun, 2) do
        try do
          {:cont, {:ok, apply(mod, fun, [step, acc])}}
        rescue
          FunctionClauseError -> {:halt, {:error, {:no_step, fun, step}}}
          e -> {:halt, {:error, {:step_failed, fun, step, Exception.message(e)}}}
        end
      else
        {:halt, {:error, {:no_step, fun, step}}}
      end
    end)
  end
end
