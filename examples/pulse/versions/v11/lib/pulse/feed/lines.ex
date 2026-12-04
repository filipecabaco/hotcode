defmodule Pulse.Feed.Lines do
  @moduledoc """
  The feed's ETS table, `:pulse_feed`: one row per open connection. `Pulse.Feed` is its only
  writer.

  v11: a row also counts the bytes the connection has sent, `{socket, lines, bytes}`. The
  deploy rewrites every row through `upgrade/2` while `Pulse.Feed` (changed in the same patch)
  is suspended; a rollback runs `downgrade/2` first, then loads the old code.
  """
  use Hotcode.Table, vsn: 2, name: :pulse_feed

  # the bytes sent before this release were not counted: they start at 0
  @impl true
  def upgrade(1, {socket, lines}), do: {socket, lines, 0}

  @impl true
  def downgrade(2, {socket, lines, _bytes}), do: {socket, lines}
end
