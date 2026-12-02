defmodule Edge.MixProject do
  use Mix.Project

  def project do
    [
      app: :edge,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: ["lib"],
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Edge.Application, []}]
  end

  defp deps do
    [
      # a real project would write {:hotcode, "~> 0.1"}
      {:hotcode, path: System.get_env("HOTCODE_PATH", "../..")},
      {:phoenix, "~> 1.8.0"},
      # pinned exactly so the example can bump them: see versions/v6
      {:phoenix_live_view, "== 1.2.15"},
      {:jason, "== 1.4.4"},
      {:phoenix_html, "~> 4.2"},
      {:bandit, "~> 1.12"},
      {:plug, "~> 1.20"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.22"},
      # The NIF lives in its OWN application. runtime: false keeps it out of :edge's
      # `applications`: Edge starts it itself, so it never has dependents (see docs/guides/restart-free.md).
      {:native, path: "native", runtime: false}
    ]
  end
end
