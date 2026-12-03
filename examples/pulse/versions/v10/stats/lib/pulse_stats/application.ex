defmodule PulseStats.Application do
  @moduledoc false
  use Application

  # start/2 runs only when the application starts. A deploy that changes it (versions/v10)
  # is refused unless the application is restarted in place.
  @impl true
  def start(_type, _args) do
    # Started before in this VM: this is an in-place restart (Hotcode.AppSwap), and the
    # counter is given its old state right after start/2 returns. Until then it must not
    # count from zero (see PulseStats.Counter).
    restart? = :persistent_term.get(PulseStats, nil) != nil
    # v10: a new start/2 (it says so: ticks report `stats.app` 2). It only runs when the
    # application starts, so this deploy restarts :pulse_stats IN PLACE: signed with
    # `--restart-app pulse_stats`, allowed by `allow_app_restart: [:pulse_stats]`. The
    # counter keeps its state through the restart (Hotcode.AppSwap).
    :persistent_term.put(PulseStats, 2)

    Supervisor.start_link([{PulseStats.Counter, await_state: restart?}],
      strategy: :one_for_one,
      name: PulseStats.Sup
    )
  end
end
