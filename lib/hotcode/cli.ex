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
  #   5  a roll started and failed (health check, load error, timeout): see the report
  #
  # With `--json`, the result is one JSON line, the LAST line of stdout (the stand-alone command
  # prints nothing else; under Mix, dependency compile lines may precede it), and the human text
  # goes to stderr.

  @codes %{usage: 2, unreachable: 3, refused: 4, failed: 5, error: 1}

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
  # a timeout means the outcome is unknown (a roll may still be running): not "nothing happened"
  def classify({:request_failed, :timeout}), do: :failed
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

  @doc "OptionParser that fails with the usage code instead of raising."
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

    if length(args) != arity,
      do: fail(:usage, "expected #{arity} argument(s), got #{length(args)}: #{inspect(args)}")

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
    |> Enum.map(fn
      "env:" <> var ->
        case System.get_env(var) do
          nil -> fail(:usage, "--key env:#{var}: the variable is not set")
          text -> read_key_text(text, "env:" <> var)
        end

      "hotcode-ed25519-private" <> _ ->
        # the key itself where a file name belongs (`--key "$KEY"`): never echo it
        fail(:usage, "--key takes a file or env:NAME, not the key itself")

      path ->
        try do
          Hotcode.Trust.read_private_key!(path)
        rescue
          e in ArgumentError -> fail(:usage, Exception.message(e))
        end
    end)
  end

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
    if String.starts_with?(target, "http") do
      case keys(opts) do
        [key | _] ->
          Hotcode.Client.new(target,
            key: key,
            cacertfile: opts[:cacert] || System.get_env("HOTCODE_CACERT")
          )

        [] ->
          fail(
            :usage,
            "an http target needs --key (a private key file) to authenticate the request"
          )
      end
    else
      unless String.contains?(target, "@"),
        do: fail(:usage, "#{target} is neither an http(s) URL nor a node name (name@host)")

      node = String.to_atom(target)
      [_, host] = String.split(target, "@")
      type = if String.contains?(host, "."), do: :longnames, else: :shortnames
      # `deploy` builds a client and then pushes with another one: start distribution once
      unless Node.alive?() do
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

      if cookie = cookie(opts), do: Node.set_cookie(String.to_atom(cookie))

      Node.connect(node) ||
        fail(:unreachable, "cannot connect to #{target} (cookie? epmd? firewall?)")

      Hotcode.Client.new(node)
    end
  end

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
    if json?() do
      false
    else
      case IO.gets("#{question} [Yn] ") do
        :eof -> false
        {:error, _} -> false
        answer -> String.downcase(String.trim(answer)) in ["", "y", "yes"]
      end
    end
  end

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
    if info.force, do: say("  FORCE:       overrides the analyzer's safety blocks")

    if info.restart_apps != [],
      do: say("  RESTARTS:    #{list.(info.restart_apps)} (in place)")

    if info.accept_major != [],
      do: say("  ACCEPTS:     breaking version changes of #{list.(info.accept_major)}")

    if info.requires != [],
      do: say("  REQUIRES:    release #{list.(info.requires)} live on every node")

    if policy = Map.get(info, :auto_rollback), do: say("  " <> auto_rollback_line(policy))

    for {app, vsn} <- Map.get(info, :versions, []),
        do: say("  app version: #{s.(app)} #{s.(vsn)}")

    if not info.patch_matches_statement and info.type == "deploy",
      do: say("  WARNING:     the patch does not match the statement")

    for m <- Map.get(info, :replaces, []), do: say("  replaces:    #{s.(m)}")
    for m <- Map.get(info, :removes, []), do: say("  removes:     #{s.(m)}")
    if info[:otp], do: say("  built with:  OTP #{s.(info.otp)} / Elixir #{s.(info.elixir)}")
    if info[:bundle_sha256], do: say("  patch sha256: #{s.(info.bundle_sha256)}")
    say("  signatures:  #{info.signatures} so far")
    say("")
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
        ms =
          case parse_duration(text) do
            {:ok, ms} -> ms
            {:error, msg} -> fail(:usage, "--auto-rollback-after: " <> msg)
          end

        if attempts != nil and not (is_integer(attempts) and attempts in 1..100),
          do: fail(:usage, "--auto-rollback-attempts: from 1 to 100")

        [after_ms: ms, attempts: attempts]
    end
  end

  @doc "`\"90s\"` / `\"2m\"` -> `{:ok, ms}`, within 10 s .. 24 h; `{:error, why}` otherwise."
  def parse_duration(text) when is_binary(text) do
    case Regex.run(~r/\A(\d{1,6})(s|m)\z/, String.trim(text)) do
      [_, n, unit] ->
        ms = String.to_integer(n) * if(unit == "m", do: 60_000, else: 1_000)

        cond do
          ms < @auto_rollback_floor_ms -> {:error, "at least 10s"}
          ms > @auto_rollback_ceiling_ms -> {:error, "at most 24h (1440m)"}
          true -> {:ok, ms}
        end

      nil ->
        {:error, "a whole number of seconds or minutes, like 120s or 5m (got #{inspect(text)})"}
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

  def print_plan(plan) do
    get = fn m, k -> Map.get(m, k) || Map.get(m, Atom.to_string(k)) end
    say("#{get.(plan, :processes)} process(es) will be suspended and migrated")

    for f <- get.(plan, :findings) || [],
        do: say("  [#{get.(f, :severity)}] #{get.(f, :message)}")
  end
end
