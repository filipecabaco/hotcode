defmodule Pulse.Feed.Lines do
  @moduledoc """
  The feed's ETS table, `:pulse_feed`: one row per open connection. `Pulse.Feed` is its only
  writer.

  v12: a row also says when the connection last sent a line, `{socket, lines, bytes, last_at}`.
  """
  use Hotcode.Table, vsn: 3, name: :pulse_feed

  @impl true
  def migrate(1, {socket, lines}), do: {socket, lines, 0}
  def migrate(2, {socket, lines, bytes}), do: {socket, lines, bytes, 0}

  # THE MISTAKE: downgrade(3, _) was forgotten, so this release could not be rolled back. The
  # node migrates the rows, runs a sample back down the chain, finds no clause, puts the rows
  # back as they were and refuses the release.
  @impl true
  def downgrade(2, {socket, lines, _bytes}), do: {socket, lines}
end
