defmodule Demo.Insights do
  @moduledoc """
  v4: a module that did not exist before. Cluster-wide statistics over every client's latest
  reading, shown in a new panel. A patch can add modules; rolling it back removes them.
  """

  def summarize([]), do: nil

  def summarize(streams) do
    values = Enum.map(streams, & &1.last)
    mean = Enum.sum(values) / length(values)

    %{
      clients: length(values),
      mean: Float.round(mean, 1),
      min: values |> Enum.min() |> Float.round(1),
      max: values |> Enum.max() |> Float.round(1),
      above_50: Enum.count(values, &(&1 > 50))
    }
  end
end
