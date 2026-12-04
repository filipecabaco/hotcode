defmodule Pulse.Feed.Lines do
  @moduledoc """
  The feed's ETS table, `:pulse_feed`: one row per open connection, `{socket, lines}`, the
  number of lines that connection has sent. `Pulse.Feed` is its only writer.

  A `Hotcode.Table`, so that:

    * a deploy can change what a row holds: versions/v11 adds a byte count (`upgrade/2`), and
      its rollback takes it out again (`downgrade/2`); versions/v12 has no way back and is
      refused, with the rows untouched;
    * the table outlives its owner: when `Pulse.Feed` is replaced (versions/v9 and its
      rollback), Hotcode's table keeper holds the table and the new process takes it over, rows
      and all, in its `init/1`.
  """
  use Hotcode.Table, vsn: 1, name: :pulse_feed
end
