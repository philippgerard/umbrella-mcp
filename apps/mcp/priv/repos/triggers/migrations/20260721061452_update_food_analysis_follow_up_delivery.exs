defmodule Mcp.Repos.Triggers.Migrations.UpdateFoodAnalysisFollowUpDelivery do
  use Ecto.Migration

  @legacy_template "Background analysis for food entry {{entry_id}} finished with status {{status}} on {{local_date}}. Fetch the entry with food_get_entry. Prepare a concise summary of estimated calories, protein, carbohydrates, and fat. If the status is needs_review or partial, label the numbers as estimates that may need review. If it is failed or unanalyzed, explain that no macros were produced and mention food_reanalyze_entry as the retry path."
  @delivery_template "Background analysis for food entry {{entry_id}} finished with status {{status}} on {{local_date}}. Fetch the entry with food_get_entry. Prepare a concise summary of estimated calories, protein, carbohydrates, and fat. Return the summary only as the automation result; do not contact an external recipient unless an operator has explicitly customized this trigger. If the status is needs_review or partial, label the numbers as estimates that may need review. If it is failed or unanalyzed, explain that no macros were produced and mention food_reanalyze_entry as the retry path."

  def up do
    replace_template(@legacy_template, @delivery_template)
  end

  def down do
    replace_template(@delivery_template, @legacy_template)
  end

  defp replace_template(from, to) do
    execute("""
    UPDATE triggers
    SET payload_template = #{sql_literal(to)},
        updated_at = datetime('now')
    WHERE name = 'food-photo-analysis-follow-up'
      AND kind = 'event'
      AND event_topic = 'food.entry.analysis_completed'
      AND action = 'prompt'
      AND payload_template = #{sql_literal(from)}
    """)
  end

  defp sql_literal(value), do: "'" <> String.replace(value, "'", "''") <> "'"
end
