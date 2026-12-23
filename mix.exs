defmodule Hotcode.MixProject do
  use Mix.Project

  @version "0.2.1"
  @source_url "https://github.com/filipecabaco/hotcode"
  @description "Hot code upgrades for running Elixir applications: signed patches, state migration, cluster rollouts and rollback."

  def project do
    [
      app: :hotcode,
      version: @version,
      elixir: "~> 1.17",
      test_coverage: [
        # test scaffolding is not the library
        ignore_modules: [
          ~r/^Demo\./,
          ~r/^TestSupport\./,
          ~r/^Hotcode\.(Demo|Fixtures|TestCluster|WirePinger|E2E)/
        ],
        export: "default",
        summary: [threshold: 80]
      ],
      description: @description,
      start_permanent: Mix.env() == :prod,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: deps(),
      docs: docs(),
      package: package(),
      escript: escript(),
      source_url: @source_url,
      name: "Hotcode"
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :inets, :ssl], mod: {Hotcode.Application, []}]
  end

  defp deps do
    [
      {:telemetry, "~> 1.3"},
      # Elixir 1.17 has no `JSON` module (1.18+ does): there, list this in your own deps too
      {:jason, "~> 1.4", optional: true},
      # The `Hotcode.Cluster.Members.Syn` backend (`config :hotcode, members_backend: :syn`):
      # the version table and the spread roles kept in a `:syn` scope instead of probing every
      # node. Without it the built-in table (ETS, announce, probe) is used.
      {:syn, "~> 3.3", optional: true},
      # The `Hotcode.Credo.Check.*` rules exist only where Credo does: list it in your own dev deps
      {:credo, "~> 1.7", optional: true, runtime: false},
      # Security scan of this repository's own code, run by the pre-commit hook (`mix sobelow`)
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false},
      # `mix igniter.install hotcode` (the installer task exists only where Igniter does)
      {:igniter, "~> 0.6", optional: true},
      # Only needed for the HTTP upload endpoint. Node-to-node (distribution) deploys
      # work without them.
      {:plug, "~> 1.20", optional: true},
      {:bandit, "~> 1.12", optional: true},
      # Only for the property form of `Hotcode.Test.assert_roundtrip/3`: list it in your own
      # test deps to use it (the rest of `Hotcode.Test` works without it)
      {:stream_data, "~> 1.1", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  # The stand-alone `hotcode` command of the CI image (sign, push, status, rollback, describe).
  # `app: nil`: it is a client, it must not start a node's worth of Hotcode processes.
  defp escript do
    [main_module: Hotcode.CLI.Main, name: "hotcode", app: nil, path: "_build/escript/hotcode"]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"
      },
      files:
        ~w(lib docs/guides skills examples/README.md mix.exs README.md CHANGELOG.md SECURITY.md CONTRIBUTING.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: [
        "README.md": [title: "Overview", filename: "readme"],
        "docs/guides/features.md": [title: "Features and support", filename: "features"],
        "docs/guides/walkthrough.md": [title: "A change, step by step", filename: "walkthrough"],
        "docs/guides/getting-started.md": [filename: "getting-started"],
        "docs/guides/limits.md": [title: "Limits", filename: "limits"],
        "docs/guides/how-it-works.md": [filename: "how-it-works"],
        "docs/guides/security.md": [title: "Security", filename: "security"],
        "docs/guides/state-migration.md": [filename: "state-migration"],
        "docs/guides/restart-free.md": [
          title: "Restart-free replacement",
          filename: "restart-free"
        ],
        "docs/guides/tcp.md": [title: "TCP servers and clients", filename: "tcp"],
        "docs/guides/udp.md": [title: "UDP and HTTP/3", filename: "udp"],
        "docs/guides/clusters.md": [title: "Clusters and mixed versions", filename: "clusters"],
        "docs/guides/epidemic-rollout.md": [
          title: "Rolling out to a large cluster",
          filename: "epidemic-rollout"
        ],
        "docs/guides/ci.md": [title: "Deploying from CI", filename: "ci"],
        "docs/guides/containers.md": [title: "Containers and Kubernetes", filename: "containers"],
        "docs/guides/static-analysis.md": [title: "Credo rules", filename: "static-analysis"],
        "docs/guides/testing.md": [title: "Testing your hot deploys", filename: "testing"],
        "docs/guides/operations.md": [filename: "operations"],
        "docs/guides/troubleshooting.md": [filename: "troubleshooting"],
        "docs/guides/agent-skill.md": [
          title: "Using Hotcode with a coding agent",
          filename: "agent-skill"
        ],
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
        Deploying: [
          Hotcode.Loader,
          Hotcode.Rollout,
          Hotcode.Cluster,
          Hotcode.Cluster.Members,
          Hotcode.Fleet,
          Hotcode.Drain,
          Hotcode.Cluster.Members.Backend,
          Hotcode.Cluster.Members.Local,
          Hotcode.Cluster.Members.Syn,
          Hotcode.Spread,
          Hotcode.Spread.Policy,
          Hotcode.Spread.Plan,
          Hotcode.Store,
          Hotcode.Health
        ],
        "Containers and platforms": [
          Hotcode.Readiness,
          Hotcode.Probes,
          Hotcode.Target,
          Hotcode.Target.Kube,
          Hotcode.Target.SSH,
          Hotcode.Target.Command,
          Hotcode.Tunnel
        ],
        "Entry points": [Hotcode, Hotcode.Semver],
        "Building patches": [
          Hotcode.Patch,
          Hotcode.Dependencies,
          Hotcode.NewApps,
          Hotcode.RemovedApps,
          Hotcode.Manifest,
          Hotcode.Bundle,
          Hotcode.Hash,
          Hotcode.Archive,
          Hotcode.Analyzer,
          Hotcode.Closures,
          Hotcode.CrossNode
        ],
        "State migration": [Hotcode.StructMigrator, Hotcode.Versioned, Hotcode.Table],
        "Static analysis (Credo)": [
          Hotcode.Credo,
          Hotcode.Credo.Plugin,
          Hotcode.Credo.Check.OnLoad,
          Hotcode.Credo.Check.NoNif,
          Hotcode.Credo.Check.ClosureInState,
          Hotcode.Credo.Check.VersionedChain,
          Hotcode.Credo.Check.CompileTimeEnv,
          Hotcode.Credo.Check.HostedBehaviour,
          Hotcode.Credo.Check.LocalReceiveLoop,
          Hotcode.Credo.Check.ProtocolImplOutsidePrefix,
          Hotcode.Credo.Check.SupervisorInitSideEffects,
          Hotcode.Credo.Check.TelemetryLocalHandler,
          Hotcode.Credo.Check.TerminateClosesSockets,
          Hotcode.Credo.Check.ClosureInOptions,
          Hotcode.Credo.Check.LoggerLocalFilter,
          Hotcode.Credo.Check.LocalAcceptLoop,
          Hotcode.Credo.Check.DeriveOutsidePrefix,
          Hotcode.Credo.Check.ProcessDictionaryState,
          Hotcode.Credo.Check.ApplicationStartSideEffects
        ],
        "Restart-free replacement": [
          Hotcode.Holder,
          Hotcode.Handoff,
          Hotcode.UDP,
          Hotcode.Swap,
          Hotcode.Supervision,
          Hotcode.AppSwap
        ],
        "Testing your hot deploys": [
          Hotcode.Test,
          Hotcode.Test.Release,
          Hotcode.Test.Load,
          Hotcode.Test.Cluster
        ],
        "Extension points": [Hotcode.Hook],
        Transport: [Hotcode.Server, Hotcode.Client]
      ]
    ]
  end
end
