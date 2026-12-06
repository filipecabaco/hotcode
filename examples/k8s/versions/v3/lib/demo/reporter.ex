defmodule Demo.Reporter do
  @moduledoc """
  One per node. Once a second it broadcasts what this node runs and serves to every dashboard
  in the cluster: version, clients, readings per second, and the Postgres backends its pool
  holds (the same backend pids before and after a deploy prove the connections were kept).
  """
  # versioned from the first release, so that a later one can change what its state means
  # v3: the history changes MEANING: each sample becomes {readings, unix ms}. Every live
  # Reporter is converted by upgrade/2 on deploy, and back by downgrade/2 on rollback.
  use Hotcode.Versioned, vsn: 2

  @every 1_000
  @keep 60

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    # history: {readings in that second, unix ms}, newest first
    {:ok, %{booted: System.system_time(:millisecond), rows: 0, history: []}}
  end

  @impl true
  def upgrade(1, s), do: %{s | history: Enum.map(s.history, &{&1, nil})}

  @impl true
  def downgrade(2, s), do: %{s | history: Enum.map(s.history, fn {rate, _} -> rate end)}

  @impl true
  def handle_info(:report, s) do
    rows = :counters.get(:persistent_term.get({Demo, :rows}), 1)
    rate = rows - s.rows
    sample = {rate, System.system_time(:millisecond)}
    s = %{s | rows: rows, history: Enum.take([sample | s.history], @keep)}

    Phoenix.PubSub.broadcast(Demo.PubSub, "demo:nodes", {:report, report(s, rate)})
    schedule()
    {:noreply, s}
  end

  defp report(s, rate) do
    %{
      node: node(),
      pod: Application.get_env(:demo, :pod),
      version: Demo.version(),
      accent: Demo.accent(),
      uptime_s: div(System.system_time(:millisecond) - s.booted, 1000),
      processes: :erlang.system_info(:process_count),
      memory_mb: div(:erlang.memory(:total), 1_048_576),
      rate: rate,
      history: s.history |> Enum.reverse() |> Enum.map(&elem(&1, 0)),
      streams: Registry.select(Demo.Streams, [{{:_, :_, :"$1"}, [], [:"$1"]}]),
      db: backends(),
      at: System.system_time(:millisecond)
    }
  end

  defp backends do
    app = "demo/#{Application.get_env(:demo, :pod)}"

    case Demo.Repo.query(
           "SELECT pid, backend_start FROM pg_stat_activity WHERE application_name = $1 ORDER BY pid",
           [app]
         ) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [pid, since] -> %{pid: pid, since: since} end)
      _ -> []
    end
  end

  defp schedule, do: Process.send_after(self(), :report, @every)
end
