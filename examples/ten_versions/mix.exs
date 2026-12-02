defmodule TenVersions.MixProject do
  use Mix.Project

  def project do
    [app: :ten_versions, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {TenVersions.Application, []}]
  end

  defp deps do
    [
      # a real project would write {:hotcode, "~> 0.1"}
      {:hotcode, path: System.get_env("HOTCODE_PATH", "../..")},
      {:plug, "~> 1.20"},
      {:bandit, "~> 1.12"}
    ]
  end
end
