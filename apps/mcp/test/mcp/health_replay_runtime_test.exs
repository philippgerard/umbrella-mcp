defmodule Mcp.Health.Replay.RuntimeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Exqlite.Sqlite3
  alias Mcp.Health.Replay
  alias Mcp.Health.Replay.Runtime
  alias Mix.Tasks.Mcp.Health.Replay, as: ReplayTask

  @databases ~w(health.db foodlog.db mood.db music.db environment.db triggers.db)
  @repo_specs [
    {Mcp.Repos.Health, "health.db", Mcp.HealthReplayRuntimeTest.HealthRepo},
    {Mcp.Repos.Food, "foodlog.db", Mcp.HealthReplayRuntimeTest.FoodRepo},
    {Mcp.Repos.Mood, "mood.db", Mcp.HealthReplayRuntimeTest.MoodRepo},
    {Mcp.Repos.Music, "music.db", Mcp.HealthReplayRuntimeTest.MusicRepo},
    {Mcp.Repos.Environment, "environment.db", Mcp.HealthReplayRuntimeTest.EnvironmentRepo},
    {Mcp.Repos.Triggers, "triggers.db", Mcp.HealthReplayRuntimeTest.TriggersRepo}
  ]

  @tag :tmp_dir
  test "preflight accepts only complete, self-contained, credential-free snapshots", %{
    tmp_dir: tmp_dir
  } do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)

    assert {:ok, %{paths: paths, hashes: hashes}} = Runtime.preflight(snapshot)
    assert Map.keys(paths) |> Enum.sort() == Enum.sort(@databases)
    assert Map.keys(hashes) |> Enum.sort() == Enum.sort(@databases)
    assert Enum.all?(hashes, fn {_filename, hash} -> byte_size(hash) == 64 end)
    assert :ok = Runtime.verify_input_unchanged(Runtime.preflight(snapshot) |> elem(1))
    refute Enum.any?(@databases, &sidecar_present?(snapshot, &1))

    assert {:error, %{"code" => "replay_requires_dev"}} =
             Runtime.run(snapshot, ~U[2026-08-01 12:00:00Z], tz: "Europe/Berlin")
  end

  @tag :tmp_dir
  test "preflight rejects snapshot and database symlinks", %{tmp_dir: tmp_dir} do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)

    linked_snapshot = Path.join(tmp_dir, "linked-snapshot")
    File.ln_s!(snapshot, linked_snapshot)

    assert {:error, %{"code" => "symlink_refused"}} = Runtime.preflight(linked_snapshot)

    File.rm!(Path.join(snapshot, "mood.db"))
    File.ln_s!(Path.join(snapshot, "music.db"), Path.join(snapshot, "mood.db"))

    assert {:error, %{"code" => "symlink_refused"}} = Runtime.preflight(snapshot)
  end

  @tag :tmp_dir
  test "preflight rejects a symlink in a parent component", %{tmp_dir: tmp_dir} do
    real_parent = Path.join(tmp_dir, "real-parent")
    snapshot = Path.join(real_parent, "snapshot")
    File.mkdir!(real_parent)
    create_snapshot!(snapshot)

    linked_parent = Path.join(tmp_dir, "linked-parent")
    File.ln_s!(real_parent, linked_parent)

    assert {:error, %{"code" => "symlink_refused"}} =
             Runtime.preflight(Path.join(linked_parent, "snapshot"))
  end

  @tag :tmp_dir
  test "preflight rejects SQLite sidecars and retained provider credentials without changing input",
       %{tmp_dir: tmp_dir} do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    original_hashes = snapshot_hashes(snapshot)
    File.write!(Path.join(snapshot, "health.db-wal"), "fixture")

    assert {:error, %{"code" => "sqlite_sidecar_refused"}} = Runtime.preflight(snapshot)

    File.rm!(Path.join(snapshot, "health.db-wal"))

    with_database(Path.join(snapshot, "health.db"), fn database ->
      :ok = Sqlite3.execute(database, "INSERT INTO whoop_tokens DEFAULT VALUES")
    end)

    credential_hashes = snapshot_hashes(snapshot)
    assert {:error, %{"code" => "credentials_present"}} = Runtime.preflight(snapshot)
    assert snapshot_hashes(snapshot) == credential_hashes
    refute Enum.any?(@databases, &sidecar_present?(snapshot, &1))
    refute credential_hashes == original_hashes
  end

  @tag :tmp_dir
  test "input verification detects changes after preflight", %{tmp_dir: tmp_dir} do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    File.write!(Path.join(snapshot, "music.db"), "changed", [:append])

    assert {:error, %{"code" => "input_changed"}} = Runtime.verify_input_unchanged(input)
  end

  @tag :tmp_dir
  test "baseline is captured and removed before the candidate directory is created", %{
    tmp_dir: tmp_dir
  } do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    %{baseline: baseline, candidate: candidate, creator: creator} =
      sequential_copy_fixture(self())

    input_hashes = input.hashes

    baseline_capture = fn directory ->
      assert directory == baseline
      assert File.dir?(baseline)
      refute File.exists?(candidate)
      assert Enum.sort(File.ls!(baseline)) == Enum.sort(@databases)
      assert database_hashes(baseline) == input_hashes
      assert credential_tables_empty?(baseline)
      refute File.read!(Path.join(baseline, "health.db")) =~ "runtime-copy-private-canary"
      send(self(), {:baseline_copy_hashes, database_hashes(baseline)})
      {:ok, :baseline_capture}
    end

    candidate_capture = fn directory ->
      assert directory == candidate
      refute File.exists?(baseline)
      assert File.dir?(candidate)
      assert Enum.sort(File.ls!(candidate)) == Enum.sort(@databases)
      assert database_hashes(candidate) == input_hashes
      assert credential_tables_empty?(candidate)
      refute File.read!(Path.join(candidate, "health.db")) =~ "runtime-copy-private-canary"
      assert_receive {:baseline_copy_hashes, ^input_hashes}

      File.write!(Path.join(candidate, "music.db"), "candidate-only-mutation", [:append])
      assert :ok = Runtime.verify_input_unchanged(input)
      {:ok, :candidate_capture}
    end

    assert {:ok, %{baseline: :baseline_capture, candidate: :candidate_capture}} =
             Runtime.with_sequential_copies(
               input,
               baseline_capture,
               candidate_capture,
               creator
             )

    assert_received {:create_copy, "baseline", ^baseline, ^candidate, false, false}
    assert_received {:create_copy, "candidate", ^baseline, ^candidate, false, false}
    refute File.exists?(baseline)
    refute File.exists?(candidate)
  end

  @tag :tmp_dir
  test "replay repos and SQLite sidecars are quiescent before candidate creation", %{
    tmp_dir: tmp_dir
  } do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    original_configs =
      Map.new(@repo_specs, fn {repo, _filename, _name} ->
        {repo, Application.fetch_env(:mcp, repo)}
      end)

    on_exit(fn ->
      Enum.each(original_configs, fn
        {repo, {:ok, config}} -> Application.put_env(:mcp, repo, config)
        {repo, :error} -> Application.delete_env(:mcp, repo)
      end)
    end)

    Enum.each(@repo_specs, fn {repo, _filename, name} ->
      configured = Application.get_env(:mcp, repo, [])
      Application.put_env(:mcp, repo, Keyword.put(configured, :name, name))
    end)

    %{baseline: baseline, candidate: candidate, creator: base_creator} =
      sequential_copy_fixture(self())

    repo_names = Enum.map(@repo_specs, &elem(&1, 2))

    creator = fn label ->
      if label == "candidate" do
        assert Enum.all?(repo_names, &(Process.whereis(&1) == nil))
        refute File.exists?(baseline)
        refute sidecars_present?(baseline)
      end

      base_creator.(label)
    end

    capture = fn directory, result ->
      captured =
        Runtime.__test_with_repos__(directory, fn ->
          assert Enum.all?(repo_names, &is_pid(Process.whereis(&1)))

          Enum.each(repo_names, fn name ->
            assert {:ok, %{rows: [[1]]}} = Ecto.Adapters.SQL.query(name, "SELECT 1")
          end)

          {:ok, result}
        end)

      assert Enum.all?(repo_names, &(Process.whereis(&1) == nil))
      captured
    end

    assert {:ok, %{baseline: :baseline, candidate: :candidate}} =
             Runtime.with_sequential_copies(
               input,
               &capture.(&1, :baseline),
               &capture.(&1, :candidate),
               creator
             )

    assert Enum.all?(repo_names, &(Process.whereis(&1) == nil))
    refute File.exists?(baseline)
    refute File.exists?(candidate)
    refute sidecars_present?(baseline)
    refute sidecars_present?(candidate)
  end

  @tag :tmp_dir
  test "baseline failures clean immediately and never create a candidate", %{tmp_dir: tmp_dir} do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    %{baseline: baseline, candidate: candidate, creator: creator} =
      sequential_copy_fixture(self())

    assert {:error, %{"code" => "baseline_capture_failed"}} =
             Runtime.with_sequential_copies(
               input,
               fn directory ->
                 assert directory == baseline
                 {:error, %{"code" => "baseline_capture_failed"}}
               end,
               fn _directory -> flunk("candidate capture must not run") end,
               creator
             )

    assert_received {:create_copy, "baseline", ^baseline, ^candidate, false, false}
    refute_received {:create_copy, "candidate", ^baseline, ^candidate, _, _}
    refute File.exists?(baseline)
    refute File.exists?(candidate)
  end

  @tag :tmp_dir
  test "candidate directory failure happens only after baseline cleanup", %{tmp_dir: tmp_dir} do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    %{baseline: baseline, candidate: candidate, creator: base_creator} =
      sequential_copy_fixture(self())

    creator = fn
      "baseline" ->
        base_creator.("baseline")

      "candidate" ->
        refute File.exists?(baseline)
        {:error, %{"code" => "temporary_directory_failed"}}
    end

    assert {:error, %{"code" => "temporary_directory_failed"}} =
             Runtime.with_sequential_copies(
               input,
               fn _directory -> {:ok, :baseline_capture} end,
               fn _directory -> flunk("candidate capture must not run") end,
               creator
             )

    refute File.exists?(baseline)
    refute File.exists?(candidate)
  end

  @tag :tmp_dir
  test "phase-local cleanup covers raise, throw, and exit in both phases", %{
    tmp_dir: tmp_dir
  } do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    for phase <- [:baseline, :candidate],
        failure_kind <- [:raise, :throw, :exit] do
      %{baseline: baseline, candidate: candidate, creator: creator} =
        sequential_copy_fixture(self())

      operation = fn ->
        Runtime.with_sequential_copies(
          input,
          fn _directory ->
            if phase == :baseline,
              do: fail_phase(failure_kind, phase),
              else: {:ok, :baseline_capture}
          end,
          fn _directory -> fail_phase(failure_kind, phase) end,
          creator
        )
      end

      case failure_kind do
        :raise ->
          assert_raise RuntimeError, fn -> operation.() end

        :throw ->
          assert catch_throw(operation.()) == {:private_phase_failure, phase}

        :exit ->
          assert catch_exit(operation.()) == {:private_phase_failure, phase}
      end

      refute File.exists?(baseline)
      refute File.exists?(candidate)

      if phase == :baseline do
        refute_received {:create_copy, "candidate", ^baseline, ^candidate, _, _}
      else
        assert_received {:create_copy, "candidate", ^baseline, ^candidate, false, false}
      end
    end
  end

  @tag :tmp_dir
  test "copy and cleanup failures stay fail-closed without creating both phases", %{
    tmp_dir: tmp_dir
  } do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    %{baseline: baseline, candidate: candidate, creator: creator} =
      sequential_copy_fixture(self())

    File.rm!(input.paths["music.db"])

    assert {:error, %{"code" => "database_copy_failed"}} =
             Runtime.with_sequential_copies(
               input,
               fn _directory -> flunk("capture must not run after a failed copy") end,
               fn _directory -> flunk("candidate must not run after a failed copy") end,
               creator
             )

    refute File.exists?(baseline)
    refute File.exists?(candidate)
    refute_received {:create_copy, "candidate", ^baseline, ^candidate, _, _}

    unsafe_copy = Path.join(tmp_dir, "mcp-health-replay-baseline-unsafe")
    File.mkdir!(unsafe_copy)

    unsafe_creator = fn
      "baseline" -> {:ok, unsafe_copy}
      "candidate" -> flunk("candidate must not be created after cleanup failure")
    end

    input = %{input | paths: Map.put(input.paths, "music.db", Path.join(snapshot, "health.db"))}

    assert {:error, %{"code" => "temporary_cleanup_failed"}} =
             Runtime.with_sequential_copies(
               input,
               fn _directory -> {:error, %{"code" => "baseline_capture_failed"}} end,
               fn _directory -> flunk("candidate capture must not run") end,
               unsafe_creator
             )

    assert File.dir?(unsafe_copy)
    File.rm_rf!(unsafe_copy)

    assert {:error, %{"code" => "temporary_cleanup_failed"}} =
             Runtime.__test_finalize_copy_cleanup__(
               {:error, %{"code" => "baseline_capture_failed"}},
               {:error, :eacces, "/private/redacted"}
             )
  end

  @tag :tmp_dir
  test "the final input hash check still catches changes between replay phases", %{
    tmp_dir: tmp_dir
  } do
    snapshot = Path.join(tmp_dir, "snapshot")
    create_snapshot!(snapshot)
    assert {:ok, input} = Runtime.preflight(snapshot)

    %{baseline: baseline, candidate: candidate, creator: creator} =
      sequential_copy_fixture(self())

    assert {:ok, captures} =
             Runtime.with_sequential_copies(
               input,
               fn _directory ->
                 File.write!(input.paths["music.db"], "changed-between-phases", [:append])
                 {:ok, :baseline_capture}
               end,
               fn _directory -> {:ok, :candidate_capture} end,
               creator
             )

    input_check = Runtime.verify_input_unchanged(input)
    assert {:error, %{"code" => "input_changed"}} = input_check

    assert {:error, %{"code" => "input_changed"}} =
             Runtime.finalize_run({:ok, captures}, input_check)

    refute File.exists?(baseline)
    refute File.exists?(candidate)
  end

  test "Mix task parser validates the offline replay contract" do
    arguments = [
      "--input",
      "/tmp/scrubbed-health-snapshot",
      "--as-of",
      "2026-08-01T12:00:00Z",
      "--timezone",
      "Europe/Berlin"
    ]

    assert {:ok,
            %{
              input: "/tmp/scrubbed-health-snapshot",
              as_of: ~U[2026-08-01 12:00:00Z],
              timezone: "Europe/Berlin"
            }} = ReplayTask.parse(arguments, :dev)

    assert {:error, "health replay must run with MIX_ENV=dev"} =
             ReplayTask.parse(arguments, :test)

    assert :help = ReplayTask.parse(["--help"], :test)
    assert {:error, "--input is required"} = ReplayTask.parse([], :dev)

    assert {:error, "--as-of or --timezone is invalid"} =
             ReplayTask.parse(List.replace_at(arguments, 3, "not-a-date"), :dev)

    assert {:error, "invalid replay arguments"} =
             ReplayTask.parse(arguments ++ ["unexpected"], :dev)

    assert {:error, "invalid replay arguments"} = ReplayTask.parse(:invalid, :dev)
    assert {:error, _reason} = ReplayTask.parse(arguments)
  end

  test "Mix task help and invalid input stay operator-safe" do
    help = capture_io(fn -> assert ReplayTask.run(["--help"]) == :ok end)
    assert help =~ "--input"

    capture_io(:stderr, fn ->
      assert_raise Mix.Error, ~r/health replay must run with MIX_ENV=dev/, fn ->
        ReplayTask.run([])
      end
    end)
  end

  test "public replay contracts reject malformed inputs before touching data" do
    assert {:error, %{"code" => "invalid_arguments"}} = Runtime.run(:invalid, :invalid)
    assert {:error, %{"code" => "invalid_input_directory"}} = Runtime.preflight(:invalid)
    assert {:error, "invalid_as_of"} = Replay.capture(:invalid)

    assert {:error, _timezone_reason} =
             Replay.capture(~U[2026-08-01 12:00:00Z], tz: "No/Such-Timezone")

    assert {:error, %{"code" => "invalid_replay_seed"}} = Replay.run_backfills(:invalid)

    assert %{"compatible" => false, "error" => "invalid_manifest"} =
             Replay.compare(%{}, :invalid)

    assert %{"error" => "invalid_manifest"} = Replay.public_manifest(:invalid)
  end

  test "integrity gate rejects accepted, failed, or unmaterialized current objects" do
    passing = %{
      "integrity_ok" => true,
      "foreign_key_violations" => 0,
      "accepted_batches" => 0,
      "failed_batches" => 0,
      "unmaterialized_current_objects" => 0
    }

    assert Runtime.integrity_ok?(passing)

    for field <-
          ~w(foreign_key_violations accepted_batches failed_batches unmaterialized_current_objects) do
      refute Runtime.integrity_ok?(Map.put(passing, field, 1))
    end

    refute Runtime.integrity_ok?(Map.put(passing, "integrity_ok", false))
  end

  test "a cleanup failure outranks a concurrent input-hash failure" do
    cleanup_error = {:error, %{"code" => "temporary_cleanup_failed"}}

    assert ^cleanup_error =
             Runtime.finalize_run(cleanup_error, {:error, %{"code" => "input_changed"}})

    assert {:error, %{"code" => "input_changed"}} =
             Runtime.finalize_run(
               {:error, %{"code" => "candidate_capture_failed"}},
               {:error, %{"code" => "input_changed"}}
             )

    assert {:error, %{"code" => "replay_failed"}} =
             Runtime.finalize_run({:error, "private runtime detail"}, :ok)
  end

  test "migration diagnostics remain static and privacy-safe" do
    assert Runtime.migration_failure_code("no such column: version") ==
             "migration_schema_ledger_invalid"

    assert Runtime.migration_failure_code("could not find migrations directory priv/repo") ==
             "migration_path_unavailable"

    assert Runtime.migration_failure_code("no such table: provider_authorization_state") ==
             "migration_missing_provider_authorization_state"

    assert Runtime.migration_failure_code("no such table: private_dynamic_name") ==
             "migration_missing_table"

    assert Runtime.migration_failure_code("duplicate column name: connection_id") ==
             "migration_duplicate_column"

    assert Runtime.migration_failure_code("FOREIGN KEY constraint failed") ==
             "migration_foreign_key_constraint"

    assert Runtime.migration_failure_code("database is locked") ==
             "migration_database_locked"

    assert Runtime.migration_failure_code("attempt to write a readonly database") ==
             "migration_readonly"

    for {message, expected} <- [
          {"no such table: ecto_schema_migrations", "migration_missing_ecto_schema_migrations"},
          {"no such table: health_legacy_projection_ownership",
           "migration_missing_legacy_projection_ownership"},
          {"no such table: health_source_instances", "migration_missing_source_instances"},
          {"table health_source_instances already exists", "migration_object_exists"},
          {"foreign key mismatch", "migration_foreign_key_mismatch"},
          {"UNIQUE constraint failed", "migration_unique_constraint"},
          {"cannot start a transaction within a transaction", "migration_nested_transaction"},
          {"cannot commit - no transaction is active", "migration_transaction_state"},
          {"cannot rollback - no transaction is active", "migration_transaction_state"},
          {"near SELECT: syntax error", "migration_syntax_error"}
        ] do
      assert Runtime.migration_failure_code(message) == expected
    end

    assert Runtime.migration_failure_code(:not_a_message) == "migration_failed"

    assert Runtime.migration_failure_code("owner-specific unexpected detail") ==
             "migration_failed"

    refute Runtime.migration_failure_code("owner-specific unexpected detail") =~
             "owner-specific"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_801_093_952
           ) == "migration_foundation_failed"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_801_103_000
           ) == "migration_legacy_ownership_expansion_failed"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_801_101_500
           ) == "migration_authorization_identity_failed"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_801_104_500
           ) == "migration_sync_cursors_failed"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_802_122_829
           ) == "migration_transport_lineage_failed"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_731_120_000
           ) == "migration_existing_history_failed"

    assert Runtime.migration_failure_code(
             "owner-specific unexpected detail",
             20_260_901_000_000
           ) == "migration_unknown_stage_failed"

    assert Runtime.migration_failure_code(
             "database is locked",
             20_260_801_093_952
           ) == "migration_database_locked"
  end

  test "isolated replay restores only static Health migration configuration" do
    health = Runtime.replay_repo_config(Mcp.Repos.Health, [], "/work/health.db")

    assert health[:database] == "/work/health.db"
    assert health[:priv] == "priv/repos/health"
    assert health[:migration_source] == "ecto_schema_migrations"
    assert health[:pool] == DBConnection.ConnectionPool
    assert health[:pool_size] == 1
    assert health[:log] == false

    overridden =
      Runtime.replay_repo_config(
        Mcp.Repos.Health,
        [priv: "priv/custom", migration_source: "custom_ledger"],
        "/work/health.db"
      )

    assert overridden[:priv] == "priv/custom"
    assert overridden[:migration_source] == "custom_ledger"

    food = Runtime.replay_repo_config(Mcp.Repos.Food, [], "/work/foodlog.db")
    refute Keyword.has_key?(food, :priv)
    refute Keyword.has_key?(food, :migration_source)
  end

  test "backfill diagnostics expose only code-owned provider failure classes" do
    assert Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "error", "code" => "legacy_projection_drift"},
             "withings" => %{"status" => "complete"}
           }) == "whoop_backfill_projection_drift"

    assert Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "complete"},
             "withings" => %{
               "status" => "error",
               "code" => "legacy_group_revision_conflict"
             }
           }) == "withings_backfill_revision_conflict"

    assert Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "error", "code" => "private_owner_detail"},
             "withings" => %{"status" => "complete"}
           }) == "whoop_backfill_failed"

    assert Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "error", "code" => "invalid_legacy_cycle"},
             "withings" => %{"status" => "complete"}
           }) == "whoop_backfill_invalid_legacy_cycle"

    assert Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "complete"},
             "withings" => %{"status" => "error", "code" => %{private: "detail"}}
           }) == "withings_backfill_failed"

    assert Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "error", "code" => "storage_error"},
             "withings" => %{"status" => "error", "code" => "storage_error"}
           }) == "provider_backfills_failed"

    refute Runtime.backfill_failure_code(%{
             "whoop" => %{"status" => "error", "code" => "private_owner_detail"}
           }) =~ "private_owner_detail"

    for {provider, reason, expected} <- [
          {"whoop", :storage_error, "whoop_backfill_storage_error"},
          {"whoop", "legacy_projection_incomplete", "whoop_backfill_incomplete"},
          {"whoop", "legacy_projection_collision", "whoop_backfill_projection_collision"},
          {"whoop", "provider_account_mismatch", "whoop_backfill_account_mismatch"},
          {"whoop", "missing_source_identity", "whoop_backfill_identity_missing"},
          {"withings", "storage_error", "withings_backfill_storage_error"},
          {"withings", "legacy_projection_incomplete", "withings_backfill_incomplete"},
          {"withings", "legacy_projection_drift", "withings_backfill_projection_drift"},
          {"withings", "legacy_projection_collision", "withings_backfill_projection_collision"},
          {"withings", "invalid_legacy_measure_group", "withings_backfill_invalid_measure_group"},
          {"withings", "provider_account_mismatch", "withings_backfill_account_mismatch"},
          {"withings", "missing_source_identity", "withings_backfill_identity_missing"}
        ] do
      other = if provider == "whoop", do: "withings", else: "whoop"

      detail = %{
        provider => %{"status" => "error", "code" => reason},
        other => %{"status" => "complete"}
      }

      assert Runtime.backfill_failure_code(detail) == expected
    end

    assert Runtime.backfill_failure_code(%{}) == "backfill_failed"
    assert Runtime.backfill_failure_code(:invalid) == "backfill_failed"
  end

  test "replay evaluation covers every compatibility and integrity gate" do
    components =
      Map.new(~w(inspector timeline insights trigger_conditions), fn component ->
        {component, %{"digest" => "#{component}-digest"}}
      end)

    manifest = %{"schema_version" => 1, "components" => components}

    noop_backfills = %{
      "whoop" => %{"operation" => "noop", "error_count" => 0},
      "withings" => %{"operation" => "noop", "error_count" => 0}
    }

    round = %{
      manifest: manifest,
      compatibility: "compatibility-digest",
      foundation: "foundation-digest",
      backfills: noop_backfills,
      events: %{"event_count" => 0, "topic_counts" => %{}}
    }

    integrity = %{
      "integrity_ok" => true,
      "foreign_key_violations" => 0,
      "accepted_batches" => 0,
      "failed_batches" => 0,
      "unmaterialized_current_objects" => 0
    }

    baseline = %{manifest: manifest, compatibility: "compatibility-digest"}

    candidate = %{
      rounds: [round, round, round],
      integrity: integrity,
      semantics: %{"valid" => true}
    }

    assert {:ok, %{"status" => "passed", "checks" => checks}} =
             Runtime.__test_evaluate__(baseline, candidate)

    assert Enum.all?(checks, &elem(&1, 1))

    assert MapSet.new(Map.keys(checks)) ==
             MapSet.new(~w(
               migration_consumer_parity
               compatibility_parity
               second_capture_noop
               third_capture_noop
               foundation_noop
               compatibility_noop
               backfill_noop
               historical_events_suppressed
               integrity
               catalog_semantics
             ))

    changed_manifest = put_in(manifest, ["components", "inspector", "digest"], "changed")
    [first, second, third] = candidate.rounds

    failures = [
      {"migration_consumer_parity",
       fn ->
         {%{baseline | manifest: Map.put(manifest, "schema_version", 0)}, candidate}
       end},
      {"compatibility_parity",
       fn ->
         {baseline, %{candidate | rounds: [%{first | compatibility: "changed"}, second, third]}}
       end},
      {"second_capture_noop",
       fn ->
         {baseline, %{candidate | rounds: [first, %{second | manifest: changed_manifest}, third]}}
       end},
      {"third_capture_noop",
       fn ->
         {baseline, %{candidate | rounds: [first, second, %{third | manifest: changed_manifest}]}}
       end},
      {"foundation_noop",
       fn ->
         {baseline, %{candidate | rounds: [first, %{second | foundation: "changed"}, third]}}
       end},
      {"compatibility_noop",
       fn ->
         {baseline, %{candidate | rounds: [first, %{second | compatibility: "changed"}, third]}}
       end},
      {"backfill_noop",
       fn ->
         changed = put_in(second, [:backfills, "whoop", "operation"], "backfilled")
         {baseline, %{candidate | rounds: [first, changed, third]}}
       end},
      {"historical_events_suppressed",
       fn ->
         changed = put_in(second, [:events, "event_count"], 1)
         {baseline, %{candidate | rounds: [first, changed, third]}}
       end},
      {"integrity",
       fn ->
         {baseline, %{candidate | integrity: Map.put(integrity, "integrity_ok", false)}}
       end},
      {"catalog_semantics",
       fn ->
         {baseline, %{candidate | semantics: %{"valid" => false}}}
       end}
    ]

    Enum.each(failures, fn {gate, build_failure} ->
      {failed_baseline, failed_candidate} = build_failure.()

      assert {:error,
              %{
                "code" => "replay_checks_failed",
                "report" => %{"status" => "failed", "checks" => failed_checks}
              }} = Runtime.__test_evaluate__(failed_baseline, failed_candidate)

      refute failed_checks[gate]
    end)

    assert {:error, %{"code" => "invalid_replay_result"}} =
             Runtime.__test_evaluate__(%{}, %{})
  end

  defp sequential_copy_fixture(parent) do
    suffix = System.unique_integer([:positive])
    root = Path.expand(System.tmp_dir!())
    baseline = Path.join(root, "mcp-health-replay-baseline-test-#{suffix}")
    candidate = Path.join(root, "mcp-health-replay-candidate-test-#{suffix}")

    on_exit(fn ->
      File.rm_rf!(baseline)
      File.rm_rf!(candidate)
    end)

    creator = fn label ->
      send(
        parent,
        {:create_copy, label, baseline, candidate, File.exists?(baseline),
         File.exists?(candidate)}
      )

      directory =
        case label do
          "baseline" -> baseline
          "candidate" -> candidate
        end

      File.mkdir!(directory)
      File.chmod!(directory, 0o700)
      {:ok, directory}
    end

    %{baseline: baseline, candidate: candidate, creator: creator}
  end

  defp fail_phase(:raise, phase), do: raise("private #{phase} failure")
  defp fail_phase(:throw, phase), do: throw({:private_phase_failure, phase})
  defp fail_phase(:exit, phase), do: exit({:private_phase_failure, phase})

  defp database_hashes(directory) do
    Map.new(@databases, fn filename ->
      hash =
        directory
        |> Path.join(filename)
        |> File.read!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      {filename, hash}
    end)
  end

  defp credential_tables_empty?(directory) do
    with_database(Path.join(directory, "health.db"), fn database ->
      Enum.all?(
        ~w(whoop_tokens withings_tokens whoop_oauth_state withings_oauth_state provider_refresh_state),
        &(scalar(database, "SELECT COUNT(*) FROM \"#{&1}\"") == 0)
      )
    end)
  end

  defp scalar(database, sql) do
    {:ok, statement} = Sqlite3.prepare(database, sql)

    try do
      {:ok, [[value]]} = Sqlite3.fetch_all(database, statement)
      value
    after
      :ok = Sqlite3.release(database, statement)
    end
  end

  defp create_snapshot!(directory) do
    File.mkdir!(directory)

    Enum.each(@databases, fn filename ->
      with_database(Path.join(directory, filename), fn database ->
        :ok = Sqlite3.execute(database, "CREATE TABLE fixture (id INTEGER PRIMARY KEY)")

        if filename == "health.db" do
          Enum.each(
            ~w(whoop_tokens withings_tokens whoop_oauth_state withings_oauth_state provider_refresh_state),
            fn table ->
              :ok =
                Sqlite3.execute(
                  database,
                  "CREATE TABLE \"#{table}\" (id INTEGER PRIMARY KEY)"
                )
            end
          )
        end
      end)
    end)
  end

  defp with_database(path, fun) do
    {:ok, database} = Sqlite3.open(path)

    try do
      fun.(database)
    after
      :ok = Sqlite3.close(database)
    end
  end

  defp snapshot_hashes(snapshot) do
    Map.new(@databases, fn filename ->
      path = Path.join(snapshot, filename)
      {filename, :crypto.hash(:sha256, File.read!(path))}
    end)
  end

  defp sidecar_present?(snapshot, filename) do
    Enum.any?(~w(-wal -shm -journal), fn suffix ->
      File.exists?(Path.join(snapshot, filename <> suffix))
    end)
  end

  defp sidecars_present?(directory) do
    Enum.any?(@databases, &sidecar_present?(directory, &1))
  end
end
