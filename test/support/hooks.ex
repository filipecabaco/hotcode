defmodule Hotcode.Fixtures.SlowHook do
  @moduledoc false
  # A `before_deploy` hook that takes its time (`config :hotcode, slow_hook_ms:`), like a hook
  # that drains connections or warms a cache. The preflight and the dry run consult the hook too,
  # so the first `slow_hook_skip` calls (default 2) answer at once and only the real deploy's is slow.
  @behaviour Hotcode.Hook

  @impl true
  def before_deploy(_plan) do
    calls = Application.get_env(:hotcode, :slow_hook_calls, 0)
    Application.put_env(:hotcode, :slow_hook_calls, calls + 1)

    if calls >= Application.get_env(:hotcode, :slow_hook_skip, 2),
      do: Process.sleep(Application.get_env(:hotcode, :slow_hook_ms, 0))

    :ok
  end
end
