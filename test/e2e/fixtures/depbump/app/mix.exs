defmodule DepApp.MixProject do
  use Mix.Project

  def project, do: [app: :dep_app, version: "0.1.0", elixir: "~> 1.17", deps: deps()]

  def application, do: [extra_applications: [:logger], mod: {DepApp.Application, []}]

  defp deps do
    [
      {:hotcode, path: System.fetch_env!("HOTCODE_PATH")},
      {:plug, "~> 1.20"},
      {:bandit, "~> 1.12"},
      # Hotcode reads JSON with the optional :jason on Elixir 1.17 (1.18+ has JSON built in)
      {:jason, "~> 1.4"},
      {:fxdep, path: "../dep"}
    ]
  end
end
