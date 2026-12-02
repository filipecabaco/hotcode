defmodule Edge.Event do
  @moduledoc "One row per counted request. Version 1."
  use Ecto.Schema

  schema "events" do
    field(:conn, :string)
    field(:n, :integer)
    field(:ck, :integer)
    timestamps(updated_at: false)
  end
end
