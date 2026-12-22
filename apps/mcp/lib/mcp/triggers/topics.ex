defmodule Mcp.Triggers.Topics do
  @moduledoc """
  Code-owned catalog of the domain-event topics triggers may listen on —
  deny-by-default, mirroring the tools registry: a context cannot emit (and a
  trigger cannot reference) a topic that is not declared here. Each entry
  declares the payload fields available to filters AND to `{{field}}` template
  interpolation (short scalars only — NEVER document body text; the woken agent
  fetches content itself, which is the prompt-injection boundary), plus the
  `subject` field used for once-per-subject dedup.

  Emitters live at the shared write chokepoints of each context (the health
  upserts, the approvals terminal transitions, …) so manual tools and sync
  workers fire alike; sync backfill runs suppress per-row emits.
  """

  @topics [
    %{
      "topic" => "vault.document.ingested",
      "context" => "vault",
      "subject" => "id",
      "fields" => ~w(id filename content_type byte_size ingest_source),
      "description" => "A document was added to the vault (before OCR/classification)."
    },
    %{
      "topic" => "vault.document.classified",
      "context" => "vault",
      "subject" => "id",
      "fields" => ~w(id filename title doctype correspondent doc_date language page_count),
      "description" =>
        "A vault document finished OCR + classification (doctype/title/date now set)."
    },
    %{
      "topic" => "vault.document.failed",
      "context" => "vault",
      "subject" => "id",
      "fields" => ~w(id filename stage last_error),
      "description" => "A vault document's pipeline failed (stage + error attached)."
    },
    %{
      "topic" => "approval.resolved",
      "context" => "approvals",
      "subject" => "id",
      "fields" => ~w(id tool status connection_id notional_usd),
      "description" =>
        "A staged sensitive action reached a terminal state: status is executed, error, denied, or expired. (The momentary approved state is not emitted — it always proceeds straight to execution.)"
    },
    %{
      "topic" => "approval.auto_executed",
      "context" => "approvals",
      "subject" => "id",
      "fields" => ~w(id tool status connection_id notional_usd),
      "description" =>
        "A delegated policy auto-executed a sensitive action without a passkey ceremony; status is ok or error. Fires in addition to approval.resolved."
    },
    %{
      "topic" => "health.biometric.recorded",
      "context" => "health",
      "subject" => "key",
      "fields" =>
        ~w(key source local_date recovery_score hrv_rmssd_ms rhr_bpm sleep_minutes sleep_efficiency strain operation),
      "description" =>
        "A daily biometric row was written (whoop/withings sync or manual upsert). key is source|local_date, so once-per-subject means once per source per day. Incremental syncs re-upsert a sliding window — use once_per_subject or a cooldown."
    },
    %{
      "topic" => "health.body.measured",
      "context" => "health",
      "subject" => "source_event_id",
      "fields" =>
        ~w(source source_event_id local_date weight_kg body_fat_pct muscle_mass_kg operation),
      "description" => "A body-composition measurement was written (scale sync or manual)."
    },
    %{
      "topic" => "health.blood_panel.recorded",
      "context" => "health",
      "subject" => "panel_id",
      "fields" =>
        ~w(panel_id source source_event_id sampled_at lab panel_name markers_count flagged_count operation),
      "description" =>
        "A blood panel (with markers) was written. flagged_count is the NUMBER of out-of-range markers — marker names never ride along."
    },
    %{
      "topic" => "food.day.over_budget",
      "context" => "food",
      "subject" => "local_date",
      "fields" => ~w(local_date kcal_total kcal_goal kcal_over entries),
      "description" =>
        "A food log pushed the day past its base kcal goal (remaining went negative). Checked after each log; not emitted when no goal is set. Subject is the date, so once-per-subject fires on the first crossing only."
    },
    %{
      "topic" => "food.entry.needs_review",
      "context" => "food",
      "subject" => "entry_id",
      "fields" => ~w(entry_id status local_date input_modality),
      "description" =>
        "A logged food entry finished its pipeline in a non-analyzed state (needs_review, partial, unanalyzed, or failed)."
    },
    %{
      "topic" => "food.entry.analysis_completed",
      "context" => "food",
      "subject" => "completion_key",
      "fields" => ~w(completion_key entry_id status local_date input_modality),
      "description" =>
        "A background food-photo analysis reached a terminal state. completion_key is entry_id|status, so duplicate job delivery does not re-fire while a later recovery from failed to analyzed can. The event carries no meal contents; the woken agent fetches the entry by id."
    },
    %{
      "topic" => "zettel.note.posted",
      "context" => "zettel",
      "subject" => "id",
      "fields" => ~w(id from_agent to_agent),
      "description" =>
        "An agent posted a note to the zettel bridge. Only ids and agent names ride along — note content never does."
    },
    %{
      "topic" => "insights.pattern.changed",
      "context" => "insights",
      "subject" => "fingerprint",
      "fields" =>
        ~w(id fingerprint factor outcome lag_days lifecycle_event previous_state evidence_state direction n effect),
      "description" =>
        "A followed persisted pattern was strengthened, weakened, recovered, contradicted, requalified, or changed sources; new patterns emit only on first confirmation and dismissed patterns are silent. Only aggregate evidence rides along; raw observations never do."
    }
  ]

  @spec all() :: [map()]
  def all, do: @topics

  @spec get(String.t()) :: map() | nil
  def get(topic), do: Enum.find(@topics, &(&1["topic"] == topic))

  @spec names() :: [String.t()]
  def names, do: Enum.map(@topics, & &1["topic"])
end
