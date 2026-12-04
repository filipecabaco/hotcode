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

  ## Options

    * `:vsn` (required): the version of the state shape, a positive integer.
    * `:gen_server` (default `true`): `false` leaves out `use GenServer`, for a module whose
      process is run by a library, a Phoenix channel or LiveView for one. Only `code_change/3`
      is generated, with `@impl` set when a behaviour of the module declares that callback
      (`Phoenix.Channel` does), and only when the module does not define its own.
    * any other option is passed to `use GenServer`: `restart:`, `shutdown:`, `id:`
      (`use Hotcode.Versioned, vsn: 2, restart: :temporary`).

  ## Adopting it on a module that is already running

  A module running without `use Hotcode.Versioned` has no integer version: its `@vsn` is the
  compiler's default (an MD5 checksum). A hot deploy that turns it into `vsn: 1` keeps the live
  state as it is: the running state is taken as version 1, so the first versioned release
  must not change the state shape. Change the shape in the next release, `vsn: 2` with
  `upgrade(1, state)` and `downgrade(2, state)`. Rolling `vsn: 1` back to the unversioned
  release leaves the state alone too.

  Going from an unversioned release straight to `vsn: 2` or higher is refused with
  `{:unsupported_transition, old, new}`: nothing says which shape the running state has, so
  no `upgrade/2` step can be chosen safely. Nothing is loaded and no process is touched.
  """

  # The largest state version `use Hotcode.Versioned` accepts. A module compiled without `@vsn`
  # gets the compiler's MD5 of its code as its version, which `:beam_lib` reports as a 128-bit
  # integer: any version above this one is that checksum, not a state version.
  @max_vsn 0xFFFFFFFF

  @doc false
  defguard is_unversioned(old)
           when (is_integer(old) and old > @max_vsn) or is_list(old) or is_binary(old)

  @callback upgrade(from :: pos_integer(), state :: term()) :: term()
  @callback downgrade(from :: pos_integer(), state :: term()) :: term()
  @optional_callbacks upgrade: 2, downgrade: 2

  defmacro __using__(opts) do
    vsn = Keyword.fetch!(opts, :vsn)

    # a literal is checked here; an expression (`vsn: @state_vsn`) is the caller's business
    if not is_tuple(vsn) and not (is_integer(vsn) and vsn > 0 and vsn <= @max_vsn) do
      raise ArgumentError,
            "use Hotcode.Versioned expects vsn: a positive integer up to #{@max_vsn}, got: #{inspect(vsn)}"
    end

    {gen_server?, server_opts} =
      opts |> Keyword.delete(:vsn) |> Keyword.pop(:gen_server, true)

    if gen_server? do
      quote do
        use GenServer, unquote(server_opts)
        @behaviour Hotcode.Versioned
        @vsn unquote(vsn)

        @impl GenServer
        def code_change(old, state, extra) do
          Hotcode.Versioned.code_change(__MODULE__, unquote(vsn), old, state, extra)
        end

        defoverridable code_change: 3
      end
    else
      if server_opts != [] do
        raise ArgumentError,
              "use Hotcode.Versioned with gen_server: false takes no GenServer options, got: " <>
                inspect(server_opts)
      end

      quote do
        @behaviour Hotcode.Versioned
        @vsn unquote(vsn)
        @hotcode_versioned_vsn unquote(vsn)
        @before_compile Hotcode.Versioned
      end
    end
  end

  @doc false
  # gen_server: false. Runs once every `@behaviour` of the module is known, so `@impl` is set
  # only when one of them declares code_change/3; a code_change/3 written by hand wins.
  defmacro __before_compile__(env) do
    if Module.defines?(env.module, {:code_change, 3}) do
      :ok
    else
      vsn = Module.get_attribute(env.module, :hotcode_versioned_vsn)

      impl =
        env.module
        |> Module.get_attribute(:behaviour)
        |> List.wrap()
        |> Enum.find(&declares_code_change?/1)

      impl = if impl, do: quote(do: @impl(unquote(impl)))

      quote do
        unquote(impl)

        def code_change(old, state, extra) do
          Hotcode.Versioned.code_change(__MODULE__, unquote(vsn), old, state, extra)
        end
      end
    end
  end

  defp declares_code_change?(behaviour) do
    Code.ensure_loaded?(behaviour) and function_exported?(behaviour, :behaviour_info, 1) and
      {:code_change, 3} in behaviour.behaviour_info(:callbacks)
  end

  @doc """
  The `code_change/3` that `use Hotcode.Versioned` generates, for a module that writes its own:
  `mod` is the module, `vsn` its current state version, `old` the version the process is coming
  from (or `{:down, target}` for a rollback). Returns `{:ok, state}` or `{:error, reason}`.
  """
  def code_change(_mod, vsn, vsn, state, _extra), do: {:ok, state}
  # a rollback to a release with the same state version (only the code changed)
  def code_change(_mod, vsn, {:down, vsn}, state, _extra), do: {:ok, state}

  # first adoption: the running release was not versioned, its state is taken as version 1
  # (see "Adopting it on a module that is already running")
  def code_change(_mod, 1, old, state, _extra) when is_unversioned(old), do: {:ok, state}

  def code_change(_mod, 1, {:down, old}, state, _extra) when is_unversioned(old),
    do: {:ok, state}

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
      if function_exported?(mod, fun, 2),
        do: run_step(mod, fun, step, acc),
        else: {:halt, {:error, {:no_step, fun, step}}}
    end)
  end

  defp run_step(mod, fun, step, acc) do
    {:cont, {:ok, apply(mod, fun, [step, acc])}}
  rescue
    e -> {:halt, step_error(e, __STACKTRACE__, mod, fun, step)}
  end

  defp step_error(e, stack, mod, fun, step) do
    if no_clause?(e, stack, mod, fun, step),
      do: {:error, {:no_step, fun, step}},
      else: {:error, {:step_failed, fun, step, Exception.message(e)}}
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
    case code_change(mod, new, old, state, []) do
      {:ok, migrated} -> downgraded(code_change(mod, new, {:down, old}, migrated, []))
      _ -> :ok
    end
  end

  def check_downgrade(_mod, _new, _old, _state), do: :ok

  defp downgraded({:ok, _}), do: :ok
  defp downgraded({:error, reason}), do: {:error, reason}

  @doc "A sentence for an operator: what is wrong with a module's upgrade/downgrade chain."
  def describe(mod, {:no_step, :downgrade, step}),
    do:
      "#{inspect(mod)} has no downgrade(#{step}, _) clause: add one so this deploy can be rolled back"

  def describe(mod, {:no_step, :upgrade, step}),
    do: "#{inspect(mod)} has no upgrade(#{step}, _) clause matching the live state"

  def describe(mod, {:step_failed, fun, step, message}),
    do: "#{inspect(mod)}.#{fun}(#{step}, state) raised: #{message}"

  def describe(mod, {:unsupported_transition, old, new}) when is_unversioned(old),
    do:
      "#{inspect(mod)} cannot go straight to vsn #{new}: the running code is not a `use Hotcode.Versioned` " <>
        "release, so the shape of its state is unknown. Deploy it as vsn: 1 first (the running state " <>
        "is kept as it is), then change the state in vsn: 2"

  def describe(mod, {:unsupported_transition, {:down, old}, new}) when is_unversioned(old),
    do:
      "#{inspect(mod)} cannot roll back from vsn #{new} to a release that was not `use Hotcode.Versioned`: " <>
        "only vsn 1 can (its state is the unversioned one)"

  def describe(mod, {:unsupported_transition, old, new}),
    do:
      "#{inspect(mod)} cannot go from vsn #{inspect(old)} to #{new}: no upgrade or downgrade path"

  def describe(mod, other), do: "#{inspect(mod)}: #{inspect(other)}"
end
