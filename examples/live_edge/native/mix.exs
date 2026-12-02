defmodule Native.MixProject do
  use Mix.Project

  def project do
    [app: :native, version: "0.1.0", elixir: "~> 1.18", deps: []]
  end

  def application do
    [extra_applications: [:logger], mod: {Native.Application, []}]
  end
end
