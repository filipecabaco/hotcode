defmodule CredoApp.MixProject do
  use Mix.Project

  def project, do: [app: :credo_app, version: "0.1.0", elixir: "~> 1.17", deps: deps()]

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:hotcode, path: System.fetch_env!("HOTCODE_PATH")},
      # Hotcode reads JSON with the optional :jason on Elixir 1.17 (1.18+ has JSON built in)
      {:jason, "~> 1.4"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
