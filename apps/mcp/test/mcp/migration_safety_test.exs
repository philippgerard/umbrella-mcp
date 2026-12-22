defmodule Mcp.MigrationSafetyTest do
  use ExUnit.Case, async: false

  @root Path.expand("../..", __DIR__)
  @insights_patterns_migration Path.join(
                                 @root,
                                 "priv/repos/insights/migrations/20260719162534_create_insights_patterns.exs"
                               )
  @insights_pattern_lifecycle_migration Path.join(
                                          @root,
                                          "priv/repos/insights/migrations/20260830205730_rebuild_insights_pattern_lifecycle.exs"
                                        )
  @environment_migration Path.join(
                           @root,
                           "priv/repos/environment/migrations/20260717124500_add_location_observations.exs"
                         )
  @environment_sync_cursor_migration Path.join(
                                       @root,
                                       "priv/repos/environment/migrations/20260805150000_add_sync_state_cursor.exs"
                                     )
  @documents_migration Path.join(
                         @root,
                         "priv/repos/documents/migrations/20260717100000_add_document_public_uuid.exs"
                       )
  @crm_confirmation_nonce_migration Path.join(
                                      @root,
                                      "priv/repos/crm/migrations/20260812133258_add_confirmation_nonce_to_crm_external_identities.exs"
                                    )
  @todos_migration Path.join(@root, "priv/repos/todos/migrations/20260717120000_create_todos.exs")
  @todo_evidence_migration Path.join(
                             @root,
                             "priv/repos/todos/migrations/20260717130000_create_todo_evidence_links.exs"
                           )
  @triggers_migration Path.join(
                        @root,
                        "priv/repos/triggers/migrations/20260711150000_create_triggers.exs"
                      )
  @cron_migration Path.join(
                    @root,
                    "priv/repos/cron/migrations/20260623100000_create_cron.exs"
                  )
  @cron_action_binding_migration Path.join(
                                   @root,
                                   "priv/repos/cron/migrations/20260723120000_add_action_binding.exs"
                                 )
  @trigger_action_binding_migration Path.join(
                                      @root,
                                      "priv/repos/triggers/migrations/20260723120000_add_action_binding.exs"
                                    )
  @trigger_fire_claim_migration Path.join(
                                  @root,
                                  "priv/repos/triggers/migrations/20260723142131_add_trigger_fire_claim.exs"
                                )
  @food_follow_up_delivery_migration Path.join(
                                       @root,
                                       "priv/repos/triggers/migrations/20260721061452_update_food_analysis_follow_up_delivery.exs"
                                     )
  @food_stated_provenance_migration Path.join(
                                      @root,
                                      "priv/repos/foodlog/migrations/20260812151712_add_stated_nutrient_provenance.exs"
                                    )
  @persona_v1_migration Path.join(
                          @root,
                          "priv/repos/persona/migrations/20260728115817_create_persona.exs"
                        )
  @persona_v2_migration Path.join(
                          @root,
                          "priv/repos/persona/migrations/20260728124337_add_persona_v2_compositions_episodes_and_signals.exs"
                        )
  @persona_v2_identity_migration Path.join(
                                   @root,
                                   "priv/repos/persona/migrations/20260728131220_enforce_persona_v2_composition_identity.exs"
                                 )
  @email_send_claim_lifecycle_migration Path.join(
                                          @root,
                                          "priv/repos/email/migrations/20260729145201_ensure_email_send_claim_lifecycle.exs"
                                        )
  @health_foundation_migration Path.join(
                                 @root,
                                 "priv/repos/health/migrations/20260801093952_add_provider_neutral_health_foundation.exs"
                               )
  @health_sleep_sessions_migration Path.join(
                                     @root,
                                     "priv/repos/health/migrations/20260804072111_add_apple_health_derived_sleep_sessions.exs"
                                   )
  @health_sleep_dating_migration Path.join(
                                   @root,
                                   "priv/repos/health/migrations/20260805120000_widen_sleep_session_dating_state.exs"
                                 )
  @health_provider_identity_migration Path.join(
                                        @root,
                                        "priv/repos/health/migrations/20260801101500_add_health_provider_authorization_identity.exs"
                                      )
  @health_legacy_ownership_migration Path.join(
                                       @root,
                                       "priv/repos/health/migrations/20260801103000_expand_health_legacy_projection_ownership.exs"
                                     )
  @health_sync_cursor_migration Path.join(
                                  @root,
                                  "priv/repos/health/migrations/20260801104500_add_health_sync_cursors.exs"
                                )
  @health_blood_instant_index_migration Path.join(
                                          @root,
                                          "priv/repos/health/migrations/20260802092718_add_blood_panel_sampled_at_instant_index.exs"
                                        )
  @health_ingest_transport_ref_migration Path.join(
                                           @root,
                                           "priv/repos/health/migrations/20260802122829_add_health_ingest_transport_ref.exs"
                                         )
  @health_quantity_series_migration Path.join(
                                      @root,
                                      "priv/repos/health/migrations/20260802130000_add_apple_health_quantity_series_evidence.exs"
                                    )
  @health_quantity_series_transport_migration Path.join(
                                                @root,
                                                "priv/repos/health/migrations/20260802130100_add_apple_health_quantity_series_transport_lineage.exs"
                                              )
  @health_resolver_indexes_migration Path.join(
                                       @root,
                                       "priv/repos/health/migrations/20260803161127_add_health_resolver_read_indexes.exs"
                                     )

  @legacy_food_follow_up_template "Background analysis for food entry {{entry_id}} finished with status {{status}} on {{local_date}}. Fetch the entry with food_get_entry. Prepare a concise summary of estimated calories, protein, carbohydrates, and fat. If the status is needs_review or partial, label the numbers as estimates that may need review. If it is failed or unanalyzed, explain that no macros were produced and mention food_reanalyze_entry as the retry path."

  Code.require_file(@environment_migration)

  unless Code.ensure_loaded?(Mcp.Repos.Insights.Migrations.CreateInsightsPatterns) do
    Code.require_file(@insights_patterns_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Insights.Migrations.RebuildInsightsPatternLifecycle) do
    Code.require_file(@insights_pattern_lifecycle_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Environment.Migrations.AddSyncStateCursor) do
    Code.require_file(@environment_sync_cursor_migration)
  end

  Code.require_file(@documents_migration)

  unless Code.ensure_loaded?(Mcp.Repos.Crm.Migrations.AddConfirmationNonceToCrmExternalIdentities) do
    Code.require_file(@crm_confirmation_nonce_migration)
  end

  Code.require_file(@todos_migration)
  Code.require_file(@todo_evidence_migration)
  Code.require_file(@triggers_migration)
  Code.require_file(@cron_migration)
  Code.require_file(@cron_action_binding_migration)
  Code.require_file(@trigger_action_binding_migration)
  Code.require_file(@trigger_fire_claim_migration)
  Code.require_file(@food_stated_provenance_migration)
  Code.require_file(@persona_v1_migration)
  Code.require_file(@persona_v2_migration)
  Code.require_file(@persona_v2_identity_migration)
  Code.require_file(@email_send_claim_lifecycle_migration)
  Code.require_file(@health_foundation_migration)

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddAppleHealthDerivedSleepSessions) do
    Code.require_file(@health_sleep_sessions_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.WidenSleepSessionDatingState) do
    Code.require_file(@health_sleep_dating_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddHealthProviderAuthorizationIdentity) do
    Code.require_file(@health_provider_identity_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.ExpandHealthLegacyProjectionOwnership) do
    Code.require_file(@health_legacy_ownership_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddHealthSyncCursors) do
    Code.require_file(@health_sync_cursor_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddBloodPanelSampledAtInstantIndex) do
    Code.require_file(@health_blood_instant_index_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddHealthIngestTransportRef) do
    Code.require_file(@health_ingest_transport_ref_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddAppleHealthQuantitySeriesEvidence) do
    Code.require_file(@health_quantity_series_migration)
  end

  unless Code.ensure_loaded?(
           Mcp.Repos.Health.Migrations.AddAppleHealthQuantitySeriesTransportLineage
         ) do
    Code.require_file(@health_quantity_series_transport_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Health.Migrations.AddHealthResolverReadIndexes) do
    Code.require_file(@health_resolver_indexes_migration)
  end

  unless Code.ensure_loaded?(Mcp.Repos.Triggers.Migrations.UpdateFoodAnalysisFollowUpDelivery) do
    Code.require_file(@food_follow_up_delivery_migration)
  end

  alias Mcp.MigrationSafetyRepo, as: Repo
  alias Mcp.Repos.Insights.Migrations.CreateInsightsPatterns
  alias Mcp.Repos.Insights.Migrations.RebuildInsightsPatternLifecycle
  alias Mcp.Repos.Documents.Migrations.AddDocumentPublicUuid
  alias Mcp.Repos.Crm.Migrations.AddConfirmationNonceToCrmExternalIdentities
  alias Mcp.Repos.Environment.Migrations.AddLocationObservations
  alias Mcp.Repos.Environment.Migrations.AddSyncStateCursor
  alias Mcp.Repos.Todos.Migrations.CreateTodoEvidenceLinks
  alias Mcp.Repos.Todos.Migrations.CreateTodos
  alias Mcp.Repos.Cron.Migrations.AddActionBinding, as: AddCronActionBinding
  alias Mcp.Repos.Cron.Migrations.CreateCron
  alias Mcp.Repos.Triggers.Migrations.AddActionBinding, as: AddTriggerActionBinding
  alias Mcp.Repos.Triggers.Migrations.AddTriggerFireClaim
  alias Mcp.Repos.Triggers.Migrations.CreateTriggers
  alias Mcp.Repos.Triggers.Migrations.UpdateFoodAnalysisFollowUpDelivery
  alias Mcp.Repos.Food.Migrations.AddStatedNutrientProvenance
  alias Mcp.Repos.Persona.Migrations.AddPersonaV2CompositionsEpisodesAndSignals
  alias Mcp.Repos.Persona.Migrations.CreatePersona
  alias Mcp.Repos.Persona.Migrations.EnforcePersonaV2CompositionIdentity
  alias Mcp.Repos.Email.Migrations.EnsureEmailSendClaimLifecycle
  alias Mcp.Repos.Health.Migrations.AddProviderNeutralHealthFoundation
  alias Mcp.Repos.Health.Migrations.AddHealthProviderAuthorizationIdentity
  alias Mcp.Repos.Health.Migrations.AddHealthSyncCursors
  alias Mcp.Repos.Health.Migrations.AddBloodPanelSampledAtInstantIndex
  alias Mcp.Repos.Health.Migrations.AddHealthIngestTransportRef
  alias Mcp.Repos.Health.Migrations.AddAppleHealthQuantitySeriesEvidence
  alias Mcp.Repos.Health.Migrations.AddAppleHealthQuantitySeriesTransportLineage
  alias Mcp.Repos.Health.Migrations.AddHealthResolverReadIndexes
  alias Mcp.Repos.Health.Migrations.AddAppleHealthDerivedSleepSessions
  alias Mcp.Repos.Health.Migrations.ExpandHealthLegacyProjectionOwnership
  alias Mcp.Repos.Health.Migrations.WidenSleepSessionDatingState

  setup do
    db = Path.join(System.tmp_dir!(), "migration_safety_#{System.unique_integer([:positive])}.db")
    start_supervised!({Repo, database: db, pool_size: 1, log: false})

    on_exit(fn -> File.rm(db) end)

    :ok
  end

  test "the first Insights lifecycle migration supports an exact up/down/up boundary" do
    Ecto.Migrator.up(
      Repo,
      20_260_719_162_534,
      CreateInsightsPatterns,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_830_205_730,
      RebuildInsightsPatternLifecycle,
      log: false
    )

    assert [["semantic_fingerprint"]] =
             query!(
               "SELECT name FROM pragma_table_info('pattern_candidates') WHERE name = 'semantic_fingerprint'"
             )

    assert [["pattern_candidates_semantic_index"]] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'pattern_candidates_semantic_index'"
             )

    Ecto.Migrator.down(
      Repo,
      20_260_830_205_730,
      RebuildInsightsPatternLifecycle,
      log: false
    )

    assert [] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'pattern_candidates_semantic_index'"
             )

    assert [] =
             query!(
               "SELECT name FROM pragma_table_info('pattern_candidates') WHERE name = 'semantic_fingerprint'"
             )

    assert [["fingerprint"]] =
             query!(
               "SELECT name FROM pragma_table_info('pattern_candidates') WHERE name = 'fingerprint'"
             )

    Ecto.Migrator.up(
      Repo,
      20_260_830_205_730,
      RebuildInsightsPatternLifecycle,
      log: false
    )

    assert [["semantic_fingerprint"]] =
             query!(
               "SELECT name FROM pragma_table_info('pattern_candidates') WHERE name = 'semantic_fingerprint'"
             )

    assert [["pattern_candidates_semantic_index"]] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'pattern_candidates_semantic_index'"
             )

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "CRM confirmation nonces backfill existing links uniquely and migrate repeatably" do
    execute!("""
    CREATE TABLE crm_external_identities (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      status TEXT NOT NULL,
      contact_uid TEXT,
      confirmed_at TEXT
    )
    """)

    execute!("""
    INSERT INTO crm_external_identities (status, contact_uid, confirmed_at)
    VALUES
      ('confirmed', 'contact-a', '2026-08-12 13:00:00'),
      ('confirmed', 'contact-b', '2026-08-12 13:00:00'),
      ('candidate', NULL, NULL)
    """)

    migration_version = 20_260_812_133_258

    Ecto.Migrator.up(
      Repo,
      migration_version,
      AddConfirmationNonceToCrmExternalIdentities,
      log: false
    )

    assert [["confirmed", first_nonce], ["confirmed", second_nonce], ["candidate", nil]] =
             query!("SELECT status, confirmation_nonce FROM crm_external_identities ORDER BY id")

    assert byte_size(first_nonce) == 64
    assert byte_size(second_nonce) == 64
    refute first_nonce == second_nonce

    assert [["idx_crm_external_identities_confirmation_nonce"]] =
             query!("""
             SELECT name FROM sqlite_master
             WHERE type = 'index' AND name = 'idx_crm_external_identities_confirmation_nonce'
             """)

    execute!("DELETE FROM schema_migrations WHERE version = ?", [migration_version])

    Ecto.Migrator.up(
      Repo,
      migration_version,
      AddConfirmationNonceToCrmExternalIdentities,
      log: false
    )

    assert [[^first_nonce], [^second_nonce], [nil]] =
             query!("SELECT confirmation_nonce FROM crm_external_identities ORDER BY id")

    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "Food stated-nutrient provenance columns are additive and tolerate a repeated migration" do
    execute!("""
    CREATE TABLE food_items (
      id INTEGER PRIMARY KEY,
      food_label TEXT NOT NULL
    )
    """)

    execute!("CREATE TABLE food_memory (normalized_label TEXT PRIMARY KEY)")

    execute!("INSERT INTO food_items (id, food_label) VALUES (1, 'preserved')")

    Ecto.Migrator.up(
      Repo,
      20_260_812_151_712,
      AddStatedNutrientProvenance,
      log: false
    )

    execute!("UPDATE food_items SET water_per_100g = 88 WHERE id = 1")
    execute!("INSERT INTO food_memory (normalized_label, water_per_100g) VALUES ('drink', 91)")
    execute!("DELETE FROM schema_migrations WHERE version = 20260812151712")

    Ecto.Migrator.up(
      Repo,
      20_260_812_151_712,
      AddStatedNutrientProvenance,
      log: false
    )

    columns = query!("PRAGMA table_info(food_items)") |> Enum.map(&Enum.at(&1, 1))
    assert "water_per_100g" in columns
    assert "stated_nutrient_provenance" in columns

    memory_columns = query!("PRAGMA table_info(food_memory)") |> Enum.map(&Enum.at(&1, 1))
    assert "water_per_100g" in memory_columns

    assert [["preserved", 88.0]] =
             query!("SELECT food_label, water_per_100g FROM food_items WHERE id = 1")

    assert [[91.0]] =
             query!("SELECT water_per_100g FROM food_memory WHERE normalized_label = 'drink'")

    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "Apple quantity-series evidence and follow-up transport lineage migrate fresh and in place" do
    Ecto.Migrator.up(
      Repo,
      20_260_801_093_952,
      AddProviderNeutralHealthFoundation,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_802_130_000,
      AddAppleHealthQuantitySeriesEvidence,
      log: false
    )

    execute!("""
    INSERT INTO health_source_instances (source_ref, connector, connection_id)
    VALUES ('0123456789abcdef0123456789abcdef', 'apple_health', 'account:test')
    """)

    execute!("""
    INSERT INTO health_apple_quantity_series (
      source_instance_id, external_id, header_hash, expected_point_count,
      status, first_transport_ref, received_at, updated_at
    ) VALUES (
      1, '11111111-1111-4111-8111-111111111111',
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      2, 'staging', 'installation:first', 1, 1
    )
    """)

    execute!("""
    INSERT INTO health_apple_quantity_series_chunks (
      series_id, chunk_index, point_offset, point_count, points_hash, points_json,
      first_started_at_us, last_started_at_us, received_at
    ) VALUES (
      1, 0, 0, 1,
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      '[{"end_at":"2026-08-02T08:00:00Z","start_at":"2026-08-02T08:00:00Z","value":70}]',
      1, 1, 1
    )
    """)

    Ecto.Migrator.up(
      Repo,
      20_260_802_130_100,
      AddAppleHealthQuantitySeriesTransportLineage,
      log: false
    )

    execute!("""
    INSERT INTO health_apple_quantity_series_chunk_transports (
      series_id, chunk_index, transport_ref, first_seen_at, last_seen_at
    ) VALUES (1, 0, 'installation:first', 1, 1)
    """)

    assert [
             ["health_apple_quantity_series"],
             ["health_apple_quantity_series_chunk_transports"],
             ["health_apple_quantity_series_chunks"]
           ] =
             query!("""
             SELECT name FROM sqlite_master
             WHERE type = 'table' AND name LIKE 'health_apple_quantity_series%'
             ORDER BY name
             """)

    assert [["installation:first"]] =
             query!("SELECT transport_ref FROM health_apple_quantity_series_chunk_transports")

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "blood sampled-at instant index is additive and rollback-safe" do
    execute!("""
    CREATE TABLE blood_panels (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      sampled_at TEXT,
      UNIQUE (source, source_event_id)
    )
    """)

    execute!("CREATE INDEX idx_blood_panels_sampled_at ON blood_panels(sampled_at)")

    execute!("""
    INSERT INTO blood_panels (source, source_event_id, sampled_at)
    VALUES
      ('manual', 'utc', '2026-06-01T23:59:59Z'),
      ('manual', 'offset', '2026-06-02T01:00:00+02:00'),
      ('manual', 'unknown-time', NULL),
      ('manual', 'malformed-time', 'not-a-timestamp')
    """)

    Ecto.Migrator.up(
      Repo,
      20_260_802_092_718,
      AddBloodPanelSampledAtInstantIndex,
      log: false
    )

    assert_indexes!(~w(
      idx_blood_panels_sampled_at
      idx_blood_panels_sampled_at_instant
    ))

    assert [[4]] = query!("SELECT COUNT(*) FROM blood_panels")

    assert [[2]] =
             query!(
               """
               SELECT COUNT(*) FROM blood_panels
               WHERE julianday(sampled_at) BETWEEN julianday(?) AND julianday(?)
               """,
               ["2026-06-01T00:00:00Z", "2026-06-01T23:59:59.999999Z"]
             )

    plans =
      query!(
        """
        EXPLAIN QUERY PLAN
        SELECT * FROM blood_panels
        WHERE julianday(sampled_at) BETWEEN julianday(?) AND julianday(?)
        ORDER BY julianday(sampled_at) DESC, id DESC
        LIMIT ?
        """,
        ["2026-06-01T00:00:00Z", "2026-06-01T23:59:59.999999Z", 500]
      )

    assert Enum.any?(plans, fn plan ->
             plan
             |> List.last()
             |> String.contains?("idx_blood_panels_sampled_at_instant")
           end)

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")

    Ecto.Migrator.down(
      Repo,
      20_260_802_092_718,
      AddBloodPanelSampledAtInstantIndex,
      log: false
    )

    assert_indexes!(~w(idx_blood_panels_sampled_at))

    assert [] =
             query!(
               "SELECT name FROM sqlite_master WHERE name = 'idx_blood_panels_sampled_at_instant'"
             )

    assert [[4]] = query!("SELECT COUNT(*) FROM blood_panels")

    Ecto.Migrator.up(
      Repo,
      20_260_802_092_718,
      AddBloodPanelSampledAtInstantIndex,
      log: false
    )

    assert_indexes!(~w(
      idx_blood_panels_sampled_at
      idx_blood_panels_sampled_at_instant
    ))

    assert [[4]] = query!("SELECT COUNT(*) FROM blood_panels")
  end

  test "provider-neutral Health resolver indexes migrate additively and match date-led reads" do
    Ecto.Migrator.up(
      Repo,
      20_260_801_093_952,
      AddProviderNeutralHealthFoundation,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_803_161_127,
      AddHealthResolverReadIndexes,
      log: false
    )

    assert_indexes!(~w(
      idx_health_ingest_batch_objects_source_batch
      idx_health_daily_projections_day_current
      idx_health_assessments_day_source
      idx_health_sessions_day_started
    ))

    for {sql, params, index_name} <- [
          {
            """
            SELECT p.id FROM health_daily_projections p
            WHERE p.local_date BETWEEN ? AND ? AND p.projector_version = ?
            ORDER BY p.local_date, p.metric_id LIMIT ?
            """,
            ["2026-08-01", "2026-08-02", 1, 1001],
            "idx_health_daily_projections_day_current"
          },
          {
            """
            SELECT a.id FROM health_provider_assessments a
            WHERE a.local_date = ? ORDER BY a.assessment_id LIMIT ?
            """,
            ["2026-08-01", 201],
            "idx_health_assessments_day_source"
          },
          {
            """
            SELECT hs.id FROM health_sessions hs
            WHERE hs.local_date BETWEEN ? AND ? ORDER BY hs.started_at LIMIT ?
            """,
            ["2026-08-01", "2026-08-02", 501],
            "idx_health_sessions_day_started"
          },
          {
            """
            SELECT i.projection_id, so.producer, so.resource_kind, so.lineage_key,
                   COUNT(DISTINCT so.id) AS claim_count,
                   group_concat(DISTINCT b.transport_kind) AS transport_kinds
            FROM health_daily_projection_inputs i
            JOIN health_source_objects so ON so.id = i.source_object_id
            JOIN health_ingest_batch_objects AS bo
                 INDEXED BY idx_health_ingest_batch_objects_source_batch
              ON bo.source_object_id = so.id
            JOIN health_ingest_batches b ON b.id = bo.batch_id
            WHERE i.projection_id IN (?) AND b.status = 'projected'
            GROUP BY i.projection_id, so.producer, so.resource_kind, so.lineage_key
            ORDER BY i.projection_id, so.producer, so.resource_kind, so.lineage_key
            LIMIT ?
            """,
            [1, 2001],
            "idx_health_ingest_batch_objects_source_batch"
          }
        ] do
      plans =
        query!("EXPLAIN QUERY PLAN " <> sql, params)
        |> Enum.map(&List.last/1)

      assert Enum.any?(plans, &String.contains?(&1, index_name)),
             "expected #{index_name} in query plan, got: #{inspect(plans)}"
    end

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")

    Ecto.Migrator.down(
      Repo,
      20_260_803_161_127,
      AddHealthResolverReadIndexes,
      log: false
    )

    for index_name <- ~w(
          idx_health_ingest_batch_objects_source_batch
          idx_health_daily_projections_day_current
          idx_health_assessments_day_source
          idx_health_sessions_day_started
        ) do
      assert [] =
               query!("SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?", [
                 index_name
               ])
    end
  end

  test "health ingest transport lineage is additive, bounded, and forward-only" do
    execute!("""
    CREATE TABLE health_ingest_batches (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      idempotency_key TEXT NOT NULL,
      status TEXT NOT NULL
    )
    """)

    execute!("""
    INSERT INTO health_ingest_batches (idempotency_key, status)
    VALUES ('legacy-batch', 'projected')
    """)

    Ecto.Migrator.up(
      Repo,
      20_260_802_122_829,
      AddHealthIngestTransportRef,
      log: false
    )

    assert [["transport_ref", "TEXT", 0]] =
             query!("""
             SELECT name, type, "notnull"
             FROM pragma_table_info('health_ingest_batches')
             WHERE name = 'transport_ref'
             """)

    assert [["legacy-batch", "projected", nil]] =
             query!("""
             SELECT idempotency_key, status, transport_ref
             FROM health_ingest_batches
             """)

    transport_ref = "installation:" <> String.duplicate("a", 64)

    execute!(
      "UPDATE health_ingest_batches SET transport_ref = ? WHERE idempotency_key = ?",
      [transport_ref, "legacy-batch"]
    )

    for invalid <- ["", String.duplicate("x", 129)] do
      assert_raise Exqlite.Error, fn ->
        execute!(
          "UPDATE health_ingest_batches SET transport_ref = ? WHERE idempotency_key = ?",
          [invalid, "legacy-batch"]
        )
      end
    end

    Ecto.Migrator.down(
      Repo,
      20_260_802_122_829,
      AddHealthIngestTransportRef,
      log: false
    )

    assert [[^transport_ref]] = query!("SELECT transport_ref FROM health_ingest_batches")

    Ecto.Migrator.up(
      Repo,
      20_260_802_122_829,
      AddHealthIngestTransportRef,
      log: false
    )

    assert [[^transport_ref]] = query!("SELECT transport_ref FROM health_ingest_batches")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "health foundation is additive, referentially sound, and rollback-safe for evidence" do
    execute!("""
    CREATE TABLE activity_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source TEXT NOT NULL,
      source_event_id TEXT NOT NULL,
      started_at TEXT NOT NULL,
      ended_at TEXT NOT NULL,
      local_date TEXT NOT NULL,
      activity_kind TEXT NOT NULL,
      UNIQUE (source, source_event_id)
    )
    """)

    execute!("""
    INSERT INTO activity_events (
      source, source_event_id, started_at, ended_at, local_date, activity_kind
    ) VALUES (
      'whoop', 'legacy-workout-1', '2026-07-31T08:00:00Z',
      '2026-07-31T09:00:00Z', '2026-07-31', 'strength'
    )
    """)

    Ecto.Migrator.up(
      Repo,
      20_260_801_093_952,
      AddProviderNeutralHealthFoundation,
      log: false
    )

    assert [["whoop", "legacy-workout-1"]] =
             query!("SELECT source, source_event_id FROM activity_events")

    assert [[12]] =
             query!(
               "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name LIKE 'health_%'"
             )

    assert [["connection_id", "TEXT", 1]] =
             query!(
               "SELECT name, type, \"notnull\" FROM pragma_table_info('health_provider_backfills') WHERE name = 'connection_id'"
             )

    assert_indexes!(~w(
      idx_health_ingest_batches_status
      idx_health_source_objects_lookup
      idx_health_source_objects_current
      idx_health_source_objects_lineage
      idx_health_observations_series
      idx_health_sessions_range
      idx_health_assessments_day
      idx_health_daily_projections_series
      idx_health_legacy_ownership_source
      idx_health_provider_backfills_status
    ))

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")

    hash = String.duplicate("a", 64)

    execute!("""
    INSERT INTO health_source_instances (source_ref, connector, connection_id)
    VALUES ('0123456789abcdef0123456789abcdef', 'apple_health', 'test-phone')
    """)

    execute!(
      """
      INSERT INTO health_ingest_batches (
        source_instance_id, transport_kind, idempotency_key, schema_version,
        payload_hash, status, object_count, projected_count, accepted_at, projected_at
      ) VALUES (1, 'device_push', 'batch-1', 1, ?, 'projected', 1, 1, 1, 2)
      """,
      [hash]
    )

    assert [["live"]] = query!("SELECT projection_mode FROM health_ingest_batches")

    execute!(
      """
      INSERT INTO health_source_objects (
        source_instance_id, accepted_batch_id, resource_kind, external_id, revision,
        mapping_version, operation, producer, device_id, source_hash, payload_hash,
        envelope_json, projection_state, is_current, received_at, projected_at
      ) VALUES (
        1, 1, 'quantity_sample', 'sample-1', 1, 1, 'upsert', 'apple', '',
        ?, ?, '{}', 'projected', 1, 1, 2
      )
      """,
      [hash, hash]
    )

    execute!("""
    INSERT INTO health_provider_assessments (
      source_object_id, assessment_key, assessment_id, state, value, unit,
      local_date, time_semantics, completeness
    ) VALUES (
      1, 'recovery', 'whoop.recovery_score', 'calibrating', 44, 'score',
      '2026-07-31', 'physiological_cycle', 'complete'
    )
    """)

    assert [["calibrating", 44.0]] =
             query!(
               "SELECT state, value FROM health_provider_assessments WHERE assessment_key = 'recovery'"
             )

    assessment_check_error =
      assert_raise Exqlite.Error, fn ->
        execute!("""
        INSERT INTO health_provider_assessments (
          source_object_id, assessment_key, assessment_id, state, value, unit,
          local_date, time_semantics, completeness
        ) VALUES (
          1, 'pending-recovery', 'whoop.recovery_score', 'pending', 44, 'score',
          '2026-07-31', 'physiological_cycle', 'unknown'
        )
        """)
      end

    assert Exception.message(assessment_check_error) =~ "CHECK constraint failed"

    foreign_key_error =
      assert_raise Exqlite.Error, fn ->
        execute!(
          """
          INSERT INTO health_ingest_batches (
            source_instance_id, transport_kind, idempotency_key, schema_version,
            payload_hash, status, object_count, accepted_at
          ) VALUES (999, 'device_push', 'missing-source', 1, ?, 'accepted', 0, 1)
          """,
          [hash]
        )
      end

    assert Exception.message(foreign_key_error) =~ "FOREIGN KEY constraint failed"

    check_error =
      assert_raise Exqlite.Error, fn ->
        execute!(
          """
          INSERT INTO health_ingest_batches (
            source_instance_id, transport_kind, idempotency_key, schema_version,
            payload_hash, status, object_count, accepted_at
          ) VALUES (1, 'carrier_pigeon', 'bad-transport', 1, ?, 'accepted', 0, 1)
          """,
          [hash]
        )
      end

    assert Exception.message(check_error) =~ "CHECK constraint failed"

    Ecto.Migrator.down(
      Repo,
      20_260_801_093_952,
      AddProviderNeutralHealthFoundation,
      log: false
    )

    assert [["health_source_instances"]] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'health_source_instances'"
             )

    assert [["sample-1", 1, 1]] =
             query!("SELECT external_id, revision, mapping_version FROM health_source_objects")

    Ecto.Migrator.up(
      Repo,
      20_260_801_093_952,
      AddProviderNeutralHealthFoundation,
      log: false
    )

    assert [["sample-1", 1, 1]] =
             query!("SELECT external_id, revision, mapping_version FROM health_source_objects")

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "health provider authorization identity migration is additive and idempotent" do
    execute!("""
    CREATE TABLE provider_authorization_state (
      provider TEXT PRIMARY KEY,
      authorization_version INTEGER NOT NULL,
      completed_sync_version INTEGER NOT NULL DEFAULT 0,
      authorized_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    """)

    execute!("""
    INSERT INTO provider_authorization_state (
      provider, authorization_version, completed_sync_version, authorized_at, updated_at
    ) VALUES ('withings', 3, 2, 100, 200)
    """)

    Ecto.Migrator.up(
      Repo,
      20_260_801_101_500,
      AddHealthProviderAuthorizationIdentity,
      log: false
    )

    assert [["connection_id", "TEXT", 0]] =
             query!(
               "SELECT name, type, \"notnull\" FROM pragma_table_info('provider_authorization_state') WHERE name = 'connection_id'"
             )

    assert [["withings", 3, 2, nil, 100, 200]] =
             query!("""
             SELECT provider, authorization_version, completed_sync_version,
                    connection_id, authorized_at, updated_at
             FROM provider_authorization_state
             """)

    execute!(
      "UPDATE provider_authorization_state SET connection_id = ? WHERE provider = 'withings'",
      ["account:" <> String.duplicate("a", 64)]
    )

    Ecto.Migrator.down(
      Repo,
      20_260_801_101_500,
      AddHealthProviderAuthorizationIdentity,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_801_101_500,
      AddHealthProviderAuthorizationIdentity,
      log: false
    )

    assert [["account:" <> digest]] =
             query!("SELECT connection_id FROM provider_authorization_state")

    assert digest == String.duplicate("a", 64)
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "health ownership expansion preserves rows and supports one source object owning many targets" do
    Ecto.Migrator.up(
      Repo,
      20_260_801_093_952,
      AddProviderNeutralHealthFoundation,
      log: false
    )

    hash = String.duplicate("a", 64)

    execute!("""
    INSERT INTO health_source_instances (source_ref, connector, connection_id)
    VALUES ('0123456789abcdef0123456789abcdef', 'whoop', 'account:test')
    """)

    execute!(
      """
      INSERT INTO health_legacy_projection_ownership (
        target_kind, target_source, target_event_id, source_instance_id,
        owner_key, input_hash, target_row_hash, mapping_version
      ) VALUES ('activity_event', 'whoop', 'workout-1', 1, 'whoop.workout:1', ?, ?, 1)
      """,
      [hash, hash]
    )

    Ecto.Migrator.up(
      Repo,
      20_260_801_103_000,
      ExpandHealthLegacyProjectionOwnership,
      log: false
    )

    assert [["activity_event", "workout-1", "whoop.workout:1"]] =
             query!("""
             SELECT target_kind, target_event_id, owner_key
             FROM health_legacy_projection_ownership
             """)

    for {kind, event_id} <- [
          {"body_composition", "withings-group-1"},
          {"vital_measurement", "withings-group-1-bp"},
          {"biometric_daily", "withings-sleep-1"}
        ] do
      execute!(
        """
        INSERT INTO health_legacy_projection_ownership (
          target_kind, target_source, target_event_id, source_instance_id,
          owner_key, input_hash, target_row_hash, mapping_version
        ) VALUES (?, 'withings', ?, 1, 'withings.measure_group:1', ?, ?, 1)
        """,
        [kind, event_id, hash, hash]
      )
    end

    assert [[3, 1]] =
             query!("""
             SELECT COUNT(*), COUNT(DISTINCT owner_key)
             FROM health_legacy_projection_ownership
             WHERE owner_key = 'withings.measure_group:1'
             """)

    Ecto.Migrator.down(
      Repo,
      20_260_801_103_000,
      ExpandHealthLegacyProjectionOwnership,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_801_103_000,
      ExpandHealthLegacyProjectionOwnership,
      log: false
    )

    assert [[4]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")
    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "health sync cursors are additive, monotonic, and rollback-safe" do
    Ecto.Migrator.up(
      Repo,
      20_260_801_104_500,
      AddHealthSyncCursors,
      log: false
    )

    execute!("""
    INSERT INTO health_sync_cursors (connector, connection_id, resource_kind, cursor_value)
    VALUES ('withings', 'account:test', 'withings.measure_group', 100)
    """)

    execute!("""
    INSERT INTO health_sync_cursors (connector, connection_id, resource_kind, cursor_value)
    VALUES ('withings', 'account:test', 'withings.measure_group', 99)
    ON CONFLICT(connector, connection_id, resource_kind) DO UPDATE SET
      cursor_value = excluded.cursor_value
    WHERE excluded.cursor_value > health_sync_cursors.cursor_value
    """)

    assert [[100]] = query!("SELECT cursor_value FROM health_sync_cursors")

    Ecto.Migrator.down(
      Repo,
      20_260_801_104_500,
      AddHealthSyncCursors,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_801_104_500,
      AddHealthSyncCursors,
      log: false
    )

    assert [[100]] = query!("SELECT cursor_value FROM health_sync_cursors")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "widening sleep dating_state keeps every segment and lineage row" do
    Ecto.Migrator.up(Repo, 20_260_801_093_952, AddProviderNeutralHealthFoundation, log: false)
    Ecto.Migrator.up(Repo, 20_260_804_072_111, AddAppleHealthDerivedSleepSessions, log: false)

    seed_derived_sleep_session!()

    assert [[1]] = query!("SELECT COUNT(*) FROM health_apple_sleep_sessions")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_apple_sleep_session_segments")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_apple_sleep_session_inputs")

    Ecto.Migrator.up(Repo, 20_260_805_120_000, WidenSleepSessionDatingState, log: false)

    # The table is rebuilt by DROP + RENAME, and both child tables reference it
    # ON DELETE CASCADE. If foreign keys are enforced during that DROP the
    # children are silently emptied — no error, integrity_check still "ok" — and
    # the retained previous projection becomes sessions with no segments.
    assert [[1]] = query!("SELECT COUNT(*) FROM health_apple_sleep_sessions")
    assert [[2]] = query!("SELECT COUNT(*) FROM health_apple_sleep_session_segments")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_apple_sleep_session_inputs")

    # The point of the rebuild: the new bases are accepted and nonsense is not.
    execute!(
      "UPDATE health_apple_sleep_sessions SET dating_state = 'assumed_home_zone', sleep_day = '2026-08-02', timezone = 'Europe/Berlin'"
    )

    assert_raise Exqlite.Error, fn ->
      execute!("UPDATE health_apple_sleep_sessions SET dating_state = 'guessed'")
    end

    # A dated state must still carry both a day and a zone.
    assert_raise Exqlite.Error, fn ->
      execute!(
        "UPDATE health_apple_sleep_sessions SET dating_state = 'inferred_from_location', sleep_day = NULL"
      )
    end

    # Cascade must still work after the rebuild, or later deletes leak orphans.
    execute!("DELETE FROM health_apple_sleep_sessions")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_apple_sleep_session_segments")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_apple_sleep_session_inputs")

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")

    assert_indexes!(~w(idx_health_apple_sleep_sessions_window
         idx_health_apple_sleep_sessions_group idx_health_apple_sleep_sessions_lineage
         idx_health_apple_sleep_session_inputs_object))
  end

  test "environment migration adopts legacy location hours without poisoning from stale rebuild table" do
    seed_legacy_environment_schema!()

    Ecto.Migrator.up(Repo, 20_260_717_124_500, AddLocationObservations, log: false)

    assert [[2]] = query!("SELECT COUNT(*) FROM location_hours")

    assert [["manual", 1, "Manual override"]] =
             query!("SELECT source, manual, reason FROM location_hours WHERE hour_at = 3600")

    assert [["observation", 0, "Tracker"]] =
             query!("SELECT source, manual, reason FROM location_hours WHERE hour_at = 7200")

    assert [] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'location_hours_new'"
             )

    assert [] = query!("PRAGMA table_info(location_hours)", [], &(&1["name"] == "poison"))

    assert_indexes!(~w(location_hours_place_id_index location_hours_source_index
         location_observations_observed_at_index location_observations_place_id_index
         location_observations_source_index))
  end

  test "the sync-state cursor column is additive and survives a repeated migration" do
    seed_environment_sync_state!()

    Ecto.Migrator.up(Repo, 20_260_805_150_000, AddSyncStateCursor, log: false)

    execute!("UPDATE environment_sync_state SET cursor = ? WHERE name = 'location_backfill'", [
      ~s({"floor":"2015-01-01","cursor":"2019-04-12","fallbacks":3})
    ])

    # This store is migrated at boot. Drop the version record but keep the
    # column: that is a partially applied rollout, an adopted database that
    # already carries the column, or a restored backup — the cases where the
    # version table cannot be what protects the ALTER. A raise here takes the
    # node down before any consumer starts, so the guard has to hold on its own.
    execute!("DELETE FROM schema_migrations WHERE version = 20260805150000")

    Ecto.Migrator.up(Repo, 20_260_805_150_000, AddSyncStateCursor, log: false)

    assert [[~s({"floor":"2015-01-01","cursor":"2019-04-12","fallbacks":3})]] =
             query!("SELECT cursor FROM environment_sync_state WHERE name = 'location_backfill'")

    # The live forecast's own bookkeeping is a different row and is untouched
    # throughout.
    assert [["location", "boom"]] =
             query!("SELECT name, last_error FROM environment_sync_state WHERE name = 'location'")

    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  test "todos initial migration is cumulative for adopted standalone schemas" do
    seed_final_todos_schema!()

    Ecto.Migrator.up(Repo, 20_260_717_120_000, CreateTodos, log: false)
    Ecto.Migrator.up(Repo, 20_260_717_130_000, CreateTodoEvidenceLinks, log: false)

    assert [["todo-1", "https://dav.example.test/calendars/personal/"]] =
             query!("SELECT public_id, caldav_calendar_url FROM todos")

    assert [["todo_sync_runs"]] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'todo_sync_runs'"
             )

    assert [["todo_evidence_links"]] =
             query!(
               "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'todo_evidence_links'"
             )

    assert_indexes!(~w(idx_todos_status_due idx_todos_sync_state idx_todos_caldav_href
         idx_todos_caldav_calendar_url idx_todos_parent_id idx_todo_sync_runs_started
         idx_todo_evidence_links_todo idx_todo_evidence_links_target))
  end

  test "documents migration preserves legacy rows while adding stable public identity" do
    execute!("""
    CREATE TABLE documents (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      sha256 TEXT NOT NULL UNIQUE,
      filename TEXT NOT NULL
    )
    """)

    execute!("INSERT INTO documents (sha256, filename) VALUES ('legacy-sha', 'legacy.pdf')")

    Ecto.Migrator.up(Repo, 20_260_717_100_000, AddDocumentPublicUuid, log: false)

    assert [[1, "legacy-sha", "legacy.pdf", nil]] =
             query!("SELECT id, sha256, filename, public_uuid FROM documents")

    assert_indexes!(~w(documents_public_uuid_index))
  end

  test "email claim lifecycle migration upgrades an already-applied intermediate table" do
    execute!("""
    CREATE TABLE email_send_claims (
      client_request_id TEXT PRIMARY KEY NOT NULL,
      connection_id TEXT,
      claimed_at INTEGER NOT NULL
    )
    """)

    execute!("""
    INSERT INTO email_send_claims (client_request_id, connection_id, claimed_at)
    VALUES ('mcp-intermediate', 'conn-email', 1753800000)
    """)

    Ecto.Migrator.up(
      Repo,
      20_260_729_145_201,
      EnsureEmailSendClaimLifecycle,
      log: false
    )

    columns =
      query!("PRAGMA table_info(email_send_claims)")
      |> Enum.map(&Enum.at(&1, 1))
      |> MapSet.new()

    assert MapSet.subset?(
             MapSet.new(
               ~w(state attempt_owner from_addr to_json cc_json recipients_json subject message_id)
             ),
             columns
           )

    assert [["outcome_unknown", "", "", "[]", "[]", "[]", nil, ""]] =
             query!("""
             SELECT state, hex(attempt_owner), from_addr, to_json, cc_json,
                    recipients_json, subject, message_id
             FROM email_send_claims
             """)
  end

  test "food follow-up delivery migration upgrades only the untouched built-in prompt" do
    Ecto.Migrator.up(Repo, 20_260_711_150_000, CreateTriggers, log: false)

    execute!(
      """
      INSERT INTO triggers (
        name, enabled, kind, event_topic, filters, once_per_subject, action,
        payload_template, cooldown_minutes
      )
      VALUES (
        'food-photo-analysis-follow-up', 1, 'event',
        'food.entry.analysis_completed', '[]', 1, 'prompt', ?, 0
      )
      """,
      [@legacy_food_follow_up_template]
    )

    Ecto.Migrator.up(
      Repo,
      20_260_721_061_452,
      UpdateFoodAnalysisFollowUpDelivery,
      log: false
    )

    assert [[delivery_template, "prompt"]] =
             query!(
               "SELECT payload_template, action FROM triggers WHERE name = ?",
               ["food-photo-analysis-follow-up"]
             )

    assert delivery_template =~ "Return the summary only as the automation result"
    assert delivery_template =~ "do not contact an external recipient"

    Ecto.Migrator.down(
      Repo,
      20_260_721_061_452,
      UpdateFoodAnalysisFollowUpDelivery,
      log: false
    )

    assert [[@legacy_food_follow_up_template]] =
             query!("SELECT payload_template FROM triggers WHERE name = ?", [
               "food-photo-analysis-follow-up"
             ])

    execute!("UPDATE triggers SET action = 'echo' WHERE name = ?", [
      "food-photo-analysis-follow-up"
    ])

    Ecto.Migrator.up(
      Repo,
      20_260_721_061_452,
      UpdateFoodAnalysisFollowUpDelivery,
      log: false
    )

    assert [[@legacy_food_follow_up_template, "echo"]] =
             query!("SELECT payload_template, action FROM triggers WHERE name = ?", [
               "food-photo-analysis-follow-up"
             ])

    Ecto.Migrator.down(
      Repo,
      20_260_721_061_452,
      UpdateFoodAnalysisFollowUpDelivery,
      log: false
    )

    execute!("UPDATE triggers SET action = 'prompt', payload_template = ? WHERE name = ?", [
      "operator-customized follow-up",
      "food-photo-analysis-follow-up"
    ])

    Ecto.Migrator.up(
      Repo,
      20_260_721_061_452,
      UpdateFoodAnalysisFollowUpDelivery,
      log: false
    )

    assert [["operator-customized follow-up"]] =
             query!("SELECT payload_template FROM triggers WHERE name = ?", [
               "food-photo-analysis-follow-up"
             ])

    Ecto.Migrator.down(
      Repo,
      20_260_721_061_452,
      UpdateFoodAnalysisFollowUpDelivery,
      log: false
    )

    assert [["operator-customized follow-up"]] =
             query!("SELECT payload_template FROM triggers WHERE name = ?", [
               "food-photo-analysis-follow-up"
             ])
  end

  test "cron action-binding upgrade disables every pre-gate schedule before it can fire" do
    Ecto.Migrator.up(Repo, 20_260_623_100_000, CreateCron, log: false)

    execute!("""
    INSERT INTO jobs
      (agent, name, action, schedule_kind, cron_expr, timezone, enabled, next_run_at)
    VALUES
      ('legacy', 'brief', 'prompt', 'cron', '0 8 * * *', 'UTC', 1, '2099-01-01T08:00:00Z')
    """)

    Ecto.Migrator.up(Repo, 20_260_723_120_000, AddCronActionBinding, log: false)

    assert [["", "", 0, nil]] =
             query!(
               "SELECT action_kind, action_fingerprint, enabled, next_run_at FROM jobs WHERE name = 'brief'"
             )
  end

  test "trigger action-binding upgrade disables every pre-gate rule before it can fire" do
    Ecto.Migrator.up(Repo, 20_260_711_150_000, CreateTriggers, log: false)

    execute!("""
    INSERT INTO triggers
      (name, enabled, kind, event_topic, action, payload_template)
    VALUES
      ('legacy-rule', 1, 'event', 'vault.document.classified', 'prompt', 'review {{id}}')
    """)

    Ecto.Migrator.up(Repo, 20_260_723_120_000, AddTriggerActionBinding, log: false)

    assert [["", "", 0]] =
             query!(
               "SELECT action_kind, action_fingerprint, enabled FROM triggers WHERE name = 'legacy-rule'"
             )
  end

  test "trigger fire-claim upgrade preserves rows with an empty durable lease" do
    Ecto.Migrator.up(Repo, 20_260_711_150_000, CreateTriggers, log: false)
    Ecto.Migrator.up(Repo, 20_260_723_120_000, AddTriggerActionBinding, log: false)

    execute!("""
    INSERT INTO triggers
      (name, enabled, kind, event_topic, action, action_kind, action_fingerprint,
       payload_template)
    VALUES
      ('bound-rule', 1, 'event', 'vault.document.classified', 'prompt', 'agent',
       'fingerprint', 'review {{id}}')
    """)

    Ecto.Migrator.up(Repo, 20_260_723_142_131, AddTriggerFireClaim, log: false)

    assert [[1, nil, nil]] =
             query!("""
             SELECT enabled, fire_claim_token, fire_claim_until
             FROM triggers WHERE name = 'bound-rule'
             """)
  end

  test "persona V2 migrations preserve V1 rows and enforce composition identity" do
    Ecto.Migrator.up(Repo, 20_260_728_115_817, CreatePersona, log: false)
    seed_persona_v1_rows!()

    assert [["persona_rituals"]] =
             query!("""
             SELECT name
             FROM sqlite_master
             WHERE type = 'table' AND name LIKE 'persona_%'
             """)

    Ecto.Migrator.up(
      Repo,
      20_260_728_124_337,
      AddPersonaV2CompositionsEpisodesAndSignals,
      log: false
    )

    Ecto.Migrator.up(
      Repo,
      20_260_728_131_220,
      EnforcePersonaV2CompositionIdentity,
      log: false
    )

    assert [["health", "Health", "profiles-v1"]] =
             query!("""
             SELECT agent_id, display_name, profile_version
             FROM agent_profiles
             WHERE agent_id = 'health'
             """)

    assert [[101, "health", "2026-07-27", "persona-v1", "Quietly focused"]] =
             query!("""
             SELECT id, agent_id, local_date, generator_version, headline
             FROM agent_daily_states
             WHERE id = 101
             """)

    assert [[303, "health", "tea_reset", "A calm reset"]] =
             query!("""
             SELECT id, agent_id, ritual_code, narrative
             FROM persona_rituals
             WHERE id = 303
             """)

    assert [] = query!("SELECT daily_state_id FROM persona_daily_compositions")
    assert [] = query!("SELECT id FROM persona_episode_chapters")
    assert [] = query!("SELECT id FROM persona_signals")

    assert [[1]] = query!("PRAGMA foreign_keys")
    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")

    execute!(
      """
      INSERT INTO persona_daily_compositions (
        daily_state_id, agent_id, local_date, schema_version, catalog_version,
        scheduler_version, facets_json, episode_json, combination_fingerprint,
        selection_trace_json, inserted_at
      )
      VALUES (?, ?, ?, 2, 'persona-catalog-v2', 'persona-scheduler-v2', '{}', '{}',
              'valid-health-composition', '{}', 2000)
      """,
      [101, "health", "2026-07-27"]
    )

    insert_error =
      assert_raise Exqlite.Error, fn ->
        execute!(
          """
          INSERT INTO persona_daily_compositions (
            daily_state_id, agent_id, local_date, schema_version, catalog_version,
            scheduler_version, facets_json, episode_json, combination_fingerprint,
            selection_trace_json, inserted_at
          )
          VALUES (?, ?, ?, 2, 'persona-catalog-v2', 'persona-scheduler-v2', '{}', '{}',
                  'mismatched-insert', '{}', 2001)
          """,
          [202, "health", "2026-07-28"]
        )
      end

    assert Exception.message(insert_error) =~ "persona daily composition identity mismatch"

    update_error =
      assert_raise Exqlite.Error, fn ->
        execute!("""
        UPDATE persona_daily_compositions
        SET agent_id = 'coaching'
        WHERE daily_state_id = 101
        """)
      end

    assert Exception.message(update_error) =~ "persona daily composition identity mismatch"

    foreign_key_error =
      assert_raise Exqlite.Error, fn ->
        execute!("""
        INSERT INTO persona_episode_chapters (
          agent_id, chapter_index, seed, generator_version, catalog_version,
          definition_json, stages_json, inserted_at
        )
        VALUES (
          'missing-agent', 1, 'seed', 'persona-v2', 'persona-catalog-v2', '{}', '[]', 2002
        )
        """)
      end

    assert Exception.message(foreign_key_error) =~ "FOREIGN KEY constraint failed"

    assert [[101, "health", "2026-07-27", "valid-health-composition"]] =
             query!("""
             SELECT daily_state_id, agent_id, local_date, combination_fingerprint
             FROM persona_daily_compositions
             """)

    assert [] = query!("PRAGMA foreign_key_check")
    assert [["ok"]] = query!("PRAGMA integrity_check")
  end

  defp seed_derived_sleep_session! do
    execute!(
      "INSERT INTO health_source_instances (id, connector, connection_id, source_ref, created_at, updated_at) VALUES (1, 'apple_health', 'conn-1', '#{String.duplicate("d", 32)}', 0, 0)"
    )

    execute!("""
    INSERT INTO health_ingest_batches (
      id, source_instance_id, transport_kind, idempotency_key, schema_version,
      payload_hash, status, object_count, accepted_at
    ) VALUES (
      1, 1, 'device_push', 'batch-1', 1, '#{String.duplicate("e", 64)}', 'projected', 1, 0
    )
    """)

    execute!("""
    INSERT INTO health_source_objects (
      id, source_instance_id, accepted_batch_id, resource_kind, external_id, revision,
      mapping_version, operation, producer, device_id, started_at, ended_at, local_date,
      payload_hash, source_hash, envelope_json, unmapped_count, projection_state,
      is_current, received_at
    ) VALUES (
      1, 1, 1, 'apple_health.sleep_sample', 'ext-1', 1, 1, 'upsert', 'apple', 'watch',
      '2026-08-01T21:00:00Z', '2026-08-02T05:00:00Z', '2026-08-01',
      '#{String.duplicate("a", 64)}', '#{String.duplicate("b", 64)}', '{}', 0, 'projected', 1, 0
    )
    """)

    execute!("""
    INSERT INTO health_apple_sleep_sessions (
      id, source_instance_id, producer, device_id, session_key, window_date, sleep_day,
      dating_state, timezone, started_at, ended_at, started_at_us, ended_at_us,
      container_state, stage_state, coverage_state, completeness, resolution_state,
      segment_count, unmapped_segment_count, overlap_conflict_count, gap_count,
      lineage_conflict_group_count, input_count, projector_version, input_hash, computed_at
    ) VALUES (
      1, 1, 'apple', 'watch', 'sleep-1', '2026-08-01', NULL,
      'timezone_unknown', NULL, '2026-08-01T21:00:00Z', '2026-08-02T05:00:00Z', 0, 1,
      'anchored', 'disjoint', 'anchored_full', 'complete', 'resolved',
      2, 0, 0, 0, 0, 1, 1, '#{String.duplicate("c", 64)}', 0
    )
    """)

    for {ordinal, key} <- [{0, "seg-a"}, {1, "seg-b"}] do
      execute!("""
      INSERT INTO health_apple_sleep_session_segments (
        session_id, ordinal, segment_key, canonical_label, started_at, ended_at,
        started_at_us, ended_at_us, contained
      ) VALUES (1, #{ordinal}, '#{key}', 'core', '2026-08-01T21:00:00Z',
        '2026-08-02T05:00:00Z', 0, 1, 1)
      """)
    end

    execute!(
      "INSERT INTO health_apple_sleep_session_inputs (session_id, source_object_id) VALUES (1, 1)"
    )
  end

  defp seed_legacy_environment_schema! do
    execute!("""
    CREATE TABLE places (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      canonical_label TEXT NOT NULL,
      country_code TEXT,
      latitude REAL NOT NULL,
      longitude REAL NOT NULL,
      timezone TEXT NOT NULL,
      provider TEXT NOT NULL,
      provider_id TEXT NOT NULL,
      home INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    """)

    execute!("""
    CREATE TABLE location_hours (
      hour_at INTEGER PRIMARY KEY CHECK (hour_at % 3600 = 0),
      place_id INTEGER NOT NULL REFERENCES places(id) ON DELETE RESTRICT,
      source TEXT NOT NULL CHECK (source IN ('manual', 'owntracks', 'calendar', 'carry_forward', 'home')),
      confidence TEXT NOT NULL CHECK (confidence IN ('high', 'medium', 'low')),
      reason TEXT,
      evidence_uid TEXT,
      evidence_href TEXT,
      evidence_etag TEXT,
      anchor_at INTEGER,
      manual INTEGER NOT NULL DEFAULT 0 CHECK (manual IN (0, 1)),
      updated_at INTEGER NOT NULL,
      CHECK ((source = 'manual' AND manual = 1) OR (source <> 'manual' AND manual = 0))
    )
    """)

    execute!("CREATE TABLE location_hours_new (poison TEXT NOT NULL)")

    execute!("""
    INSERT INTO places (
      id, canonical_label, country_code, latitude, longitude, timezone, provider, provider_id,
      home, created_at, updated_at
    )
    VALUES (1, 'Home', 'XA', 10.12, 20.56, 'Etc/UTC', 'manual', 'home', 1, 1, 1)
    """)

    execute!("""
    INSERT INTO location_hours (
      hour_at, place_id, source, confidence, reason, manual, updated_at
    )
    VALUES
      (3600, 1, 'manual', 'high', 'Manual override', 1, 10),
      (7200, 1, 'owntracks', 'medium', 'Tracker', 0, 11)
    """)
  end

  defp seed_final_todos_schema! do
    execute!("""
    CREATE TABLE todos (
      id             INTEGER PRIMARY KEY AUTOINCREMENT,
      public_id      TEXT NOT NULL UNIQUE,
      uid            TEXT NOT NULL UNIQUE,
      title          TEXT NOT NULL,
      description    TEXT,
      status         TEXT NOT NULL CHECK (status IN ('proposed','open','in_progress','completed','cancelled')),
      priority       INTEGER,
      defer_at       TEXT,
      due_at         TEXT,
      completed_at   TEXT,
      project        TEXT,
      parent_id      TEXT,
      tags_json      TEXT NOT NULL DEFAULT '[]',
      recurrence     TEXT,
      deleted_at     TEXT,
      deletion_reason TEXT,
      local_revision INTEGER NOT NULL DEFAULT 1,
      sync_state     TEXT NOT NULL DEFAULT 'local_only'
        CHECK (sync_state IN ('local_only','clean','dirty','deleted','conflict','sync_error')),
      sync_error     TEXT,
      caldav_calendar TEXT,
      caldav_calendar_url TEXT,
      caldav_uid     TEXT,
      caldav_href    TEXT,
      caldav_etag    TEXT,
      caldav_sequence INTEGER NOT NULL DEFAULT 0,
      last_synced_at TEXT,
      created_at     TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
      updated_at     TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
    )
    """)

    execute!("""
    INSERT INTO todos (
      public_id, uid, title, status, tags_json, sync_state, caldav_calendar_url
    )
    VALUES (
      'todo-1', 'uid-1', 'Already adopted', 'open', '[]', 'clean',
      'https://dav.example.test/calendars/personal/'
    )
    """)
  end

  defp seed_persona_v1_rows! do
    execute!("""
    INSERT INTO agent_profiles (
      agent_id, display_name, role_code, profile_version, baseline_json,
      expression_json, inserted_at, updated_at
    )
    VALUES
      ('health', 'Health', 'health', 'profiles-v1', '{}', '{}', 1000, 1000),
      ('coaching', 'Coaching', 'coaching', 'profiles-v1', '{}', '{}', 1000, 1000)
    """)

    execute!("""
    INSERT INTO agent_daily_states (
      id, agent_id, local_date, timezone, seed, generator_version, archetype_code,
      headline, self_report, archetype_json, axes_json, phases_json, carryover_json,
      generated_at, inserted_at, updated_at
    )
    VALUES
      (
        101, 'health', '2026-07-27', 'Europe/Berlin', 'legacy-health-seed',
        'persona-v1', 'steady', 'Quietly focused', 'A steady legacy day', '{}',
        '{}', '[]', '{}', 1000, 1000, 1000
      ),
      (
        202, 'coaching', '2026-07-28', 'Europe/Berlin', 'legacy-coaching-seed',
        'persona-v1', 'curious', 'Ready to explore', 'A curious legacy day', '{}',
        '{}', '[]', '{}', 1000, 1000, 1000
      )
    """)

    execute!("""
    INSERT INTO persona_rituals (
      id, agent_id, ritual_code, source, client_request_id, local_date, performed_at,
      expires_at, definition_json, modifiers_json, narrative, inserted_at
    )
    VALUES (
      303, 'health', 'tea_reset', 'migration-test', 'legacy-ritual-1', '2026-07-27',
      1000, 2000, '{}', '{}', 'A calm reset', 1000
    )
    """)
  end

  defp assert_indexes!(names) do
    placeholders = Enum.map_join(names, ",", fn _ -> "?" end)

    actual =
      "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN (#{placeholders})"
      |> query!(names)
      |> List.flatten()
      |> MapSet.new()

    assert actual == MapSet.new(names)
  end

  defp seed_environment_sync_state! do
    execute!("""
    CREATE TABLE IF NOT EXISTS environment_sync_state (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT NOT NULL UNIQUE,
      last_run_at INTEGER,
      last_success_at INTEGER,
      last_error TEXT,
      last_row_count INTEGER
    )
    """)

    execute!(
      "INSERT INTO environment_sync_state (name, last_error) VALUES ('location', 'boom'), ('location_backfill', NULL)"
    )
  end

  defp execute!(sql, params \\ []), do: Repo.query!(sql, params)

  defp query!(sql, params \\ [], filter \\ fn _ -> true end) do
    result = Repo.query!(sql, params)

    result.rows
    |> Enum.map(fn row -> Map.new(Enum.zip(result.columns, row)) end)
    |> Enum.filter(filter)
    |> Enum.map(fn row -> Enum.map(result.columns, &Map.fetch!(row, &1)) end)
  end
end
