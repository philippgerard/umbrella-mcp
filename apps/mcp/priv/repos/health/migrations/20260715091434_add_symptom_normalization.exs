defmodule Mcp.Repos.Health.Migrations.AddSymptomNormalization do
  use Ecto.Migration

  def change do
    alter table(:symptom_observations) do
      add :canonical_symptom, :text
      add :canonical_key, :text
      add :normalization_status, :text, null: false, default: "unmapped"
      add :normalization_method, :text, null: false, default: "none"
      add :normalization_confidence, :text
      add :normalization_suggestion, :text
      add :normalization_model, :text
      add :normalization_version, :integer, null: false, default: 1
    end

    create index(:symptom_observations, [:canonical_key, :local_date],
             name: :idx_symptom_observations_canonical_date
           )

    create index(:symptom_observations, [:normalization_status, :local_date],
             name: :idx_symptom_observations_normalization_review
           )
  end
end
