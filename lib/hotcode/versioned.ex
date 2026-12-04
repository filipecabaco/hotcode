defmodule Hotcode.Versioned do
  @moduledoc """
  A GenServer whose state shape is versioned, so hot upgrades are a chain of
  tiny, testable functions instead of one hand-written `code_change/3`.

      defmodule Counter do
        use Hotcode.Versioned, vsn: 3

        # upgrade: vN -> vN+1 (one step per clause)
        def upgrade(1, state), do: Map.put(state, :history, [])
        def upgrade(2, state), do: Map.put(state, :started_at, 0)

        # downgrade: vN -> vN-1 (needed for rollback)
        def downgrade(3, state), do: Map.delete(state, :started_at)
        def downgrade(2, state), do: Map.delete(state, :history)
      end

  `code_change/3` is generated. Deploying v1 -> v3 runs `upgrade(1)` then
  `upgrade(2)`. Rolling back v3 -> v1 runs `downgrade(3)` then `downgrade(2)`.
  A missing clause is an error, which makes `Hotcode.Loader` abort and roll back
  instead of leaving a process with a state its code does not understand.

  ## Why downgrade lives in the *newer* module

  A rollback must reshape state *before* the old code runs again, and the old
  code cannot know about shapes invented after it was written. So rollback is
  `change_code({:down, old_vsn})` executed by the new code, followed by loading
  the old code back. `Hotcode.Loader` does that ordering for you.
  """

  @callback upgrade(from :: pos_integer(), state :: term()) :: term()
  @callback downgrade(from :: pos_integer(), state :: term()) :: term()
  @optional_callbacks upgrade: 2, downgrade: 2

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
  # a rollback to a release with the same state version (only the code changed)
  def code_change(_mod, vsn, {:down, vsn}, state, _extra), do: {:ok, state}

  def code_change(mod, new, old, state, _extra)
      when is_integer(old) and old < new do
    run(mod, :upgrade, Enum.to_list(old..(new - 1)//1), state)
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
          e ->
            if no_clause?(e, __STACKTRACE__, mod, fun, step),
              do: {:halt, {:error, {:no_step, fun, step}}},
              else: {:halt, {:error, {:step_failed, fun, step, Exception.message(e)}}}
        end
      else
        {:halt, {:error, {:no_step, fun, step}}}
      end
    end)
  end

  # "No clause of mod.fun/2 matched THIS step" only when the call that failed is the very one
  # made above. A FunctionClauseError raised further down, inside a clause that did match
  # (a helper, `Map.fetch!`, a nested `upgrade` call with another step), is a broken step.
  defp no_clause?(
         %FunctionClauseError{module: mod, function: fun, arity: 2},
         stack,
         mod,
         fun,
         step
       ),
       do: match?([{^mod, ^fun, [^step, _], _} | _], stack)

  defp no_clause?(_, _, _, _, _), do: false

  @doc """
  Proves, without touching the process, that a state migrated from `old` to `new` can be
  brought back: runs the `upgrade/2` chain and then the `downgrade/2` chain on `state` (a
  copy: nothing is written back). `Hotcode.Loader` calls it for every process before it
  migrates the real state, so a release that could not be rolled back is refused up front.

  Returns `:ok`, or `{:error, reason}` when the downgrade chain is missing a clause or raises.
  A failing `upgrade/2` is not reported here: the real migration reports it.
  """
  def check_downgrade(mod, new, old, state)
      when is_integer(old) and is_integer(new) and old < new do
    with {:ok, migrated} <- code_change(mod, new, old, state, []) do
      case code_change(mod, new, {:down, old}, migrated, []) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> :ok
    end
  end

  def check_downgrade(_mod, _new, _old, _state), do: :ok

  @doc "A sentence for an operator: what is wrong with a module's upgrade/downgrade chain."
  def describe(mod, {:no_step, :downgrade, step}),
    do:
      "#{inspect(mod)} has no downgrade(#{step}, _) clause: add one so this deploy can be rolled back"

  def describe(mod, {:no_step, :upgrade, step}),
    do: "#{inspect(mod)} has no upgrade(#{step}, _) clause matching the live state"

  def describe(mod, {:step_failed, fun, step, message}),
    do: "#{inspect(mod)}.#{fun}(#{step}, state) raised: #{message}"

  def describe(mod, {:unsupported_transition, old, new}),
    do:
      "#{inspect(mod)} cannot go from vsn #{inspect(old)} to #{new}: the running code was not a `use Hotcode.Versioned` release"

  def describe(mod, other), do: "#{inspect(mod)}: #{inspect(other)}"
end
