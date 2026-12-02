defmodule Hotcode.MixProject do
  use Mix.Project

  @version "0.1.0"
  @description "Hot code upgrades for any Elixir application: no restart, open sockets kept, state migrated, and no standing way in for anyone without a signing key."

  def project do
    [
      app: :hotcode,
      version: @version,
      elixir: "~> 1.18",
      description: @description,
      start_permanent: Mix.env() == :prod,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: deps(),
      docs: docs(),
      package: package(),
      name: "Hotcode"
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :inets, :ssl], mod: {Hotcode.Application, []}]
  end

  defp deps do
    [
      {:telemetry, "~> 1.3"},
      # Only needed for the HTTP upload endpoint. Node-to-node (distribution) deploys
      # work without them.
      {:plug, "~> 1.20", optional: true},
      {:bandit, "~> 1.12", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      # add a `links:` entry (source repository) once the project has a public home
      links: %{},
      files:
        ~w(lib docs/guides examples/README.md mix.exs README.md CHANGELOG.md SECURITY.md CONTRIBUTING.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: [
        "README.md": [title: "Overview", filename: "readme"],
        "docs/guides/getting-started.md": [filename: "getting-started"],
        "docs/guides/how-it-works.md": [filename: "how-it-works"],
        "docs/guides/security.md": [title: "Security", filename: "security"],
        "docs/guides/state-migration.md": [filename: "state-migration"],
        "docs/guides/restart-free.md": [
          title: "Restart-free replacement",
          filename: "restart-free"
        ],
        "docs/guides/operations.md": [filename: "operations"],
        "docs/guides/troubleshooting.md": [filename: "troubleshooting"],
        "examples/README.md": [title: "Examples", filename: "examples"],
        "CONTRIBUTING.md": [title: "Contributing", filename: "contributing"],
        "CHANGELOG.md": [title: "Changelog", filename: "changelog"],
        "SECURITY.md": [title: "Security policy", filename: "security-policy"],
        LICENSE: [title: "License", filename: "license"]
      ],
      groups_for_extras: [
        Guides: ~r{docs/guides/},
        Project: [
          "examples/README.md",
          "CONTRIBUTING.md",
          "CHANGELOG.md",
          "SECURITY.md",
          "LICENSE"
        ]
      ],
      groups_for_modules: [
        "Authorization (who may deploy)": [
          Hotcode.Trust,
          Hotcode.Envelope,
          Hotcode.Guard,
          Hotcode.Audit
        ],
        Deploying: [Hotcode.Loader, Hotcode.Rollout, Hotcode.Store, Hotcode.Health],
        "Building patches": [
          Hotcode.Patch,
          Hotcode.Manifest,
          Hotcode.Bundle,
          Hotcode.Hash,
          Hotcode.Archive,
          Hotcode.Analyzer
        ],
        "State migration": [Hotcode.StructMigrator, Hotcode.Versioned],
        "Restart-free replacement": [
          Hotcode.Holder,
          Hotcode.Handoff,
          Hotcode.Swap,
          Hotcode.Supervision,
          Hotcode.AppSwap
        ],
        "Extension points": [Hotcode.Hook],
        Transport: [Hotcode.Server, Hotcode.Client]
      ]
    ]
  end
end
