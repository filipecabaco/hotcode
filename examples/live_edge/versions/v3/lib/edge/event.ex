defmodule Edge.Event do
  @moduledoc "One row per counted request. Version 3: also records which algorithm computed the checksum."
  use Ecto.Schema

  schema "events" do
    field(:conn, :string)
    field(:n, :integer)
    field(:ck, :integer)
    field(:algo, :string)
    timestamps(updated_at: false)
  end
end
