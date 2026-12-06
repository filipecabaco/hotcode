defmodule Demo.Stream do
  @moduledoc """
  One client's stream, kept in its channel (`socket.assigns.stream`) for as long as it stays
  connected. Every reading bumps `n`; the client checks that `n` only ever rises by one, so
  state lost or reset by a deploy shows up on the dashboard as an error.
  """
  # v2: `peak` is new. Every live channel's struct gains it on deploy (Hotcode migrates it in
  # place, with the default), and loses it again on rollback.
  # v5: `recent` keeps the last 12 readings. Migrated into every live channel with [].
  defstruct id: nil, n: 0, sum: 0.0, last: 0.0, peak: 0.0, recent: []

  # v10: a deliberate REGRESSION. Every 20th reading skips a number; the clients notice at once
  # and the dashboard turns red. Roll it back.
  def add(%__MODULE__{} = s, value) do
    step = if rem(s.n, 20) == 19, do: 2, else: 1

    %{
      s
      | n: s.n + step,
        sum: s.sum + value,
        last: value,
        peak: max(s.peak, value),
        recent: Enum.take([value | s.recent], 12)
    }
  end

  @doc "Written for every reading: one row in Postgres."
  def record(%__MODULE__{} = s) do
    Demo.Repo.insert_all("readings", [
      %{
        stream: s.id,
        n: s.n,
        value: s.last,
        node: Atom.to_string(node()),
        inserted_at: NaiveDateTime.utc_now(:second)
      }
    ])

    :counters.add(:persistent_term.get({Demo, :rows}), 1, 1)
    :ok
  end

  def reply(%__MODULE__{} = s), do: %{v: Demo.version(), n: s.n, avg: avg(s), peak: s.peak}

  @doc "What the dashboard shows for this client (kept in the `Demo.Streams` registry)."
  def summary(%__MODULE__{} = s, client) do
    %{
      id: s.id,
      n: s.n,
      last: s.last,
      avg: avg(s),
      peak: Float.round(s.peak, 1),
      recent: Enum.reverse(s.recent),
      v: Demo.version(),
      accent: Demo.accent(),
      reconnects: client["reconnects"] || 0,
      errors: client["errors"] || 0
    }
  end

  defp avg(%{n: 0}), do: 0.0
  defp avg(s), do: Float.round(s.sum / s.n, 2)
end
