defmodule PulseStats.MixProject do
  use Mix.Project

  # A separate OTP application so that it can be restarted IN PLACE (versions/v10) without
  # touching the main one. pulse lists it with `runtime: false` and starts it itself: an
  # application that another running application depends on is never restarted.
  def project do
    [app: :pulse_stats, version: "0.1.0", elixir: "~> 1.18", deps: []]
  end

  def application do
    [extra_applications: [:logger], mod: {PulseStats.Application, []}]
  end
end
