defmodule Pulse.Hooks do
  @moduledoc """
  `Hotcode.Hook`s, configured in config/runtime.exs (`hooks: [Pulse.Hooks]`).

    * `before_deploy/1` VETOES every deploy while the maintenance flag file exists
      (`elixir ctl.exs maintenance on`): nothing is loaded, nothing changes.
    * `after_deploy/1` and `after_rollback/1` write a line to the hook log (what changed in
      the supervision tree, which application was restarted in place) and announce the move
      to every client in `room:lobby` (a `"notice"` event the checker counts).

  They run inside the deploy, on the node, so they are quick and never raise.
  """
  @behaviour Hotcode.Hook

  @impl true
  def before_deploy(_plan) do
    flag = Application.get_env(:pulse, :maintenance_flag)
    if flag && File.exists?(flag), do: {:error, :maintenance_window}, else: :ok
  end

  @impl true
  def after_deploy(report), do: announce("deployed", report.version, report)

  @impl true
  def after_rollback(report), do: announce("rolled_back", report.rolled_back, report)

  defp announce(event, patch, report) do
    # at boot (stored patches re-applied) the endpoint is not running yet
    live? = Process.whereis(PulseWeb.Endpoint) != nil

    if log = Application.get_env(:pulse, :hook_log) do
      line =
        Enum.join(
          ["#{System.os_time(:millisecond)} #{event} patch #{patch}: pulse v#{Pulse.version()}"] ++
            effects(report),
          "; "
        )

      File.write!(log, line <> if(live?, do: "\n", else: " (while booting)\n"), [:append])
    end

    if live? do
      PulseWeb.Endpoint.broadcast("room:lobby", "notice", %{
        event: event,
        v: Pulse.version(),
        patch: patch,
        id: System.unique_integer([:positive])
      })
    end

    :ok
  end

  # what the deploy did besides loading code
  defp effects(report) do
    tree =
      for {sup, plan} <- Map.get(report, :supervision, %{}),
          kind <- [:added, :changed, :removed],
          (ids = Map.get(plan, kind, [])) != [] do
        ids = Enum.map_join(ids, ", ", &inspect/1)

        # `supervision: :report` only reports what it would do
        if Map.get(plan, :applied, true),
          do: "#{name(sup)}: #{kind} #{ids}",
          else: "#{name(sup)}: NOT APPLIED (supervision: :report): #{kind} #{ids}"
      end

    apps =
      for %{app: app} = r <- Map.get(report, :app_restart, []) do
        restored = r |> Map.get(:restored, []) |> Enum.map_join(", ", &inspect(List.last(&1)))
        lost = Map.get(r, :lost, [])
        "#{app} restarted in place, state restored: #{restored}, lost: #{length(lost)}"
      end

    tree ++ apps
  end

  defp name(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> inspect(name)
      _ -> inspect(pid)
    end
  end
end
