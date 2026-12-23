# Hotcode

Hotcode is an Elixir library for hot code upgrades. It deploys the modules you changed to a running
application and keeps its processes, their state and their open sockets.

[![CI](https://github.com/filipecabaco/hotcode/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/filipecabaco/hotcode/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

> **Status: experimental.** 0.1.0 is the first release. It has not run against a production fleet.

## The problem

A rolling restart drops every websocket and TCP connection, and throws away the state held in
processes and ETS. Clients reconnect all at once and caches start cold, so teams schedule deploy
windows. OTP's own hot upgrades avoid this, but their appup and relup files are written by hand, and
Mix releases do not generate them.

## What Hotcode does

Hotcode compares your build with the running node, ships only the modules that changed, and loads
them atomically.

* A struct that gains a field is rebuilt in every live process. State that changes meaning takes one
  `upgrade/2` step, and so do the rows of an ETS table made with `Hotcode.Table`.
* Connections stay open. When a process has to be replaced, `Hotcode.Swap` hands its state and
  its TCP and UDP sockets to the new one.
* A node loads only signed patches. It holds public keys, and checks that a patch has enough Ed25519
  signatures, was made for its environment, has not expired (15 minutes by default) and was not used
  before.
* A new dependency can be added and started without a restart, when the signers ask and the node
  allows it ([Adding an application](docs/guides/operations.md#adding-an-application)). A
  dependency change that cannot ship whole fails the build and says why.
* A cluster is upgraded node by node, with a health check after each. If one fails, the nodes already
  done go back to the previous release.
* In a large cluster you can deploy to a few canaries and let the other nodes pull the release from
  each other, with a cap on how many upgrade at once.
* The commands have `--json` output and exit codes that tell a pipeline whether a deploy was refused
  with nothing changed or was rolled back.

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

`examples/pulse` is a Phoenix Channels app with Postgres, a Rust NIF and a raw TCP feed, running on
three nodes. The demo tries eleven new versions on the cluster, including some built to be refused,
and rolls back. Meanwhile a separate process holds websockets and TCP connections open and verifies
every answer.

```
git clone https://github.com/filipecabaco/hotcode && cd hotcode
elixir examples/pulse/demo.exs
```

It takes about 4 minutes, longer the first time, and needs `cargo` and the PostgreSQL command-line
tools. [examples/README.md](examples/README.md) has the details, and a second example that runs on
local Kubernetes.

## Is it for you

It fits if you have:

* long-lived connections (websockets, raw TCP, Phoenix Channels, HTTP/3) that you do not want to drop;
* state in GenServers or ETS that is slow or costly to rebuild;
* a team that can require two signatures for a deploy and keep the keys off servers.

It does not fit if you need a production track record today, or if your application has nothing to
keep across a restart.

### How far to trust it

CI runs more than 800 tests on eight pairs of Elixir and OTP, from 1.17 / 26 to 1.20 / 29. They
include real multi-node clusters, TLS, live sockets, hostile input and end-to-end deploys. The
large-cluster mode has been tested in a simulation of 200 nodes, and not on a real cluster of that
size. [SECURITY.md](SECURITY.md#what-has-been-reviewed) says what has been reviewed.

Start on staging with `threshold: 2`, and test your own upgrades with
[`Hotcode.Test`](docs/guides/testing.md).

### Limits

The ones that matter most:

* Upgrading OTP, Elixir or Hotcode itself, or replacing a loaded NIF, needs a restart. For a NIF,
  restarting its application inside the VM can be enough.
* An `fn` kept in state, ETS or a message fails with `:badfun` after the second deploy that
  replaces its module. The dry run reports those in the states of the processes a deploy
  touches.
* A new dependency with `priv/`, a NIF or `@on_load` needs a release.
* Plain `:ets.new/2` tables, `Agent`, `Task` and plain `spawn` loops are not migrated.
* Nodes on different releases must understand each other's messages. A message format change
  takes three releases.
* Patches must be built with the same OTP and Elixir as the running release.
* It does not protect against a holder of the Erlang cookie or a compromised signer's machine.

The full list is in [Limits](docs/guides/limits.md).

## Install and first deploy

Hotcode needs Elixir 1.17 or later and OTP 26 to 29. On Elixir 1.17, also add `{:jason, "~> 1.4"}`.

```elixir
{:hotcode, "~> 0.3.0"},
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
| [TCP servers and clients](docs/guides/tcp.md) | connections, listeners, TLS, and what happens to each when a process is replaced |
| [UDP and HTTP/3](docs/guides/udp.md) | UDP servers, QUIC, and which other datagram protocols it matters for |
| [Clusters and mixed versions](docs/guides/clusters.md) | rolls, message format changes, convergence, deadman rollback |
| [Rolling out to a large cluster](docs/guides/epidemic-rollout.md) | canaries, then the nodes spread a release among themselves |
| [Security](docs/guides/security.md) | threat model, what a signature binds, key management |
| [Deploying from CI](docs/guides/ci.md) | the toolchain image, exit codes, GitHub Actions, Argo Workflows |
| [Containers and Kubernetes](docs/guides/containers.md) | `k8s://` targets, readiness probes, baking patches into images, `mix hotcode.gen.k8s` |
| [Testing your hot deploys](docs/guides/testing.md) | `use Hotcode.Test` and its assertions |
| [Credo rules](docs/guides/static-analysis.md) | `mix hotcode.check` and the seventeen rules |
| [Operations](docs/guides/operations.md) | configuration, commands, audit, telemetry, hooks, runbook |
| [Troubleshooting](docs/guides/troubleshooting.md) | every refusal and failure, and what to do |
| [Using Hotcode with a coding agent](docs/guides/agent-skill.md) | the agent skill, its audit script, how to install and prompt it |
| [Security policy](SECURITY.md) | reporting a vulnerability, what has been reviewed |
| [Changelog](CHANGELOG.md), [Contributing](CONTRIBUTING.md) | |

## License

[MIT](LICENSE).
