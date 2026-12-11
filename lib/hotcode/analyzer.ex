defmodule Hotcode.Analyzer do
  @moduledoc """
  Preflight checks: looks at what a patch changes and flags the cases hot loading
  cannot or should not handle.

  Each finding is `%{severity: :block | :warn | :info, module: mod | nil, code: atom, message: binary}`.
  `:block` findings abort the deploy unless it is forced.

  | code | severity | why |
  |---|---|---|
  | `:otp_mismatch` | block | beams from another OTP release may not load |
  | `:elixir_mismatch` | warn | stdlib/consolidated protocol layout may differ |
  | `:build_env` | warn | the patch was compiled in a Mix environment other than `prod`: a release runs `prod` code, with its `compile_env` and config |
  | `:removed_exports` | warn | a changed module no longer exports functions the loaded one does: an MFA in a job queue, a message in flight or a capture elsewhere that names them fails with `:undef` |
  | `:removed` | info | a module the patch unloads |
  | `:unloadable` | block | the beam cannot be loaded on this node |
  | `:self_upgrade` | block | the loader cannot replace itself while running |
  | `:nif` | block, warn if the module is new | replacing a NIF library is unsafe (processes die on purge); a NEW module replaces nothing |
  | `:on_load` | block, warn if the module is new | `@on_load` runs on every load; same distinction |
  | `:application_callback` | block | the module has the `Application` behaviour (any function of it changed): `Application.start/2` does not run again, so the change would not apply |
  | `:dependency_bump` | info, warn (pre-release) | an application changes version by semver patch/minor, see `Hotcode.Semver` |
  | `:major_bump` | block, warn if the signers accepted it | a major bump, a downgrade or a non-semver version of an application: breaking by contract |
  | `:supervisor` | warn | its running children are reconciled after the deploy (`Hotcode.Supervision`), or only reported with `supervision: :report` |

  The plan (`Hotcode.Loader.plan/1`, a dry run, every deploy) adds findings that need the running
  node:

  | code | severity | why |
  |---|---|---|
  | `:no_rollback_binary` | block | the beam on disk is not the code that is loaded, so the deploy could not be rolled back |
  | `:state_not_read` | warn | processes running your code do not answer `:sys`: their state is not read and they are not suspended. Extra key: `processes` |
  | `:closure_in_state` | warn, block with `block_on_closure_in_state: true` | a process the deploy touches keeps a closure defined in a patched module (`Hotcode.Closures`): `:badfun` once that version is purged. Extra keys: `process`, `processes`, `path`, `closure_module` |
  | `:closure_scan_sampled` | info | `struct_scan: [max_processes: n]` capped the states read for closures |
  | `:struct_scan_limit` | block | a struct change would read more states than `struct_scan: [max_processes: n]` |
  | `:cross_node_contract` | warn | the app calls, on other nodes, a function the patch removes or adds (`Hotcode.CrossNode`). Extra keys: `caller`, `function`, `change` |
  """

  @doc """
  Options: `:versions` (`%{app => version}` the node runs) and `:accept_major` (application
  names the signers accepted a major bump of).
  """
  @spec run(Hotcode.Bundle.t(), [module()], [module()], keyword()) :: [map()]
  def run(bundle, changed, removed, opts \\ []) do
    version_findings(bundle) ++
      build_env_findings(bundle) ++
      bump_findings(bundle, opts) ++
      load_findings(bundle, changed) ++
      Enum.flat_map(changed, &module_findings(&1, bundle.modules[&1].binary)) ++
      Enum.flat_map(removed, fn mod ->
        [finding(:info, mod, :removed, "#{inspect(mod)} will be unloaded")]
      end)
  end

  defp bump_findings(bundle, opts) do
    running = Keyword.get(opts, :versions, %{})
    accepted = Keyword.get(opts, :accept_major, [])

    for {app, to} <- Enum.sort(bundle.versions),
        from = running[app],
        kind = Hotcode.Semver.classify(from, to),
        kind != :same do
      msg = "#{app} #{from} -> #{to} (#{kind})"

      cond do
        Hotcode.Semver.needs_acceptance?(kind) and app in accepted ->
          finding(:warn, nil, :major_bump, msg <> "; the signers accepted this")

        Hotcode.Semver.needs_acceptance?(kind) ->
          finding(
            :block,
            nil,
            :major_bump,
            msg <> ": breaking by semver; the signers must accept it (--accept-major #{app})"
          )

        kind == :prerelease ->
          finding(
            :warn,
            nil,
            :dependency_bump,
            msg <> ": a pre-release carries no stability promise"
          )

        true ->
          finding(:info, nil, :dependency_bump, msg)
      end
    end
  end

  def blocking(findings), do: Enum.filter(findings, &(&1.severity == :block))

  defp version_findings(bundle) do
    otp =
      if bundle.otp && bundle.otp != System.otp_release(), do: [otp_mismatch(bundle)], else: []

    elixir =
      if bundle.elixir && minor(bundle.elixir) != minor(System.version()) do
        [
          finding(
            :warn,
            nil,
            :elixir_mismatch,
            "built with Elixir #{bundle.elixir}, node runs #{System.version()}"
          )
        ]
      else
        []
      end

    otp ++ elixir
  end

  defp build_env_findings(%{mix_env: env}) when env in [nil, "prod"], do: []

  defp build_env_findings(%{mix_env: env}) do
    [
      finding(
        :warn,
        nil,
        :build_env,
        "compiled with MIX_ENV=#{env}: build patches with MIX_ENV=prod, the environment of the release"
      )
    ]
  end

  defp otp_mismatch(bundle) do
    finding(
      :block,
      nil,
      :otp_mismatch,
      "built with OTP #{bundle.otp}, node runs OTP #{System.otp_release()}"
    )
  end

  # @on_load is not recorded in any beam chunk, so ask the loader itself: it
  # refuses on_load modules in atomic loading, and refuses beams it cannot read.
  # prepare_loading has no side effects; the prepared code is just discarded.
  defp load_findings(bundle, changed) do
    entries = for m <- changed, do: {m, ~c"hotcode://#{m}", bundle.modules[m].binary}

    case :code.prepare_loading(entries) do
      {:ok, _discarded} ->
        []

      {:error, errors} ->
        for {mod, reason} <- errors, do: load_finding(mod, reason)
    end
  end

  defp load_finding(mod, :on_load_not_allowed),
    do: native_finding(mod, :on_load, "#{inspect(mod)} has an @on_load hook")

  defp load_finding(mod, other) do
    finding(
      :block,
      mod,
      :unloadable,
      "#{inspect(mod)} cannot be loaded: #{inspect(other)}"
    )
  end

  # Replacing a loaded module that has @on_load or a NIF is dangerous: the old library is
  # unloaded when the old code is purged, and processes running it die. Adding a NEW such
  # module replaces nothing, so it is safe (this is the pattern for Rustler, which cannot
  # upgrade a library in place: ship each version as a new module and switch a facade).
  defp native_finding(mod, code, message) do
    if :code.is_loaded(mod) == false do
      finding(
        :warn,
        mod,
        code,
        message <> "; it is a NEW module, so nothing is replaced and no restart is needed"
      )
    else
      finding(:block, mod, code, message)
    end
  end

  defp minor(version), do: version |> String.split(".") |> Enum.take(2) |> Enum.join(".")

  # exported functions the loaded version has and the patch does not
  defp removed_exports(mod, binary) do
    with true <- :erlang.module_loaded(mod),
         {:ok, {_, [exports: new]}} <- :beam_lib.chunks(binary, [:exports]) do
      old = mod.module_info(:exports)
      removed_exports_finding(mod, (old -- new) -- [module_info: 0, module_info: 1])
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp removed_exports_finding(_mod, []), do: nil

  defp removed_exports_finding(mod, gone) do
    names =
      gone |> Enum.sort() |> Enum.take(6) |> Enum.map_join(", ", fn {f, a} -> "#{f}/#{a}" end)

    more = if length(gone) > 6, do: " and #{length(gone) - 6} more", else: ""

    finding(
      :warn,
      mod,
      :removed_exports,
      "#{inspect(mod)} no longer exports #{names}#{more}: anything that still names them (a queued job, a message in flight, a capture) fails with :undef"
    )
  end

  defp module_findings(mod, binary) do
    {:ok, {_, chunks}} = :beam_lib.chunks(binary, [:attributes, :imports])
    attrs = chunks[:attributes]
    imports = chunks[:imports]
    behaviours = List.wrap(attrs[:behaviour]) ++ List.wrap(attrs[:behavior])

    [
      removed_exports(mod, binary),
      if String.starts_with?(Atom.to_string(mod), "Elixir.Hotcode.") do
        finding(:block, mod, :self_upgrade, "#{inspect(mod)} belongs to Hotcode itself")
      end,
      if {:erlang, :nif_error, 1} in imports or {:erlang, :load_nif, 2} in imports do
        native_finding(mod, :nif, "#{inspect(mod)} contains a NIF")
      end,
      if Application in behaviours do
        finding(
          :block,
          mod,
          :application_callback,
          "#{inspect(mod)} is an Application callback; start/2 will not run again"
        )
      end,
      if Supervisor in behaviours or :supervisor in behaviours do
        finding(
          :warn,
          mod,
          :supervisor,
          "#{inspect(mod)} is a Supervisor: " <> supervision_note()
        )
      end
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp supervision_note do
    if Application.get_env(:hotcode, :supervision, :auto) == :report,
      do: "changes to its children are only reported (supervision: :report)",
      else:
        "its running children are reconciled after the deploy (added: started, removed: stopped, changed spec: replaced)"
  end

  @doc false
  def finding(severity, module, code, message),
    do: %{severity: severity, module: module, code: code, message: message}
end
