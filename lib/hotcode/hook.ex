defmodule Hotcode.Hook do
  @moduledoc """
  Extension points for the parts of an upgrade only your application understands:
  re-reading runtime config, restarting a supervisor whose children changed,
  warming a cache, flipping a feature flag.

      defmodule MyApp.HotHooks do
        @behaviour Hotcode.Hook

        @impl true
        def before_deploy(%{changed: changed}) do
          if MyApp.Billing in changed and MyApp.Billing.busy?(), do: {:error, :billing_busy}, else: :ok
        end

        @impl true
        def after_deploy(_report), do: MyApp.Config.reload()
      end

      # config/runtime.exs
      config :hotcode, hooks: [MyApp.HotHooks]

  `before_deploy/1` may veto a deploy by returning `{:error, reason}`; one that raises, throws
  or exits vetoes it too (`{:vetoed_by_hook, mod, message}`). It runs once in the preflight of a
  roll and again in the deploy, and a preflight may not be followed by a deploy. Hooks run on
  every node, inside the loader process, so keep them quick.
  """

  @callback before_deploy(plan :: map()) :: :ok | {:error, term()}
  @callback after_deploy(report :: map()) :: any()
  @callback after_rollback(report :: map()) :: any()

  @doc """
  An application was restarted in place (see `Hotcode.AppSwap`). `keys` are holder
  entries of its DYNAMIC children: start replacements and give each one its state
  and sockets with `Hotcode.Handoff.restore/3`. Whatever is not claimed within 30
  seconds is dropped and its sockets are closed.
  """
  @callback after_app_restart(%{app: atom(), keys: [term()]}) :: any()
  @optional_callbacks before_deploy: 1,
                      after_deploy: 1,
                      after_rollback: 1,
                      after_app_restart: 1

  @doc false
  def before_deploy(plan) do
    Enum.reduce_while(hooks(), :ok, fn mod, :ok ->
      case call(mod, :before_deploy, plan) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:vetoed_by_hook, mod, reason}}}
        other -> {:halt, {:error, {:bad_hook_result, mod, other}}}
      end
    end)
  end

  @doc false
  def notify(event, arg), do: Enum.each(hooks(), &call_safely(&1, event, arg))

  # Hooks run inside the loader: an exception, a throw or an exit (a `GenServer.call` to a process
  # that is not running, say) is turned into a refusal, so it can never take the loader down.
  defp call(mod, fun, arg) do
    # under interactive code loading (`mix run`, dev) a module is loaded on first use, and
    # function_exported?/3 answers false for a module that is not loaded yet
    Code.ensure_loaded(mod)
    if function_exported?(mod, fun, 1), do: apply(mod, fun, [arg]), else: :ok
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  defp call_safely(mod, fun, arg) do
    call(mod, fun, arg)
    :ok
  end

  defp hooks, do: Application.get_env(:hotcode, :hooks, [])
end
