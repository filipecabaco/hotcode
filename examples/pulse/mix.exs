defmodule Pulse.MixProject do
  use Mix.Project

  def project do
    [app: :pulse, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {Pulse.Application, []}]
  end

  defp deps do
    [
      # a real project would write {:hotcode, "~> 0.1"}
      {:hotcode, path: System.get_env("HOTCODE_PATH", "../..")},
      # pinned exactly so that versions/v6 can bump them
      {:phoenix, "== 1.8.16"},
      {:jason, "== 1.4.4"},
      {:bandit, "~> 1.12"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.22"},
      # its own OTP application, started by Pulse.Application: `runtime: false` so that :pulse
      # does not depend on it, which would forbid restarting it in place (versions/v10)
      {:pulse_stats, path: "stats", runtime: false}
    ]
  end
end
