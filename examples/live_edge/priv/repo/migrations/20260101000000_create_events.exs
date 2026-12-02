defmodule Edge.Repo.Migrations.CreateEvents do
  use Ecto.Migration

  def change do
    create table(:events) do
      add(:conn, :string)
      add(:n, :integer)
      add(:ck, :bigint)
      timestamps(updated_at: false)
    end
  end
end
