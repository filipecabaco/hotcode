defmodule Pulse.Repo.Migrations.AddNifToHits do
  use Ecto.Migration

  # EXPAND: a nullable column, added BEFORE the code that writes it is deployed. The running
  # code ignores it, and it stays when that deploy is rolled back.
  def change do
    alter table(:hits) do
      add(:nif, :integer)
    end
  end
end
