# Contributing

Hotcode is security-sensitive, so a change to behaviour needs a test that fails without it.

## Setup

```
mix deps.get
mix test                  # includes real :peer nodes, TLS, live sockets and end-to-end tests
mix test --exclude e2e    # skips the tests that start real OS processes
mix format --check-formatted
mix compile --force --warnings-as-errors
mix docs          # the guides, built with ExDoc
```

Requirements: Elixir 1.17+, OTP 26+, `openssl` on the `PATH` (for the TLS tests), `lsof` (for the
end-to-end tests), and `epmd` reachable (the cluster tests start distributed nodes; they are skipped
automatically if distribution cannot start, unless `HOTCODE_REQUIRE_CLUSTER=1` is set, as in CI).

### Git hooks

Install the hooks once per clone:

```
elixir scripts/install_hooks.exs
```

`pre-commit` runs no tests (CI does). It checks that:

* the staged Elixir files are formatted;
* no private key, `.env` file or crash dump is staged;
* when `lib/`, `test/support/` or `mix.exs` changed, the project compiles without warnings, and
  `mix hotcode.check --strict` passes on the tree;
* when a `lib/` file is staged, `mix credo --strict` passes on it (Credo plus the Hotcode rules, see
  `.credo.exs`), and `mix sobelow` has no high-confidence finding. Mark a reviewed one with
  `# sobelow_skip ["Type"]` above its function and a comment saying why.

`pre-push` runs `mix format --check-formatted` on the committed tree with Elixir 1.17 in docker,
because the formatter output differs between Elixir versions. It is skipped with a warning when docker
is not running. Skip either hook once with `--no-verify` or `HOTCODE_SKIP_HOOKS=1`.

The CI matrix (Elixir 1.17 / OTP 26 up to Elixir 1.20 / OTP 29, `.github/workflows/ci.yml`) runs
locally in docker with `elixir scripts/matrix.exs` (all pairs) or `elixir scripts/matrix.exs
1.17:26 1.20:29` (chosen ones); logs land in `/tmp/hotcode_matrix/`.

## Layout

| path | what |
|---|---|
| `lib/hotcode/` | the library |
| `lib/mix/tasks/` | the `mix hotcode.*` tasks |
| `test/` | the suite, one file per concern (`security_test`, `app_swap_test`, `store_test`, ...) |
| `test/e2e/` | end-to-end tests: a real Mix project, a real node (`mix run`), the real `mix hotcode.*` tasks over HTTP, a real TCP client. Tagged `:e2e`; helpers in `test/support/e2e.ex` |
| `test/credo/` | the Credo rules (`lib/hotcode/credo`): `checks_test.exs` runs each on source text with `Credo.Test.Case` (what it flags, the near misses it must leave alone); `mix_credo_test.exs` runs the real `mix credo` and reads its JSON and exit code; `install_test.exs` covers the `.credo.exs` editing; `test/e2e/credo_e2e_test.exs` runs `mix hotcode.check` and `mix hotcode.credo.install` in a real project that depends on Hotcode and Credo |
| `test/cli_test.exs` | the contract a pipeline relies on: exit codes, `--json`, keys from the environment, the stand-alone `hotcode` command |
| `test/cluster_e2e_test.exs`, `test/cluster_wire_test.exs` | real multi-node clusters (`:peer`): rolls, refusals, partitions, restarts, messages between mixed versions; helper in `test/support/test_cluster.ex`. Tagged `:cluster` |
| `test/robustness_test.exs`, `test/transport_test.exs`, `test/requires_test.exs` | bad input and failing environments (garbage envelopes, every health-check shape, UDP and failed swaps), the client over HTTP and distribution, `requires` and preflight |
| `test/fixtures/` | small applications compiled on demand by the tests (see `test/support/fixtures.ex`) |
| `examples/` | runnable examples for users |
| `docs/guides/` | the guides published with the docs |
| `docs/research/` | the sourced research the design is based on |

## Writing tests here

* Fixtures are compiled in a separate OS process (`elixirc`), because compiling in the test
  VM would load the new code before the loader could orchestrate it.
* The test helper sets `unsafe_allow_unsigned: true` for every suite. Anything about authorization must turn it off with `Hotcode.Fixtures.trust!/0` and use real signatures.
* `Hotcode.Fixtures.signed/3` builds a signed envelope; `trust!(threshold: 2)` sets up the
  two-person rule.
* End-to-end tests (`test/e2e/`) need network for `mix deps.get`, use free ports they pick
  themselves, and start real OS processes: keep them few, and prove mechanisms in the faster
  suites first. When you touch the loader, also run `elixir examples/pulse/demo.exs`.
* The CI image test (`:docker`) is off by default: it needs a docker daemon and a node a
  container can reach (it serves TLS on all interfaces for the container): `mix test --include docker`.
* The struct scan benchmark (`:bench`) is off by default and prints timings:
  `mix test --only bench test/struct_scan_bench_test.exs`. Update the table in the operations
  guide when its numbers move.
* Check that your test can fail: remove the fix and run it.
* Never compare `System.monotonic_time/0` with zero: it can be negative.

## Releasing

Merging a PR releases it. The start of the PR title says how, and CI rejects a title without one:

| Title | Release |
|---|---|
| `feat/ …` | minor version |
| `fix/ …` | patch version |
| `chore/ …` | none |

`feat:` and `feat(scope):` work too. Write the notes under `## [Unreleased]` in `CHANGELOG.md`; if
there are none, the PR title is used. For another version, such as 1.0.0, set `@version` in `mix.exs`
in a `feat/` or `fix/` PR: it is released as that.

`.github/workflows/tag.yml` then commits the version and the changelog to `main`, pushes the tag
`vX.Y.Z` and starts `.github/workflows/release.yml` on it. That runs the whole test matrix, then
publishes to Hex (with docs) and the CI image to ghcr.io, and creates a GitHub release from the
changelog section. If a step fails, fix the cause and re-run the failed jobs.

It needs one secret, once. Make a key with write access to the API at
<https://hex.pm/dashboard/keys>, and save it as `HEX_API_KEY` in a GitHub environment called `hex`.
Restrict that environment to tags `v*`. To approve each release by hand, add yourself to it as a
required reviewer.

## License

By contributing you agree that your contribution is licensed under the [MIT license](LICENSE).

## Security-sensitive changes

If you touch `Trust`, `Envelope`, `Guard`, `Store`, `Server`, `Loader`'s verification steps or
`AppSwap`, say so in the pull request, and describe the failure you considered at each step.
Report vulnerabilities privately; see [SECURITY.md](SECURITY.md).
