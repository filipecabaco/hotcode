defmodule Hotcode.Rollout do
  @moduledoc """
  Rolls a patch across nodes one at a time, gating each step on a health check
  (`Hotcode.Health`), and undoing the nodes already done if a later one fails.

  Distribution (`:erpc`) is the transport between nodes, so the Erlang cookie is
  the trust boundary inside the cluster. Authenticity of an upload is checked at
  the edge (`Hotcode.Server`).

  Options: `:force` (ignore analyzer blocks), `:scope` (`:cluster` default, or
  `:local`), `:health` (`fn node -> :ok | {:error, term}`), `:settle` (ms to wait
  before the health check, default `config :hotcode, settle: 0`).
  """

  # a deploy that restarts applications can take minutes; configurable per fleet
  defp call_timeout, do: Application.get_env(:hotcode, :node_timeout, 600_000)

  @doc "Entry point used by the HTTP endpoint and the CLI: rolls across this node and its peers."
  def deploy_cluster(binary, opts \\ []), do: roll(binary, nodes(opts), opts)

  @doc "Rolls back on every node. Each node verifies the signed rollback itself."
  def rollback_cluster(envelope, opts \\ []),
    do:
      Map.new(nodes(opts), fn n -> {n, call(n, Hotcode.Loader, :rollback_signed, [envelope])} end)

  def status_cluster(opts \\ []),
    do: Map.new(nodes(opts), fn n -> {n, call(n, Hotcode.Loader, :status, [])} end)

  def nodes(opts) do
    case Keyword.get(opts, :scope, :cluster) do
      :local -> [node()]
      _ -> [node() | Enum.filter(Node.list(), &runs_loader?/1)]
    end
  end

  # Tooling nodes (the mix task's own node, remote shells, observers) join the
  # cluster too and must not be treated as deploy targets.
  defp runs_loader?(node) do
    :erpc.call(node, Process, :whereis, [Hotcode.Loader], 5_000) != nil
  catch
    _, _ -> false
  end

  def roll(binary, nodes, opts \\ []) do
    health = Keyword.get(opts, :health, &default_health/1)
    settle = Keyword.get(opts, :settle, Application.get_env(:hotcode, :settle, 0))
    deploy_opts = Keyword.take(opts, [:force])
    do_roll(nodes, [], binary, deploy_opts, health, settle)
  end

  defp do_roll([], done, _, _, _, _), do: {:ok, Enum.reverse(done)}

  defp do_roll([node | rest], done, binary, deploy_opts, health, settle) do
    case call(node, Hotcode.Loader, :deploy_binary, [binary, deploy_opts]) do
      {:ok, report} ->
        done = [{node, report} | done]
        if settle > 0, do: Process.sleep(settle)

        case health.(node) do
          :ok -> do_roll(rest, done, binary, deploy_opts, health, settle)
          {:error, reason} -> fail(node, :health, reason, done)
        end

      # The node may still be working, and may finish and commit. Rolling it back
      # blindly could undo a deploy we have not seen the result of, so it is reported
      # for the operator instead and only the nodes that definitely finished are undone.
      {:error, {:erpc, :timeout}} ->
        failure = fail(node, :timeout, :timed_out_state_unknown, done)
        {:error, Map.put(elem(failure, 1), :needs_attention, [node])}

      {:error, reason} ->
        fail(node, :deploy, reason, done)
    end
  end

  # Only nodes where something actually changed have anything to roll back.
  defp fail(node, stage, reason, done) do
    rolled_back =
      for {n, %{changed: changed, removed: removed}} <- done, changed != [] or removed != [] do
        {n, call(n, Hotcode.Loader, :rollback, [])}
      end

    {:error, %{node: node, stage: stage, reason: reason, rolled_back: rolled_back}}
  end

  defp default_health(node), do: call(node, Hotcode.Health, :check, [])

  defp call(node, mod, fun, args) do
    :erpc.call(node, mod, fun, args, call_timeout())
  catch
    :error, {:erpc, reason} -> {:error, {:erpc, reason}}
    :exit, reason -> {:error, {:exit, reason}}
  end
end
