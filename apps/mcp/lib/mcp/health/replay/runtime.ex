defmodule Mcp.Health.Replay.Runtime do
  @moduledoc false

  alias Exqlite.{Flags, Sqlite3, Sqlite3NIF}
  alias Mcp.Health.{CanonicalHash, Replay}

  @database_specs [
    {Mcp.Repos.Health, "health.db"},
    {Mcp.Repos.Food, "foodlog.db"},
    {Mcp.Repos.Mood, "mood.db"},
    {Mcp.Repos.Music, "music.db"},
    {Mcp.Repos.Environment, "environment.db"},
    {Mcp.Repos.Triggers, "triggers.db"}
  ]
  @credential_tables ~w(
    whoop_tokens
    withings_tokens
    whoop_oauth_state
    withings_oauth_state
    provider_refresh_state
  )
  @sidecar_suffixes ~w(-wal -shm -journal)
  @temporary_prefix "mcp-health-replay-"
  @repo_timeout 5_000
  @health_replay_repo_defaults [
    priv: "priv/repos/health",
    migration_source: "ecto_schema_migrations"
  ]
  @whoop_backfill_reason_codes ~w(
    batch_not_found
    batch_too_large
    delete_contains_projection_data
    duplicate_child_key
    duplicate_object
    envelope_too_large
    invalid_collection
    invalid_command
    invalid_cycle_group
    invalid_datetime
    invalid_enum_value
    invalid_envelope
    invalid_interval
    invalid_json_shape
    invalid_legacy_cycle
    invalid_legacy_workout
    invalid_local_date
    invalid_nonnegative_integer
    invalid_object
    invalid_object_count
    invalid_operation
    invalid_positive_integer
    invalid_projection_mode
    invalid_provider_revision_policy
    invalid_raw_payload
    invalid_recovery
    invalid_recovery_date
    invalid_sleep
    invalid_slug
    invalid_source
    invalid_string
    invalid_timezone
    invalid_wake_date
    invalid_workout
    legacy_row_missing
    recovery_cycle_mismatch
    source_identity_mismatch
    stored_envelope_decode_failed
    stored_envelope_hash_mismatch
    unsupported_schema_version
  )

  @doc "Run one fail-closed, disposable Health replay."
  @spec run(String.t(), DateTime.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def run(input_dir, as_of, opts \\ [])

  def run(input_dir, %DateTime{} = as_of, opts) when is_binary(input_dir) do
    timezone = Keyword.get(opts, :tz)
    mode = Keyword.get(opts, :mode, :dev)

    with :ok <- ensure_runtime(mode),
         :ok <- ensure_application_stopped(),
         :ok <- validate_timezone(as_of, timezone),
         {:ok, input} <- preflight(input_dir) do
      result = run_disposable(input, as_of, timezone)
      finalize_run(result, verify_input_unchanged(input))
    end
  rescue
    _ -> error("replay_runtime_error")
  catch
    :exit, _ -> error("replay_runtime_exit")
  end

  def run(_, _, _), do: error("invalid_arguments")

  @doc false
  @spec preflight(String.t()) :: {:ok, map()} | {:error, map()}
  def preflight(input_dir) when is_binary(input_dir) do
    expanded = Path.expand(input_dir)

    with :ok <- reject_symlink_components(expanded),
         :ok <- regular_directory(expanded),
         {:ok, paths} <- required_databases(expanded),
         :ok <- validate_database_files(paths),
         :ok <- reject_credentials(Map.fetch!(paths, "health.db")),
         {:ok, hashes} <- hash_files(paths) do
      {:ok, %{dir: expanded, paths: paths, hashes: hashes}}
    end
  rescue
    _ -> error("invalid_snapshot")
  end

  def preflight(_), do: error("invalid_input_directory")

  defp ensure_runtime(:dev) do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :dev,
      do: :ok,
      else: error("replay_requires_dev")
  end

  defp ensure_runtime(:production_job) do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :prod and
         System.get_env("MCP_HEALTH_REPLAY_JOB") == "1",
       do: :ok,
       else: error("replay_requires_production_job")
  end

  defp ensure_runtime(_mode), do: error("invalid_replay_mode")

  defp ensure_application_stopped do
    started? =
      Enum.any?(Application.started_applications(), fn {application, _description, _version} ->
        application in [:mcp, :mcp_web, :oban, :finch]
      end)

    named_process? =
      Enum.any?([Mcp.Supervisor, Mcp.Finch, Mcp.Server], &(Process.whereis(&1) != nil))

    if started? or named_process?, do: error("application_already_started"), else: :ok
  end

  defp validate_timezone(%DateTime{} = as_of, timezone)
       when is_binary(timezone) and timezone != "" do
    case DateTime.shift_zone(as_of, timezone, Tz.TimeZoneDatabase) do
      {:ok, _shifted} -> :ok
      {:error, _reason} -> error("invalid_timezone")
    end
  end

  defp validate_timezone(_, _), do: error("invalid_timezone")

  defp run_disposable(input, as_of, timezone) do
    with :ok <- start_safe_dependencies() do
      try do
        with_effect_guards(timezone, fn ->
          execute_replay(input, as_of, timezone)
        end)
      rescue
        _ -> error("replay_execution_failed")
      catch
        :exit, _ -> error("replay_execution_exit")
        _, _ -> error("replay_execution_failed")
      end
    end
  end

  defp start_safe_dependencies do
    with {:ok, _} <- Application.ensure_all_started(:ecto_sqlite3),
         {:ok, _} <- Application.ensure_all_started(:tz) do
      if Application.get_application(Mcp.Application) == :mcp and
           Enum.any?(Application.started_applications(), fn {application, _, _} ->
             application in [:mcp, :mcp_web, :oban, :finch]
           end) do
        error("unsafe_dependency_start")
      else
        :ok
      end
    else
      _ -> error("dependency_start_failed")
    end
  end

  defp execute_replay(input, as_of, timezone) do
    baseline_capture = &capture_baseline(&1, as_of, timezone)
    candidate_capture = &capture_candidate(&1, input.hashes, as_of, timezone)

    with {:ok, %{baseline: baseline, candidate: candidate}} <-
           with_sequential_copies(input, baseline_capture, candidate_capture) do
      evaluate(baseline, candidate)
    end
  end

  defp capture_baseline(directory, as_of, timezone) do
    with_repos(directory, fn ->
      case Replay.capture(as_of, tz: timezone) do
        {:ok, manifest} ->
          {:ok,
           %{
             manifest: manifest,
             compatibility: Replay.compatibility_digest()
           }}

        {:error, _reason} ->
          error("baseline_capture_failed")
      end
    end)
  end

  defp capture_candidate(directory, input_hashes, as_of, timezone) do
    with_repos(directory, fn ->
      with :ok <- migrate_health(),
           {:ok, first} <- candidate_round(input_hashes, as_of, timezone),
           {:ok, second} <- candidate_round(input_hashes, as_of, timezone),
           {:ok, third} <- candidate_round(input_hashes, as_of, timezone) do
        {:ok,
         %{
           rounds: [first, second, third],
           integrity: Replay.integrity_report(),
           semantics: Replay.semantic_report()
         }}
      end
    end)
  end

  defp candidate_round(input_hashes, as_of, timezone) do
    reference = make_ref()
    previous_emits = env_value(:trigger_emits)
    Application.put_env(:mcp, :trigger_emits, {:capture, self(), reference})

    try do
      seed = CanonicalHash.sha256(input_hashes)

      with {:ok, backfills} <- Replay.run_backfills(seed, tz: timezone),
           {:ok, manifest} <- Replay.capture(as_of, tz: timezone) do
        {:ok,
         %{
           backfills: backfills,
           manifest: manifest,
           compatibility: Replay.compatibility_digest(),
           foundation: Replay.foundation_digest(),
           events: captured_events(reference)
         }}
      else
        {:error, detail} when is_map(detail) ->
          error(backfill_failure_code(detail))

        {:error, _reason} ->
          error("candidate_capture_failed")
      end
    after
      discard_captured_events(reference)
      restore_env_value(:trigger_emits, previous_emits)
    end
  end

  @doc false
  def backfill_failure_code(detail) when is_map(detail) do
    whoop = backfill_provider_code(detail["whoop"] || detail[:whoop])
    withings = backfill_provider_code(detail["withings"] || detail[:withings])

    case {whoop, withings} do
      {nil, nil} -> "backfill_failed"
      {code, nil} -> provider_backfill_failure_code("whoop", code)
      {nil, code} -> provider_backfill_failure_code("withings", code)
      {_whoop, _withings} -> "provider_backfills_failed"
    end
  end

  def backfill_failure_code(_detail), do: "backfill_failed"

  defp backfill_provider_code(detail) when is_map(detail) do
    status = detail["status"] || detail[:status]
    code = detail["code"] || detail[:code]
    if status in ["error", :error], do: code, else: nil
  end

  defp backfill_provider_code(_detail), do: nil

  defp provider_backfill_failure_code(provider, code) when is_atom(code),
    do: provider_backfill_failure_code(provider, Atom.to_string(code))

  defp provider_backfill_failure_code(provider, code) when is_binary(code) do
    case {provider, code} do
      {"whoop", "storage_error"} ->
        "whoop_backfill_storage_error"

      {"whoop", "legacy_projection_incomplete"} ->
        "whoop_backfill_incomplete"

      {"whoop", "legacy_projection_drift"} ->
        "whoop_backfill_projection_drift"

      {"whoop", "legacy_projection_collision"} ->
        "whoop_backfill_projection_collision"

      {"whoop", "provider_account_mismatch"} ->
        "whoop_backfill_account_mismatch"

      {"whoop", "missing_source_identity"} ->
        "whoop_backfill_identity_missing"

      {"withings", "storage_error"} ->
        "withings_backfill_storage_error"

      {"withings", "legacy_projection_incomplete"} ->
        "withings_backfill_incomplete"

      {"withings", "legacy_projection_drift"} ->
        "withings_backfill_projection_drift"

      {"withings", "legacy_projection_collision"} ->
        "withings_backfill_projection_collision"

      {"withings", "invalid_legacy_measure_group"} ->
        "withings_backfill_invalid_measure_group"

      {"withings", "legacy_group_revision_conflict"} ->
        "withings_backfill_revision_conflict"

      {"withings", "provider_account_mismatch"} ->
        "withings_backfill_account_mismatch"

      {"withings", "missing_source_identity"} ->
        "withings_backfill_identity_missing"

      {"whoop", _unknown} ->
        if code in @whoop_backfill_reason_codes,
          do: "whoop_backfill_#{code}",
          else: "whoop_backfill_failed"

      {"withings", _unknown} ->
        "withings_backfill_failed"
    end
  end

  defp provider_backfill_failure_code("whoop", _unknown), do: "whoop_backfill_failed"
  defp provider_backfill_failure_code("withings", _unknown), do: "withings_backfill_failed"

  defp migrate_health do
    previous_leader = Process.group_leader()

    with {:ok, capture} <- StringIO.open("") do
      try do
        Process.group_leader(self(), capture)

        Mcp.Repos.Health
        |> Ecto.Migrator.migrations()
        |> Enum.filter(&match?({:down, _version, _name}, &1))
        |> Enum.reduce_while(:ok, fn {:down, version, _name}, :ok ->
          case migrate_health_to(version) do
            :ok -> {:cont, :ok}
            {:error, _detail} = error -> {:halt, error}
          end
        end)
      rescue
        exception -> exception |> Exception.message() |> migration_failure_code() |> error()
      after
        Process.group_leader(self(), previous_leader)
        StringIO.close(capture)
      end
    else
      _ -> error("migration_capture_failed")
    end
  end

  defp migrate_health_to(version) do
    try do
      Ecto.Migrator.run(Mcp.Repos.Health, :up, to: version, log: false)
      :ok
    rescue
      exception ->
        exception
        |> Exception.message()
        |> migration_failure_code(version)
        |> error()
    end
  end

  @doc false
  def migration_failure_code(message) when is_binary(message) do
    normalized = String.downcase(message)

    cond do
      String.contains?(normalized, "no such column: version") ->
        "migration_schema_ledger_invalid"

      String.contains?(normalized, "could not find migrations directory") ->
        "migration_path_unavailable"

      String.contains?(normalized, "no such table") ->
        missing_table_code(normalized)

      String.contains?(normalized, "duplicate column name") ->
        "migration_duplicate_column"

      String.contains?(normalized, "already exists") ->
        "migration_object_exists"

      String.contains?(normalized, "foreign key constraint failed") ->
        "migration_foreign_key_constraint"

      String.contains?(normalized, "foreign key mismatch") ->
        "migration_foreign_key_mismatch"

      String.contains?(normalized, "unique constraint failed") ->
        "migration_unique_constraint"

      String.contains?(normalized, "database is locked") ->
        "migration_database_locked"

      String.contains?(normalized, "readonly") ->
        "migration_readonly"

      String.contains?(normalized, "cannot start a transaction") ->
        "migration_nested_transaction"

      String.contains?(normalized, "cannot commit") or
          String.contains?(normalized, "cannot rollback") ->
        "migration_transaction_state"

      String.contains?(normalized, "syntax error") ->
        "migration_syntax_error"

      true ->
        "migration_failed"
    end
  end

  def migration_failure_code(_message), do: "migration_failed"

  @doc false
  def migration_failure_code(message, version) do
    case migration_failure_code(message) do
      "migration_failed" -> migration_stage_failure_code(version)
      classified -> classified
    end
  end

  defp migration_stage_failure_code(20_260_801_093_952),
    do: "migration_foundation_failed"

  defp migration_stage_failure_code(20_260_801_101_500),
    do: "migration_authorization_identity_failed"

  defp migration_stage_failure_code(20_260_801_103_000),
    do: "migration_legacy_ownership_expansion_failed"

  defp migration_stage_failure_code(20_260_801_104_500),
    do: "migration_sync_cursors_failed"

  defp migration_stage_failure_code(20_260_802_122_829),
    do: "migration_transport_lineage_failed"

  defp migration_stage_failure_code(version) when version < 20_260_801_093_952,
    do: "migration_existing_history_failed"

  defp migration_stage_failure_code(_version), do: "migration_unknown_stage_failed"

  defp missing_table_code(message) do
    cond do
      String.contains?(message, "ecto_schema_migrations") ->
        "migration_missing_ecto_schema_migrations"

      String.contains?(message, "provider_authorization_state") ->
        "migration_missing_provider_authorization_state"

      String.contains?(message, "health_legacy_projection_ownership") ->
        "migration_missing_legacy_projection_ownership"

      String.contains?(message, "health_source_instances") ->
        "migration_missing_source_instances"

      true ->
        "migration_missing_table"
    end
  end

  defp evaluate(
         baseline,
         %{rounds: [first, second, third], integrity: integrity, semantics: semantics}
       ) do
    baseline_candidate = Replay.compare(baseline.manifest, first.manifest)
    first_second = Replay.compare(first.manifest, second.manifest)
    second_third = Replay.compare(second.manifest, third.manifest)

    checks = %{
      "migration_consumer_parity" => baseline_candidate["compatible"] == true,
      "compatibility_parity" => baseline.compatibility == first.compatibility,
      "second_capture_noop" => first_second["compatible"] == true,
      "third_capture_noop" => second_third["compatible"] == true,
      "foundation_noop" =>
        first.foundation == second.foundation and second.foundation == third.foundation,
      "compatibility_noop" =>
        first.compatibility == second.compatibility and
          second.compatibility == third.compatibility,
      "backfill_noop" => noop_backfills?(second.backfills) and noop_backfills?(third.backfills),
      "historical_events_suppressed" =>
        Enum.all?([first, second, third], &(&1.events["event_count"] == 0)),
      "integrity" => integrity_ok?(integrity),
      "catalog_semantics" => semantics["valid"] == true
    }

    report = %{
      "schema_version" => 1,
      "status" => if(Enum.all?(checks, &elem(&1, 1)), do: "passed", else: "failed"),
      "checks" => checks,
      "component_migration_parity" => baseline_candidate["checks"] || %{},
      "baseline" => Replay.public_manifest(baseline.manifest),
      "candidate" => Replay.public_manifest(first.manifest),
      "backfills" => %{
        "first" => first.backfills,
        "second" => second.backfills,
        "third" => third.backfills
      },
      "events" => %{
        "first" => first.events,
        "second" => second.events,
        "third" => third.events
      },
      "integrity" => integrity,
      "semantics" => semantics
    }

    if report["status"] == "passed",
      do: {:ok, report},
      else: {:error, %{"code" => "replay_checks_failed", "report" => report}}
  end

  defp evaluate(_, _), do: error("invalid_replay_result")

  @doc false
  def integrity_ok?(integrity) do
    integrity["integrity_ok"] == true and
      integrity["foreign_key_violations"] == 0 and
      integrity["accepted_batches"] == 0 and
      integrity["failed_batches"] == 0 and
      integrity["unmaterialized_current_objects"] == 0
  end

  defp noop_backfills?(backfills) do
    Enum.all?(~w(whoop withings), fn provider ->
      case backfills[provider] do
        %{"operation" => "noop", "error_count" => 0} -> true
        _ -> false
      end
    end)
  end

  defp captured_events(reference) do
    events = receive_captured_events(reference, [])

    topics =
      events
      |> Enum.map(& &1.topic)
      |> Enum.frequencies()

    %{"event_count" => length(events), "topic_counts" => topics}
  end

  defp receive_captured_events(reference, events) do
    receive do
      {:mcp_trigger_event, ^reference, event} ->
        receive_captured_events(reference, [event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp discard_captured_events(reference) do
    receive do
      {:mcp_trigger_event, ^reference, _event} -> discard_captured_events(reference)
    after
      0 -> :ok
    end
  end

  defp with_repos(directory, fun) when is_function(fun, 0) do
    previous = Map.new(@database_specs, fn {repo, _file} -> {repo, env_value(repo)} end)

    try do
      configure_repos(directory)

      case start_repos(directory) do
        {:ok, pids} ->
          outcome = capture_outcome(fun)

          case stop_repos(pids) do
            :ok -> restore_outcome(outcome)
            {:error, _} -> error("temporary_cleanup_failed")
          end

        {:error, pids} ->
          case stop_repos(pids) do
            :ok -> error("repo_start_failed")
            {:error, _} -> error("temporary_cleanup_failed")
          end
      end
    after
      restore_repo_env(previous)
    end
  end

  defp configure_repos(directory) do
    Enum.each(@database_specs, fn {repo, filename} ->
      replay_config =
        replay_repo_config(
          repo,
          Application.get_env(:mcp, repo, []),
          Path.join(directory, filename)
        )

      Application.put_env(:mcp, repo, replay_config)
    end)
  end

  @doc false
  def replay_repo_config(repo, configured, database)
      when is_atom(repo) and is_list(configured) and is_binary(database) do
    defaults = if repo == Mcp.Repos.Health, do: @health_replay_repo_defaults, else: []

    defaults
    |> Keyword.merge(configured)
    |> Keyword.put(:database, database)
    |> Keyword.put(:pool, DBConnection.ConnectionPool)
    |> Keyword.put(:pool_size, 1)
    |> Keyword.put(:journal_mode, :wal)
    |> Keyword.put(:busy_timeout, @repo_timeout)
    |> Keyword.put(:log, false)
  end

  defp start_repos(directory) do
    Enum.reduce_while(@database_specs, {:ok, []}, fn {repo, filename}, {:ok, pids} ->
      opts =
        Application.fetch_env!(:mcp, repo)
        |> Keyword.put(:database, Path.join(directory, filename))

      result =
        try do
          repo.start_link(opts)
        catch
          :exit, _reason -> {:error, :repo_start_exit}
        end

      case result do
        {:ok, pid} -> {:cont, {:ok, [pid | pids]}}
        {:error, _reason} -> {:halt, {:error, pids}}
      end
    end)
  end

  defp stop_repos(pids) do
    results = Enum.map(pids, &stop_repo/1)

    if Enum.all?(results, &(&1 == :ok)),
      do: :ok,
      else: error("repo_stop_failed")
  end

  defp stop_repo(pid) do
    monitor = Process.monitor(pid)

    stop_result =
      try do
        Supervisor.stop(pid, :normal, @repo_timeout)
      catch
        :exit, _reason -> :error
      end

    down_result =
      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        @repo_timeout -> :error
      end

    Process.demonitor(monitor, [:flush])

    if stop_result == :ok and down_result == :ok, do: :ok, else: :error
  end

  defp restore_repo_env(previous) do
    Enum.each(previous, fn {repo, value} -> restore_env_value(repo, value) end)
  end

  defp install_effect_guards(timezone) do
    guarded = %{
      trigger_emits: :disabled,
      whoop_adapter_enabled: false,
      withings_adapter_enabled: false,
      whoop_profile_get: &deny0/0,
      whoop_api_get: &deny2/2,
      withings_api_post: &deny3/3,
      health_oauth_poster: &deny2/2,
      whoop_sync_runner: &deny1/1,
      withings_sync_runner: &deny1/1,
      local_tz: timezone
    }

    previous = Map.new(guarded, fn {key, _value} -> {key, env_value(key)} end)
    Enum.each(guarded, fn {key, value} -> Application.put_env(:mcp, key, value) end)
    previous
  end

  defp with_effect_guards(timezone, fun) when is_function(fun, 0) do
    previous = Map.new(effect_guard_keys(), &{&1, env_value(&1)})

    try do
      install_effect_guards(timezone)
      fun.()
    after
      restore_env(previous)
    end
  end

  defp effect_guard_keys do
    ~w(
      trigger_emits
      whoop_adapter_enabled
      withings_adapter_enabled
      whoop_profile_get
      whoop_api_get
      withings_api_post
      health_oauth_poster
      whoop_sync_runner
      withings_sync_runner
      local_tz
    )a
  end

  defp restore_env(previous) do
    Enum.each(previous, fn {key, value} -> restore_env_value(key, value) end)
  end

  defp env_value(key) do
    case Application.fetch_env(:mcp, key) do
      {:ok, value} -> {:set, value}
      :error -> :unset
    end
  end

  defp restore_env_value(key, {:set, value}), do: Application.put_env(:mcp, key, value)
  defp restore_env_value(key, :unset), do: Application.delete_env(:mcp, key)

  defp deny0, do: raise("offline_replay_network_denied")
  defp deny1(_arg), do: raise("offline_replay_network_denied")
  defp deny2(_first, _second), do: raise("offline_replay_network_denied")
  defp deny3(_first, _second, _third), do: raise("offline_replay_network_denied")

  defp regular_directory(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, %File.Stat{type: :symlink}} -> error("symlink_refused")
      _ -> error("invalid_input_directory")
    end
  end

  defp reject_symlink_components(path) do
    path
    |> Path.split()
    |> Enum.reduce_while(nil, fn component, current ->
      current = append_path_component(current, component)

      case File.lstat(current) do
        {:ok, %File.Stat{type: :symlink} = stat} ->
          if trusted_root_alias?(current, stat),
            do: {:cont, current},
            else: {:halt, error("symlink_refused")}

        {:ok, _stat} ->
          {:cont, current}

        {:error, _reason} ->
          {:halt, error("invalid_input_directory")}
      end
    end)
    |> case do
      {:error, _} = error -> error
      _path -> :ok
    end
  end

  defp append_path_component(nil, component), do: component
  defp append_path_component(current, component), do: Path.join(current, component)

  # Darwin exposes root-owned aliases such as /var -> /private/var and
  # /tmp -> /private/tmp. They are outside the user-controlled snapshot path
  # and cannot be replaced by the invoking user; every later component remains
  # subject to the strict no-symlink check.
  defp trusted_root_alias?(path, %File.Stat{uid: 0}), do: Path.dirname(path) == "/"
  defp trusted_root_alias?(_path, _stat), do: false

  defp required_databases(directory) do
    paths =
      Map.new(@database_specs, fn {_repo, filename} ->
        {filename, Path.join(directory, filename)}
      end)

    case Enum.find(paths, fn {_filename, path} -> not regular_file?(path) end) do
      nil ->
        {:ok, paths}

      {_filename, path} ->
        if symlink?(path), do: error("symlink_refused"), else: error("missing_database")
    end
  end

  defp validate_database_files(paths) do
    Enum.reduce_while(paths, :ok, fn {_filename, path}, :ok ->
      cond do
        Enum.any?(@sidecar_suffixes, &sidecar_present?(path <> &1)) ->
          {:halt, error("sqlite_sidecar_refused")}

        sqlite_ok?(path) ->
          {:cont, :ok}

        true ->
          {:halt, error("invalid_sqlite_database")}
      end
    end)
  end

  defp reject_credentials(health_path) do
    with_readonly(health_path, fn database ->
      Enum.reduce_while(@credential_tables, :ok, fn table, :ok ->
        if table_exists?(database, table) and
             scalar(database, "SELECT COUNT(*) FROM \"#{table}\"") > 0 do
          {:halt, error("credentials_present")}
        else
          {:cont, :ok}
        end
      end)
    end)
  end

  defp sqlite_ok?(path) do
    case with_readonly(path, fn database -> scalar(database, "PRAGMA quick_check") == "ok" end) do
      true -> true
      _ -> false
    end
  end

  defp with_readonly(path, fun) do
    # A normal read-only open of a WAL-mode database may still create `-shm`
    # and zero-length `-wal` files beside it. Replay inputs are immutable by
    # contract, so use SQLite's URI `immutable=1` mode and verify their hashes
    # again after the run. The preceding lstat and sidecar checks keep this
    # safe for the self-contained snapshots accepted by this runtime.
    uri = "file:" <> encode_sqlite_path(path) <> "?mode=ro&immutable=1"

    flags =
      Flags.put_file_open_flags([
        :sqlite_open_readonly,
        :sqlite_open_uri
      ])

    case Sqlite3NIF.open(uri, flags) do
      {:ok, database} ->
        try do
          :ok = Sqlite3.execute(database, "PRAGMA query_only = ON")
          fun.(database)
        after
          Sqlite3NIF.close(database)
        end

      {:error, _reason} ->
        error("database_unavailable")
    end
  end

  defp encode_sqlite_path(path) do
    URI.encode(path, fn character ->
      URI.char_unreserved?(character) or character == ?/
    end)
  end

  defp table_exists?(database, table) do
    scalar(
      database,
      "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table]
    ) == 1
  end

  defp scalar(database, sql, params \\ []) do
    with {:ok, statement} <- Sqlite3.prepare(database, sql) do
      try do
        :ok = Sqlite3.bind(statement, params)

        case Sqlite3.fetch_all(database, statement) do
          {:ok, [[value] | _]} -> value
          _ -> nil
        end
      after
        Sqlite3.release(database, statement)
      end
    else
      _ -> nil
    end
  end

  defp hash_files(paths) do
    hashes = Map.new(paths, fn {filename, path} -> {filename, file_hash(path)} end)

    if Enum.all?(hashes, fn {_filename, hash} -> is_binary(hash) end),
      do: {:ok, hashes},
      else: error("input_hash_failed")
  end

  defp file_hash(path) do
    state =
      path
      |> File.stream!(1_048_576, [])
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))

    state
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  rescue
    _ -> nil
  end

  @doc false
  def verify_input_unchanged(input) do
    with :ok <- validate_database_files(input.paths),
         {:ok, current} <- hash_files(input.paths),
         true <- current == input.hashes do
      :ok
    else
      _ -> error("input_changed")
    end
  end

  @doc false
  def with_sequential_copies(
        input,
        baseline_capture,
        candidate_capture,
        directory_creator \\ &create_copy_directory/1
      )

  def with_sequential_copies(
        input,
        baseline_capture,
        candidate_capture,
        directory_creator
      )
      when is_function(baseline_capture, 1) and is_function(candidate_capture, 1) and
             is_function(directory_creator, 1) do
    with {:ok, baseline} <-
           with_disposable_copy(input, "baseline", baseline_capture, directory_creator),
         {:ok, candidate} <-
           with_disposable_copy(input, "candidate", candidate_capture, directory_creator) do
      {:ok, %{baseline: baseline, candidate: candidate}}
    end
  end

  def with_sequential_copies(_input, _baseline_capture, _candidate_capture, _directory_creator),
    do: error("invalid_copy_arguments")

  defp with_disposable_copy(input, label, capture, directory_creator) do
    case directory_creator.(label) do
      {:ok, directory} when is_binary(directory) ->
        outcome =
          capture_outcome(fn ->
            with :ok <- copy_databases(input.paths, directory) do
              capture.(directory)
            end
          end)

        finalize_copy_outcome(outcome, cleanup_directory(directory))

      {:ok, _invalid} ->
        error("temporary_directory_failed")

      {:error, _} = error ->
        error

      _ ->
        error("temporary_directory_failed")
    end
  end

  defp capture_outcome(fun) do
    try do
      {:returned, fun.()}
    catch
      kind, reason -> {:raised, kind, reason, __STACKTRACE__}
    end
  end

  defp finalize_copy_outcome(outcome, {:ok, _removed}), do: restore_outcome(outcome)

  defp finalize_copy_outcome(_outcome, _cleanup_failure),
    do: error("temporary_cleanup_failed")

  defp restore_outcome({:returned, result}), do: result

  defp restore_outcome({:raised, kind, reason, stacktrace}) do
    :erlang.raise(kind, reason, stacktrace)
  end

  defp create_copy_directory(label) do
    root = Path.expand(System.tmp_dir!())
    random = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(root, @temporary_prefix <> label <> "-" <> random)

    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok ->
            {:ok, path}

          {:error, _reason} ->
            cleanup_directory(path)
            error("temporary_directory_failed")
        end

      {:error, :eexist} ->
        create_copy_directory(label)

      {:error, _reason} ->
        error("temporary_directory_failed")
    end
  end

  defp copy_databases(paths, destination) do
    Enum.reduce_while(paths, :ok, fn {filename, source}, :ok ->
      target = Path.join(destination, filename)

      with :ok <- File.cp(source, target),
           :ok <- File.chmod(target, 0o600) do
        {:cont, :ok}
      else
        _ -> {:halt, error("database_copy_failed")}
      end
    end)
  end

  defp cleanup_directory(path) do
    expanded = Path.expand(path)
    root = Path.expand(System.tmp_dir!())

    if Path.dirname(expanded) == root and
         String.starts_with?(Path.basename(expanded), @temporary_prefix) do
      File.rm_rf(expanded)
    else
      {:error, :unsafe_cleanup_target}
    end
  end

  defp regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp sidecar_present?(path) do
    case File.lstat(path) do
      {:ok, _stat} -> true
      {:error, :enoent} -> false
      {:error, _reason} -> true
    end
  end

  defp finalize_input_check({:ok, report}),
    do: {:ok, Map.put(report, "input_unchanged", true)}

  defp finalize_input_check({:error, %{"report" => report} = failure}) do
    {:error, %{failure | "report" => Map.put(report, "input_unchanged", true)}}
  end

  defp finalize_input_check({:error, %{} = failure}), do: {:error, failure}
  defp finalize_input_check({:error, _reason}), do: error("replay_failed")

  if Mix.env() == :test do
    @doc false
    def __test_candidate_round__(input_hashes, as_of, timezone),
      do: candidate_round(input_hashes, as_of, timezone)

    @doc false
    def __test_evaluate__(baseline, candidate), do: evaluate(baseline, candidate)

    @doc false
    def __test_with_effect_guards__(timezone, fun), do: with_effect_guards(timezone, fun)

    @doc false
    def __test_with_repos__(directory, fun), do: with_repos(directory, fun)

    @doc false
    def __test_finalize_copy_cleanup__(result, cleanup_result),
      do: finalize_copy_outcome({:returned, result}, cleanup_result)
  end

  @doc false
  def finalize_run(
        {:error, %{"code" => "temporary_cleanup_failed"}} = cleanup_error,
        _input_check
      ),
      do: cleanup_error

  def finalize_run(result, :ok), do: finalize_input_check(result)
  def finalize_run(_result, {:error, _}), do: error("input_changed")

  defp error(code), do: {:error, %{"code" => code}}
end
