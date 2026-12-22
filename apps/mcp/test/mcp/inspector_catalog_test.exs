defmodule Mcp.InspectorCatalogTest do
  use ExUnit.Case, async: false

  alias Mcp.Inspector.{Catalog, Connection}

  @hidden_table_groups [
    {Mcp.Repos.Auth, :authority,
     ~w(oauth_clients oauth_authorization_requests oauth_auth_codes oauth_tokens webauthn_credentials service_tokens)},
    {Mcp.Repos.Oban, :operational_queue, ~w(oban_jobs)},
    {Mcp.Repos.Logbook, :not_yet_curated,
     ~w(log_entries log_entries_fts log_entry_links log_entry_provenance log_entry_reviews logbook_upkeep_runs)},
    {Mcp.Repos.Zettel, :not_yet_curated, ~w(notes documents)},
    {Mcp.Repos.Health, :operational_sync, ~w(sync_state provider_authorization_state)},
    {Mcp.Repos.Health, :operational_import,
     ~w(whoop_journal_import_files whoop_journal_cycles whoop_journal_responses)},
    {Mcp.Repos.Health, :provider_credentials,
     ~w(whoop_tokens whoop_oauth_state withings_tokens withings_oauth_state provider_refresh_state)},
    {Mcp.Repos.Health, :normalization_cache, ~w(symptom_normalization_terms)},
    {Mcp.Repos.Health, :provider_neutral_ingest,
     ~w(health_source_instances health_ingest_batches health_source_objects health_ingest_batch_objects health_sync_cursors)},
    {Mcp.Repos.Health, :unverified_client_claim, ~w(health_intake_scan_reports)},
    {Mcp.Repos.Health, :provider_raw_evidence,
     ~w(health_apple_quantity_series health_apple_quantity_series_chunks health_apple_quantity_series_chunk_transports)},
    {Mcp.Repos.Health, :provider_neutral_projection,
     ~w(health_observations health_sessions health_session_segments health_provider_assessments health_daily_projections health_daily_projection_inputs health_legacy_projection_ownership health_provider_backfills health_apple_sleep_sessions health_apple_sleep_session_segments health_apple_sleep_session_inputs)},
    {Mcp.Repos.Music, :operational_sync, ~w(sync_state)},
    {Mcp.Repos.Mood, :normalization_cache, ~w(mood_normalization_terms)},
    {Mcp.Repos.Persona, :simulated_agent_state,
     ~w(agent_profiles agent_daily_states persona_daily_compositions persona_episode_chapters persona_rituals persona_signals)},
    {Mcp.Repos.Insights, :connection_bound_task_handles, ~w(pattern_scan_tasks)},
    {Mcp.Repos.Insights, :derived_pattern_store,
     ~w(pattern_runs pattern_candidates pattern_scan_requests pattern_run_sources pattern_evidence pattern_ledger_state)},
    {Mcp.Repos.Environment, :operational_sync, ~w(environment_sync_state)},
    {Mcp.Repos.Environment, :normalization_cache, ~w(location_normalizations)},
    {Mcp.Repos.Environment, :raw_provider_events, ~w(location_observations)},
    {Mcp.Repos.Todos, :managed_by_todo_context, ~w(todos todo_evidence_links)},
    {Mcp.Repos.Todos, :operational_sync, ~w(todo_sync_runs)},
    {Mcp.Repos.Parqet, :operational_sync, ~w(sync_log parqet_views parqet_token_health)},
    {Mcp.Repos.Parqet, :provider_credentials, ~w(parqet_tokens parqet_oauth_state)},
    {Mcp.Repos.Scalable, :provider_credentials,
     ~w(scalable_oauth_registrations scalable_oauth_tokens scalable_oauth_states)},
    {Mcp.Repos.Cron, :effect_orchestration, ~w(jobs runs)},
    {Mcp.Repos.Approvals, :authority,
     ~w(pending_actions approval_audit console_audit auto_policies)},
    {Mcp.Repos.Llm, :internal_ledger_or_config, ~w(llm_calls llm_overrides)},
    {Mcp.Repos.Food, :cache_or_reference, ~w(food_lookup_cache ciqual_foods)},
    {Mcp.Repos.Email, :not_yet_curated, ~w(sent_messages vault_ingested_messages)},
    {Mcp.Repos.Email, :delivery_authority, ~w(email_send_claims)},
    {Mcp.Repos.Bank, :authority_or_operational, ~w(sessions jobs job_runs)},
    {Mcp.Repos.Crm, :not_yet_curated,
     ~w(crm_contacts crm_interactions crm_notes crm_cadences crm_tags crm_interactions_fts crm_notes_fts)},
    {Mcp.Repos.Crm, :privacy_minimized_chat_metadata,
     ~w(crm_chat_source_instances crm_external_identities crm_chat_activity_days crm_chat_ingest_batches crm_chat_writer_lease crm_external_identity_tombstones)},
    {Mcp.Repos.Documents, :search_index, ~w(documents_fts document_pages_fts)},
    {Mcp.Repos.Triggers, :effect_orchestration, ~w(triggers trigger_fires)},
    {Mcp.Repos.Audit, :existing_console_surface, ~w(mcp_requests)},
    {Mcp.Repos.SyncDiagnostics, :existing_console_surface, ~w(sync_failure_runs)},
    {Mcp.Repos.Secrets, :credentials, ~w(secrets)}
  ]

  @hidden_tables for {repo, reason, tables} <- @hidden_table_groups,
                     table <- tables,
                     do: {{repo, table}, reason}

  test "catalog is the exact curated allowlist and excludes operational/security tables" do
    collections = Catalog.all()
    tables = MapSet.new(collections, & &1.table)

    assert length(collections) == 40

    assert Enum.frequencies_by(collections, & &1.context) == %{
             health: 8,
             food: 8,
             mood: 1,
             environment: 4,
             music: 1,
             bank: 9,
             parqet: 5,
             documents: 4
           }

    for exposed <- ~w(
      activity_events biometric_daily body_composition blood_panels blood_markers
      vital_measurements regimen_items symptom_observations food_entries food_items item_revisions goals
      weight_log user_profile food_memory verify_verdicts banks accounts transactions
      balances_history nudges categories transaction_category category_rules
      merchant_aliases mood_observations scrobbles portfolios holdings activities quotes
      rent_schedules environment_days environment_hours location_hours places
      documents document_tags document_pages document_events
    ) do
      assert MapSet.member?(tables, exposed), "expected #{exposed} to be exposed"
    end

    for hidden <- ~w(
      oauth_authorization_requests oauth_tokens service_tokens webauthn_credentials secrets pending_actions auto_policies
      mcp_requests oban_jobs sync_state provider_authorization_state whoop_tokens whoop_oauth_state withings_tokens
      withings_oauth_state provider_refresh_state food_lookup_cache ciqual_foods symptom_normalization_terms
      mood_normalization_terms sessions jobs job_runs parqet_tokens parqet_oauth_state
      scalable_oauth_registrations scalable_oauth_tokens scalable_oauth_states
      parqet_token_health sync_log parqet_views documents_fts document_pages_fts
      location_normalizations whoop_journal_import_files whoop_journal_cycles
      whoop_journal_responses sync_failure_runs email_send_claims health_source_instances
      health_ingest_batches health_source_objects health_ingest_batch_objects
      health_observations health_sessions health_session_segments health_provider_assessments
      health_daily_projections health_daily_projection_inputs health_legacy_projection_ownership
      health_provider_backfills health_sync_cursors health_apple_quantity_series
      health_apple_quantity_series_chunks health_apple_quantity_series_chunk_transports
      health_intake_scan_reports health_apple_sleep_sessions
      health_apple_sleep_session_segments health_apple_sleep_session_inputs
    ) do
      refute MapSet.member?(tables, hidden), "expected #{hidden} to stay hidden"
    end
  end

  test "every application table has one explicit exposure decision" do
    exposed = MapSet.new(Catalog.all(), &{&1.repo, &1.table})
    hidden = Map.new(@hidden_tables)
    hidden_keys = hidden |> Map.keys() |> MapSet.new()

    assert length(@hidden_tables) == map_size(hidden), "hidden table decisions must be unique"
    assert MapSet.disjoint?(exposed, hidden_keys), "a table cannot be both exposed and hidden"

    actual =
      Application.fetch_env!(:mcp, :ecto_repos)
      |> Enum.flat_map(fn repo -> Enum.map(application_tables(repo), &{repo, &1}) end)
      |> MapSet.new()

    assert actual == MapSet.union(exposed, hidden_keys),
           "new tables must be explicitly exposed or hidden with a reason"
  end

  test "storage locators and bank consent linkage are absent from declared fields" do
    assert {:ok, entries} = Catalog.fetch(:food, :entries)
    assert {:ok, accounts} = Catalog.fetch(:bank, :accounts)
    assert {:ok, documents} = Catalog.fetch(:documents, :documents)

    refute :image_local_path in entries.detail_fields
    refute :image_key in entries.detail_fields
    refute :session_id in accounts.detail_fields
    refute :rel_path in documents.detail_fields

    assert :raw_input in entries.lazy_fields
    assert :raw_json in elem(Catalog.fetch(:bank, :transactions), 1).lazy_fields
    assert :markdown in elem(Catalog.fetch(:documents, :ocr_pages), 1).lazy_fields
  end

  test "new personal records expose row evidence without authority or cache tables" do
    assert {:ok, symptoms} = Catalog.fetch(:health, :symptoms)
    assert {:ok, mood} = Catalog.fetch(:mood, :observations)
    assert {:ok, scrobbles} = Catalog.fetch(:music, :scrobbles)
    assert {:ok, holdings} = Catalog.fetch(:parqet, :holdings)
    assert {:ok, environment_hours} = Catalog.fetch(:environment, :hours)
    assert {:ok, location_hours} = Catalog.fetch(:environment, :location_hours)
    assert {:ok, places} = Catalog.fetch(:environment, :places)

    refute :connection_id in symptoms.detail_fields
    refute :connection_id in mood.detail_fields
    assert :normalization_reason in symptoms.lazy_fields
    assert :label_normalizations_json in mood.lazy_fields
    assert :raw_payload in scrobbles.lazy_fields
    assert :metadata in holdings.lazy_fields
    assert :raw_weather in environment_hours.lazy_fields
    assert :raw_air in environment_hours.lazy_fields
    assert :evidence_uid in location_hours.lazy_fields
    assert :provider in places.preview_fields
    assert places.semantic_warning =~ "calendar_geo"
    assert places.semantic_warning =~ "airport codes or street addresses"
    assert places.semantic_warning =~ "country code may be absent"

    assert {:ok, %{label: "Temperature (°C)"}} =
             Catalog.field(environment_hours, :temperature_2m)

    assert {:ok, %{label: "PM2.5 (µg/m³)"}} = Catalog.field(environment_hours, :pm2_5)

    assert {:ok, %{label: "Grass pollen (grains/m³)"}} =
             Catalog.field(environment_hours, :grass_pollen)

    refute :evidence_href in location_hours.detail_fields
    refute :evidence_etag in location_hours.detail_fields

    refute Enum.any?(Catalog.all(), &(&1.table == "symptom_normalization_terms"))
    refute Enum.any?(Catalog.all(), &(&1.table == "mood_normalization_terms"))
    refute Enum.any?(Catalog.all(), &(&1.table == "parqet_tokens"))
    refute Enum.any?(Catalog.all(), &(&1.table == "provider_refresh_state"))
    refute Enum.any?(Catalog.all(), &(&1.table == "scalable_oauth_registrations"))
    refute Enum.any?(Catalog.all(), &(&1.table == "scalable_oauth_tokens"))
    refute Enum.any?(Catalog.all(), &(&1.table == "scalable_oauth_states"))
    refute Enum.any?(Catalog.all(), &(&1.table == "environment_sync_state"))
    refute Enum.any?(Catalog.all(), &(&1.table == "location_normalizations"))
  end

  test "every relation targets an exact-filterable catalog field" do
    for collection <- Catalog.all(), relation <- collection.relations do
      assert {:ok, _source_field} = Catalog.field(collection, relation.field)
      assert {:ok, target} = Catalog.fetch(relation.target_context, relation.target_collection)
      assert {:ok, target_field} = Catalog.field(target, relation.target_field)

      assert :exact in target_field.filter_ops,
             "#{relation.target_context}.#{relation.target_collection}.#{relation.target_field} must support exact relation filters"
    end
  end

  test "unknown context, collection, and field identifiers fail closed" do
    assert {:error, :unknown_collection} = Catalog.fetch("auth", "users")
    assert {:error, :unknown_collection} = Catalog.fetch("health", "whoop_tokens")

    assert {:error, :unknown_collection} =
             Catalog.fetch("health", "symptom_normalization_terms")

    assert {:error, :unknown_collection} = Catalog.fetch("mood", "mood_normalization_terms")
    assert {:error, :unknown_collection} = Catalog.fetch("parqet", "parqet_tokens")
    assert [] = Catalog.collections("secrets")

    assert {:ok, collection} = Catalog.fetch("documents", "documents")
    assert {:error, :unknown_field} = Catalog.field(collection, "rel_path")
    assert {:error, :unknown_field} = Catalog.field(collection, "id; DROP TABLE documents")
  end

  defp application_tables(repo) do
    database = Application.fetch_env!(:mcp, repo) |> Keyword.fetch!(:database)

    assert {:ok, %{rows: rows}} =
             Connection.run(database, &Connection.query(&1, "PRAGMA table_list"))

    for ["main", name, type, _columns, _without_rowid, _strict] <- rows,
        type in ["table", "virtual"],
        not String.starts_with?(name, "sqlite_"),
        name not in ["schema_migrations", "ecto_schema_migrations"] do
      name
    end
  end
end
