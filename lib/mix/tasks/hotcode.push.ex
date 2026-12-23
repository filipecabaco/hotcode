defmodule Mix.Tasks.Hotcode.Push do
  @shortdoc "Uploads a signed patch envelope to a running node/cluster, or to a fleet"
  @moduledoc """
      mix hotcode.push patch.hcp TARGET [--key FILE] [--dry-run] [--local] [--cookie C] [--json]
        [--wait-for-old-code 60s]
      mix hotcode.push patch.hcp --targets FILE|- | --target URL ... | --targets-cmd CMD
        --key FILE [--max-parallel N] [--canary N] [--soak 5m] [--max-failures N]
        [--canary-match KEY=VALUE ...] [--group-by KEY] [--group-order V1,V2]
        [--health-url URL] [--health-timeout 30s]
        [--rollback-file F | --no-rollback] [--wait-for-old-code 60s] [--dry-run] [--json]

  `TARGET` is `https://host:4747` (needs `--key` to sign the request), a node
  name (`app@10.0.0.5`, cookie), or a platform target reached through a tunnel opened for the
  command: `k8s://NAMESPACE/KIND/NAME` (`kubectl port-forward`), `ssh://USER@HOST` (`ssh -L`),
  `cmd:COMMAND` (any forwarder of `{port}`), see `Hotcode.Target`. After a deploy, a `k8s://`
  target records the release in a ConfigMap (`--no-record` to skip), and before one it refuses
  while the workload is rolling out another image (`--during-rollout` to deploy anyway). Whatever
  the transport, the node decides by the signatures inside the envelope.

  A roll is refused (`:nodes_differ`, exit 4, nothing touched) when the nodes do not all run the
  same patched code: one missed an earlier patch. Let it catch up, or pass `--allow-uneven`.

  `--canary N` and/or `--canary-match KEY=VALUE` (repeatable; a key given twice matches either
  value) deploy only to the canaries of a release whose signed statement carries a rollout policy:
  the nodes whose metadata (`config :hotcode, metadata:`) matches, those with `config :hotcode,
  canary: true` first, then by name; N of them, or every matching node without `--canary`. The
  nodes then spread it themselves; follow it with
  `hotcode status --spread` or wait for it with `hotcode wait`. With `--canary N` alone the policy's
  `canary` selector picks the nodes. With neither flag the push rolls over every node.

  `--wait-for-old-code 60s` (1 s to 10 minutes): before refusing a deploy because a process still
  runs the old version of a module the patch replaces (`:lingering_old_code`), each node waits up
  to that long for it to end. See `Hotcode.Drain`.

  ## A fleet that is not an Erlang cluster

  With `--targets FILE` (one `https://host:4747 [key=value ...]` per line, the pairs being the
  node's metadata; `-` reads standard input), `--target URL[,key=value,...]` (repeatable) or
  `--targets-cmd CMD` (a shell command that prints the
  list, such as one that lists ECS tasks or Fly machines), the envelope goes to each node on its
  own (`scope: local`), see `Hotcode.Fleet`: every target is surveyed (status and dry run) first
  and the ones already on the release are skipped, then `--canary N` targets (default 1, here
  NOT the spread's canaries; with `--canary-match KEY=VALUE` the matching targets, all of them
  unless `--canary` is given) are deployed and checked, `--soak` passes, and the rest follow,
  `--max-parallel` at a time (default 1): with `--group-by KEY` group by group of the targets'
  metadata, in the order they first appear or `--group-order V1,V2` first. Each target is checked after its
  deploy: its status must list the release, and `--health-url` (where `{host}` is the target's
  host; a `health=URL` field in the file overrides it) must answer 2xx within
  `--health-timeout`. More than `--max-failures` failed targets (default 0; a canary failure
  always) halts the push and rolls back the targets it changed with a rollback signed by the same
  `--key`s, or `--rollback-file F` (pre-signed: needed when one key is below the threshold;
  checked before anything is deployed: a rollback of this release's version and audience that
  outlives `--soak`), or nothing with `--no-rollback`. `--dry-run` surveys only. One `--target`
  value is one target (no whitespace, control characters or `health=`); `--targets-cmd` runs
  without the
  signing key and cookie variables in its environment.

  The result (`--json`) lists every target with its `status`: `deployed`, `skipped`, `planned`,
  `failed`, `unknown` (the request timed out: may still finish, not rolled back),
  `not_started`, `rolled_back`, `rollback_failed`. Exit codes: 0 every target is on the release
  (or skipped); 3 or 4 nothing was changed anywhere (every failure unreachable, or refused); 5 a
  target failed after the push had changed something (read `targets` and `needs_attention`).

  `--cacert FILE` is the CA that signed the nodes' TLS certificates (or `HOTCODE_CACERT`).

  `--key` takes a file, or `env:NAME` to read the key from an environment variable.
  `--json` prints the result as one JSON line, the last line of stdout (human text goes to
  stderr). Exit codes: 0 ok,
  2 usage, 3 node unreachable, 4 refused (nothing changed), 5 the roll failed. See the
  CI guide.
  """
  use Mix.Task

  @switches [
    key: [:string, :keep],
    cookie: :string,
    cacert: :string,
    dry_run: :boolean,
    local: :boolean,
    canary: :integer,
    canary_match: [:string, :keep],
    wait_for_old_code: :string,
    targets: :string,
    target: [:string, :keep],
    targets_cmd: :string,
    max_parallel: :integer,
    soak: :string,
    max_failures: :integer,
    health_url: :string,
    health_timeout: :string,
    group_by: :string,
    group_order: :string,
    rollback_file: :string,
    rollback: :boolean,
    record: :boolean,
    during_rollout: :boolean,
    allow_uneven: :boolean
  ]

  @fleet_flags [
    :max_parallel,
    :soak,
    :max_failures,
    :health_url,
    :health_timeout,
    :group_by,
    :group_order,
    :rollback_file,
    :rollback
  ]

  @impl true
  def run(argv) do
    {opts, args} = Hotcode.CLI.parse(argv, @switches, [1, 2])
    fleet? = Enum.any?([:targets, :target, :targets_cmd], &Keyword.has_key?(opts, &1))

    case {args, fleet?} do
      {[file], true} ->
        fleet(read!(file), opts)

      {[file, target], false} ->
        no_fleet_flags!(opts)
        push(read!(file), target, opts)

      {[_, _], true} ->
        Hotcode.CLI.fail(:usage, "give either TARGET or --targets/--target/--targets-cmd")

      {[_], false} ->
        Hotcode.CLI.fail(:usage, "expected TARGET, or --targets/--target/--targets-cmd")
    end
  end

  defp read!(file) do
    case File.read(file) do
      {:ok, bin} -> bin
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot read #{file}: #{:file.format_error(r)}")
    end
  end

  defp no_fleet_flags!(opts) do
    if Enum.any?(@fleet_flags, &Keyword.has_key?(opts, &1)),
      do:
        Hotcode.CLI.fail(
          :usage,
          "--max-parallel, --soak, --max-failures, --health-url, --group-by, --group-order and the rollback flags go with --targets/--target"
        )
  end

  # --canary / --canary-match: only the canaries of a release that spreads itself
  @doc false
  def scope_opts(opts) do
    scope = scope(opts[:local], opts[:canary] || Keyword.has_key?(opts, :canary_match), opts)
    scope = with_wait(scope, Hotcode.CLI.wait_opt(opts))
    if opts[:allow_uneven], do: scope ++ [allow_uneven: true], else: scope
  end

  defp scope(local, canary, opts) do
    cond do
      local && canary ->
        Hotcode.CLI.fail(:usage, "--local and --canary/--canary-match exclude each other")

      local ->
        [scope: :local]

      canary ->
        [
          scope: :canary,
          canary: opts[:canary],
          canary_match: Hotcode.CLI.match_opt(opts, :canary_match)
        ]
        |> Enum.reject(fn {_, v} -> is_nil(v) end)

      true ->
        []
    end
  end

  defp with_wait(scope, nil), do: scope
  defp with_wait(scope, ms), do: scope ++ [wait_for_old_code: ms]

  @doc false
  def push(envelope, target, opts) do
    deploy_opts = scope_opts(opts)
    unless opts[:dry_run], do: Hotcode.CLI.platform_ready!(target, opts)
    client = Hotcode.CLI.client(target, opts)
    plan = plan!(client, envelope)

    if opts[:dry_run],
      do: Hotcode.CLI.ok(%{status: :planned, plan: plan}),
      else:
        deploy(client, envelope, plan, deploy_opts, fn ->
          Hotcode.CLI.record(target, client, opts)
        end)
  end

  defp plan!(client, envelope) do
    case Hotcode.Client.plan(client, envelope) do
      {:ok, plan} ->
        Hotcode.CLI.print_plan(plan)
        plan

      {:error, reason} ->
        Hotcode.CLI.fail_reason("plan refused", reason)
    end
  end

  defp deploy(client, envelope, plan, deploy_opts, record) do
    case Hotcode.Client.deploy(client, envelope, deploy_opts) do
      {:ok, result} ->
        Hotcode.CLI.say("deployed: #{Hotcode.CLI.show(result)}")
        Hotcode.CLI.print_kept(result)
        record.()
        Hotcode.CLI.ok(%{status: :deployed, plan: plan, result: result})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("deploy refused", reason)
    end
  end

  # -- fleet ---------------------------------------------------------------------------------

  @doc false
  def fleet(envelope, opts) do
    if opts[:local] || opts[:cookie],
      do:
        Hotcode.CLI.fail(
          :usage,
          "--local and --cookie do not apply to a fleet push (each target is deployed alone, over http(s))"
        )

    if opts[:group_order] && !opts[:group_by],
      do: Hotcode.CLI.fail(:usage, "--group-order goes with --group-by")

    targets = targets!(opts)
    keys = Hotcode.CLI.keys(opts)

    if keys == [],
      do: Hotcode.CLI.fail(:usage, "--key is required: it signs every request to every target")

    rollback = rollback_opt(opts, keys)
    check_rollback_file!(rollback, envelope, opts)
    counts!(opts)

    envelope
    |> Hotcode.Fleet.run(targets, run_opts(opts, keys, rollback))
    |> report()
  end

  defp rollback_opt(opts, keys) do
    cond do
      opts[:rollback_file] && opts[:rollback] == false ->
        Hotcode.CLI.fail(:usage, "--rollback-file and --no-rollback exclude each other")

      opts[:rollback_file] ->
        {:envelope, read!(opts[:rollback_file])}

      opts[:rollback] == false ->
        :none

      true ->
        {:keys, keys}
    end
  end

  # A pre-signed rollback is only used when the push halts, so a wrong one would be found out at
  # the worst moment (`rollback_failed`): it is checked before any target is deployed.
  defp check_rollback_file!({:envelope, rb}, envelope, opts) do
    with {:ok, release} <- Hotcode.Envelope.describe(envelope),
         {:ok, undo} <- Hotcode.Envelope.describe(rb),
         :ok <- rollback_type(undo),
         :ok <- rollback_target(undo, release),
         :ok <- rollback_expiry(undo, Hotcode.CLI.duration_opt(opts, :soak, 0)) do
      :ok
    else
      {:error, :unreadable_envelope} ->
        Hotcode.CLI.fail(:usage, "--rollback-file or the envelope is not a readable envelope")

      {:error, why} ->
        Hotcode.CLI.fail(:usage, "--rollback-file: " <> why)
    end
  end

  defp check_rollback_file!(_rollback, _envelope, _opts), do: :ok

  defp rollback_type(%{type: "rollback"}), do: :ok
  defp rollback_type(%{type: type}), do: {:error, "it is a #{inspect(type)}, not a rollback"}

  defp rollback_target(%{version: v, audience: a}, %{version: v, audience: a}), do: :ok

  defp rollback_target(undo, release),
    do:
      {:error,
       "it undoes #{inspect(undo.version)} for audience #{inspect(undo.audience)}, " <>
         "this push deploys #{inspect(release.version)} for #{inspect(release.audience)}"}

  defp rollback_expiry(%{expires_at: %DateTime{} = at}, soak_ms) do
    needed = DateTime.add(DateTime.utc_now(), soak_ms, :millisecond)

    if DateTime.compare(at, needed) == :gt,
      do: :ok,
      else: {:error, "it expires at #{DateTime.to_iso8601(at)}, before this push can finish"}
  end

  defp rollback_expiry(_undo, _soak_ms), do: {:error, "it has no expiry"}

  defp counts!(opts) do
    if (opts[:max_parallel] || 1) < 1, do: Hotcode.CLI.fail(:usage, "--max-parallel: 1 or more")
    if (opts[:max_failures] || 0) < 0, do: Hotcode.CLI.fail(:usage, "--max-failures: 0 or more")
    if (opts[:canary] || 0) < 0, do: Hotcode.CLI.fail(:usage, "--canary: 0 or more")
  end

  # `health` is the target-list field of a health URL, never a metadata key of a target
  defp group_by!("health"),
    do: Hotcode.CLI.fail(:usage, "--group-by: health= is not a metadata key of a target")

  defp group_by!(key), do: Hotcode.CLI.key_opt("--group-by", key)

  defp run_opts(opts, keys, rollback) do
    [
      max_parallel: opts[:max_parallel],
      canary: opts[:canary],
      canary_match: Hotcode.CLI.match_opt(opts, :canary_match),
      group_by: group_by!(opts[:group_by]),
      soak_ms: Hotcode.CLI.duration_opt(opts, :soak, 0),
      max_failures: opts[:max_failures],
      health_url: opts[:health_url],
      health_timeout_ms: Hotcode.CLI.duration_opt(opts, :health_timeout, 1_000),
      group_order: String.split(opts[:group_order] || "", ",", trim: true),
      rollback: rollback,
      dry_run: opts[:dry_run] || false,
      wait_for_old_code: Hotcode.CLI.wait_opt(opts),
      ctx: [key: hd(keys), cacertfile: opts[:cacert] || System.get_env("HOTCODE_CACERT")],
      log: log_fun()
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
  end

  defp report({:ok, report}) do
    Hotcode.CLI.say(summary(report))
    Hotcode.CLI.ok(report)
  end

  defp report({:error, :usage, %{message: why}}), do: Hotcode.CLI.fail(:usage, why)

  defp report({:error, kind, report}),
    do: Hotcode.CLI.fail(kind, "fleet push: " <> summary(report), report)

  # progress lines come from the per-target tasks too, which do not know about --json: decide here
  defp log_fun do
    device = if Hotcode.CLI.json?(), do: :stderr, else: :stdio
    fn line -> IO.puts(device, line) end
  end

  @doc false
  def summary(report) do
    counts =
      report.counts
      |> Enum.sort()
      |> Enum.map_join(", ", fn {status, n} -> "#{n} #{status}" end)

    halted = if report.halted, do: " (halted: #{inspect(report.halted)})", else: ""

    attention =
      if report.needs_attention == [],
        do: "",
        else: "; NEEDS ATTENTION: " <> Enum.join(report.needs_attention, ", ")

    "release #{report.release}: #{report.status}#{halted}: #{counts}#{attention}"
  end

  @doc false
  def targets!(opts) do
    lines =
      [
        opts[:targets] && from_file(opts[:targets]),
        opts[:targets_cmd] && from_cmd(opts[:targets_cmd], opts)
        | opts |> Keyword.get_values(:target) |> Enum.map(&one_target!/1)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    case Hotcode.Fleet.parse_targets(lines) do
      {:ok, []} -> Hotcode.CLI.fail(:usage, "the target list is empty")
      {:ok, targets} -> targets
      {:error, why} -> Hotcode.CLI.fail(:usage, "targets: " <> why)
    end
  end

  defp from_file("-") do
    case IO.read(:stdio, :eof) do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp from_file(path), do: read!(path)

  # One `--target` value is ONE target, `URL[,key=value,...]`: a value with whitespace or a
  # control character (a CI variable holding a newline) could otherwise add targets, and a
  # `health=` pair would set a health URL; both are refused. Returns the target's line.
  defp one_target!(value) do
    # `#` starts a comment in a target list: the line below would be cut at it
    if value =~ ~r/[\s[:cntrl:]#]/u,
      do:
        Hotcode.CLI.fail(
          :usage,
          "--target #{inspect(value)}: one URL[,key=value,...], no spaces or #"
        )

    line = value |> String.split(",") |> Enum.join(" ")

    if line |> String.split() |> Enum.any?(&String.starts_with?(&1, "health=")),
      do: Hotcode.CLI.fail(:usage, "--target #{inspect(value)}: health= goes in --targets FILE")

    case Hotcode.Fleet.parse_target(line) do
      {:ok, _} -> line
      {:error, why} -> Hotcode.CLI.fail(:usage, "--target #{inspect(value)}: #{why}")
    end
  end

  # The command (`aws`, `fly`, `jq`...) does not need the signing key or the cookie: they are
  # removed from its environment.
  defp from_cmd(cmd, opts) do
    case System.cmd("sh", ["-c", cmd], env: secret_env(opts)) do
      {out, 0} -> out
      {_, code} -> Hotcode.CLI.fail(:usage, "--targets-cmd exited with #{code}")
    end
  end

  @secret_vars ["HOTCODE_KEY", "HOTCODE_COOKIE", "RELEASE_COOKIE"]

  @doc false
  def secret_env(opts) do
    named =
      for value <- Keyword.get_values(opts, :key) ++ List.wrap(opts[:cookie]),
          "env:" <> var <- [value],
          do: var

    for var <- Enum.uniq(@secret_vars ++ named), do: {var, nil}
  end
end
