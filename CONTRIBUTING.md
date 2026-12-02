# Contributing

Thanks for looking. Hotcode is security-sensitive, so the bar for changes is: *a change to
behaviour needs a test that fails without it.*

## Setup

```
mix deps.get
mix test                  # about a minute; includes real :peer nodes, TLS, live sockets and end-to-end tests
mix test --exclude e2e    # about 20 seconds: skips the tests that start real OS processes
mix format --check-formatted
mix compile --force --warnings-as-errors
mix docs          # the guides, built with ExDoc
```

Requirements: Elixir 1.18+, OTP with `:peer` (25+), `openssl` on the `PATH` (for the TLS
tests), and `epmd` reachable (the cluster tests start distributed nodes; they are skipped
automatically if distribution cannot start).

## Layout

| path | what |
|---|---|
| `lib/hotcode/` | the library |
| `lib/mix/tasks/` | the `mix hotcode.*` tasks |
| `test/` | the suite, one file per concern (`security_test`, `app_swap_test`, `store_test`, ...) |
| `test/e2e/` | end-to-end tests: a real Mix project, a real node (`mix run`), the real `mix hotcode.*` tasks over HTTP, a real TCP client. Tagged `:e2e`; helpers in `test/support/e2e.ex` |
| `test/fixtures/` | small applications compiled on demand by the tests (see `test/support/fixtures.ex`) |
| `examples/` | runnable examples for users |
| `docs/guides/` | the guides published with the docs |
| `docs/research/` | the sourced research the design is based on |

## Writing tests here

* Fixtures are compiled in a **separate OS process** (`elixirc`), because compiling in the test
  VM would load the new code before the loader could orchestrate it.
* The legacy suites run with `unsafe_allow_unsigned: true`. Anything about authorization
  must turn it off with `Hotcode.Fixtures.trust!/0` and use real signatures.
* `Hotcode.Fixtures.signed/3` builds a signed envelope; `trust!(threshold: 2)` sets up the
  two-person rule.
* End-to-end tests (`test/e2e/`) need network for `mix deps.get`, use free ports they pick
  themselves, and start real OS processes: keep them few, and prove mechanisms in the faster
  suites first. When you touch the loader, also run `elixir examples/live_edge/demo.exs`.
* **Check that your test can fail.** A mutation check (remove the fix, see the test fail) has
  caught tests here that passed for the wrong reason more than once.
* Never compare `System.monotonic_time/0` with zero: it can be negative.

## License

By contributing you agree that your contribution is licensed under the [MIT license](LICENSE).

## Security-sensitive changes

If you touch `Trust`, `Envelope`, `Guard`, `Store`, `Server`, `Loader`'s verification steps or
`AppSwap`, say so in the pull request, and describe the failure you considered at each step.
Report vulnerabilities privately; see [SECURITY.md](SECURITY.md).
