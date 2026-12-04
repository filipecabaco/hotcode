defmodule Hotcode.Closures do
  @moduledoc """
  Finds functions kept in a term (a process state) that point at the code of given modules.

  An anonymous function (`fn ... end`) and a local capture (`&helper/1`) are bound to the exact
  version of the module that created them. A hot deploy that replaces that module keeps the
  old version loaded until the next deploy of the module purges it; from then on, calling the
  function raises `:badfun`. A function created before an earlier deploy of the module already
  points at the version this deploy purges. An external capture (`&MyApp.Mod.fun/2`) is looked
  up by name at each call and is safe.

  `Hotcode.Loader` runs `find/3` on the states it reads before a deploy (see "Closures held in
  state" in the "How it works" guide) and reports each hit as a `:closure_in_state` finding.

  The walk is bounded so that a huge state stays cheap: at most `:max_depth` levels (default
  24) and `:max_terms` visited terms (default 20 000). Binaries, pids, ports and
  references are not looked into. Maps, lists, tuples, structs and the variables a closure
  captured are.

      iex> fun = fn x -> x end
      iex> {[hit], :complete} = Hotcode.Closures.find(%{callbacks: [fun]}, [__MODULE__])
      iex> hit.path
      "state.callbacks.0"
      iex> Hotcode.Closures.find(%{callbacks: [&Enum.count/1]}, [Enum])
      {[], :complete}
  """

  @max_depth 24
  @max_terms 20_000

  @typedoc "A closure found in a term: where it is, and the module whose code it runs."
  @type hit :: %{path: String.t(), module: module(), name: atom() | nil}

  @doc """
  Returns `{hits, :complete | :truncated}`: the local functions (anonymous functions and local
  captures) in `term` whose defining module is in `modules`, with a path into the term
  (`state.callbacks.0`, `state.opts[\"key\"]`). `:truncated` means a bound was reached and
  the rest of the term was not looked at.

  Options: `:max_depth`, `:max_terms`, `:root` (the first path segment, default `"state"`).
  """
  @spec find(term(), Enumerable.t(module()), keyword()) :: {[hit()], :complete | :truncated}
  def find(term, modules, opts \\ []) do
    ctx = %{
      modules: MapSet.new(modules),
      max_depth: Keyword.get(opts, :max_depth, @max_depth)
    }

    root = [Keyword.get(opts, :root, "state")]
    acc = {[], Keyword.get(opts, :max_terms, @max_terms)}
    {hits, budget} = walk(term, root, 0, ctx, acc)
    status = if budget < 0, do: :truncated, else: :complete

    {hits |> Enum.reverse() |> Enum.map(&render/1), status}
  end

  # acc = {hits, budget}; a negative budget means the walk was cut short
  defp walk(_term, _path, _depth, _ctx, {_hits, budget} = acc) when budget < 0, do: acc

  defp walk(_term, _path, depth, %{max_depth: max}, {hits, _budget}) when depth > max,
    do: {hits, -1}

  defp walk(term, path, depth, ctx, {hits, budget}) when is_function(term),
    do: fun(term, path, depth, ctx, {hits, budget - 1})

  defp walk(term, path, depth, ctx, {hits, budget}) when is_map(term) do
    map(:maps.next(:maps.iterator(term)), path, depth + 1, ctx, {hits, budget - 1})
  end

  defp walk(term, path, depth, ctx, {hits, budget}) when is_list(term),
    do: list(term, 0, path, depth + 1, ctx, {hits, budget - 1})

  defp walk(term, path, depth, ctx, {hits, budget}) when is_tuple(term),
    do: tuple(term, 0, tuple_size(term), path, depth + 1, ctx, {hits, budget - 1})

  defp walk(_term, _path, _depth, _ctx, {hits, budget}), do: {hits, budget - 1}

  defp fun(f, path, depth, ctx, acc) do
    {:type, type} = :erlang.fun_info(f, :type)
    {:module, mod} = :erlang.fun_info(f, :module)

    if type == :local do
      {hits, budget} = acc
      {:name, name} = :erlang.fun_info(f, :name)

      hits = add_hit(hits, ctx, %{path: path, module: mod, name: name})

      # the variables it captured may hold more closures
      {:env, env} = :erlang.fun_info(f, :env)
      list(env, 0, ["(captured)" | path], depth + 1, ctx, {hits, budget})
    else
      acc
    end
  end

  defp add_hit(hits, ctx, %{module: mod} = hit),
    do: if(MapSet.member?(ctx.modules, mod), do: [hit | hits], else: hits)

  defp map(:none, _path, _depth, _ctx, acc), do: acc

  defp map({:__struct__, _mod, next}, path, depth, ctx, acc),
    do: map(:maps.next(next), path, depth, ctx, acc)

  defp map({key, value, next}, path, depth, ctx, acc) do
    case walk(value, [key_segment(key) | path], depth, ctx, acc) do
      {_hits, budget} = acc when budget < 0 -> acc
      acc -> map(:maps.next(next), path, depth, ctx, acc)
    end
  end

  defp list([], _i, _path, _depth, _ctx, acc), do: acc
  defp list(_term, _i, _path, _depth, _ctx, {_hits, budget} = acc) when budget < 0, do: acc

  defp list([head | tail], i, path, depth, ctx, acc),
    do: list(tail, i + 1, path, depth, ctx, walk(head, [i | path], depth, ctx, acc))

  # an improper list's tail
  defp list(tail, i, path, depth, ctx, acc), do: walk(tail, [i | path], depth, ctx, acc)

  defp tuple(_t, size, size, _path, _depth, _ctx, acc), do: acc
  defp tuple(_t, _i, _size, _path, _depth, _ctx, {_hits, budget} = acc) when budget < 0, do: acc

  defp tuple(t, i, size, path, depth, ctx, acc),
    do: tuple(t, i + 1, size, path, depth, ctx, walk(elem(t, i), [i | path], depth, ctx, acc))

  defp key_segment(key) when is_atom(key), do: {:key, key}
  defp key_segment(key), do: {:index, key}

  defp render(%{path: path} = hit) do
    %{hit | path: path |> Enum.reverse() |> Enum.map_join(&segment/1)}
  end

  defp segment(root) when is_binary(root) and root != "(captured)", do: root
  defp segment("(captured)"), do: ".(captured)"
  defp segment(i) when is_integer(i), do: ".#{i}"
  defp segment({:key, key}), do: ".#{key}"
  defp segment({:index, key}), do: "[#{key |> inspect(limit: 3) |> String.slice(0, 40)}]"
end
