defmodule Pulse.Hit do
  @moduledoc "One row per counted request."
  use Ecto.Schema

  schema "hits" do
    field(:client, :string)
    field(:n, :integer)
    field(:ck, :integer)
    timestamps(updated_at: false)
  end

  def record(client, n, ck) do
    Pulse.Repo.insert!(%__MODULE__{client: client, n: n, ck: ck})
    :ok
  end
end
