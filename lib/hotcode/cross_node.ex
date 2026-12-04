defmodule Hotcode.CrossNode do
  @moduledoc """
  Finds calls to other nodes whose target a patch removes or adds, for the
  `:cross_node_contract` finding of a plan.

  During a roll, a spread or a canary, some nodes run the new release and some the old one. A
  function called on ANOTHER node must exist there:

    * a function the patch REMOVES (or whose arity it changes) is still called by old nodes:
      they get `:undef` from the nodes already upgraded;
    * a function the patch ADDS and calls remotely is not there on old nodes yet: the new
      nodes get `:undef` from them.

  The call sites are read from the compiled code (`:beam_disasm`, which works on stripped
  beams too). Only calls whose module and function are literal atoms are recognised, which
  keeps false positives low:

      :erpc.call(node, MyApp.Cart, :total, [id])
      :rpc.call(node, MyApp.Cart, :total, [id])
      Node.spawn(node, MyApp.Cart, :total, [id])
      :gen_rpc.call(node, MyApp.Cart, :total, [id])

  plus `:erpc.cast/multicall/multicast/send_request`, `:rpc.cast/multicall/async_call/block_call`,
  `:erlang.spawn/spawn_link/spawn_monitor/spawn_opt` with a node, and
  `:gen_rpc.cast/async_call/multicall`. The arity is known when the argument list is a literal
  or built in place (`[a, b]`); otherwise any arity of that name matches.

  Not seen: an MFA kept in a variable, config (`config :my_app, job: {M, :f, []}`) or a
  message, and messages sent to `{name, node}` (`GenServer.call/3`): the shape of a message is
  a contract this check does not read.
  """

  # {module, function, arity} => positions of the M, F and A argument registers
  @remote %{
    {:erpc, :call, 4} => [1, 2, 3],
    {:erpc, :call, 5} => [1, 2, 3],
    {:erpc, :cast, 4} => [1, 2, 3],
    {:erpc, :multicall, 4} => [1, 2, 3],
    {:erpc, :multicall, 5} => [1, 2, 3],
    {:erpc, :multicast, 4} => [1, 2, 3],
    {:erpc, :send_request, 4} => [1, 2, 3],
    {:erpc, :send_request, 6} => [1, 2, 3],
    {:rpc, :call, 4} => [1, 2, 3],
    {:rpc, :call, 5} => [1, 2, 3],
    {:rpc, :block_call, 4} => [1, 2, 3],
    {:rpc, :block_call, 5} => [1, 2, 3],
    {:rpc, :cast, 4} => [1, 2, 3],
    {:rpc, :async_call, 4} => [1, 2, 3],
    {:rpc, :multicall, 3} => [0, 1, 2],
    {:rpc, :multicall, 5} => [1, 2, 3],
    {:rpc, :eval_everywhere, 3} => [0, 1, 2],
    {:rpc, :eval_everywhere, 4} => [1, 2, 3],
    {:erlang, :spawn, 4} => [1, 2, 3],
    {:erlang, :spawn_link, 4} => [1, 2, 3],
    {:erlang, :spawn_monitor, 4} => [1, 2, 3],
    {:erlang, :spawn_opt, 5} => [1, 2, 3],
    {:gen_rpc, :call, 4} => [1, 2, 3],
    {:gen_rpc, :call, 5} => [1, 2, 3],
    {:gen_rpc, :call, 6} => [1, 2, 3],
    {:gen_rpc, :cast, 4} => [1, 2, 3],
    {:gen_rpc, :cast, 5} => [1, 2, 3],
    {:gen_rpc, :async_call, 4} => [1, 2, 3],
    {:gen_rpc, :multicall, 3} => [0, 1, 2],
    {:gen_rpc, :multicall, 5} => [1, 2, 3],
    {:gen_rpc, :eval_everywhere, 3} => [0, 1, 2]
  }

  # :rpc.multicall/4 is both (Nodes, M, F, A) and (M, F, A, Timeout)
  @ambiguous %{
    {:rpc, :multicall, 4} => [[1, 2, 3], [0, 1, 2]],
    {:gen_rpc, :multicall, 4} => [[1, 2, 3], [0, 1, 2]],
    {:gen_rpc, :eval_everywhere, 4} => [[1, 2, 3], [0, 1, 2]]
  }

  @max_callers 5_000

  @typedoc "A remote call site: `arity` is nil when the argument list is not known."
  @type call :: %{
          caller: module(),
          module: module(),
          function: atom(),
          arity: non_neg_integer() | nil,
          via: String.t()
        }

  @doc """
  The remote calls in a beam whose module and function are literal atoms.

  Returns `[]` for a binary that cannot be disassembled.
  """
  @spec remote_calls(binary()) :: [call()]
  def remote_calls(binary) when is_binary(binary) do
    case :beam_disasm.file(binary) do
      {:beam_file, caller, _exports, _attrs, _info, code} ->
        code
        |> Enum.flat_map(fn {:function, _name, _arity, _entry, instructions} ->
          scan(instructions, %{}, caller, [])
        end)
        |> Enum.uniq()

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # regs: %{x_index => {:atom, a} | {:len, n}}
  defp scan([], _regs, _caller, acc), do: acc

  defp scan([{:move, {:atom, a}, {:x, n}} | rest], regs, caller, acc),
    do: scan(rest, Map.put(regs, n, {:atom, a}), caller, acc)

  defp scan([{:move, nil, {:x, n}} | rest], regs, caller, acc),
    do: scan(rest, Map.put(regs, n, {:len, 0}), caller, acc)

  defp scan([{:move, {:literal, list}, {:x, n}} | rest], regs, caller, acc) when is_list(list),
    do: scan(rest, Map.put(regs, n, list_len(list)), caller, acc)

  defp scan([{:move, {:x, from}, {:x, n}} | rest], regs, caller, acc),
    do: scan(rest, put_or_delete(regs, n, Map.get(regs, from)), caller, acc)

  defp scan([{:put_list, _head, tail, {:x, n}} | rest], regs, caller, acc),
    do: scan(rest, put_or_delete(regs, n, cons(tail, regs)), caller, acc)

  defp scan([{:swap, {:x, a}, {:x, b}} | rest], regs, caller, acc) do
    regs = regs |> put_or_delete(a, Map.get(regs, b)) |> put_or_delete(b, Map.get(regs, a))
    scan(rest, regs, caller, acc)
  end

  defp scan([{call, arity, {:extfunc, m, f, arity}} | rest], regs, caller, acc)
       when call in [:call_ext, :call_ext_only, :call_ext_last],
       do: scan(rest, %{}, caller, remote(caller, {m, f, arity}, regs) ++ acc)

  defp scan(
         [{:call_ext_last, arity, {:extfunc, m, f, arity}, _dealloc} | rest],
         regs,
         caller,
         acc
       ),
       do: scan(rest, %{}, caller, remote(caller, {m, f, arity}, regs) ++ acc)

  defp scan([other | rest], regs, caller, acc),
    do: scan(rest, forget(regs, other), caller, acc)

  defp list_len(list) do
    if :proper == proper(list), do: {:len, length(list)}, else: nil
  end

  defp proper([]), do: :proper
  defp proper([_ | t]), do: proper(t)
  defp proper(_), do: :improper

  defp cons(nil, _regs), do: {:len, 1}
  defp cons({:literal, list}, _regs) when is_list(list), do: bump(list_len(list))
  defp cons({:x, n}, regs), do: bump(Map.get(regs, n))
  defp cons(_, _regs), do: nil

  defp bump({:len, n}), do: {:len, n + 1}
  defp bump(_), do: nil

  defp put_or_delete(regs, n, nil), do: Map.delete(regs, n)
  defp put_or_delete(regs, n, value), do: Map.put(regs, n, value)

  # Any other instruction: labels and calls end what is known; anything that names an x
  # register may have written it, so it is forgotten (unknown is safe: no finding).
  defp forget(_regs, {:label, _}), do: %{}

  defp forget(regs, instruction) when is_tuple(instruction) do
    if elem(instruction, 0) in [
         :call,
         :call_only,
         :call_last,
         :call_fun,
         :call_fun2,
         :apply,
         :apply_last
       ] do
      %{}
    else
      Map.drop(regs, x_regs(instruction, []))
    end
  end

  defp forget(regs, _), do: regs

  defp x_regs({:x, n}, acc) when is_integer(n), do: [n | acc]
  defp x_regs(t, acc) when is_tuple(t), do: t |> Tuple.to_list() |> x_regs(acc)
  defp x_regs([h | t], acc), do: x_regs(t, x_regs(h, acc))
  defp x_regs(_, acc), do: acc

  defp remote(caller, mfa, regs) do
    mfa
    |> positions()
    |> Enum.find_value([], &remote_at(&1, caller, mfa, regs))
  end

  defp positions(mfa) do
    case @remote do
      %{^mfa => pos} -> [pos]
      _ -> Map.get(@ambiguous, mfa, [])
    end
  end

  defp remote_at([pm, pf, pa], caller, {rm, rf, ra}, regs) do
    with {:atom, m} when m != nil <- Map.get(regs, pm),
         {:atom, f} when f != nil <- Map.get(regs, pf) do
      arity = known_len(Map.get(regs, pa))
      [%{caller: caller, module: m, function: f, arity: arity, via: "#{rm}:#{rf}/#{ra}"}]
    else
      _ -> nil
    end
  end

  defp known_len({:len, n}), do: n
  defp known_len(_), do: nil

  @doc false
  # The `:cross_node_contract` findings of a patch. `callers` is a list of `{module, binary}`:
  # the code the node runs now (old nodes still run it during a roll); the patch's own new
  # binaries are read too.
  @spec findings(Hotcode.Bundle.t(), [module()], (-> [{module(), binary()}])) :: [map()]
  def findings(bundle, changed, callers) do
    {removed, added} = export_changes(bundle, changed)

    from_old =
      if removed == %{} do
        []
      else
        for {_mod, bin} <- Enum.take(callers.(), @max_callers),
            call <- remote_calls(bin),
            hit = hit(call, removed),
            do: {:removed, call, hit}
      end

    from_new =
      if removed == %{} and added == %{} do
        []
      else
        for mod <- changed,
            call <- remote_calls(bundle.modules[mod].binary),
            {kind, set} <- [removed: removed, added: added],
            hit = hit(call, set),
            do: {kind, call, hit}
      end

    (from_old ++ from_new)
    |> Enum.uniq_by(fn {kind, call, {f, a}} -> {kind, call.caller, call.module, f, a} end)
    |> Enum.sort_by(fn {kind, call, {f, a}} -> {call.module, f, a, kind, call.caller} end)
    |> Enum.map(&finding/1)
  end

  # %{module => [{fun, arity}]} for exports removed from loaded modules and exports added
  # (every export of a new module)
  defp export_changes(bundle, changed) do
    Enum.reduce(changed, {%{}, %{}}, &export_change(&1, &2, bundle))
  end

  defp export_change(mod, {removed, added}, bundle) do
    case :beam_lib.chunks(bundle.modules[mod].binary, [:exports]) do
      {:ok, {_, [exports: new]}} ->
        old = loaded_exports(mod)
        skip = [module_info: 0, module_info: 1, __info__: 1]
        gone = (old -- new) -- skip
        fresh = (new -- old) -- skip

        {put_unless_empty(removed, mod, gone), put_unless_empty(added, mod, fresh)}

      _ ->
        {removed, added}
    end
  end

  defp loaded_exports(mod),
    do: if(:erlang.module_loaded(mod), do: mod.module_info(:exports), else: [])

  defp put_unless_empty(map, _mod, []), do: map
  defp put_unless_empty(map, mod, list), do: Map.put(map, mod, list)

  defp hit(%{module: m, function: f, arity: a}, set) do
    Enum.find(Map.get(set, m, []), fn {ef, ea} -> ef == f and (a == nil or a == ea) end)
  end

  defp finding({kind, call, {f, a}}) do
    target = "#{inspect(call.module)}.#{f}/#{a}"

    what = contract_change(kind, call, target)

    arity =
      if call.arity == nil, do: " (the call's arity is not known: matched by name)", else: ""

    Hotcode.Analyzer.finding(
      :warn,
      call.module,
      :cross_node_contract,
      what <>
        arity <>
        ". Change a cross-node contract in three releases: add the new function, switch callers " <>
        "gated by Hotcode.Cluster.applied?/1, remove the old one"
    )
    |> Map.merge(%{caller: call.caller, function: "#{f}/#{a}", change: kind})
  end

  defp contract_change(:removed, call, target) do
    "#{inspect(call.caller)} calls #{target} on other nodes (#{call.via}) and this patch removes it: " <>
      "while the roll runs, a node on the old release calling an upgraded one gets :undef"
  end

  defp contract_change(:added, call, target) do
    "#{inspect(call.caller)} calls #{target} on other nodes (#{call.via}) and this patch adds it: " <>
      "an upgraded node calling one still on the old release gets :undef"
  end
end
