defmodule Hotcode.Credo.Funs do
  @moduledoc false
  # AST helpers shared by the Credo rules: is this term (or a literal container around it) an
  # anonymous function or a capture of a LOCAL function, which points at one version of a module?

  @doc false
  # the line of the first closure in `ast`, looking through literal maps, lists, tuples and
  # keyword lists only (a call's arguments are not stored, its result is)
  def closure_line({:fn, meta, _}), do: meta[:line] || 0

  def closure_line({:&, meta, [{:/, _, [{name, _, ctx}, arity]}]})
      when is_atom(name) and is_atom(ctx) and is_integer(arity),
      do: meta[:line] || 0

  # `&Mod.fun/1` is an external function: it always means the current code
  def closure_line({:&, _, [{:/, _, [_, _]}]}), do: nil

  # `&String.upcase(&1)` compiles to the external `&String.upcase/1`
  def closure_line({:&, meta, [expr]}) when not is_integer(expr) do
    if external_capture?(expr), do: nil, else: meta[:line] || 0
  end

  def closure_line({:%{}, _, kvs}), do: first(kvs)
  def closure_line({:%, _, [_, map]}), do: closure_line(map)
  def closure_line({:{}, _, elems}), do: first(elems)
  def closure_line({a, b}), do: first([a, b])
  def closure_line(list) when is_list(list), do: first(list)
  def closure_line(_), do: nil

  @doc false
  def closure?(ast), do: closure_line(ast) != nil

  defp first(terms), do: Enum.find_value(terms, &closure_line/1)

  # `&(&1.field)` and `&(&1.fun(&2))` are anonymous functions, not external captures
  defp external_capture?({{:., _, [{:&, _, _}, _fun]}, _, _}), do: false

  defp external_capture?({{:., _, [_mod, _fun]}, _, args}) when is_list(args) and args != [] do
    args |> Enum.with_index(1) |> Enum.all?(fn {a, i} -> match?({:&, _, [^i]}, a) end)
  end

  defp external_capture?(_), do: false

  @doc false
  # `{:__aliases__, _, [:Jason, :Encoder]}` or an atom -> module name, else nil
  # The parts are atoms already, from the AST of the project's own source that Credo reads: one
  # module name per alias written in that code.
  # sobelow_skip ["DOS.ModuleConcat"]
  def module_name({:__aliases__, _, parts}) when is_list(parts) do
    if Enum.all?(parts, &is_atom/1), do: Module.concat(parts), else: nil
  end

  def module_name(atom) when is_atom(atom), do: atom
  def module_name(_), do: nil

  @doc false
  # the expressions at the top of a module body
  def exprs({:__block__, _, list}), do: list
  def exprs(single), do: [single]

  @doc false
  # does the module body `use`/`@behaviour` one of `mods` (`use Mod` or `use Mod, opts`)
  def uses?(exprs, mods) do
    Enum.any?(exprs, fn
      {:use, _, [mod | _]} -> module_name(mod) in mods
      {:@, _, [{:behaviour, _, [mod]}]} -> module_name(mod) in mods
      _ -> false
    end)
  end
end
