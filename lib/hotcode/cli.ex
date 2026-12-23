defmodule Hotcode.CLI do
  @moduledoc false
  # Shared plumbing for the mix tasks and the stand-alone `hotcode` command. Nothing in here
  # may call `Mix.*`: the stand-alone command runs without Mix.
  #
  # Exit codes (the contract CI relies on):
  #
  #   0  success (including "nothing to deploy")
  #   1  unexpected error
  #   2  usage: bad flags, missing key or file
  #   3  the node cannot be reached (network, cookie, epmd, TLS)
  #   4  the node refused: signatures, audience, expiry, replay, base, requires, policy, plan
  #   5  a roll started and failed (health check, load error, timeout): see the report;
  #      `wait`: the spread of the release halted
  #   6  `wait` only: the time ran out and the spread is still going (neither done nor halted)
  #
  # With `--json`, the result is one JSON line, the LAST line of stdout (the stand-alone command
  # prints nothing else; under Mix, dependency compile lines may precede it), and the human text
  # goes to stderr.

  @codes %{usage: 2, unreachable: 3, refused: 4, failed: 5, error: 1, pending: 6}

  @doc "Exit codes by failure kind."
  def codes, do: @codes

  @doc "Starts a command: remembers whether stdout belongs to a JSON result."
  def init(opts), do: Process.put(:hotcode_json, opts[:json] == true)

  def json?, do: Process.get(:hotcode_json, false)

  @doc "A line for the operator: stdout normally, stderr when stdout is reserved for JSON."
  def say(line), do: if(json?(), do: IO.puts(:stderr, line), else: IO.puts(line))

  @doc "Ends a command successfully; with `--json`, prints the result as the one JSON object."
  def ok(result \\ %{}) do
    if json?(), do: IO.puts(Hotcode.JSON.encode!(jsonable(Map.put(result, :ok, true))))
    :ok
  end

  @doc """
  Ends a command with a failure: says why on stderr, prints the JSON error with `--json`, and
  exits with the code of `kind` (see the table above).
  """
  def fail(kind, message, data \\ nil) do
    IO.puts(:stderr, message)

    if json?() do
      error = %{kind: kind, message: message, exit_code: Map.fetch!(@codes, kind)}
      error = if data == nil, do: error, else: Map.put(error, :detail, data)
      IO.puts(Hotcode.JSON.encode!(jsonable(%{ok: false, error: error})))
    end

    exit({:shutdown, Map.fetch!(@codes, kind)})
  end

  @doc "Which kind of failure a client error is."
  # a timeout, or a connection lost during a roll, means the outcome is unknown (the roll may still
  # be running): not "nothing happened"
  def classify({:request_failed, :timeout}), do: :failed
  def classify({:request_failed, {:connection_lost, _}}), do: :failed
  def classify({:request_failed, _}), do: :unreachable
  # a gateway in front of the node, not the node
  def classify({status, _}) when status in [502, 503, 504], do: :unreachable
  def classify({status, _}) when is_integer(status) and status >= 500, do: :error
  def classify({409, %{"failure" => %{"stage" => stage}}}) when stage != "plan", do: :failed
  def classify({status, _}) when is_integer(status), do: :refused
  def classify(%{stage: stage}) when stage in [:health, :deploy, :timeout], do: :failed
  def classify(%{"stage" => stage}) when stage in ["health", "deploy", "timeout"], do: :failed
  def classify(_), do: :refused

  @doc "Fails a command for a client error, with the exit code that says what happened."
  def fail_reason(what, reason),
    do: fail(classify(reason), "#{what}: #{show_failure(reason)}", reason)

  @doc "OptionParser that fails with the usage code instead of raising. `arity`: a count or a list."
  def parse(argv, switches, arity) do
    {opts, args} =
      try do
        OptionParser.parse!(argv, strict: [json: :boolean] ++ switches)
      rescue
        e in OptionParser.ParseError ->
          init(json: "--json" in argv)
          fail(:usage, Exception.message(e))
      end

    init(opts)

    if length(args) not in List.wrap(arity),
      do:
        fail(
          :usage,
          "expected #{Enum.join(List.wrap(arity), " or ")} argument(s), got #{length(args)}: #{inspect(args)}"
        )

    {opts, args}
  end

  @doc "A JSON-encodable copy of any term: tuples become lists, atoms strings, the rest `inspect`."
  def jsonable(%DateTime{} = d), do: DateTime.to_iso8601(d)

  def jsonable(%{} = m) when not is_struct(m),
    do: Map.new(m, fn {k, v} -> {key(k), jsonable(v)} end)

  def jsonable([_ | _] = l) when is_list(l) do
    if List.ascii_printable?(l), do: to_string(l), else: Enum.map(l, &jsonable/1)
  end

  def jsonable(l) when is_list(l), do: Enum.map(l, &jsonable/1)
  def jsonable(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.map(&jsonable/1)
  def jsonable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  def jsonable(v) when is_atom(v), do: key(v)
  def jsonable(v), do: inspect(v)

  defp key(k) when is_binary(k), do: k

  defp key(k) when is_atom(k),
    do:
      if(String.starts_with?(Atom.to_string(k), "Elixir."),
        do: inspect(k),
        else: Atom.to_string(k)
      )

  defp key(k), do: inspect(k)

  @doc """
  Private keys named with `--key` (repeatable). A name of the form `env:NAME` reads the key
  from that environment variable (a CI secret), so it never has to touch the disk.
  """
  def keys(opts) do
    opts
    |> Keyword.get_values(:key)
    |> Enum.map(&read_key/1)
  end

  defp read_key("env:" <> var), do: read_env_key(System.get_env(var), var)

  # the key itself where a file name belongs (`--key "$KEY"`): never echo it
  defp read_key("hotcode-ed25519-private" <> _),
    do: fail(:usage, "--key takes a file or env:NAME, not the key itself")

  defp read_key(path) do
    Hotcode.Trust.read_private_key!(path)
  rescue
    e in ArgumentError -> fail(:usage, Exception.message(e))
  end

  defp read_env_key(nil, var), do: fail(:usage, "--key env:#{var}: the variable is not set")
  defp read_env_key(text, var), do: read_key_text(text, "env:" <> var)

  @doc """
  The host part of OUR node name. It must be an address the target can reach back, so it is
  not the target's host (that only works when the target is on this machine): by default the
  local address the operating system would use to reach the target (on a Tailscale network, the
  tailnet address), `HOTCODE_CLI_HOST` to override.
  """
  def local_host(target_host, type) do
    cond do
      (override = System.get_env("HOTCODE_CLI_HOST")) not in [nil, ""] ->
        override

      type == :shortnames ->
        {:ok, name} = :inet.gethostname()
        List.to_string(name)

      true ->
        route_address(target_host) || target_host
    end
  end

  # asks the kernel which of our addresses routes to the target: a connected UDP socket sends nothing
  defp route_address(host) do
    with {:ok, sock} <- :gen_udp.open(0, [:inet]),
         {:ok, ip} <- :inet.getaddr(String.to_charlist(host), :inet),
         :ok <- :gen_udp.connect(sock, ip, 4369),
         {:ok, {local, _}} <- :inet.sockname(sock) do
      :gen_udp.close(sock)
      local |> :inet.ntoa() |> List.to_string()
    else
      _ -> nil
    end
  end

  defp read_key_text(text, origin) do
    # same shape as a key file; never echo the contents into an error or a CI log
    with [header, b64 | _] <- String.split(text, ~r/\r?\n/, trim: true),
         "hotcode-ed25519-private" <- String.trim(header),
         {:ok, key} <- Base.decode64(String.trim(b64)),
         32 <- byte_size(key) do
      key
    else
      _ -> fail(:usage, "#{origin} is not a valid hotcode private key")
    end
  end

  # `--cookie VALUE`, `--cookie env:NAME` (keeps it out of process listings) or HOTCODE_COOKIE
  defp cookie(opts) do
    case opts[:cookie] do
      "env:" <> var ->
        System.get_env(var) ||
          fail(:usage, "--cookie env:#{var}: the variable is not set")

      value when is_binary(value) ->
        value

      nil ->
        System.get_env("HOTCODE_COOKIE")
    end
  end

  def client(target, opts) do
    cond do
      resolved = resolve_target(target) ->
        http_client(tunnel(target, resolved), keys(opts), opts)

      String.starts_with?(target, "http") ->
        http_client(target, keys(opts), opts)

      true ->
        node_client(target, opts)
    end
  end

  defp resolve_target(target) do
    Hotcode.Target.resolve(target)
  rescue
    e in ArgumentError -> fail(:usage, Exception.message(e))
  end

  # A platform target (`k8s://`, `ssh://`, `cmd:`, or one from config) is reached through a
  # tunnel opened once per command (`deploy` builds against a node, then pushes to it) that
  # dies with this VM. A tunnel that cannot open is unreachable, in the tool's own words.
  defp tunnel(target, resolved) do
    Process.get({__MODULE__, :tunnel, target}) ||
      try do
        {url, _handle} = Hotcode.Target.open(resolved)
        Process.put({__MODULE__, :tunnel, target}, url)
        url
      rescue
        e in RuntimeError -> fail(:unreachable, Exception.message(e))
      end
  end

  @doc """
  Before a deploy through a platform target: refused while the platform is replacing the nodes with
  another image (`c:Hotcode.Target.ready/1`), unless `--during-rollout`. When the platform does not
  say (no permission to read the workload), only a warning.
  """
  def platform_ready!(target, opts) do
    with nil <- opts[:during_rollout],
         resolved when resolved != nil <- resolve_target(target) do
      case Hotcode.Target.ready(resolved) do
        :ok ->
          :ok

        {:unknown, why} ->
          IO.puts(:stderr, "warning: could not tell whether #{target} is rolling out: #{why}")

        {:error, why} ->
          fail(
            :refused,
            "deploy refused: #{target} is rolling out another image (#{why}). Deploy once it is " <>
              "done, or pass --during-rollout",
            %{reason: :rollout_in_progress, detail: why}
          )
      end
    end

    :ok
  end

  @doc """
  The nodes of a cluster status that lack a patch another node runs:
  `[{node, missing_versions | :no_answer}]`. By name: what a node hot-deployed, plus the releases
  its image contains.
  """
  def behind(status) do
    nodes = Map.get(status, "nodes", status)

    all = for {_, st} <- nodes, v <- field(st, :history), uniq: true, do: v

    for {node, st} <- nodes,
        missing = missing(st, all),
        missing != [],
        do: {to_string(node), missing}
  end

  defp missing(st, all) do
    if answered?(st), do: all -- (field(st, :history) ++ field(st, :releases)), else: :no_answer
  end

  defp answered?(%{} = st), do: is_map_key(st, :history) or is_map_key(st, "history")
  defp answered?(_), do: false

  # HTTP answers with string keys, distribution with atoms
  defp field(%{} = st, key), do: Map.get(st, key) || Map.get(st, Atom.to_string(key)) || []
  defp field(_, _key), do: []

  @doc """
  After a deploy or a rollback through a platform target, let the platform record the release
  the node now runs (`Hotcode.Target`: the `k8s://` adapter writes a ConfigMap). Nothing for
  URLs and node names, and nothing with `--no-record`. A failure only warns: the deploy or the
  rollback already happened.
  """
  def record(target, client, opts) do
    with true <- Keyword.get(opts, :record, true),
         resolved when resolved != nil <- resolve_target(target),
         {:ok, version} <- running_version(client) do
      case Hotcode.Target.record(resolved, version) do
        :recorded ->
          say("recorded release #{version || "release"} on #{target}")

        :ok ->
          :ok

        {:error, out} ->
          IO.puts(:stderr, "warning: could not record the release on #{target}: #{inspect(out)}")
      end
    end

    :ok
  end

  # what the node behind the tunnel runs now (nil: the release it booted)
  defp running_version(client) do
    case Hotcode.Client.status(client, scope: :local) do
      {:ok, %{"nodes" => nodes}} when is_map(nodes) and map_size(nodes) > 0 ->
        status = nodes |> Map.values() |> hd()
        {:ok, Map.get(status, "version") || Map.get(status, :version)}

      _ ->
        IO.puts(:stderr, "warning: could not read the release to record it")
        :error
    end
  end

  defp http_client(target, [key | _], opts) do
    Hotcode.Client.new(target,
      key: key,
      cacertfile: opts[:cacert] || System.get_env("HOTCODE_CACERT")
    )
  end

  defp http_client(_target, [], _opts) do
    fail(
      :usage,
      "an http target needs --key (a private key file) to authenticate the request"
    )
  end

  defp node_client(target, opts) do
    unless String.contains?(target, "@"),
      do: fail(:usage, "#{target} is neither an http(s) URL nor a node name (name@host)")

    node = node_name(target)
    [_, host] = String.split(target, "@")
    type = if String.contains?(host, "."), do: :longnames, else: :shortnames
    # `deploy` builds a client and then pushes with another one: start distribution once
    unless Node.alive?(), do: start_distribution(host, type)
    if cookie = cookie(opts), do: Node.set_cookie(cookie_atom(cookie))

    Node.connect(node) ||
      fail(:unreachable, "cannot connect to #{target} (cookie? epmd? firewall?)")

    Hotcode.Client.new(node)
  end

  # Distribution addresses a node by an atom, so the operator's `name@host` becomes one: a
  # command-line argument of a short-lived CLI run, one atom per run.
  # sobelow_skip ["DOS.StringToAtom"]
  defp node_name(target), do: String.to_atom(target)

  # `Node.set_cookie/1` takes an atom: the operator's own cookie (flag, env), one per run.
  # sobelow_skip ["DOS.StringToAtom"]
  defp cookie_atom(cookie), do: String.to_atom(cookie)

  # `epmd` is the executable found on PATH, run with a fixed argument; our node name is built
  # from a random integer and the local address (`local_host/2`), one atom per run.
  # sobelow_skip ["CI.System", "DOS.BinToAtom"]
  defp start_distribution(host, type) do
    # a fresh runner or container has no epmd, and a name needs one
    if epmd = System.find_executable("epmd"), do: System.cmd(epmd, ["-daemon"])

    case Node.start(
           :"hotcode_cli_#{System.unique_integer([:positive])}@#{local_host(host, type)}",
           type
         ) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        fail(:unreachable, "cannot start distribution: #{inspect(reason)} (epmd running?)")
    end
  end

  # The application names are the directories `mix compile` wrote under our own build path,
  # not external input.
  # sobelow_skip ["DOS.StringToAtom"]
  def compile_dirs do
    build_path = Mix.Project.build_path()

    for path <- Path.wildcard(Path.join(build_path, "lib/*/ebin")) do
      {path |> Path.dirname() |> Path.basename() |> String.to_atom(), path}
    end ++ [{:consolidated, consolidation_path(build_path)}]
  end

  # Where `mix compile` writes consolidated protocols: `_build/ENV/lib/APP/consolidated` on
  # current Elixir, `_build/ENV/consolidated` on old ones. Reading the wrong one ships the
  # UNconsolidated protocol beams of every allowed dependency, which then replace the
  # consolidated ones the node runs.
  defp consolidation_path(build_path) do
    if function_exported?(Mix.Project, :consolidation_path, 0),
      do: Mix.Project.consolidation_path(),
      else: Path.join(build_path, "consolidated")
  end

  def show(term), do: inspect(term, pretty: true, limit: 15, printable_limit: 80)

  @doc "Why something was refused, in full: a cut-off reason hides the one line that matters."
  def show_failure(term),
    do: inspect(term, pretty: not json?(), limit: 50, printable_limit: 4096)

  @doc "Asks a yes/no question on the terminal; never in `--json` mode, never without a terminal."
  def confirm?(question) do
    if json?(), do: false, else: yes?(IO.gets("#{question} [Yn] "))
  end

  @doc "As `confirm?/1`, but the default is no and a script without a terminal never waits for an answer."
  def agree?(question) do
    if json?() or not terminal?(),
      do: false,
      else: typed_yes?(IO.gets("#{question} [y/N] "))
  end

  defp typed_yes?(answer),
    do: is_binary(answer) and String.downcase(String.trim(answer)) in ["y", "yes"]

  # OTP before 28 has no `:stdin`, and a device that says neither is asked
  defp terminal? do
    case :io.getopts() do
      opts when is_list(opts) ->
        Keyword.get(opts, :stdin, Keyword.get(opts, :terminal, true))

      _ ->
        true
    end
  end

  defp yes?(:eof), do: false
  defp yes?({:error, _}), do: false
  defp yes?(answer), do: String.downcase(String.trim(answer)) in ["", "y", "yes"]

  @doc "What an envelope authorizes, for a human (`hotcode.sign`, `hotcode.describe`)."
  def show_info(info) do
    # Everything printed here comes from the envelope, and a co-signer decides by reading it:
    # a terminal escape in a field ("erase the FORCE line") must not be able to hide anything.
    s = &safe/1
    list = fn l -> l |> List.wrap() |> Enum.map_join(", ", s) end

    say("")
    say("  type:        #{s.(info.type)}")
    say("  audience:    #{s.(info.audience)}")
    say("  version:     #{s.(info.version)}")
    say("  issued:      #{s.(info.issued_at)}")
    say("  expires:     #{s.(info.expires_at)}")
    show_overrides(info, list)
    show_spread(info, s)

    for {app, vsn} <- Map.get(info, :versions, []),
        do: say("  app version: #{s.(app)} #{s.(vsn)}")

    show_contents(info, s)
    say("  signatures:  #{info.signatures} so far")
    say("")
  end

  # what the signers accept beyond loading the code: force, restarts, majors, requirements
  defp show_overrides(info, list) do
    if info.force, do: say("  FORCE:       overrides the analyzer's safety blocks")

    if info.restart_apps != [],
      do: say("  RESTARTS:    #{list.(info.restart_apps)} (in place)")

    if info.add_apps != [],
      do: say("  ADDS:        application #{list.(info.add_apps)}")

    if info.remove_apps != [],
      do: say("  REMOVES:     application #{list.(info.remove_apps)}")

    if info.accept_major != [],
      do: say("  ACCEPTS:     breaking version changes of #{list.(info.accept_major)}")

    if info.requires != [],
      do: say("  REQUIRES:    release #{list.(info.requires)} live on every node")
  end

  # the deadman and rollout policies, and what a resume or a promote applies to
  defp show_spread(info, s) do
    if policy = Map.get(info, :auto_rollback), do: say("  " <> auto_rollback_line(policy))

    for line <- Hotcode.Spread.Policy.describe(Map.get(info, :rollout)),
        do: say("  " <> safe(line))

    show_spread_statement(info.type, info, s)
  end

  defp show_spread_statement("resume", info, s) do
    say(
      "  RESUMES:     the HALTED spread of release #{s.(info.version)} (statement #{s.(info[:release_seq])}): failed nodes are retried once"
    )
  end

  defp show_spread_statement("promote", info, s) do
    say(
      "  PROMOTES:    the canaries of release #{s.(info.version)} (statement #{s.(info[:release_seq])}) may start the spread"
    )
  end

  defp show_spread_statement(_type, _info, _s), do: :ok

  defp show_contents(info, s) do
    if not info.patch_matches_statement and info.type == "deploy",
      do: say("  WARNING:     the patch does not match the statement")

    for m <- Map.get(info, :replaces, []), do: say("  replaces:    #{s.(m)}")
    for m <- Map.get(info, :removes, []), do: say("  removes:     #{s.(m)}")
    if info[:otp], do: say("  built with:  OTP #{s.(info.otp)} / Elixir #{s.(info.elixir)}")
    if info[:bundle_sha256], do: say("  patch sha256: #{s.(info.bundle_sha256)}")
  end

  @doc """
  The line a co-signer reads for a signed deadman policy (`"auto_rollback"` in the statement).
  Whatever the envelope holds is shown as text; the node rejects a malformed one.
  """
  def auto_rollback_line(%{after_ms: ms} = policy) do
    after_text =
      if is_integer(ms) and rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s", else: "#{safe(ms)} ms"

    attempts =
      case policy[:attempts] do
        nil -> ""
        n -> " (or after #{safe(n)} failed catch-up attempts)"
      end

    "AUTO-ROLLBACK: undone cluster-wide if a reachable node has not progressed after " <>
      after_text <> attempts
  end

  @auto_rollback_floor_ms 10_000
  @auto_rollback_ceiling_ms 86_400_000

  @doc """
  The deadman policy asked for with `--auto-rollback-after DURATION` (`90s`, `2m`; from 10 s to
  24 h) and `--auto-rollback-attempts N` (1..100, only with `--auto-rollback-after`): `nil`
  or `[after_ms:, attempts:]` for `Hotcode.Envelope.build/2`. Anything else fails with the usage
  code.
  """
  def auto_rollback_opt(opts) do
    case {opts[:auto_rollback_after], opts[:auto_rollback_attempts]} do
      {nil, nil} ->
        nil

      {nil, _} ->
        fail(:usage, "--auto-rollback-attempts needs --auto-rollback-after")

      {text, attempts} ->
        ms = duration!("--auto-rollback-after", text)
        [after_ms: ms, attempts: attempts!(attempts)]
    end
  end

  defp attempts!(nil), do: nil
  defp attempts!(n) when is_integer(n) and n in 1..100, do: n
  defp attempts!(_), do: fail(:usage, "--auto-rollback-attempts: from 1 to 100")

  @doc ~S|`"90s"` / `"2m"` -> `{:ok, ms}`, within 10 s .. 24 h; `{:error, why}` otherwise.|
  def parse_duration(text, floor_ms \\ @auto_rollback_floor_ms) when is_binary(text) do
    case Regex.run(~r/\A(\d{1,6})(s|m)\z/, String.trim(text)) do
      [_, n, unit] ->
        within_bounds(String.to_integer(n) * unit_ms(unit), floor_ms)

      nil ->
        {:error, "a whole number of seconds or minutes, like 120s or 5m (got #{inspect(text)})"}
    end
  end

  defp unit_ms("m"), do: 60_000
  defp unit_ms(_), do: 1_000

  defp within_bounds(ms, floor_ms) when ms < floor_ms,
    do: {:error, "at least #{div(floor_ms, 1000)}s"}

  defp within_bounds(ms, _floor_ms) when ms > @auto_rollback_ceiling_ms,
    do: {:error, "at most 24h (1440m)"}

  defp within_bounds(ms, _floor_ms), do: {:ok, ms}

  @doc """
  `--wait-for-old-code DURATION` (`30s`, `2m`; from 1 s to 10 minutes) as milliseconds, or `nil`.
  See `Hotcode.Drain`.
  """
  def wait_opt(opts), do: wait_ms(opts[:wait_for_old_code])

  defp wait_ms(nil), do: nil

  defp wait_ms(text) do
    case parse_duration(text, 1_000) do
      {:ok, ms} when ms <= 600_000 -> ms
      {:ok, _} -> fail(:usage, "--wait-for-old-code: at most 10m")
      {:error, msg} -> fail(:usage, "--wait-for-old-code: " <> msg)
    end
  end

  @doc "A duration flag (`90s`, `2m`) as milliseconds, at least `floor_ms`; `nil` when absent."
  def duration_opt(opts, key, floor_ms) do
    case opts[key] do
      nil -> nil
      text -> duration!("--#{String.replace(to_string(key), "_", "-")}", text, floor_ms)
    end
  end

  @rollout_flags [
    :rollout_canary,
    :rollout_canary_match,
    :rollout_min_canaries,
    :rollout_soak,
    :rollout_deadline,
    :rollout_success,
    :rollout_fanout,
    :rollout_push_after,
    :rollout_max_unavailable,
    :rollout_group_by,
    :rollout_order,
    :rollout_halt_failures,
    :require_promote
  ]

  @doc "The OptionParser switches of the signed rollout policy (`mix hotcode.build`, `deploy`)."
  def rollout_switches,
    do: [
      rollout_canary: :integer,
      rollout_canary_match: [:string, :keep],
      rollout_min_canaries: :integer,
      rollout_soak: :string,
      rollout_deadline: :string,
      rollout_success: :string,
      rollout_fanout: :integer,
      rollout_push_after: :integer,
      rollout_max_unavailable: :string,
      rollout_group_by: :string,
      rollout_order: :string,
      rollout_halt_failures: :string,
      require_promote: :boolean
    ]

  @doc """
  The rollout policy asked for with the `--rollout-*` flags (see `Hotcode.Spread.Policy`): `nil`
  when none is given, else options for `Hotcode.Envelope.build/2`. `--rollout-soak` is required
  with any of them; `--rollout-success` defaults to 1.0 (every sample healthy). Anything invalid
  fails with the usage code. `ttl_ms` is the envelope's life: a policy whose canary deadline does
  not fit in it could never spread, so that is a usage error too.
  """
  def rollout_opt(opts, ttl_ms \\ nil) do
    if Enum.any?(@rollout_flags, &Keyword.has_key?(opts, &1)) do
      soak = soak!(opts[:rollout_soak])
      policy = rollout_policy(opts, soak)
      valid_policy!(policy)
      outlasts_deadline!(ttl_ms, policy[:deadline_ms] || 2 * soak)
      policy
    end
  end

  defp soak!(nil), do: fail(:usage, "--rollout-soak is required with the other --rollout-* flags")
  defp soak!(text), do: duration!("--rollout-soak", text)

  defp rollout_policy(opts, soak) do
    [
      canary: canary!(opts[:rollout_canary]),
      canary_match: match_opt(opts, :rollout_canary_match),
      min_canaries: opts[:rollout_min_canaries],
      soak_ms: soak,
      deadline_ms:
        opts[:rollout_deadline] && duration!("--rollout-deadline", opts[:rollout_deadline]),
      success: success!(opts[:rollout_success]),
      require_promote: if(opts[:require_promote], do: true),
      fanout: opts[:rollout_fanout],
      push_after_attempts: opts[:rollout_push_after],
      max_unavailable_pct: pct!(opts[:rollout_max_unavailable]),
      group_by: key_opt("--rollout-group-by", opts[:rollout_group_by]),
      order: order!(opts[:rollout_order]),
      halt_failures: halt!(opts[:rollout_halt_failures])
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
  end

  defp valid_policy!(policy) do
    Hotcode.Spread.Policy.field(policy)
  rescue
    ArgumentError ->
      fail(:usage, "the --rollout-* flags do not make a valid policy: #{inspect(policy)}")
  end

  defp outlasts_deadline!(ttl_ms, deadline) do
    if ttl_ms && ttl_ms <= deadline,
      do:
        fail(
          :usage,
          "--ttl-minutes must outlast the canary deadline (#{div(deadline, 1000)} s): an envelope " <>
            "that expires before it can be promoted can never spread"
        )
  end

  defp duration!(flag, text, floor_ms \\ @auto_rollback_floor_ms) do
    case parse_duration(text, floor_ms) do
      {:ok, ms} -> ms
      {:error, msg} -> fail(:usage, "#{flag}: " <> msg)
    end
  end

  defp canary!(nil), do: nil
  defp canary!(n) when n >= 1, do: n
  defp canary!(_n), do: fail(:usage, "--rollout-canary: a count, 1 or more")

  @doc """
  A metadata key given to a flag (`--rollout-group-by`, `--group-by`): `nil` when the flag is
  absent. A key of 1 to 64 bytes without `[` or `]` (`Hotcode.Spread.Policy.key?/1`); anything
  else fails with the usage code.
  """
  def key_opt(_flag, nil), do: nil

  def key_opt(flag, text) do
    if Hotcode.Spread.Policy.key?(text),
      do: text,
      else: fail(:usage, "#{flag}: a metadata key of 1 to 64 bytes, without [ or ]")
  end

  @doc """
  The metadata selector given with a repeatable `key=value` flag (`--canary-match`,
  `--rollout-canary-match`): `%{key => [value]}`, a key given more than once matching any of its
  values, or `nil` when the flag is absent. A malformed pair fails with the usage code.
  """
  def match_opt(opts, flag) do
    case Keyword.get_values(opts, flag) do
      [] ->
        nil

      pairs ->
        match =
          pairs
          |> Enum.map(&match_pair!(&1, flag))
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Map.new(fn {k, vs} -> {k, Enum.uniq(vs)} end)

        if Hotcode.Spread.Policy.selector?(match),
          do: match,
          else: fail(:usage, "--#{flag_name(flag)}: at most 16 keys and 50 values per key")
    end
  end

  defp flag_name(flag), do: flag |> to_string() |> String.replace("_", "-")

  defp match_pair!(text, flag) do
    case Hotcode.Fleet.parse_pair(text) do
      {:ok, k, v} ->
        {k, v}

      :error ->
        fail(
          :usage,
          "--#{flag_name(flag)} #{inspect(text)}: expected key=value (1 to 64 bytes each, " <>
            "the key without [ or ])"
        )
    end
  end

  defp success!(nil), do: 1.0

  defp success!(text) do
    case Float.parse(text) do
      {x, ""} when x > 0 and x <= 1 -> x
      _ -> fail(:usage, "--rollout-success: a number above 0 and at most 1, like 0.99")
    end
  end

  defp pct!(nil), do: nil

  defp pct!(text) do
    case Integer.parse(String.trim_trailing(text, "%")) do
      {n, ""} when n in 1..100 -> n
      _ -> fail(:usage, "--rollout-max-unavailable: a percentage from 1% to 100%")
    end
  end

  defp order!(nil), do: nil
  defp order!(o) when o in ["group_by_group", "any"], do: o
  defp order!(_), do: fail(:usage, "--rollout-order: group_by_group or any")

  defp halt!(nil), do: nil

  defp halt!(text) do
    cond do
      text =~ ~r/\A\d{1,3}%\z/ -> text
      match?({n, ""} when n >= 1, Integer.parse(text)) -> elem(Integer.parse(text), 0)
      true -> fail(:usage, "--rollout-halt-failures: a count (3) or a percentage (5%)")
    end
  end

  # printable text: control characters (terminal escapes, carriage returns) are shown as
  # \u{..} instead of being sent to the terminal
  @doc false
  def safe(term) do
    text = if is_binary(term), do: term, else: to_string_safely(term)

    Regex.replace(~r/[\x00-\x1f\x7f]|[\x{80}-\x{9f}]/u, text, fn c ->
      "\\u{" <> Integer.to_string(hd(String.to_charlist(c)), 16) <> "}"
    end)
  end

  defp to_string_safely(term) do
    to_string(term)
  rescue
    _ -> inspect(term)
  end

  def print_summary(s) do
    say(
      "patch #{s.version}: #{length(s.changed)} changed, #{length(s.new)} new, #{length(s.removed)} removed (#{s.bytes} bytes)"
    )

    for b <- Map.get(s, :bumps, []),
        do: say("  dependency #{b.app} #{b.from} -> #{b.to} (#{b.kind})")

    for d <- Map.get(s, :dependencies, []),
        do: say("  #{Hotcode.Dependencies.describe(d)}")

    for m <- s.changed ++ s.new, do: say("  ~ #{m}")
    for m <- s.removed, do: say("  - #{m}")

    if s[:skipped] not in [nil, []] do
      say(
        "  not shipped: #{length(s.skipped)} module(s) differ but are outside the node's allowed_prefixes " <>
          "(often a dependency built in another directory): #{Enum.join(Enum.take(s.skipped, 4), ", ")}" <>
          if(length(s.skipped) > 4, do: ", ...", else: "")
      )
    end
  end

  @doc "Says which dependencies a node (or each node of a roll) was asked to remove and kept."
  def print_kept(result) do
    for {app, why} <- result |> kept_apps() |> Enum.uniq() |> Enum.sort(),
        do: say("  - #{safe(app)} kept: #{safe(why)}")

    :ok
  end

  defp kept_apps(%_{}), do: []

  defp kept_apps(%{} = map) do
    Enum.flat_map(map, fn {key, value} ->
      if key in [:kept_apps, "kept_apps"] and is_map(value),
        do: Map.to_list(value),
        else: kept_apps(value)
    end)
  end

  defp kept_apps(list) when is_list(list), do: Enum.flat_map(list, &kept_apps/1)
  defp kept_apps(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> kept_apps()
  defp kept_apps(_other), do: []

  def print_plan(plan) do
    get = fn m, k -> Map.get(m, k) || Map.get(m, Atom.to_string(k)) end
    say("#{get.(plan, :processes)} process(es) will be suspended and migrated")

    for f <- get.(plan, :findings) || [],
        do: say("  [#{get.(f, :severity)}] #{get.(f, :message)}")
  end
end
