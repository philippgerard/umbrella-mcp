defmodule Mcp.Repos.Triggers.Migrations.AddFoodAnalysisFollowUpTrigger do
  use Ecto.Migration

  def up do
    # Photo logging returns a durable receipt before the vision pipeline finishes.
    # The example is disabled until an operator reviews its prompt and configures
    # the automation wake endpoint. The event contains only scalar identifiers;
    # the automation retrieves the entry through food_get_entry.
    execute("""
    INSERT OR IGNORE INTO triggers
      (name, enabled, kind, event_topic, filters, once_per_subject, action,
       payload_template, cooldown_minutes)
    VALUES
      ('food-photo-analysis-follow-up', 0, 'event',
       'food.entry.analysis_completed', '[]', 1, 'prompt',
       'Background analysis for food entry {{entry_id}} finished with status {{status}} on {{local_date}}. Fetch the entry with food_get_entry. Prepare a concise summary of estimated calories, protein, carbohydrates, and fat. Return the summary only as the automation result; do not contact an external recipient unless an operator has explicitly customized this trigger. If the status is needs_review or partial, label the numbers as estimates that may need review. If it is failed or unanalyzed, explain that no macros were produced and mention food_reanalyze_entry as the retry path.',
       0)
    """)
  end

  def down do
    execute("DELETE FROM triggers WHERE name = 'food-photo-analysis-follow-up'")
  end
end
