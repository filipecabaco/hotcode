defmodule Demo.MixProject do
  use Mix.Project

  def project do
    [
      app: :demo,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [demo: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [extra_applications: [:logger, :runtime_tools], mod: {Demo.Application, []}]
  end

  defp deps do
    [
      # a real project would write {:hotcode, "~> 0.1"}
      {:hotcode, path: System.get_env("HOTCODE_PATH", "../..")},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.1"},
      {:phoenix_html, "~> 4.2"},
      {:jason, "~> 1.4"},
      {:bandit, "~> 1.12"},
      # the swarm's HTTP/1.1 and HTTP/2 client
      {:mint, "~> 1.11"},
      # HTTP/3
      {:quic, "~> 3.3"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.22"},
      {:dns_cluster, "~> 0.2"},
      # v13: a new dependency with its own supervision tree, added to the running pods
      {:beacon, path: "vendor/beacon"}
    ]
  end
end
