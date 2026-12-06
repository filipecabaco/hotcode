defmodule Demo.Reporter do
  @moduledoc """
  One per node. Once a second it broadcasts what this node runs and serves to every dashboard
  in the cluster: version, clients, readings per second, and the Postgres backends its pool
  holds (the same backend pids before and after a deploy prove the connections were kept).
  """
  # versioned from the first release, so that a later one can change what its state means
  # v3: the history changes MEANING: each sample becomes {readings, unix ms}. Every live
  # Reporter is converted by upgrade/2 on deploy, and back by downgrade/2 on rollback.
  # v6: and the state gains a memory history (vsn 3). Deploying from v1 runs upgrade(1) then
  # upgrade(2); rolling back runs downgrade(3) then downgrade(2).
  # v9: REFUSED ON PURPOSE. upgrade(3, _) raises on the live state, so every node refuses the
  # deploy, puts everything back and keeps running what it ran.
  use Hotcode.Versioned, vsn: 4

  @every 1_000
  @keep 60

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    # history: {readings in that second, unix ms}, newest first
    {:ok, %{booted: System.system_time(:millisecond), rows: 0, history: [], mem_history: []}}
  end

  @impl true
  def upgrade(1, s), do: %{s | history: Enum.map(s.history, &{&1, nil})}

  def upgrade(2, s), do: Map.put(s, :mem_history, [])

  def upgrade(3, s),
    do: Map.put(s, :peak_mem, Enum.max(s.mem_history) / length(s.history -- s.history))

  @impl true
  def downgrade(4, s), do: Map.delete(s, :peak_mem)
  def downgrade(3, s), do: Map.delete(s, :mem_history)
  def downgrade(2, s), do: %{s | history: Enum.map(s.history, fn {rate, _} -> rate end)}

  @impl true
  def handle_info(:report, s) do
    rows = :counters.get(:persistent_term.get({Demo, :rows}), 1)
    rate = rows - s.rows
    sample = {rate, System.system_time(:millisecond)}
    mem = div(:erlang.memory(:total), 1_048_576)

    s = %{
      s
      | rows: rows,
        history: Enum.take([sample | s.history], @keep),
        mem_history: Enum.take([mem | s.mem_history], @keep)
    }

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
      mem_history: Enum.reverse(s.mem_history),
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
