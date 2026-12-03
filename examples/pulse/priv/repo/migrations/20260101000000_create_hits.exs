defmodule Pulse.Repo.Migrations.CreateHits do
  use Ecto.Migration

  def change do
    create table(:hits) do
      add(:client, :string)
      add(:n, :integer)
      add(:ck, :bigint)
      timestamps(updated_at: false)
    end
  end
end
