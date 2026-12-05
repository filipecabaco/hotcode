defmodule Hotcode.Spread.Metadata do
  @moduledoc """
  What a node says about itself (`config :hotcode, metadata:`): free-form labels it publishes to
  the others, such as `%{"region" => "eu-west-1", "tier" => "edge"}`. Hotcode gives no key a
  meaning: a rollout policy picks canaries by a `match` on them and groups nodes by one key
  (`group_by`), see `Hotcode.Spread.Policy`.

  The setting is a map, a keyword list, or `{m, f, a}` returning one. Keys and values are turned
  into strings; a pair whose key or value is not 1 to 64 bytes (`Policy.label?/1`), or whose key
  has a `[` or `]` (`Policy.key?/1`), is dropped, and at most 32 pairs are kept (the first 32 by
  key). The node logs one warning, once, when it drops any. `%{}` when there is none or it
  cannot be read.

  `{m, f, a}` is user code and `Hotcode.Loader.status/0` reads the metadata inside the loader
  process, so the function runs in a process of its own with 250 ms to answer, and its answer
  is kept for 30 s. A crash or a timeout keeps the last answer (`%{}` before the first): a node
  whose labels flap would change group and break the caps the groups give.
  """

  require Logger

  alias Hotcode.Spread.Policy

  @max_pairs 32
  @hook_ms 250
  @keep_ms 30_000

  @doc "This node's metadata, as described in the moduledoc."
  @spec get() :: %{String.t() => String.t()}
  def get do
    case Application.get_env(:hotcode, :metadata) do
      {m, f, a} = mfa when is_atom(m) and is_atom(f) and is_list(a) -> hook(mfa)
      nil -> %{}
      meta -> labels(meta)
    end
  end

  @doc false
  # for tests: the next `get/0` runs the function again
  def expire do
    case Application.get_env(:hotcode, :metadata_cache) do
      {mfa, _at, value} -> Application.put_env(:hotcode, :metadata_cache, {mfa, :never, value})
      _ -> :ok
    end
  end

  defp hook(mfa) do
    now = System.monotonic_time(:millisecond)

    case Application.get_env(:hotcode, :metadata_cache) do
      {^mfa, at, value} when is_integer(at) and now - at < @keep_ms -> value
      cached -> refresh(mfa, now, cached)
    end
  end

  defp refresh({m, f, a} = mfa, now, cached) do
    value =
      case run(m, f, a) do
        {:ok, meta} -> labels(meta)
        :error -> last_answer(mfa, cached)
      end

    Application.put_env(:hotcode, :metadata_cache, {mfa, now, value})
    value
  end

  defp last_answer(mfa, {mfa, _at, value}), do: value
  defp last_answer(_mfa, _cached), do: %{}

  defp run(m, f, a) do
    reply = Process.alias()
    {pid, mon} = spawn_monitor(fn -> send(reply, {reply, apply(m, f, a)}) end)

    result =
      receive do
        {^reply, value} -> {:ok, value}
        {:DOWN, ^mon, :process, ^pid, _} -> :error
      after
        @hook_ms -> :error
      end

    # unalias first: an answer that comes after this point is dropped, not left in the mailbox
    Process.unalias(reply)

    receive do
      {^reply, _late} -> :ok
    after
      0 -> :ok
    end

    Process.exit(pid, :kill)
    Process.demonitor(mon, [:flush])
    result
  end

  defp labels(meta) when is_map(meta) or is_list(meta) do
    kept = meta |> Enum.flat_map(&label_pair/1) |> Enum.sort() |> Enum.take(@max_pairs)
    dropped = Enum.count(meta) - length(kept)
    if dropped > 0, do: warn_dropped(dropped)
    Map.new(kept)
  end

  defp labels(_other), do: %{}

  defp label_pair({k, v}) do
    key = text(k)
    value = text(v)
    if Policy.key?(key) and Policy.label?(value), do: [{key, value}], else: []
  end

  defp label_pair(_other), do: []

  defp text(x) when is_binary(x), do: x
  defp text(x) when is_atom(x) and not is_nil(x), do: Atom.to_string(x)
  defp text(x) when is_integer(x), do: Integer.to_string(x)
  defp text(_x), do: nil

  # said once per boot: the table is read every few seconds
  defp warn_dropped(n) do
    unless :persistent_term.get({__MODULE__, :warned}, false) do
      :persistent_term.put({__MODULE__, :warned}, true)

      Logger.warning(
        "Hotcode: #{n} pair(s) of `config :hotcode, metadata:` are not published " <>
          "(keys and values are 1 to 64 bytes, keys without [ or ], at most #{@max_pairs} pairs)"
      )
    end
  end
end
