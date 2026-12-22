defmodule Beacon.MixProject do
  use Mix.Project

  def project, do: [app: :beacon, version: "0.1.0", elixir: "~> 1.18", deps: []]

  def application,
    do: [extra_applications: [:logger], env: [interval_ms: 200], mod: {Beacon.Application, []}]
end
