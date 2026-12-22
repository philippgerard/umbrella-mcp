defmodule Mcp.Repos.Mood.Migrations.AddMoodNormalization do
  use Ecto.Migration

  def change do
    alter table(:mood_observations) do
      add :canonical_labels_json, :text, null: false, default: "[]"
      add :label_normalizations_json, :text, null: false, default: "[]"
      add :normalization_review_count, :integer, null: false, default: 0
    end

    create index(:mood_observations, [:normalization_review_count, :local_date],
             name: :idx_mood_observations_normalization_review
           )
  end
end
