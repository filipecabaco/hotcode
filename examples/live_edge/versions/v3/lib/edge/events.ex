defmodule Edge.Events do
  @moduledoc "Writes and counts `Edge.Event` rows."
  import Ecto.Query

  def record(conn, n, ck, algo \\ nil) do
    Edge.Repo.insert!(%Edge.Event{conn: conn, n: n, ck: ck, algo: algo})
    :ok
  end

  def count, do: Edge.Repo.aggregate(Edge.Event, :count)

  def recent(limit \\ 5),
    do: Edge.Repo.all(from(e in Edge.Event, order_by: [desc: e.id], limit: ^limit))
end
