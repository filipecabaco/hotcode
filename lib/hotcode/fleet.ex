defmodule Hotcode.Fleet do
  @moduledoc """
  Pushes one signed envelope to many nodes that are NOT an Erlang cluster: independent releases
  behind a load balancer, ECS tasks, Fly machines, boxes reached through a tunnel. Each node is
  deployed on its own (`scope: :local`) and verifies the envelope itself, exactly as for a single
  `hotcode push`; this module only decides the order, how many at once, and when to stop.

  `hotcode push patch.hcp --targets FILE` (or `--target URL`, `--targets-cmd CMD`) runs it:

    1. **survey**: every target is asked its status and a dry run (`/plan`), at most
       `max_parallel` at a time. A target whose history already holds the release is `skipped`
       (so running the same command again resumes where it stopped). A target that refuses the
       plan or cannot be reached counts as a failure: more than `max_failures` and nothing is
       deployed anywhere.
    2. **canaries**: the first `canary` targets (default 1) are deployed, or with `canary_match`
       the targets whose metadata matches (all of them, or the first `canary` when it is given),
       then checked: the node's
       own status must list the release and be accepting, and the health URL (if any) must
       answer 2xx within `health_timeout_ms`. Then `soak_ms` passes and the canaries are checked
       again. Any canary failure halts the push, whatever `max_failures` says.
    3. **the rest**, at most `max_parallel` at a time; with `group_by` (a metadata key) group by
       group (the order of first appearance, or `group_order`), a group finished before the next
       starts. Each target is
       checked as the canaries were. When the failures exceed `max_failures`, no new target is
       started.
    4. **on a halt**, every target this run changed is rolled back, newest first, with a signed
       rollback (`Hotcode.Envelope.build_rollback/1` signed by the same keys, or a pre-signed
       one): the node verifies it like any rollback. A target whose deploy timed out is NOT
       rolled back blindly (it may still finish): it is reported as `unknown`.

  A failure that the node handled itself (its own health check, a load error) has already been
  undone on that node by its own roll.

  Every per-node call goes through a transport (`Hotcode.Fleet.Transport`); the default,
  `Hotcode.Fleet.HTTP`, uses `Hotcode.Client`. Tests swap it for a simulated fleet.
  """

  alias Hotcode.Fleet.Target

  defmodule Target do
    @moduledoc "One node of a fleet: its URL, free-form metadata, an optional health URL."
    @enforce_keys [:url]
    defstruct [:url, metadata: %{}, health: nil]

    @type t :: %__MODULE__{
            url: String.t(),
            metadata: %{String.t() => String.t()},
            health: String.t() | nil
          }
  end

  @type result :: %{
          target: String.t(),
          metadata: %{String.t() => String.t()},
          phase: :survey | :canary | :fleet,
          status:
            :deployed
            | :skipped
            | :planned
            | :failed
            | :unknown
            | :not_started
            | :rolled_back
            | :rollback_failed,
          kind: nil | :refused | :unreachable | :failed | :error,
          reason: term(),
          applied: boolean(),
          ms: non_neg_integer() | nil
        }

  @doc """
  Reads a target list: one target per line, `#` starts a comment, blank lines are skipped.

      https://10.0.0.5:4747
      https://10.0.0.6:4747 region=eu-west tier=canary
      https://10.0.1.7:4747 region=us-east health=https://10.0.1.7/healthz

  A target is an `http://` or `https://` URL of a node's Hotcode endpoint, then any number of
  `key=value` metadata pairs (free-form: `canary_match` and `group_by` use them), and `health=URL`,
  the one reserved key. Keys and values are 1 to 64 bytes. Returns
  `{:ok, [Target]}` or `{:error, message}` naming the line.
  """
  @spec parse_targets(String.t()) :: {:ok, [Target.t()]} | {:error, String.t()}
  def parse_targets(text) when is_binary(text) do
    parsed =
      text
      |> String.split(~r/\r?\n/)
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, &parse_numbered_line/2)

    with {:ok, targets} <- parsed, do: check_unique(Enum.reverse(targets))
  end

  defp parse_numbered_line({line, n}, {:ok, acc}) do
    case line |> String.replace(~r/#.*$/, "") |> String.split() do
      [] -> {:cont, {:ok, acc}}
      tokens -> tokens |> parse_line() |> add_target(n, acc)
    end
  end

  defp add_target({:ok, t}, _n, acc), do: {:cont, {:ok, [t | acc]}}
  defp add_target({:error, why}, n, _acc), do: {:halt, {:error, "line #{n}: #{why}"}}

  @doc "A target from one `URL [key=value ...]` argument (`--target`)."
  @spec parse_target(String.t()) :: {:ok, Target.t()} | {:error, String.t()}
  def parse_target(text), do: parse_line(String.split(text))

  # `URL=VALUE` is not a target: metadata comes after the URL, as `key=value` fields
  defp parse_line([first | extras]) do
    url = String.trim_trailing(first, "/")

    with :ok <- check_url(url),
         :ok <- no_equals(url) do
      Enum.reduce_while(extras, {:ok, %Target{url: url}}, &parse_field/2)
    end
  end

  defp parse_field("health=" <> h, {:ok, t}), do: h |> check_url() |> put_health(t, h)

  defp parse_field(field, {:ok, t}) do
    case parse_pair(field) do
      {:ok, k, v} ->
        if Map.has_key?(t.metadata, k),
          do: {:halt, {:error, "the key #{inspect(k)} is given twice"}},
          else: {:cont, {:ok, %{t | metadata: Map.put(t.metadata, k, v)}}}

      :error ->
        {:halt, {:error, "bad field #{inspect(field)} (expected key=value or health=URL)"}}
    end
  end

  @doc """
  One `key=value` pair, both 1 to 64 bytes and the key without `[` or `]`
  (`Hotcode.Spread.Policy.key?/1`): `{:ok, key, value}` or `:error`.
  """
  @spec parse_pair(String.t()) :: {:ok, String.t(), String.t()} | :error
  def parse_pair(text) do
    case String.split(text, "=", parts: 2) do
      [k, v] when byte_size(v) in 1..64 ->
        if Hotcode.Spread.Policy.key?(k), do: {:ok, k, v}, else: :error

      _ ->
        :error
    end
  end

  defp put_health(:ok, %{health: nil} = t, h), do: {:cont, {:ok, %{t | health: h}}}
  defp put_health(:ok, _t, _h), do: {:halt, {:error, "health= is given twice"}}
  defp put_health(error, _t, _h), do: {:halt, error}

  defp check_url(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> :ok
      _ -> {:error, "#{inspect(url)} is not an http(s) URL"}
    end
  end

  defp no_equals(url) do
    if String.contains?(url, "="),
      do:
        {:error,
         "#{inspect(url)}: put metadata after the URL as key=value fields " <>
           "(a target list: separated by spaces; --target: by commas)"},
      else: :ok
  end

  defp check_unique(targets) do
    case targets |> Enum.frequencies_by(& &1.url) |> Enum.find(fn {_, n} -> n > 1 end) do
      nil -> {:ok, targets}
      {url, _} -> {:error, "#{url} is listed twice"}
    end
  end

  @doc """
  Targets in the order they are deployed. Without `group_by`, the list's order. With it (a
  metadata key), grouped by that key's value, the values in `group_order` first (in that order),
  then the others in the order they first appear. Targets without the key form the group `nil`,
  placed where they first appear. Within a group the list's order is kept.
  """
  @spec order([Target.t()], String.t() | nil, [String.t()]) :: [Target.t()]
  def order(targets, group_by, group_order \\ [])
  def order(targets, nil, _group_order), do: targets

  def order(targets, group_by, group_order) do
    seen = targets |> Enum.map(&group_of(&1, group_by)) |> Enum.uniq()
    values = Enum.filter(group_order, &(&1 in seen)) ++ (seen -- group_order)
    groups = Enum.group_by(targets, &group_of(&1, group_by))
    Enum.flat_map(values, &Map.get(groups, &1, []))
  end

  defp group_of(_t, nil), do: nil
  defp group_of(t, key), do: Map.get(t.metadata, key)

  @doc """
  Deploys `envelope` (signed) to `targets`. Options:

    * `:max_parallel` - targets in flight at once, default 1
    * `:canary` - targets deployed and checked first, default 1 (0: none)
    * `:canary_match` - a metadata selector (`%{"tier" => "canary"}`, a value or a list of
      values per key): the canaries are the matching targets, every one unless `:canary` is given
    * `:soak_ms` - wait after the canaries before checking them again, default 0
    * `:max_failures` - failures tolerated before halting, default 0 (canaries: always 0)
    * `:health_url` - checked after each deploy; `{host}` is replaced by the target's host
    * `:health_timeout_ms` - how long a health URL may take to answer 2xx, default 30 s
    * `:group_by` - a metadata key: the targets are deployed group by group
    * `:group_order` - with `:group_by`, these values first, in this order
    * `:rollback` - `{:keys, [private_key]}` (build and sign a rollback when needed),
      `{:envelope, binary}` (a pre-signed rollback), or `:none` (the default: leave the done
      targets)
    * `:dry_run` - survey only
    * `:wait_for_old_code` - ms each node waits for processes on displaced code (`Hotcode.Drain`)
    * `:transport` - a `Hotcode.Fleet.Transport`, default `Hotcode.Fleet.HTTP`
    * `:ctx` - passed to every transport call (`Hotcode.Fleet.HTTP`: `key:`, `cacertfile:`)
    * `:log` - `fn line -> ... end` for progress lines
    * `:sleep` - `fn ms -> ... end`, default `Process.sleep/1`

  A `:canary_match` that no target matches is a usage error: nothing is surveyed or deployed.

  Returns `{:ok, report}` when no target failed and `{:error, kind, report}` otherwise, where
  `kind` is `:refused` or `:unreachable` when nothing was changed anywhere, else `:failed`. The
  report is `%{release:, status:, halted:, counts:, targets: [result], needs_attention:}`.
  """
  @spec run(binary(), [Target.t()], keyword()) ::
          {:ok, map()} | {:error, :refused | :unreachable | :failed | :usage, map()}
  def run(envelope, targets, opts \\ []) do
    o = options(opts)

    with {:ok, rel} <- release(envelope),
         :ok <- canaries_exist(targets, o) do
      do_run(envelope, rel, targets, o)
    else
      {:error, why} -> {:error, :usage, %{message: why, targets: []}}
    end
  end

  # a canary_match that is malformed, that no target has, or that comes with `canary: 0` would
  # leave the push without the canaries it names: refused before the survey. (Matching targets
  # that are all already on the release are fine: a rerun resumes, and says so.)
  defp canaries_exist(_targets, %{canary_match: nil}), do: :ok

  defp canaries_exist(targets, %{canary_match: match, canary: n}) do
    cond do
      not Hotcode.Spread.Policy.selector?(match) ->
        {:error, "canary_match #{inspect(match)} is not a valid selector"}

      n == 0 ->
        {:error, "canary_match with canary 0 picks no canary"}

      Enum.any?(targets, &Hotcode.Spread.Policy.matches?(match, &1.metadata)) ->
        :ok

      true ->
        {:error, "no target matches canary_match #{inspect(match)}"}
    end
  end

  defp release(envelope) do
    case Hotcode.Envelope.describe(envelope) do
      {:ok, %{type: "deploy", version: v} = info} when is_binary(v) ->
        {:ok, %{version: v, audience: info.audience, expires_at: info.expires_at}}

      {:ok, %{type: type}} ->
        {:error, "the envelope is a #{inspect(type)}, not a deploy"}

      _ ->
        {:error, "not a readable envelope"}
    end
  end

  defp options(opts) do
    %{
      max_parallel: max(Keyword.get(opts, :max_parallel, 1), 1),
      canary: opts |> Keyword.get(:canary) |> canary_count(opts[:canary_match]),
      canary_match:
        opts[:canary_match] && Hotcode.Spread.Policy.normalize_match(opts[:canary_match]),
      soak_ms: Keyword.get(opts, :soak_ms, 0),
      max_failures: max(Keyword.get(opts, :max_failures, 0), 0),
      health_url: opts[:health_url],
      health_timeout_ms: Keyword.get(opts, :health_timeout_ms, 30_000),
      group_by: opts[:group_by],
      group_order: Keyword.get(opts, :group_order, []),
      rollback: Keyword.get(opts, :rollback, :none),
      dry_run: Keyword.get(opts, :dry_run, false),
      transport: Keyword.get(opts, :transport, Hotcode.Fleet.HTTP),
      ctx:
        opts
        |> Keyword.get(:ctx, [])
        |> Keyword.put(:wait_for_old_code, opts[:wait_for_old_code]),
      log: Keyword.get(opts, :log, fn _ -> :ok end),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
    }
  end

  defp canary_count(nil, nil), do: 1
  defp canary_count(nil, _match), do: :all
  defp canary_count(n, _match), do: max(n, 0)

  defp do_run(envelope, rel, targets, o) do
    ordered = order(targets, o.group_by, o.group_order)
    o.log.("release #{rel.version}: #{length(ordered)} target(s)")

    {surveyed, []} =
      bounded(ordered, o.max_parallel, &survey(&1, envelope, rel, o), fn _ -> false end)

    survey_failures = Enum.filter(surveyed, &failure?/1)
    # the survey finishes in any order; the deploy follows the list's
    planned = for r <- surveyed, r.status == :planned, into: MapSet.new(), do: r.target
    pending = Enum.filter(ordered, &MapSet.member?(planned, &1.url))

    o =
      Map.put(o, :position, ordered |> Enum.with_index() |> Map.new(fn {t, i} -> {t.url, i} end))

    cond do
      length(survey_failures) > o.max_failures ->
        finish(rel, surveyed, {:survey, length(survey_failures)}, o)

      o.dry_run ->
        finish(rel, surveyed, nil, o)

      true ->
        {canaries, rest} = split_canaries(pending, o)

        if canaries == [] and o.canary_match,
          do: o.log.("no matching target is pending: the rest deploys without a canary phase")

        surveyed = Enum.reject(surveyed, &(&1.status == :planned))
        deploy_phases(envelope, rel, canaries, rest, surveyed, o)
    end
  end

  # the first `canary` targets, or the matching ones (all, or the first `canary` of them)
  defp split_canaries(pending, %{canary_match: nil, canary: n}), do: Enum.split(pending, n)

  defp split_canaries(pending, %{canary_match: match, canary: n}) do
    matching = Enum.filter(pending, &Hotcode.Spread.Policy.matches?(match, &1.metadata))
    canaries = if n == :all, do: matching, else: Enum.take(matching, n)
    {canaries, pending -- canaries}
  end

  defp deploy_phases(envelope, rel, canaries, rest, surveyed, o) do
    {canary_results, not_started} =
      bounded(canaries, o.max_parallel, &deploy_one(&1, :canary, envelope, rel, o), fn acc ->
        Enum.any?(acc, &failure?/1)
      end)

    canary_results = canary_results ++ Enum.map(not_started, &not_started(&1, :canary))

    if Enum.any?(canary_results, &failure?/1),
      do: halt_canaries(rel, surveyed, canary_results, rest, o, :canary),
      else: soaked(envelope, rel, soak(canary_results, rel, o), rest, surveyed, o)
  end

  defp soaked(envelope, rel, canary_results, rest, surveyed, o) do
    if Enum.any?(canary_results, &failure?/1),
      do: halt_canaries(rel, surveyed, canary_results, rest, o, :soak),
      else: fleet(envelope, rel, rest, surveyed ++ canary_results, o)
  end

  defp halt_canaries(rel, surveyed, canary_results, rest, o, why),
    do: halt(rel, surveyed ++ canary_results ++ Enum.map(rest, &not_started(&1, :fleet)), o, why)

  defp soak(canaries, _rel, %{soak_ms: 0}), do: canaries
  defp soak([], _rel, _o), do: []

  defp soak(canaries, rel, o) do
    o.log.("soak: #{div(o.soak_ms, 1000)} s")
    o.sleep.(o.soak_ms)

    {checked, []} =
      bounded(canaries, o.max_parallel, &soak_check(&1, rel, o), fn _ -> false end)

    checked
  end

  defp soak_check(r, rel, o) do
    case check(r.t, rel, o) do
      :ok -> r
      {:error, reason} -> %{r | status: :failed, kind: :failed, reason: {:soak, reason}}
    end
  end

  defp fleet(envelope, rel, rest, done, o) do
    groups = Enum.chunk_by(rest, &group_of(&1, o.group_by))
    tolerated = o.max_failures

    {results, halted?} =
      Enum.reduce(groups, {done, false}, &deploy_group(&1, &2, envelope, rel, o))

    if halted?,
      do: halt(rel, results, o, {:max_failures, tolerated}),
      else: finish(rel, results, nil, o)
  end

  # a group after the halt: nothing of it starts
  defp deploy_group(group, {acc, true}, _envelope, _rel, _o),
    do: {acc ++ Enum.map(group, &not_started(&1, :fleet)), true}

  defp deploy_group(group, {acc, false}, envelope, rel, o) do
    tolerated = o.max_failures
    before = Enum.count(acc, &failure?/1)

    {res, not_started} =
      bounded(group, o.max_parallel, &deploy_one(&1, :fleet, envelope, rel, o), fn so_far ->
        before + Enum.count(so_far, &failure?/1) > tolerated
      end)

    acc = acc ++ res ++ Enum.map(not_started, &not_started(&1, :fleet))
    {acc, Enum.count(acc, &failure?/1) > tolerated}
  end

  @doc """
  The status of every target, `max_parallel` (default 8) at a time:
  `[%{target:, metadata:, version:, history:, accepting:, error:}]`, in the targets' order.
  Options: `:max_parallel`, `:transport`, `:ctx` as for `run/3`.
  """
  @spec status([Target.t()], keyword()) :: [map()]
  def status(targets, opts \\ []) do
    transport = Keyword.get(opts, :transport, Hotcode.Fleet.HTTP)
    ctx = Keyword.get(opts, :ctx, [])

    {results, []} =
      bounded(
        targets,
        Keyword.get(opts, :max_parallel, 8),
        &target_status(&1, transport, ctx),
        fn _ -> false end
      )

    by_url = Map.new(results, &{&1.target, &1})
    Enum.map(targets, &by_url[&1.url])
  end

  defp target_status(t, transport, ctx) do
    base = %{target: t.url, metadata: t.metadata}

    case transport.status(t, ctx) do
      {:ok, st} -> Map.merge(base, Map.take(st, [:version, :history, :accepting]))
      {:error, reason} -> Map.put(base, :error, reason)
    end
  end

  # -- one target ---------------------------------------------------------------------------

  defp survey(t, envelope, rel, o) do
    t0 = now()

    with {:ok, st} <- o.transport.status(t, o.ctx),
         false <- rel.version in (st[:history] || []) or st[:version] == rel.version,
         {:ok, _plan} <- o.transport.plan(t, envelope, o.ctx) do
      result(t, :survey, :planned, t0)
    else
      true ->
        o.log.("#{t.url}: already on #{rel.version}, skipped")
        result(t, :survey, :skipped, t0)

      {:error, reason} ->
        o.log.("#{t.url}: #{kind(reason)} at survey: #{short(reason)}")
        fail(t, :survey, reason, t0)
    end
  end

  defp deploy_one(t, phase, envelope, rel, o) do
    t0 = now()

    if expired?(rel),
      do: %{result(t, phase, :failed, t0) | kind: :refused, reason: :expired},
      else: deployed(o.transport.deploy(t, envelope, o.ctx), t, phase, rel, o, t0)
  end

  defp deployed({:ok, _}, t, phase, rel, o, t0),
    do: checked(check(t, rel, o), t, phase, rel, o, t0)

  defp deployed({:error, reason}, t, phase, _rel, o, t0) do
    o.log.("#{t.url}: #{kind(reason)}: #{short(reason)}")

    if timeout?(reason),
      do: %{fail(t, phase, reason, t0) | status: :unknown},
      else: fail(t, phase, reason, t0)
  end

  defp checked(:ok, t, phase, rel, o, t0) do
    o.log.("#{t.url}: deployed #{rel.version} (#{phase})")
    %{result(t, phase, :deployed, t0) | applied: true}
  end

  defp checked({:error, reason}, t, phase, _rel, o, t0) do
    o.log.("#{t.url}: deployed but unhealthy: #{short(reason)}")
    %{fail(t, phase, {:health, reason}, t0) | kind: :failed, applied: true}
  end

  defp expired?(%{expires_at: %DateTime{} = at}),
    do: DateTime.compare(DateTime.utc_now(), at) != :lt

  defp expired?(_), do: false

  # The node's own word first (it lists the release and accepts deploys), then the health URL.
  defp check(t, rel, o) do
    with :ok <- node_check(t, rel, o),
         do: health_check(t, t.health || template(o.health_url, t), o)
  end

  defp health_check(_t, nil, _o), do: :ok
  defp health_check(t, url, o), do: poll_health(t, url, o, now() + o.health_timeout_ms)

  defp node_check(t, rel, o) do
    case o.transport.status(t, o.ctx) do
      {:ok, st} -> node_state(st, rel)
      {:error, reason} -> {:error, {:status, reason}}
    end
  end

  defp node_state(st, rel) do
    cond do
      st[:version] != rel.version and rel.version not in (st[:history] || []) ->
        {:error, {:not_on_release, st[:version]}}

      st[:accepting] == false ->
        {:error, :not_accepting}

      true ->
        :ok
    end
  end

  defp poll_health(t, url, o, deadline) do
    case o.transport.health(t, url, o.ctx) do
      :ok -> :ok
      {:error, reason} -> retry_health(t, url, o, deadline, reason)
    end
  end

  defp retry_health(t, url, o, deadline, reason) do
    if now() >= deadline do
      {:error, {:health_url, url, reason}}
    else
      o.sleep.(1_000)
      poll_health(t, url, o, deadline)
    end
  end

  defp template(nil, _t), do: nil

  defp template(url, t) do
    host = URI.parse(t.url).host || ""
    # an IPv6 address goes back in brackets
    String.replace(url, "{host}", if(String.contains?(host, ":"), do: "[#{host}]", else: host))
  end

  # -- halting and undo ---------------------------------------------------------------------

  defp halt(rel, results, o, why) do
    o.log.("halted (#{short(why)})")
    applied = results |> Enum.filter(& &1.applied) |> Enum.sort_by(& &1.done_at, :desc)

    undone =
      case {applied, rollback_envelope(rel, o)} do
        {[], _} ->
          %{}

        {_, nil} ->
          o.log.("no rollback (--no-rollback): #{length(applied)} target(s) keep #{rel.version}")
          %{}

        {_, rb} ->
          {res, []} =
            bounded(applied, o.max_parallel, &undo(&1, rb, o), fn _ -> false end)

          Map.new(res, &{&1.target, &1})
      end

    results = Enum.map(results, &Map.get(undone, &1.target, &1))
    finish(rel, results, why, o)
  end

  defp rollback_envelope(_rel, %{rollback: :none}), do: nil
  defp rollback_envelope(_rel, %{rollback: {:envelope, bin}}), do: bin

  defp rollback_envelope(rel, %{rollback: {:keys, keys}}) when keys != [] do
    rb = Hotcode.Envelope.build_rollback(audience: rel.audience, target_version: rel.version)
    Enum.reduce(keys, rb, &Hotcode.Envelope.sign(&2, &1))
  end

  defp rollback_envelope(_rel, _), do: nil

  defp undo(r, rb, o) do
    case o.transport.rollback(r.t, rb, o.ctx) do
      {:ok, _} ->
        o.log.("#{r.target}: rolled back")
        %{r | status: :rolled_back, applied: false}

      {:error, reason} ->
        o.log.("#{r.target}: ROLLBACK FAILED: #{short(reason)}")
        %{r | status: :rollback_failed, reason: {:rollback, reason}}
    end
  end

  # -- the report ---------------------------------------------------------------------------

  defp finish(rel, results, halted, o) do
    position = Map.get(o, :position, %{})

    results =
      results |> Enum.sort_by(&Map.get(position, &1.target, 0)) |> Enum.map(&public/1)

    counts = Enum.frequencies_by(results, & &1.status)
    failures = Enum.filter(results, &failure?/1)

    report = %{
      release: rel.version,
      status: report_status(halted, failures, counts, o.dry_run),
      halted: halted,
      counts: counts,
      needs_attention: for(r <- results, r.status in [:unknown, :rollback_failed], do: r.target),
      targets: results
    }

    outcome(report, failures, halted)
  end

  defp report_status(halted, _failures, _counts, _dry_run) when halted != nil, do: :halted
  defp report_status(_halted, [_ | _], _counts, _dry_run), do: :failed

  defp report_status(_halted, [], _counts, dry_run) when dry_run not in [nil, false],
    do: :planned

  defp report_status(_halted, [], counts, _dry_run),
    do: if(Map.get(counts, :deployed, 0) == 0, do: :no_changes, else: :deployed)

  defp outcome(report, [], nil), do: {:ok, report}

  defp outcome(report, failures, _halted) do
    cond do
      Enum.any?(report.targets, &changed?/1) -> {:error, :failed, report}
      Enum.all?(failures, &(&1.kind == :unreachable)) -> {:error, :unreachable, report}
      Enum.all?(failures, &(&1.kind in [:refused, :unreachable])) -> {:error, :refused, report}
      true -> {:error, :failed, report}
    end
  end

  defp changed?(r), do: r.applied or r.status in [:rolled_back, :rollback_failed, :unknown]

  defp public(r), do: Map.drop(r, [:t, :done_at])

  defp result(t, phase, status, t0) do
    %{
      t: t,
      target: t.url,
      metadata: t.metadata,
      phase: phase,
      status: status,
      kind: nil,
      reason: nil,
      applied: false,
      ms: now() - t0,
      done_at: System.monotonic_time()
    }
  end

  defp fail(t, phase, reason, t0),
    do: %{result(t, phase, :failed, t0) | kind: kind(reason), reason: reason}

  defp not_started(t, phase), do: %{result(t, phase, :not_started, now()) | ms: nil}

  # a target that failed counts toward the limit, also once it has been rolled back (`kind` stays
  # set); one that was deployed fine and rolled back because of another did not fail
  defp failure?(%{status: s}) when s in [:failed, :unknown], do: true
  defp failure?(%{status: s, kind: k}) when s in [:rolled_back, :rollback_failed], do: k != nil
  defp failure?(_), do: false

  defp kind(reason), do: Hotcode.CLI.classify(reason)

  defp timeout?({:request_failed, :timeout}), do: true
  defp timeout?({:request_failed, {:connection_lost, _}}), do: true
  defp timeout?(_), do: false

  defp short(term), do: inspect(term, limit: 8, printable_limit: 200)
  defp now, do: System.monotonic_time(:millisecond)

  # -- bounded parallelism -------------------------------------------------------------------

  # Runs `fun` on each item, at most `n` at once, in order of start. Before starting the next
  # item it asks `stop?` with the results so far; once it says true nothing new starts and the
  # items in flight finish. Returns `{results in completion order, items never started}`.
  @doc false
  def bounded(items, n, fun, stop?), do: loop(items, %{}, [], n, fun, stop?)

  defp loop(queue, running, acc, n, fun, stop?) do
    start? = queue != [] and map_size(running) < n and not stop?.(Enum.reverse(acc))

    cond do
      start? ->
        [item | rest] = queue
        task = Task.async(fn -> safely(fun, item) end)
        loop(rest, Map.put(running, task.ref, item), acc, n, fun, stop?)

      map_size(running) == 0 ->
        {Enum.reverse(acc), queue}

      true ->
        {ref, result} =
          receive do
            {ref, result} when is_map_key(running, ref) -> {ref, result}
          end

        Process.demonitor(ref, [:flush])
        loop(queue, Map.delete(running, ref), [result | acc], n, fun, stop?)
    end
  end

  # a crash in one target's work is that target's failure, never the whole push's
  defp safely(fun, item) do
    fun.(item)
  rescue
    e -> crashed(item, Exception.message(e))
  catch
    kind, reason -> crashed(item, inspect({kind, reason}))
  end

  defp crashed(%Target{} = t, why),
    do: %{fail(t, :fleet, {:crashed, why}, now()) | kind: :error}

  # a soak check or an undo that crashed: the target is in an unknown state
  defp crashed(%{t: _} = r, why),
    do: %{r | status: :unknown, kind: :error, reason: {:crashed, why}}

  defp crashed(item, why), do: {:crashed, item, why}
end
