defmodule Hotcode.Spread.Policy do
  @moduledoc """
  The signed rollout policy: the optional `"rollout"` field of a deploy statement, which lets the
  nodes of a cluster spread a release among themselves (see `Hotcode.Spread` and the guide
  "Rolling out to a large cluster").

      "rollout": {
        "canary": 2,                 # how many canaries, or the nodes whose metadata matches:
                                     #   {"match": {"tier": "canary"}, "count": 2}
        "min_canaries": 1,           # canaries that must pass before any of them promotes
        "soak_ms": 60000,            # how long a canary is watched
        "deadline_ms": 120000,       # the canaries must pass before this (default 2 x soak_ms)
        "success": 0.99,             # the share of good health samples a canary needs
        "require_promote": false,    # true: a signed promote, not the canaries, ends the canary phase
        "spread": {
          "fanout": 4,               # envelopes one node serves at once
          "push_after_attempts": 3,  # failed pulls before a spreader pushes to the node
          "max_unavailable_pct": 10, # share of a group (or of the cluster) upgrading at once
          "group_by": "region",      # optional: a metadata key; the cap above is per group
          "order": "group_by_group"  # or "any": with group_by, groups go one after the other
        },
        "halt_failures": 3           # or "5%": the epidemic stops when this many nodes failed
      }

  `soak_ms` and `success` are required. The defaults of the rest: `canary`, `min_canaries` and
  `halt_failures` 1, `deadline_ms` twice `soak_ms`, `require_promote` false, `fanout` 4,
  `push_after_attempts` 3, `max_unavailable_pct` 10, no `group_by` (the cap is then cluster-wide
  and there is one group), `order` `"group_by_group"`. `order` needs `group_by`.

  Nodes describe themselves with free-form metadata (`config :hotcode, metadata: %{"region" =>
  "eu-west-1", "tier" => "edge"}`, see `Hotcode.Spread.metadata/0`). Hotcode gives no key a
  meaning: a `canary` match picks nodes by it, and `group_by` names the key whose value groups
  them (nodes without the key form one group of their own). In `match`, a value is a string or
  a list of strings (any of them); a node matches when every key matches. Without `count`,
  every matching node is a canary.

  `Hotcode.Trust` checks the shape before a node accepts the statement (`:bad_statement`
  otherwise).
  """

  @keys ~w(canary min_canaries soak_ms deadline_ms success require_promote spread halt_failures)
  @spread_keys ~w(fanout max_unavailable_pct group_by order push_after_attempts)
  @canary_keys ~w(match count)
  @orders %{"group_by_group" => :group_by_group, "any" => :any}
  @max_match_keys 16
  @max_match_values 50

  @min_ms 1_000
  @max_ms 86_400_000
  @max_count 1_000

  @type t :: %{
          canary: {:count, pos_integer()} | {:match, match(), pos_integer() | :all},
          min_canaries: pos_integer(),
          soak_ms: pos_integer(),
          deadline_ms: pos_integer(),
          success: number(),
          require_promote: boolean(),
          fanout: pos_integer(),
          push_after_attempts: pos_integer(),
          max_unavailable_pct: pos_integer(),
          group_by: String.t() | nil,
          order: :group_by_group | :any,
          halt_failures: {:count, pos_integer()} | {:pct, pos_integer()}
        }

  @typedoc "A metadata selector: every key must match one of its values."
  @type match :: %{String.t() => [String.t()]}

  @doc "Is this the JSON shape of a valid policy (`nil`, absent, is valid)?"
  @spec valid?(term()) :: boolean()
  def valid?(nil), do: true

  def valid?(%{} = p) do
    known_keys?(p, @keys) and timing?(p) and canary?(p["canary"]) and
      opt_count?(p["min_canaries"]) and opt_boolean?(p["require_promote"]) and
      spread?(p["spread"]) and halt?(p["halt_failures"])
  end

  def valid?(_), do: false

  defp known_keys?(map, keys), do: Enum.all?(Map.keys(map), &(&1 in keys))

  # the soak, the deadline (never before the soak ends) and the share of good samples
  defp timing?(p),
    do: ms?(p["soak_ms"]) and deadline?(p["deadline_ms"], p["soak_ms"]) and success?(p["success"])

  defp deadline?(nil, _soak), do: true
  defp deadline?(deadline, soak), do: ms?(deadline) and deadline >= soak

  defp success?(x), do: is_number(x) and x > 0 and x <= 1

  defp opt_boolean?(x), do: is_nil(x) or is_boolean(x)
  defp opt_in?(x, range), do: is_nil(x) or (is_integer(x) and x in range)

  defp ms?(ms), do: is_integer(ms) and ms >= @min_ms and ms <= @max_ms
  defp count?(n), do: is_integer(n) and n >= 1 and n <= @max_count
  defp opt_count?(n), do: is_nil(n) or count?(n)

  defp canary?(nil), do: true
  defp canary?(n) when is_integer(n), do: count?(n)

  defp canary?(%{"match" => match} = c),
    do: known_keys?(c, @canary_keys) and selector?(match) and opt_count?(c["count"])

  defp canary?(_), do: false

  @doc "Is this a valid metadata selector (`%{key => value | [value]}`, at least one key)?"
  @spec selector?(term()) :: boolean()
  def selector?(%{} = m) when map_size(m) in 1..@max_match_keys,
    do: Enum.all?(m, fn {k, v} -> key?(k) and match_values?(v) end)

  def selector?(_), do: false

  defp match_values?(v) when is_binary(v), do: label?(v)

  defp match_values?([_ | _] = vs),
    do: length(vs) <= @max_match_values and Enum.all?(vs, &label?/1)

  defp match_values?(_), do: false

  @doc "Is this a metadata label (a key or a value): a string of 1 to 64 bytes?"
  @spec label?(term()) :: boolean()
  def label?(x), do: is_binary(x) and byte_size(x) in 1..64

  @doc """
  Is this a valid metadata key? A label of 1 to 64 bytes without `[` or `]`: a selector travels
  as `canary_match[KEY][]=VALUE` in a query string, and a bracket in KEY would change how the
  server parses it.
  """
  @spec key?(term()) :: boolean()
  def key?(x), do: label?(x) and not String.contains?(x, ["[", "]"])

  defp spread?(nil), do: true

  defp spread?(%{} = s) do
    known_keys?(s, @spread_keys) and
      Enum.all?(~w(fanout push_after_attempts max_unavailable_pct), &opt_in?(s[&1], 1..100)) and
      (is_nil(s["group_by"]) or key?(s["group_by"])) and order?(s["order"], s["group_by"])
  end

  defp spread?(_), do: false

  # an order orders groups: without `group_by` there is nothing to order, and a statement that
  # says something with no effect is refused
  defp order?(nil, _group_by), do: true
  defp order?(order, group_by), do: group_by != nil and Map.has_key?(@orders, order)

  defp halt?(nil), do: true
  defp halt?(n) when is_integer(n), do: n >= 1 and n <= 100_000
  defp halt?(pct) when is_binary(pct), do: match?({:pct, _}, parse_pct(pct))
  defp halt?(_), do: false

  defp parse_pct(text) do
    case Regex.run(~r/\A(\d{1,3})%\z/, text) do
      [_, n] -> n |> String.to_integer() |> pct_in_range()
      _ -> :error
    end
  end

  defp pct_in_range(n) when n in 1..100, do: {:pct, n}
  defp pct_in_range(_n), do: :error

  @doc "The policy of a verified statement, with defaults filled in: `nil` or `t:t/0`."
  @spec normalize(map() | nil) :: t() | nil
  def normalize(nil), do: nil

  def normalize(%{} = p) do
    s = p["spread"] || %{}
    soak = p["soak_ms"]

    %{
      canary: normalize_canary(p["canary"]),
      min_canaries: p["min_canaries"] || 1,
      soak_ms: soak,
      deadline_ms: p["deadline_ms"] || min(2 * soak, @max_ms),
      success: p["success"],
      require_promote: p["require_promote"] == true,
      fanout: s["fanout"] || 4,
      push_after_attempts: s["push_after_attempts"] || 3,
      max_unavailable_pct: s["max_unavailable_pct"] || 10,
      group_by: s["group_by"],
      order: Map.get(@orders, s["order"] || default_order(s["group_by"])),
      halt_failures: normalize_halt(p["halt_failures"])
    }
  end

  defp default_order(nil), do: "any"
  defp default_order(_group_by), do: "group_by_group"

  defp normalize_canary(nil), do: {:count, 1}
  defp normalize_canary(n) when is_integer(n), do: {:count, n}

  defp normalize_canary(%{"match" => match} = c),
    do: {:match, normalize_match(match), c["count"] || :all}

  @doc "A valid selector with every value as a list."
  @spec normalize_match(map()) :: match()
  def normalize_match(match), do: Map.new(match, fn {k, v} -> {k, List.wrap(v)} end)

  @doc "Does `metadata` (a node's, `%{String.t() => String.t()}`) match the selector?"
  @spec matches?(match(), map() | nil) :: boolean()
  def matches?(match, metadata) do
    meta = metadata || %{}
    Enum.all?(match, fn {k, vs} -> Map.get(meta, k) in vs end)
  end

  defp normalize_halt(nil), do: {:count, 1}
  defp normalize_halt(n) when is_integer(n), do: {:count, n}
  defp normalize_halt(pct), do: parse_pct(pct)

  @doc """
  The JSON field for `Hotcode.Envelope.build/2` from options: `canary:` (a count),
  `canary_match:` (a selector, `%{"tier" => "canary"}`; with `canary:` it is the count among the
  matching nodes),
  `min_canaries:`, `soak_ms:`, `deadline_ms:`, `success:`, `require_promote:`, `fanout:`,
  `push_after_attempts:`,
  `max_unavailable_pct:`, `group_by:` (a metadata key), `order:` (`:group_by_group | :any`),
  `halt_failures:`
  (count or `"5%"`). Only what is given is written. Raises `ArgumentError` on an invalid policy.
  """
  @spec field(keyword() | map() | nil) :: map() | nil
  def field(nil), do: nil

  def field(opts) when is_list(opts) or is_map(opts) do
    o = Map.new(opts)

    spread =
      %{
        "fanout" => o[:fanout],
        "push_after_attempts" => o[:push_after_attempts],
        "max_unavailable_pct" => o[:max_unavailable_pct],
        "group_by" => o[:group_by],
        "order" => o[:order] && to_string(o[:order])
      }
      |> compact()

    policy =
      %{
        "canary" => canary_field(o[:canary], o[:canary_match]),
        "min_canaries" => o[:min_canaries],
        "soak_ms" => o[:soak_ms],
        "deadline_ms" => o[:deadline_ms],
        "success" => o[:success],
        "require_promote" => o[:require_promote],
        "spread" => if(spread == %{}, do: nil, else: spread),
        "halt_failures" => o[:halt_failures]
      }
      |> compact()

    if valid?(policy), do: policy, else: raise(ArgumentError, "invalid rollout policy")
  end

  defp canary_field(count, nil), do: count
  defp canary_field(count, match), do: compact(%{"match" => match, "count" => count})

  defp compact(map), do: map |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()

  @doc """
  The failed-node count at which the epidemic halts, for a cluster of `known` nodes: a count, or
  the percentage rounded up (at least 1).
  """
  @spec halt_limit(t(), non_neg_integer()) :: pos_integer()
  def halt_limit(%{halt_failures: {:count, n}}, _known), do: n

  def halt_limit(%{halt_failures: {:pct, p}}, known),
    do: max(1, div(p * known + 99, 100))

  @doc "How many nodes of a group of `size` may be upgrading at once (at least 1)."
  @spec cap(t(), non_neg_integer()) :: pos_integer()
  def cap(%{max_unavailable_pct: pct}, size), do: max(1, div(pct * size, 100))

  @doc """
  The lines a co-signer reads (`mix hotcode.sign`, `hotcode describe`). Whatever the envelope holds
  is shown as text, valid or not: the node judges the shape, the signer reads it.
  """
  @spec describe(term()) :: [String.t()]
  def describe(nil), do: []

  def describe(%{} = p) do
    if valid?(p),
      do: describe_valid(normalize(p)),
      else: ["ROLLOUT:     (malformed) #{inspect(p)}"]
  end

  def describe(other), do: ["ROLLOUT:     (malformed) #{inspect(other)}"]

  defp describe_valid(p) do
    canary =
      case p.canary do
        {:count, n} -> "#{n} canary node(s)"
        {:match, m, :all} -> "every node with #{describe_match(m)}"
        {:match, m, n} -> "#{n} canary node(s) with #{describe_match(m)}"
      end

    promote =
      if p.require_promote,
        do: "then waits for a SIGNED promote",
        else: "then promote themselves"

    halt =
      case p.halt_failures do
        {:count, n} -> "#{n} failed node(s)"
        {:pct, n} -> "#{n}% of the nodes failed"
      end

    {order, scope} = group_text(p)

    [
      "ROLLOUT:     the nodes spread this release among themselves",
      "  canary:    #{canary}, soak #{secs(p.soak_ms)}, >= #{pct(p.success)} healthy " <>
        "(at least #{p.min_canaries} passing, by #{secs(p.deadline_ms)}), #{promote}",
      "  spread:    #{order}; <= #{p.max_unavailable_pct}% #{scope} upgrading at once; " <>
        "each node serves <= #{p.fanout} at once; pushed to a node after " <>
        "#{p.push_after_attempts} failed pull(s)",
      "  halts at:  #{halt}"
    ]
  end

  defp group_text(%{group_by: nil}), do: {"the whole cluster at once", "of the cluster"}
  defp group_text(%{group_by: k, order: :any}), do: {"all #{k} groups at once", "of a #{k} group"}
  defp group_text(%{group_by: k}), do: {"one #{k} group after the other", "of a #{k} group"}

  defp describe_match(m),
    do: m |> Enum.sort() |> Enum.map_join(" and ", fn {k, vs} -> "#{k}=#{Enum.join(vs, "|")}" end)

  defp secs(ms) when rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp secs(ms), do: "#{ms} ms"

  defp pct(x), do: "#{Float.round(x * 100.0, 2)}%"
end
