defmodule Acs.Repo.Migrations.AddRecordJsonToMemories do
  use Ecto.Migration

  # Structured payload for operational record kinds (ledger, cursor, bet):
  # evidence, subject/position, due_at/settlement, contest.
  def change do
    alter table(:acs_memories) do
      add(:record_json, :text)
    end
  end
end
