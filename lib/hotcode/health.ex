defmodule Hotcode.Health do
  @moduledoc """
  Health gate used between nodes of a rollout. By default a node is healthy when
  it can be reached. Add your own check with

      config :hotcode, health_check: {MyApp.Health, :ready?, []}   # returns :ok | true | {:error, _} | false

  It runs ON the node that was just upgraded.
  """

  @doc "`:ok` if the node is healthy, else `{:error, reason}`. A check that raises is an error."
  @spec check() :: :ok | {:error, term()}
  def check do
    case Application.get_env(:hotcode, :health_check) do
      nil -> :ok
      {m, f, a} -> m |> apply(f, a) |> verdict()
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp verdict(r) when r in [:ok, true], do: :ok
  defp verdict({:error, _} = e), do: e
  defp verdict(other), do: {:error, {:unhealthy, other}}
end
