defmodule Hotcode.Health do
  @moduledoc """
  Health gate used between nodes of a rollout. By default a node is healthy when
  its loader answers. Add your own check with

      config :hotcode, health_check: {MyApp.Health, :ready?, []}   # returns :ok | true | {:error, _} | false

  It runs ON the node that was just upgraded.
  """

  @doc "`:ok` if the node is healthy, else `{:error, reason}`. Never raises."
  @spec check() :: :ok | {:error, term()}
  def check do
    case Application.get_env(:hotcode, :health_check) do
      nil ->
        :ok

      {m, f, a} ->
        case apply(m, f, a) do
          r when r in [:ok, true] -> :ok
          {:error, _} = e -> e
          other -> {:error, {:unhealthy, other}}
        end
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end
