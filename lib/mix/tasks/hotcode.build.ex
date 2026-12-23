defmodule Mix.Tasks.Hotcode.Build do
  @shortdoc "Builds an unsigned patch envelope against a live node or a saved manifest"
  @moduledoc """
      mix hotcode.build TARGET --out patch.hcp [--key FILE] [--force] [--ttl-minutes 15]
        [--requires VERSION] [--keep-dep APP] [--sync-deps] [--add-app APP] [--auto-rollback-after 120s [--auto-rollback-attempts N]] [--json]
      mix hotcode.build --manifest manifest.json --out patch.hcp [--audience NAME] [...]

  Compiles, asks the node what it runs, and writes the smallest patch as an
  envelope bound to that node's audience, its current code (`base`) and a
  15-minute validity window. It carries no signatures yet: pass it around with
  `mix hotcode.sign` until `threshold` people have signed, then `mix hotcode.push`.

  `--manifest FILE` builds against a manifest saved when the release was built
  (`mix hotcode.manifest`) instead of asking a node, so the build needs no route to production.
  The audience comes from the manifest (`--audience` overrides it). The node still checks the
  patch against what it actually runs: if the manifest does not describe it (another release,
  a patch deployed since), the deploy is refused (`:base_mismatch`), nothing is loaded.

  `--restart-app my_app` (repeatable) records that the signers accept restarting that
  application IN PLACE (never the node) so changes to its `Application.start/2`,
  `@on_load` or NIF modules can apply. The node's operator must also list it in
  `config :hotcode, allow_app_restart:`. Workers keep their state and open sockets.

  `--accept-major APP` (repeatable) records that the signers accept a semver-major bump, a
  downgrade or a non-semver version of that application (usually a dependency). Without it
  the node refuses such a patch.

  The build is refused when it needs an application the node does not have, or when a
  dependency changes version but not all of its changed modules may ship
  (`Hotcode.Dependencies`): add the prefix to `allowed_prefixes`, or cut a release.
  A dependency you added to `mix.exs` is found by itself, with the new ones it needs, and so is one
  you took out: the build lists them and asks. `--sync-deps` answers yes. Without it, a build with
  `--json` or without a terminal is refused when a dependency is new, and leaves alone the ones you
  took out. Each application is recorded in the signed statement. The node's operator allows this
  once, with `config :hotcode, sync_deps: :signed`, or lists the new ones in `allow_new_apps:`
  (`Hotcode.NewApps`). The node keeps a dependency that something still uses, and says why
  (`Hotcode.RemovedApps`). `--add-app APP` (repeatable) adds only the applications you name.
  `--keep-dep APP` (repeatable) leaves that application as it is instead: none of its modules ship,
  and it is not removed. For a new application that means code calling it fails.

  `--requires VERSION` (repeatable) makes the patch refuse to apply on a node, and a cluster roll
  refuse to start, unless that earlier release is live on EVERY node (a `--local` push or a direct
  deploy checks that one node only). Build the earlier release with `--version NAME` so the name is
  yours: the default version is a git short SHA, which two builds of one commit share. Use it for the release
  that starts writing a new message format: the one before it taught every node to read it.

  `--auto-rollback-after DURATION` (`120s`, `5m`; from 10 s to 24 h) puts a deadman policy inside the
  signed statement: on a cluster running `convergence: [mode: :auto]`, if a reachable node has not
  caught up with this release that long after it was applied (and its pulls have failed), the
  release is undone on every node that has it. `--auto-rollback-attempts N` lets the undo start
  once the lagging nodes have made N (1 to 100) failed catch-up attempts. Co-signers see it as an
  `AUTO-ROLLBACK:` line. Without the flag the statement has no such field and nothing is ever
  undone automatically. See "Deadman rollback" in the clusters guide.

  `--rollout-soak 60s` (with `--rollout-canary N`, `--rollout-canary-match KEY=VALUE` (repeatable:
  the canaries are the nodes whose metadata matches), `--rollout-success 0.99`,
  `--rollout-min-canaries N`, `--rollout-deadline 5m`, `--rollout-max-unavailable 10%`,
  `--rollout-fanout N`, `--rollout-push-after N`, `--rollout-group-by KEY` (the cap
  is per group of nodes sharing that
  metadata value), `--rollout-order group_by_group|any` (needs `--rollout-group-by`),
  `--rollout-halt-failures 3|5%`, `--require-promote`) puts a rollout policy inside the signed
  statement: on a cluster running `convergence: [mode: :spread]`, the release is deployed to the
  canaries only (`mix hotcode.push --canary N`) and the nodes spread it among themselves within
  these limits. Co-signers see it as `ROLLOUT:` lines. The envelope must outlive the canary phase:
  raise `--ttl-minutes` for a large cluster (see "Rolling out to a large cluster").

  `--version NAME` names the release (default: the git short SHA). `--cookie C` is the Erlang
  cookie for a node-name target; `--cacert FILE` the CA that signed the node's TLS certificate
  (or the `HOTCODE_CACERT` environment variable).

  `--json` prints the result as one JSON line, the last line of stdout (human text goes to
  stderr; Mix itself may print `==> dep` lines before the task runs). Exit codes: 0 ok
  (also when there is nothing to deploy), 2 usage, 3 node unreachable, 4 refused (a major
  bump, a module the node does not allow...). See the CI guide.

  `--forward-only` refuses (exit 4) unless what the node runs is an ancestor of `HEAD`, or `HEAD`
  itself, so a pipeline job for an older commit that runs late cannot put the older code back. What
  the node runs is the name of its last hot patch (the git short SHA, unless `--version` said
  otherwise) and the commit its image was built from:

      config :hotcode, commit: System.get_env("HOTCODE_COMMIT")

  A node that names neither, or a commit this clone does not have (a shallow one: `fetch-depth: 0`),
  is refused too, because nothing can be said about it.

  `--force` records, inside the signed statement, that the signers accept
  overriding analyzer blocks. A caller cannot add it later.
  """
  use Mix.Task

  @switches [
              out: :string,
              manifest: :string,
              audience: :string,
              key: [:string, :keep],
              cookie: :string,
              cacert: :string,
              force: :boolean,
              ttl_minutes: :integer,
              version: :string,
              restart_app: [:string, :keep],
              accept_major: [:string, :keep],
              keep_dep: [:string, :keep],
              add_app: [:string, :keep],
              sync_deps: :boolean,
              requires: [:string, :keep],
              auto_rollback_after: :string,
              auto_rollback_attempts: :integer,
              forward_only: :boolean
            ] ++ Hotcode.CLI.rollout_switches()

  @impl true
  def run(argv) do
    {opts, args} = Hotcode.CLI.parse(argv, @switches, [0, 1])

    target =
      case {args, opts[:manifest]} do
        {[target], nil} -> target
        {[], file} when is_binary(file) -> nil
        {[_], _} -> Hotcode.CLI.fail(:usage, "give either TARGET or --manifest FILE, not both")
        {[], nil} -> Hotcode.CLI.fail(:usage, "expected TARGET or --manifest FILE")
      end

    out = opts[:out] || Hotcode.CLI.fail(:usage, "--out is required")
    # a bad policy is a usage error before anything is compiled or contacted
    Hotcode.CLI.auto_rollback_opt(opts)
    Hotcode.CLI.rollout_opt(opts, ttl_ms(opts))
    compile(opts)

    case build(target, opts) do
      {:ok, envelope, summary} ->
        File.write!(out, envelope)
        Hotcode.CLI.print_summary(summary)
        Hotcode.CLI.say("wrote #{out}; now: mix hotcode.sign #{out} --key YOUR.key")
        Hotcode.CLI.ok(%{status: :built, out: out, patch: Map.drop(summary, [:base])})

      :no_changes ->
        Hotcode.CLI.say("nothing to deploy: the node already runs this build")
        Hotcode.CLI.ok(%{status: :no_changes})

      {:no_changes, skipped} ->
        Hotcode.CLI.say(
          "nothing to deploy; #{length(skipped)} module(s) differ but are not allowed by the node"
        )

        Hotcode.CLI.ok(%{status: :no_changes, not_allowed: skipped})
    end
  end

  @doc false
  # `mix compile` talks on stdout; with `--json` stdout belongs to the result
  def compile(opts) do
    shell = Mix.shell()
    if opts[:json], do: Mix.shell(Mix.Shell.Quiet)

    try do
      Mix.Task.run("compile")
    after
      Mix.shell(shell)
    end
  end

  # the builder's own policy: a manifest's `allowed_prefixes` can only narrow it (`Hotcode.Patch`)
  defp local_prefixes do
    case Application.get_env(:hotcode, :allowed_prefixes, []) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  defp ttl_ms(opts), do: (opts[:ttl_minutes] || 15) * 60_000

  @doc false
  def build(target, opts) do
    with {:ok, remote} <- remote_manifest(target, opts),
         :ok <- if(opts[:forward_only], do: forward_only!(remote), else: :ok),
         audience when is_binary(audience) <-
           opts[:audience] || remote["audience"] || no_audience(target),
         {:ok, bundle, summary} <- patch(remote, opts) do
      envelope =
        Hotcode.Envelope.build(bundle,
          audience: audience,
          base: summary.base,
          force: opts[:force] || false,
          restart_apps: Keyword.get_values(opts, :restart_app),
          add_apps: summary.new_apps,
          remove_apps: summary.remove_apps,
          accept_major: Keyword.get_values(opts, :accept_major),
          requires: Keyword.get_values(opts, :requires),
          auto_rollback: Hotcode.CLI.auto_rollback_opt(opts),
          rollout: Hotcode.CLI.rollout_opt(opts, ttl_ms(opts)),
          ttl_ms: ttl_ms(opts)
        )

      {:ok, envelope, summary}
    else
      :no_changes -> :no_changes
      {:no_changes, skipped} -> {:no_changes, skipped}
      {:error, {:dependencies, blocked} = reason} -> refuse_dependencies(blocked, reason)
      {:error, reason} -> Hotcode.CLI.fail_reason("hotcode", reason)
    end
  end

  @doc false
  def forward_only!(remote) do
    running = for key <- ["commit", "running"], name = remote[key], uniq: true, do: name
    # a release name that is not a commit says nothing about order
    commits = Enum.filter(running, &(&1 =~ ~r/\A[0-9a-f]{7,40}\z/))

    if commits == [],
      do:
        not_forward!(
          "the node names no commit it runs (#{inspect(running)}): set config :hotcode, commit:"
        )

    for commit <- commits do
      cond do
        not git?(["cat-file", "-e", commit <> "^{commit}"]) ->
          not_forward!("commit #{commit}, which the node runs, is not in this clone")

        not git?(["merge-base", "--is-ancestor", commit, "HEAD"]) ->
          not_forward!("the node runs #{commit}, which is not an ancestor of HEAD")

        true ->
          :ok
      end
    end

    :ok
  end

  defp not_forward!(why),
    do: Hotcode.CLI.fail(:refused, "--forward-only: #{why}", %{reason: :not_forward})

  # `git` is the executable found on PATH; the only argument from outside is a hexadecimal name.
  # sobelow_skip ["CI.System"]
  defp git?(args) do
    case System.find_executable("git") do
      nil -> Hotcode.CLI.fail(:usage, "--forward-only needs git")
      git -> match?({_, 0}, System.cmd(git, args, stderr_to_stdout: true))
    end
  end

  # What `mix.exs` changed is worked out first and asked about once. A no builds the patch without
  # it, which a new dependency then refuses.
  defp patch(remote, opts) do
    case patch_syncing(remote, opts) do
      {:ok, _, %{dependencies: dependencies}} = built ->
        asked = Keyword.get_values(opts, :add_app)

        if Enum.any?(dependencies, &sync?(&1, asked)) and not agreed?(dependencies, opts),
          do: patch(remote, opts, add: [], remove: false),
          else: built

      other ->
        if other == :no_changes, do: say_kept(remote)
        other
    end
  end

  defp sync?(%{status: :removes}, _asked), do: true
  defp sync?(%{status: :adds, app: app}, asked), do: app not in asked
  defp sync?(_dependency, _asked), do: false

  # A dependency new in `mix.exs` refuses the patch. Built again with it added: if that does not
  # ship either, its reason says more than "new".
  defp patch_syncing(remote, opts) do
    with {:error, {:dependencies, blocked}} = refused <-
           patch(remote, opts, add: [], remove: true) do
      case Hotcode.Dependencies.addable(blocked) do
        [] -> refused
        apps -> patch(remote, opts, add: apps, remove: true)
      end
    end
  end

  defp say_kept(remote), do: Hotcode.CLI.print_kept(Map.take(remote, ["kept_apps"]))

  defp patch(remote, opts, sync) do
    Hotcode.Patch.build(
      remote,
      Hotcode.CLI.compile_dirs(),
      Keyword.take(opts, [:version]) ++
        [
          allowed_prefixes: local_prefixes(),
          keep: Keyword.get_values(opts, :keep_dep),
          add: Keyword.get_values(opts, :add_app) ++ sync[:add],
          # inside an umbrella the siblings are not known, and would look removed
          remove: sync[:remove] and project_apps() != nil,
          own: own_apps(),
          project: project_apps(),
          elsewhere: declared_deps()
        ]
    )
  end

  # a dry run changes nothing, so it shows what a yes would do
  defp agreed?(dependencies, opts) do
    opts[:sync_deps] == true or opts[:dry_run] == true or ask(dependencies)
  end

  defp ask(dependencies) do
    Hotcode.CLI.say("mix.exs changed since the node's release:")

    for %{status: status} = d <- dependencies do
      case status do
        :adds ->
          Hotcode.CLI.say("  + #{d.app} #{d.to}, #{d.shipped} module(s)")

        :removes ->
          Hotcode.CLI.say("  - #{d.app} #{d.from}")

        s when s in [:gone, :other_env] ->
          Hotcode.CLI.say("  - #{Hotcode.Dependencies.describe(d)}")

        _ ->
          :ok
      end
    end

    Hotcode.CLI.agree?("Add (+) and remove (-) these on the node?")
  end

  # an umbrella's applications, else the project's one
  defp own_apps do
    apps =
      case Mix.Project.apps_paths() do
        nil -> [Mix.Project.config()[:app]]
        paths -> Map.keys(paths)
      end

    Enum.map(apps, &to_string/1)
  end

  # The project's applications and dependencies as mix.exs has them now: `_build` may still hold a
  # removed one. An application inside an umbrella (it sets `build_path`) does not know its
  # siblings, so there `_build` decides.
  defp project_apps do
    if Mix.Project.config()[:build_path] == nil,
      do: own_apps() ++ Enum.map(Mix.Project.deps_apps(), &to_string/1)
  end

  # every dependency `mix.exs` declares, for any environment
  defp declared_deps do
    configs =
      for {app, path} <- Mix.Project.apps_paths() || %{},
          do: Mix.Project.in_project(app, path, fn _ -> Mix.Project.config() end)

    for config <- [Mix.Project.config() | configs],
        dep <- config[:deps] || [],
        uniq: true,
        do: dep |> elem(0) |> to_string()
  end

  defp refuse_dependencies(blocked, reason) do
    lines = Enum.map_join(blocked, "\n", &("  " <> Hotcode.Dependencies.describe(&1)))

    Hotcode.CLI.fail(
      :refused,
      "hotcode: the dependencies cannot ship whole:\n#{lines}\n" <>
        "Cut a release, allow the missing prefixes, or leave an application out with " <>
        "--keep-dep APP, or add the new ones with --sync-deps. Check MIX_ENV matches the node's.",
      reason
    )
  end

  defp remote_manifest(nil, opts) do
    case Hotcode.Manifest.read(opts[:manifest]) do
      {:ok, m} ->
        warn_otp(m["otp"])
        {:ok, m}

      {:error, why} ->
        Hotcode.CLI.fail(:usage, why)
    end
  end

  defp remote_manifest(target, opts),
    do: target |> Hotcode.CLI.client(opts) |> Hotcode.Client.manifest()

  defp warn_otp(otp) do
    if otp && otp != System.otp_release(),
      do:
        Hotcode.CLI.say(
          "warning: the manifest is of OTP #{otp}, this build runs OTP #{System.otp_release()}: the node will refuse the patch (:otp_mismatch)"
        )
  end

  defp no_audience(nil),
    do: Hotcode.CLI.fail(:usage, "the manifest names no audience: pass --audience NAME")

  defp no_audience(_), do: Hotcode.CLI.fail(:refused, "the node has no :audience configured")
end
