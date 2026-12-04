defmodule Hotcode.Credo do
  @moduledoc """
  Credo rules for code that will be hot-deployed: they catch, while you write it, what
  `Hotcode.Analyzer` would block or warn about at deploy time, and what only fails after the
  second deploy. Needs Credo in your own dependencies (`only: [:dev, :test]` is enough).

      mix hotcode.check               # run them, no configuration
      mix hotcode.credo.install       # or add them to every `mix credo` run

  Installed, they are one line in `.credo.exs` (`mix hotcode.credo.install` writes it):

      plugins: [{Hotcode.Credo.Plugin, []}]

  | check | finds | why it matters |
  |---|---|---|
  | `Hotcode.Credo.Check.OnLoad` | `@on_load` | runs on every load; the analyzer blocks replacing such a module |
  | `Hotcode.Credo.Check.NoNif` | `:erlang.load_nif/2` | replacing a NIF library kills the processes running it |
  | `Hotcode.Credo.Check.ClosureInState` | an `fn` or local capture kept in state, ETS, a message | the closure points at the code that built it, and fails with `:badfun` once a second deploy has replaced that module |
  | `Hotcode.Credo.Check.TelemetryLocalHandler` | `:telemetry.attach` with an `fn` or local capture | the handler is silently detached once a second deploy has replaced the module |
  | `Hotcode.Credo.Check.LocalReceiveLoop` | a `receive` loop that calls itself locally | the process never moves to new code, and blocks the next deploy as lingering code |
  | `Hotcode.Credo.Check.SupervisorInitSideEffects` | `:ets.new`, `:persistent_term.put`, `:telemetry.attach` in a supervisor's `init/1` | Hotcode runs `init/1` again after a deploy |
  | `Hotcode.Credo.Check.CompileTimeEnv` | `@attr Application.get_env(...)`, `System.get_env(...)` | a patch freezes the build's value, not the node's runtime config |
  | `Hotcode.Credo.Check.ProtocolImplOutsidePrefix` | `defimpl` of a standard-library protocol | its module name is outside `allowed_prefixes` and the consolidated protocol it needs is a standard-library module: a patch does not ship it, and calls raise `Protocol.UndefinedError` until a release does |
  | `Hotcode.Credo.Check.HostedBehaviour` | `use GenStage`, `use Broadway`, `gen_event` | unless the host is listed in `config :hotcode, :hosts`, their `code_change/3` is not run and their structs are not migrated |
  | `Hotcode.Credo.Check.VersionedChain` | a `use Hotcode.Versioned` module with a missing `upgrade/2` or `downgrade/2` step | a missing step aborts the deploy, or the rollback |
  | `Hotcode.Credo.Check.TerminateClosesSockets` | a GenServer or `:gen_statem` `terminate` that closes a socket or port, or stops a listener, without checking `Hotcode.Swap.swapping?/0` | during a `Hotcode.Swap` it closes the connection handed to the replacement process |
  | `Hotcode.Credo.Check.ClosureInOptions` | an `fn` or local capture in a child spec (`{Task, fn}`, `start: {M, :f, [fn]}`) or in a long-kept option (`configure:`, `after_connect:`, `measurement:`, `tag_values:`, `keep:`, `drop:`, `sni_fun:`, `verify_fun:`) | the supervisor, pool, reporter or `:ssl` keeps it, and it fails with `:badfun` once a second deploy has replaced the module |
  | `Hotcode.Credo.Check.LoggerLocalFilter` | `:logger.add_primary_filter`, `add_handler_filter`, `add_handler` and config updates with an `fn` or local capture | `:logger` removes the filter after the second deploy, and the events it dropped or rewrote go through |
  | `Hotcode.Credo.Check.LocalAcceptLoop` | a function that waits in `accept` or `recv` and calls itself locally | the loop never moves to new code, and blocks the next deploy as lingering code |
  | `Hotcode.Credo.Check.DeriveOutsidePrefix` | `@derive` of a standard-library protocol | like HC0007: a new or changed derived implementation is not shipped by a patch |
  | `Hotcode.Credo.Check.ProcessDictionaryState` | `Process.put` in a GenServer's `init/1` or `handle_*` | state kept there is not migrated by `code_change/3` or struct migration |
  | `Hotcode.Credo.Check.ApplicationStartSideEffects` | `:ets.new`, `:persistent_term.put`, telemetry or logger handlers in `Application.start/2` | `start/2` does not run again on a hot deploy, so a patch cannot change that setup |

  The checks read source, so they are hints: each one says what it saw and why. Silence one
  with `# credo:disable-for-next-line Hotcode.Credo.Check.NoNif` when you know better.
  """

  @doc "The checks, as `{module, params}` pairs (what `Hotcode.Credo.Plugin` registers)."
  def checks do
    [
      {Hotcode.Credo.Check.OnLoad, []},
      {Hotcode.Credo.Check.NoNif, []},
      {Hotcode.Credo.Check.ClosureInState, []},
      {Hotcode.Credo.Check.TelemetryLocalHandler, []},
      {Hotcode.Credo.Check.LocalReceiveLoop, []},
      {Hotcode.Credo.Check.SupervisorInitSideEffects, []},
      {Hotcode.Credo.Check.CompileTimeEnv, []},
      {Hotcode.Credo.Check.ProtocolImplOutsidePrefix, []},
      {Hotcode.Credo.Check.HostedBehaviour, []},
      {Hotcode.Credo.Check.VersionedChain, []},
      {Hotcode.Credo.Check.TerminateClosesSockets, []},
      {Hotcode.Credo.Check.ClosureInOptions, []},
      {Hotcode.Credo.Check.LoggerLocalFilter, []},
      {Hotcode.Credo.Check.LocalAcceptLoop, []},
      {Hotcode.Credo.Check.DeriveOutsidePrefix, []},
      {Hotcode.Credo.Check.ProcessDictionaryState, []},
      {Hotcode.Credo.Check.ApplicationStartSideEffects, []}
    ]
  end
end
