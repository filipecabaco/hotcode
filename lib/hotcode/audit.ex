defmodule Hotcode.Audit do
  @moduledoc """
  Every deploy attempt, accepted or refused, leaves a trace in three places:

    * `Logger` at `:notice`
    * telemetry `[:hotcode, :audit]` (measurements `%{}`, metadata `%{event:, ...}`)
      so you can alert on `:rejected` / `:lockout`
    * an append-only JSON-lines file, `audit.log` in `:store_dir`, when configured

  Events:

    * deploys: `:deployed`, `:rolled_back`, `:rejected`, `:failed`, `:rollback_requested`,
      `:deploy_crashed`, `:app_restore_degraded`
    * the node: `:lockout`, `:node_locked`, `:persist_failed`, `:superseded` (stored patches the
      release already contains)
    * `Hotcode.Cluster.Members`: `:cluster_diverged`, `:cluster_converged`, `:cluster_node_down`,
      `:cluster_converge_attempt`, `:cluster_converge_failed`, `:cluster_cannot_converge`,
      `:cluster_auto_rollback` (with `via: :spread_halt` for the undo of a halted release),
      `:cluster_auto_rollback_failed`
    * `Hotcode.Spread`: `:spread_canary_passed`, `:spread_promoted`, `:spread_infected`,
      `:spread_failed`, `:spread_halted`, `:spread_done`, `:spread_promote_signed`,
      `:spread_resumed`, `:spread_resume_signed`, `:spread_pushed`
  """

  require Logger

  @doc """
  Records one event. `opts[:file]` (default `true`) controls the `audit.log` entry; it is
  `false` for unauthenticated noise that anyone could use to grow the file.
  """
  @spec record(atom(), map(), keyword()) :: :ok
  def record(event, meta \\ %{}, opts \\ []) do
    meta =
      Map.merge(
        %{event: event, node: node(), at: DateTime.utc_now() |> DateTime.to_iso8601()},
        meta
      )

    Logger.notice("hotcode audit: #{inspect(meta)}")
    :telemetry.execute([:hotcode, :audit], %{}, meta)
    # unauthenticated noise (anyone can send garbage) must not grow the file
    if Keyword.get(opts, :file, true), do: write(meta)
    :ok
  end

  # The path is `store_dir` (operator configuration) and a fixed file name: no part of it comes
  # from the event.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(meta) do
    with dir when is_binary(dir) <- Hotcode.Store.dir() do
      File.mkdir_p!(dir)
      line = meta |> Map.new(fn {k, v} -> {k, printable(v)} end) |> Hotcode.JSON.encode!()
      File.write(Path.join(dir, "audit.log"), line <> "\n", [:append])
    end

    :ok
  rescue
    _ -> :ok
  end

  defp printable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp printable(v) when is_atom(v), do: Atom.to_string(v)
  defp printable(v) when is_list(v), do: Enum.map(v, &printable/1)
  defp printable(v), do: inspect(v)
end
