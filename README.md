# Hotcode

Hot code upgrades for a running Elixir application: deploy changed modules, keep the processes,
their state and their open sockets.

[![CI](https://github.com/filipecabaco/hotcode/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/filipecabaco/hotcode/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

> **Status: experimental.** Not published to Hex and not yet run against a production fleet.

## The problem

A rolling restart drops every websocket and TCP connection, and every client has to reconnect.
It throws away the state held in processes and ETS, so caches start cold. Teams schedule deploy
windows to keep that pain small. OTP's own hot upgrades avoid it, but their appup and relup files
are written by hand, and Mix releases do not generate them.

## What Hotcode does

Hotcode diffs your build against the running node, ships only the modules that changed, and
loads them atomically.

* **State migrates in place.** A struct that gains a field is rebuilt in every live process. A
  field that changes meaning gets one `upgrade/2` step, so a session counting units moves to
  cents without a reconnect.
* **ETS rows migrate too.** A table made with `Hotcode.Table` is rewritten row by row on deploy
  and survives its owner process being replaced.
* **Sockets stay open.** When a process must be replaced, `Hotcode.Swap` hands its state and
  sockets to the new one, so a client mid-conversation sees no disconnect.
* **No standing way in.** The node holds public keys only. It loads a patch only when it carries
  enough Ed25519 signatures, for its environment, once, within 15 minutes.
* **Cluster rollouts undo themselves.** A roll goes node by node with a health check after each.
  When one fails, the nodes already done go back to the previous release.
* **Large clusters spread a release themselves.** With a rollout policy in the signed statement,
  you deploy to a few canaries; once they have been healthy long enough the nodes pull the
  release from each other, a capped share of nodes at a time, and halt (and undo, if
  the signers allowed it) when too many fail. No node coordinates the others.
* **CI can drive it.** Every command takes `--json` and exits with a code that says what changed
  on the nodes, so a pipeline can tell "refused, nothing ran" from "rolled back".

## What it looks like

A GenServer whose state changes meaning declares a version and one step each way:

```elixir
defmodule Cart do
  use Hotcode.Versioned, vsn: 3

  # upgrade: vN -> vN+1
  def upgrade(1, s), do: %{items: Enum.map(s.items, &{&1, 0}), total: 0}
  def upgrade(2, s), do: Map.put(s, :currency, "EUR")

  # downgrade: vN -> vN-1, needed for rollback
  def downgrade(3, s), do: Map.delete(s, :currency)
  def downgrade(2, s), do: %{items: Enum.map(s.items, &elem(&1, 0))}
end
```

A deploy from your machine, then the same with two signers:

```
mix hotcode.deploy https://host:4747 --key alice.key --dry-run   # what changes, what is risky
mix hotcode.deploy https://host:4747 --key alice.key             # roll it out, node by node
mix hotcode.rollback https://host:4747 --key alice.key           # needs the same signers as a deploy

alice$ mix hotcode.build https://host:4747 --key alice.key --out patch.hcp
alice$ mix hotcode.sign  patch.hcp --key alice.key
bob$   mix hotcode.sign  patch.hcp --key bob.key      # shows what he is signing, asks first
bob$   mix hotcode.push  patch.hcp https://host:4747 --key bob.key
```

From CI, with the key in a secret: `hotcode push patch.hcp "$TARGET" --key env:HOTCODE_KEY --json`.

[A change, step by step](docs/guides/walkthrough.md) follows one TCP session from v1 to v3 and
back, with the client connected the whole time.

## See it run

`examples/pulse` is a Phoenix Channels app with Postgres, a Rust NIF and a raw TCP feed, running
on three nodes. A separate checker holds websockets and TCP connections open while the cluster
moves through eleven new versions and back, and verifies every answer.
Run `elixir examples/pulse/demo.exs` (about 4 minutes warm). It needs `cargo` and the PostgreSQL
command-line tools. Details in [examples/README.md](examples/README.md).

## Is it for you

A good fit:

* long-lived connections (websockets, raw TCP, Phoenix Channels, HTTP/3) that you do not want to drop;
* state in GenServers or ETS that is slow or costly to rebuild;
* a team that can require two signatures for a deploy and keep the keys off servers.

Not a fit, or not yet:

* anything that needs a production track record today;
* a change that upgrades OTP, Elixir or Hotcode itself, or replaces a loaded NIF without
  restarting its application.

### Limits

The ones that matter most:

* An `fn` kept in state, ETS or a message fails with `:badfun` after the second deploy that
  replaces its module. The dry run reports those in the states of the processes a deploy
  touches.
* Plain `:ets.new/2` tables, `Agent`, `Task` and plain `spawn` loops are not migrated.
* Nodes on different releases must understand each other's messages. A message format change
  takes three releases.
* Patches must be built with the same OTP and Elixir as the running release.
* It does not protect against a holder of the Erlang cookie or a compromised signer's machine.

The full list is in [Limits](docs/guides/limits.md).

## Install and first deploy

Elixir 1.17 or later, OTP 26 to 29. Not on Hex yet, so use a path or git dependency:

```elixir
{:hotcode, github: "filipecabaco/hotcode"},
{:plug, "~> 1.20"}, {:bandit, "~> 1.12"}      # only for the HTTP endpoint
```

1. `mix hotcode.gen_key alice` makes a key pair. The private key never goes on a server.
2. Set `trusted_keys`, `audience` and `allowed_prefixes` in `config/runtime.exs`. Until all
   three are set, the node refuses every deploy.
3. Ship one normal release, then `mix hotcode.deploy` from a build with the same OTP and Elixir.

[Getting started](docs/guides/getting-started.md) has each step with the full configuration.

To have a coding agent do the adoption, give it the skill in `skills/hotcode/` ([guide](docs/guides/agent-skill.md)).

## Documentation

| guide | contents |
|---|---|
| [Features and support](docs/guides/features.md) | everything it does, versions it runs on, how it is tested |
| [A change, step by step](docs/guides/walkthrough.md) | one session upgraded, migrated and rolled back |
| [Getting started](docs/guides/getting-started.md) | install, configure, deploy, add a second signer |
| [Limits](docs/guides/limits.md) | what needs a restart, what is not detected |
| [How it works](docs/guides/how-it-works.md) | each step of a deploy, and what happens when one fails |
| [State migration](docs/guides/state-migration.md) | structs, `Hotcode.Versioned`, `code_change/3`, ETS tables |
| [Restart-free replacement](docs/guides/restart-free.md) | swap, supervision changes, in-place application restart, NIFs |
| [UDP and HTTP/3](docs/guides/udp.md) | UDP servers, QUIC, and which other datagram protocols it matters for |
| [Clusters and mixed versions](docs/guides/clusters.md) | rolls, message format changes, convergence, deadman rollback |
| [Rolling out to a large cluster](docs/guides/epidemic-rollout.md) | canaries, then the nodes spread a release among themselves; the policy, the rails, Realtime |
| [Security](docs/guides/security.md) | threat model, what a signature binds, key management |
| [Deploying from CI](docs/guides/ci.md) | the toolchain image, exit codes, GitHub Actions, Argo |
| [Containers and Kubernetes](docs/guides/containers.md) | `k8s://` targets, catch-up and readiness probes, health-gated rolls, baking, `mix hotcode.gen.k8s` |
| [Testing your hot deploys](docs/guides/testing.md) | `use Hotcode.Test` and its assertions |
| [Credo rules](docs/guides/static-analysis.md) | `mix hotcode.check` and the seventeen rules |
| [Operations](docs/guides/operations.md) | configuration, commands, audit, telemetry, hooks, runbook |
| [Troubleshooting](docs/guides/troubleshooting.md) | every refusal and failure, and what to do |
| [Using Hotcode with a coding agent](docs/guides/agent-skill.md) | the agent skill, its audit script, how to install and prompt it |
| [Security policy](SECURITY.md) | reporting a vulnerability, what has been reviewed |
| [Changelog](CHANGELOG.md), [Contributing](CONTRIBUTING.md) | |

## License

[MIT](LICENSE).
