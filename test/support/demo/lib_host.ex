defmodule Lib.Host do
  @moduledoc """
  A behaviour host standing in for a library such as GenStage (not part of any patch, and
  outside `allowed_prefixes`): it runs `init/1`, `handle_call/3` and `code_change/3` of the
  user module it is started with, and keeps it in its state as `%{mod: mod, state: state}`.
  Like GenStage, the VM reports its processes as `{Lib.Host, :init, 1}`.
  """
  use GenServer

  def start_link(mod, arg), do: GenServer.start_link(__MODULE__, {mod, arg})

  @impl true
  def init({mod, arg}) do
    {:ok, state} = mod.init(arg)
    {:ok, %{mod: mod, state: state, buffer: []}}
  end

  @impl true
  def handle_call(msg, from, %{mod: mod, state: state} = host) do
    {:reply, reply, state} = mod.handle_call(msg, from, state)
    {:reply, reply, %{host | state: state}}
  end

  # the same as GenStage.code_change/3
  @impl true
  def code_change(old_vsn, %{mod: mod, state: state} = host, extra) do
    if function_exported?(mod, :code_change, 3) do
      case mod.code_change(old_vsn, state, extra) do
        {:ok, state} -> {:ok, %{host | state: state}}
        other -> other
      end
    else
      {:ok, host}
    end
  end

  @doc "Reader for `config :hotcode, hosts: [{Lib.Host, {Lib.Host, :user}}]`."
  def user(%{mod: mod, state: state}), do: {mod, state}
end
