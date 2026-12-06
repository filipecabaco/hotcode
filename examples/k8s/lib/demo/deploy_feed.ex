defmodule Demo.DeployFeed do
  @moduledoc "Hotcode's deploy and rollback telemetry, broadcast to every dashboard."

  def attach do
    :telemetry.attach_many(
      "demo-deploy-feed",
      [[:hotcode, :deploy], [:hotcode, :rollback], [:hotcode, :audit]],
      &__MODULE__.handle/4,
      nil
    )
  end

  def handle([:hotcode, :audit], _, %{event: event} = meta, _)
      when event in [:rejected, :failed, :deploy_crashed, :node_locked, :persist_failed] do
    publish(%{kind: event, detail: Map.get(meta, :reason) |> inspect(limit: 5)})
  end

  # good news: convergence caught this pod up (Hotcode.Cluster.Members), or the boot replay
  # found that the image already contains its stored patches
  def handle([:hotcode, :audit], _, %{event: :cluster_converge_attempt, result: :ok} = meta, _),
    do:
      publish(%{
        kind: :caught_up,
        result: :ok,
        ms: nil,
        detail: "#{inspect(meta[:versions])} from #{meta[:source]}"
      })

  def handle([:hotcode, :audit], _, %{event: :cluster_converge_failed} = meta, _),
    do: publish(%{kind: :catch_up_failed, detail: inspect(meta[:reason], limit: 5)})

  def handle([:hotcode, :audit], _, %{event: :superseded}, _),
    do:
      publish(%{
        kind: :superseded,
        result: :ok,
        ms: nil,
        detail: "the image contains its patches"
      })

  def handle([:hotcode, :audit], _, _, _), do: :ok

  def handle([:hotcode, kind], %{duration_ms: ms}, meta, _) do
    # the health check measures from here: errors after this deploy are this release's
    if kind == :deploy, do: Demo.Health.mark()
    publish(%{kind: kind, result: meta[:result], ms: ms})
  end

  defp publish(event) do
    event =
      Map.merge(event, %{
        node: node(),
        pod: Application.get_env(:demo, :pod),
        version: Demo.version(),
        accent: Demo.accent(),
        at: System.system_time(:millisecond)
      })

    Phoenix.PubSub.broadcast(Demo.PubSub, "demo:deploys", {:deploy, event})
  catch
    _, _ -> :ok
  end
end
