defmodule Demo.Repo.Migrations.CreateReadings do
  use Ecto.Migration

  def change do
    create table(:readings) do
      add(:stream, :string)
      add(:n, :integer)
      add(:value, :float)
      add(:node, :string)
      timestamps(updated_at: false)
    end
  end
end
