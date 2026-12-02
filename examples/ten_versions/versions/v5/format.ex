defmodule TenVersions.Format do
  @moduledoc "Version 5 only: builds a reply line from key/value pairs."

  def line(vsn, pairs) do
    "v#{vsn} " <> Enum.map_join(pairs, " ", fn {k, v} -> "#{k}=#{v}" end)
  end
end
