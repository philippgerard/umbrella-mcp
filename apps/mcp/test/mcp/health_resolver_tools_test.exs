defmodule Mcp.HealthResolverToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Health.{Ingest, Resolver}
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @repo_query_event [:mcp, :repo, :query]

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous_limits = Application.get_env(:mcp, :health_resolver_query_limits)

    on_exit(fn ->
      restore_env(:health_resolver_query_limits, previous_limits)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "catalog and all four resolver tools are read-scoped and wired" do
    assert {:ok, %{"metrics" => metrics, "assessments" => assessments}} =
             call_tool(Tools.HealthGetMetricCatalog, %{})

    assert %{"methods" => %{"sdnn" => "latest"}, "unit" => "ms"} =
             Enum.find(metrics, &(&1["id"] == "hrv.sdnn"))

    assert %{"methods" => %{"rmssd" => "latest"}, "unit" => "ms"} =
             Enum.find(metrics, &(&1["id"] == "hrv.rmssd"))

    assert Enum.any?(assessments, &(&1["id"] == "whoop.recovery_score"))
    refute Enum.any?(assessments, &(&1["id"] == "recovery_score"))

    tools = [
      Tools.HealthGetMetricCatalog,
      Tools.HealthGetMetricSeries,
      Tools.HealthGetResolvedDay,
      Tools.HealthGetSessions
    ]

    advertised = Mcp.Server.__components__(:tool) |> Enum.map(& &1.handler) |> MapSet.new()
    registered = Mcp.Registry.tools() |> MapSet.new()

    for tool <- tools do
      assert tool.scopes() == ["health:read"]
      assert MapSet.member?(advertised, tool)
      assert MapSet.member?(registered, tool)
    end
  end

  test "metric series preserves zero, missing, completeness, and private lineage boundaries" do
    assert {:ok, _receipt} =
             Ingest.ingest_batch(
               metric_command(
                 source("apple_health", "device_push"),
                 "apple-zero",
                 "apple-steps-zero",
                 "apple",
                 "activity.steps",
                 "provider_summary",
                 0,
                 "count",
                 "calendar_day",
                 "partial"
               )
             )

    assert {:ok, %{"days" => [observed, missing]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.steps",
               from: "2026-08-01",
               to: "2026-08-02",
               connector: "apple_health",
               producer: "apple"
             })

    assert %{
             "status" => "selected",
             "selected" => %{
               "value" => zero,
               "completeness" => "partial",
               "source" => %{
                 "connector" => "apple_health",
                 "producer" => "apple",
                 "transport_kinds" => ["device_push"],
                 "source_ref" => source_ref,
                 "device_ref" => device_ref
               }
             }
           } = observed

    assert zero == 0.0
    assert source_ref =~ ~r/\A[0-9a-f]{32}\z/
    assert device_ref =~ ~r/\A[0-9a-f]{64}\z/
    assert %{"status" => "missing", "candidates" => []} = missing

    selected = observed["selected"]

    for private_key <-
          ~w(source_object_id external_id connection_id device_id payload envelope_json) do
      refute Map.has_key?(selected, private_key)
      refute Map.has_key?(selected["source"], private_key)
    end

    assert {:ok, %{"days" => [%{"status" => "selected"}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.steps",
               from: "2026-08-01",
               to: "2026-08-01",
               source_ref: source_ref,
               device_ref: device_ref
             })
  end

  test "direct and HealthKit-mirrored Garmin evidence stays conflicted until exactly filtered" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(source("garmin", "cloud_pull"), "direct", "garmin-workout-7")
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(
                 source("apple_health", "device_push"),
                 "mirrored",
                 "healthkit-workout-9"
               )
             )

    assert {:ok,
            %{
              "days" => [
                %{
                  "status" => "conflict",
                  "conflict_reason" => "same_origin_claim",
                  "candidates" => candidates
                }
              ]
            }} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.active_energy",
               from: "2026-08-01",
               to: "2026-08-01"
             })

    assert Enum.map(candidates, &get_in(&1, ["source", "connector"])) |> Enum.sort() == [
             "apple_health",
             "garmin"
           ]

    assert Enum.all?(candidates, &(get_in(&1, ["source", "producer"]) == "garmin"))

    assert {:ok, %{"days" => [%{"status" => "selected", "selected" => direct}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.active_energy",
               from: "2026-08-01",
               to: "2026-08-01",
               connector: "garmin"
             })

    assert get_in(direct, ["source", "connector"]) == "garmin"
    assert get_in(direct, ["source", "producer"]) == "garmin"

    assert {:ok, %{"sessions" => sessions}} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-08-01",
               to: "2026-08-01"
             })

    assert length(sessions) == 2
    assert Enum.all?(sessions, &(&1["lineage_status"] == "same_origin_claim"))
    assert sessions |> Enum.map(& &1["lineage_group"]) |> Enum.uniq() |> length() == 1
  end

  test "session lineage conflicts count distinct source objects, not sessions" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(
                 source("garmin", "cloud_pull"),
                 "two-sessions-one-object",
                 "two-sessions-one-object",
                 ["warmup", "workout"]
               )
             )

    assert {:ok, %{"sessions" => one_object_sessions}} =
             Resolver.sessions(
               "2026-08-01",
               "2026-08-01",
               %{"connector" => "garmin"}
             )

    assert one_object_sessions |> Enum.map(& &1["session_key"]) |> Enum.sort() == [
             "warmup",
             "workout"
           ]

    assert Enum.all?(one_object_sessions, &(&1["lineage_status"] == "independent"))
    assert one_object_sessions |> Enum.map(& &1["lineage_group"]) |> Enum.uniq() |> length() == 1

    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(
                 source("apple_health", "device_push"),
                 "second-object",
                 "second-object"
               )
             )

    assert {:ok, %{"sessions" => same_lineage_sessions}} =
             Resolver.sessions("2026-08-01", "2026-08-01")

    assert length(same_lineage_sessions) == 3
    assert Enum.all?(same_lineage_sessions, &(&1["lineage_status"] == "same_origin_claim"))

    assert same_lineage_sessions |> Enum.map(& &1["lineage_group"]) |> Enum.uniq() |> length() ==
             1
  end

  test "resolved day keeps Apple SDNN, RMSSD, and provider assessments separate" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("apple_health", "device_push"),
                 "apple-sdnn",
                 "apple-sdnn-1",
                 "apple",
                 "hrv.sdnn",
                 "sdnn",
                 46,
                 "ms",
                 "sleep_day",
                 "complete"
               )
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("oura", "cloud_webhook"),
                 "oura-rmssd",
                 "oura-rmssd-1",
                 "oura",
                 "hrv.rmssd",
                 "rmssd",
                 52,
                 "ms",
                 "sleep_day",
                 "complete"
               )
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               assessment_command(
                 source("whoop", "cloud_pull"),
                 "whoop-score",
                 "whoop-cycle-1",
                 "whoop",
                 "whoop.recovery_score",
                 82
               )
             )

    assert {:ok, day} =
             call_tool(Tools.HealthGetResolvedDay, %{
               date: "2026-08-01",
               time_semantics: "sleep_day"
             })

    assert %{"status" => "selected", "selected" => %{"value" => 46.0, "method" => "sdnn"}} =
             day["metrics"]["hrv.sdnn"]

    assert %{
             "status" => "selected",
             "selected" => %{"value" => 52.0, "method" => "rmssd"}
           } = day["metrics"]["hrv.rmssd"]

    assert %{"status" => "selected", "selected" => %{"value" => 82.0}} =
             day["assessments"]["whoop.recovery_score"]

    refute Map.has_key?(day["metrics"], "hrv")
    refute Map.has_key?(day["assessments"], "recovery_score")
  end

  test "session reads retain sleep-day boundaries and controlled provider labels" do
    assert {:ok, _} = Ingest.ingest_batch(sleep_command())

    assert {:ok, %{"sessions" => []}} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-07-31",
               to: "2026-07-31"
             })

    assert {:ok, %{"sessions" => [session]}} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-08-01",
               to: "2026-08-01",
               connector: "oura",
               time_semantics: "sleep_day"
             })

    assert %{
             "local_date" => "2026-08-01",
             "time_semantics" => "sleep_day",
             "provider_type" => "long_sleep",
             "segments" => [
               %{"canonical_label" => "core", "provider_label" => "light"},
               %{"canonical_label" => "rem", "provider_label" => "rem_sleep"}
             ]
           } = session

    assert session["evidence_ref"] =~ ~r/\A[0-9a-f]{64}\z/
    refute Map.has_key?(session, "external_id")
    refute Map.has_key?(session["source"], "device_id")
  end

  test "date, method, time-semantics, and opaque-source filters fail closed" do
    base = %{
      metric_id: "hrv.sdnn",
      from: "2026-08-01",
      to: "2026-08-01"
    }

    assert {:error, "unknown_metric"} =
             call_tool(Tools.HealthGetMetricSeries, %{base | metric_id: "provider.raw"})

    for invalid <- ["", "2026-02-30", "not-a-date"] do
      assert {:error, "invalid_date_range"} =
               call_tool(Tools.HealthGetMetricSeries, %{base | from: invalid})
    end

    assert {:error, "invalid_date_range"} =
             call_tool(Tools.HealthGetMetricSeries, %{
               base
               | from: "2026-08-02",
                 to: "2026-08-01"
             })

    assert {:ok, %{"days" => days}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               base
               | from: "2024-01-01",
                 to: "2024-12-31"
             })

    assert length(days) == 366

    assert {:error, "date_range_too_large"} =
             call_tool(Tools.HealthGetMetricSeries, %{
               base
               | from: "2024-01-01",
                 to: "2025-01-01"
             })

    for {field, value, message} <- [
          {:connector, "", "invalid_filter: connector"},
          {:connector, "Apple Health", "invalid_filter: connector"},
          {:producer, "Garmin", "invalid_filter: producer"},
          {:source_ref, String.duplicate("A", 32), "invalid_filter: source_ref"},
          {:device_ref, String.duplicate("a", 63), "invalid_filter: device_ref"},
          {:method, "rmssd", "invalid_method"},
          {:time_semantics, "interval", "invalid_time_semantics"}
        ] do
      assert {:error, ^message} =
               call_tool(Tools.HealthGetMetricSeries, Map.put(base, field, value))
    end

    assert {:error, "invalid_filter: method"} =
             call_tool(Tools.HealthGetResolvedDay, %{date: "2026-08-01", method: "sdnn"})

    assert {:error, "invalid_time_semantics"} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-08-01",
               to: "2026-08-01",
               time_semantics: "instant"
             })

    assert {:error, "invalid_filter: method"} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-08-01",
               to: "2026-08-01",
               method: "sdnn"
             })

    assert {:error, "invalid_filters"} =
             Resolver.series("hrv.sdnn", "2026-08-01", "2026-08-01", [])
  end

  test "projection candidate, input, and provenance caps never return a partial resolution" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("garmin", "cloud_pull"),
                 "candidate-direct",
                 "candidate-direct",
                 "garmin",
                 "hrv.sdnn",
                 "sdnn",
                 40,
                 "ms",
                 "sleep_day",
                 "complete"
               )
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               metric_command(
                 source("apple_health", "device_push"),
                 "candidate-mirror",
                 "candidate-mirror",
                 "garmin",
                 "hrv.sdnn",
                 "sdnn",
                 40,
                 "ms",
                 "sleep_day",
                 "complete"
               )
             )

    put_limits(%{projection_candidates: 1})

    assert {:error, error} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "hrv.sdnn",
               from: "2026-08-01",
               to: "2026-08-01"
             })

    assert error =~ "result_too_large: projection_candidates"

    assert {:ok, %{"days" => [%{"status" => "selected"}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "hrv.sdnn",
               from: "2026-08-01",
               to: "2026-08-01",
               connector: "garmin"
             })

    Application.delete_env(:mcp, :health_resolver_query_limits)

    for {key, lineage, value} <- [{"sum-a", "origin-a", 1}, {"sum-b", "origin-b", 2}] do
      assert {:ok, _} =
               Ingest.ingest_batch(
                 metric_command(
                   source("oura", "cloud_webhook"),
                   key,
                   key,
                   "oura",
                   "activity.steps",
                   "sample_sum",
                   value,
                   "count",
                   "calendar_day",
                   "complete",
                   lineage
                 )
               )
    end

    put_limits(%{projection_inputs: 1})

    assert {:error, input_error} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.steps",
               from: "2026-08-01",
               to: "2026-08-01",
               connector: "oura"
             })

    assert input_error =~ "result_too_large: projection_inputs"

    put_limits(%{projection_provenance_groups: 1})

    assert {:error, provenance_error} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.steps",
               from: "2026-08-01",
               to: "2026-08-01",
               connector: "oura"
             })

    assert provenance_error =~ "result_too_large: projection_provenance_groups"
  end

  test "the actual projection-provenance query uses the reverse batch-object index" do
    assert {:ok, _receipt} =
             Ingest.ingest_batch(
               metric_command(
                 source("apple_health", "device_push"),
                 "indexed-provenance",
                 "indexed-provenance",
                 "apple",
                 "activity.steps",
                 "provider_summary",
                 10,
                 "count",
                 "calendar_day",
                 "complete"
               )
             )

    handler_id = "health-resolver-provenance-plan-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        &__MODULE__.forward_health_query/4,
        {self(), Repo}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, %{"days" => [%{"status" => "selected"}]}} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "activity.steps",
               from: "2026-08-01",
               to: "2026-08-01"
             })

    assert {sql, params} =
             take_health_queries()
             |> Enum.find(fn {sql, _params} ->
               String.contains?(sql, "FROM health_daily_projection_inputs i") and
                 String.contains?(sql, "JOIN health_ingest_batch_objects AS bo")
             end)

    plans =
      Repo.query!("EXPLAIN QUERY PLAN " <> sql, params).rows
      |> Enum.map(&List.last/1)

    assert Enum.any?(
             plans,
             &String.contains?(&1, "idx_health_ingest_batch_objects_source_batch")
           ),
           "expected reverse batch-object index in query plan, got: #{inspect(plans)}"
  end

  test "all public multi-query reads run inside and reuse one read transaction" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(
                 source("garmin", "cloud_pull"),
                 "snapshot-boundaries",
                 "snapshot-boundaries"
               )
             )

    handler_id = "health-resolver-read-transactions-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        &__MODULE__.forward_health_query_transaction/4,
        {self(), Repo}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    reads = [
      fn ->
        Resolver.series(
          "activity.active_energy",
          "2026-08-01",
          "2026-08-01"
        )
      end,
      fn -> Resolver.day("2026-08-01") end,
      fn -> Resolver.sessions("2026-08-01", "2026-08-01") end
    ]

    for read <- reads do
      assert {:ok, _result} = read.()

      transaction_states = take_health_query_transaction_states()
      assert length(transaction_states) >= 2
      assert Enum.all?(transaction_states)
    end

    assert {:ok, results} = Repo.transaction(fn -> Enum.map(reads, & &1.()) end)
    assert Enum.all?(results, &match?({:ok, _}, &1))

    transaction_states = take_health_query_transaction_states()
    assert length(transaction_states) >= 6
    assert Enum.all?(transaction_states)
  end

  @tag :tmp_dir
  test "session rows and segments stay on one WAL snapshot during a writer commit", %{
    tmp_dir: tmp_dir
  } do
    database_path = Path.join(tmp_dir, "health-resolver-snapshot.db")
    repo_name = Module.concat(__MODULE__, SnapshotRepo)

    initialize_snapshot_database(database_path)
    start_snapshot_repo(repo_name, database_path)
    seed_snapshot_database(repo_name)

    task_supervisor = start_supervised!(Task.Supervisor)
    parent = self()

    reader =
      Task.Supervisor.async_nolink(task_supervisor, fn ->
        with_dynamic_repo(repo_name, fn ->
          receive do
            :start_snapshot_read ->
              Resolver.sessions("2026-08-01", "2026-08-01")
          after
            1_000 -> raise "timed out waiting to start snapshot read"
          end
        end)
      end)

    handler_id = "health-resolver-session-interleave-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        &__MODULE__.pause_after_session_rows/4,
        {parent, reader.pid}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    send(reader.pid, :start_snapshot_read)

    assert_receive {:session_rows_read, reader_pid, true}, 1_000

    writer =
      Task.Supervisor.async_nolink(task_supervisor, fn ->
        with_dynamic_repo(repo_name, fn ->
          Repo.query!("""
          INSERT INTO health_session_segments (
            session_id, segment_key, segment_kind, canonical_label, provider_label,
            started_at, ended_at
          ) VALUES (1, 'after', 'phase', 'after', 'after',
                    '2026-08-01T08:30:00Z', '2026-08-01T09:00:00Z')
          """)
        end)
      end)

    assert %{num_rows: 1} = Task.await(writer, 1_000)
    send(reader_pid, :continue_snapshot_read)

    assert {:ok, %{"sessions" => [%{"segments" => segments}]}} =
             Task.await(reader, 1_000)

    assert Enum.map(segments, & &1["segment_key"]) == ["before"]

    assert %{rows: [[2]]} =
             Ecto.Adapters.SQL.query!(repo_name, "SELECT COUNT(*) FROM health_session_segments")
  end

  test "assessment, session, and segment caps fail before returning partial day data" do
    for {connector, transport, key} <- [
          {"whoop", "cloud_pull", "direct-assessment"},
          {"apple_health", "device_push", "mirrored-assessment"}
        ] do
      assert {:ok, _} =
               Ingest.ingest_batch(
                 assessment_command(
                   source(connector, transport),
                   key,
                   key,
                   "whoop",
                   "whoop.recovery_score",
                   82
                 )
               )
    end

    put_limits(%{assessment_candidates: 1})

    assert {:error, assessment_error} =
             call_tool(Tools.HealthGetResolvedDay, %{date: "2026-08-01"})

    assert assessment_error =~ "result_too_large: assessment_candidates"

    Application.delete_env(:mcp, :health_resolver_query_limits)

    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(source("garmin", "cloud_pull"), "session-a", "session-a")
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               workout_command(
                 source("apple_health", "device_push"),
                 "session-b",
                 "session-b"
               )
             )

    put_limits(%{sessions: 1})

    assert {:error, session_error} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-08-01",
               to: "2026-08-01"
             })

    assert session_error =~ "result_too_large: sessions"

    Application.delete_env(:mcp, :health_resolver_query_limits)
    assert {:ok, _} = Ingest.ingest_batch(sleep_command("segment-cap"))
    put_limits(%{session_segments: 1})

    assert {:error, segment_error} =
             call_tool(Tools.HealthGetSessions, %{
               from: "2026-08-01",
               to: "2026-08-01",
               connector: "oura"
             })

    assert segment_error =~ "result_too_large: session_segments"
  end

  defp metric_command(
         source,
         idempotency_key,
         external_id,
         producer,
         metric_id,
         method,
         value,
         unit,
         semantics,
         completeness,
         lineage_key \\ nil
       ) do
    %{
      "source" => source,
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "daily_summary",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => producer,
          "device_id" => "device",
          "lineage_key" => lineage_key,
          "local_date" => "2026-08-01",
          "time_semantics" => semantics,
          "observations" => [
            %{
              "key" => metric_id,
              "metric_id" => metric_id,
              "method" => method,
              "value" => value,
              "unit" => unit,
              "completeness" => completeness
            }
          ]
        }
      ]
    }
  end

  defp workout_command(source, idempotency_key, external_id, session_keys \\ ["workout"]) do
    %{
      "source" => source,
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "workout",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => "garmin",
          "device_id" => "fenix",
          "lineage_key" => "garmin-origin-workout-7",
          "started_at" => "2026-08-01T08:00:00Z",
          "ended_at" => "2026-08-01T09:00:00Z",
          "local_date" => "2026-08-01",
          "time_semantics" => "session",
          "observations" => [
            %{
              "key" => "active-energy",
              "metric_id" => "activity.active_energy",
              "method" => "workout_sum",
              "value" => 500,
              "unit" => "kcal",
              "completeness" => "complete"
            }
          ],
          "sessions" =>
            Enum.map(session_keys, fn session_key ->
              %{
                "key" => session_key,
                "session_kind" => "workout",
                "canonical_type" => "running",
                "provider_type" => "trail_running",
                "started_at" => "2026-08-01T08:00:00Z",
                "ended_at" => "2026-08-01T09:00:00Z",
                "local_date" => "2026-08-01",
                "time_semantics" => "session",
                "completeness" => "complete"
              }
            end)
        }
      ]
    }
  end

  defp assessment_command(source, idempotency_key, external_id, producer, id, value) do
    %{
      "source" => source,
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "daily_assessment",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => producer,
          "device_id" => "device",
          "local_date" => "2026-08-01",
          "time_semantics" => "sleep_day",
          "assessments" => [
            %{
              "key" => id,
              "assessment_id" => id,
              "state" => "available",
              "value" => value,
              "unit" => "score",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp sleep_command(idempotency_key \\ "sleep-session") do
    %{
      "source" => source("oura", "cloud_webhook"),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "sleep",
          "external_id" => idempotency_key,
          "revision" => 1,
          "producer" => "oura",
          "device_id" => "ring",
          "started_at" => "2026-07-31T22:30:00Z",
          "ended_at" => "2026-08-01T06:30:00Z",
          "timezone" => "Europe/Berlin",
          "local_date" => "2026-08-01",
          "time_semantics" => "sleep_day",
          "sessions" => [
            %{
              "key" => "main-sleep",
              "session_kind" => "sleep",
              "canonical_type" => "sleep",
              "provider_type" => "long_sleep",
              "started_at" => "2026-07-31T22:30:00Z",
              "ended_at" => "2026-08-01T06:30:00Z",
              "local_date" => "2026-08-01",
              "time_semantics" => "sleep_day",
              "completeness" => "complete",
              "segments" => [
                %{
                  "key" => "stage-1",
                  "segment_kind" => "sleep_stage",
                  "canonical_label" => "core",
                  "provider_label" => "light",
                  "started_at" => "2026-07-31T23:00:00Z",
                  "ended_at" => "2026-08-01T00:00:00Z"
                },
                %{
                  "key" => "stage-2",
                  "segment_kind" => "sleep_stage",
                  "canonical_label" => "rem",
                  "provider_label" => "rem_sleep",
                  "started_at" => "2026-08-01T00:00:00Z",
                  "ended_at" => "2026-08-01T01:00:00Z"
                }
              ]
            }
          ]
        }
      ]
    }
  end

  defp source(connector, transport_kind) do
    %{
      "connector" => connector,
      "connection_id" => "#{connector}-test",
      "transport_kind" => transport_kind
    }
  end

  defp put_limits(limits), do: Application.put_env(:mcp, :health_resolver_query_limits, limits)

  @doc false
  def forward_health_query(_event, _measurements, %{repo: repo} = metadata, {pid, repo}) do
    send(pid, {:health_repo_query, metadata.query, Map.get(metadata, :params, [])})
  end

  def forward_health_query(_event, _measurements, _metadata, _config), do: :ok

  @doc false
  def forward_health_query_transaction(
        _event,
        _measurements,
        %{repo: repo, query: query},
        {pid, repo}
      ) do
    if String.trim_leading(query) |> String.starts_with?("SELECT") do
      send(pid, {:health_query_transaction, Repo.in_transaction?()})
    end
  end

  def forward_health_query_transaction(_event, _measurements, _metadata, _config), do: :ok

  @doc false
  def pause_after_session_rows(
        _event,
        _measurements,
        %{query: query},
        {parent, reader_pid}
      ) do
    if self() == reader_pid and String.contains?(query, "FROM health_sessions hs") do
      send(parent, {:session_rows_read, self(), Repo.in_transaction?()})

      receive do
        :continue_snapshot_read -> :ok
      after
        1_000 -> raise "timed out waiting to continue snapshot read"
      end
    end
  end

  defp take_health_queries(queries \\ []) do
    receive do
      {:health_repo_query, query, params} -> take_health_queries([{query, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  defp take_health_query_transaction_states(states \\ []) do
    receive do
      {:health_query_transaction, in_transaction?} ->
        take_health_query_transaction_states([in_transaction? | states])
    after
      0 -> Enum.reverse(states)
    end
  end

  defp initialize_snapshot_database(path) do
    {:ok, database} = Exqlite.Sqlite3.open(path)

    statements = [
      "PRAGMA journal_mode=WAL",
      """
      CREATE TABLE health_source_instances (
        id INTEGER PRIMARY KEY,
        source_ref TEXT NOT NULL,
        connector TEXT NOT NULL
      )
      """,
      """
      CREATE TABLE health_source_objects (
        id INTEGER PRIMARY KEY,
        source_instance_id INTEGER NOT NULL,
        resource_kind TEXT NOT NULL,
        revision INTEGER NOT NULL,
        mapping_version INTEGER NOT NULL,
        external_id TEXT NOT NULL,
        producer TEXT NOT NULL,
        device_id TEXT,
        lineage_key TEXT,
        is_current INTEGER NOT NULL,
        projection_state TEXT NOT NULL
      )
      """,
      """
      CREATE TABLE health_sessions (
        id INTEGER PRIMARY KEY,
        source_object_id INTEGER NOT NULL,
        session_key TEXT NOT NULL,
        session_kind TEXT NOT NULL,
        canonical_type TEXT,
        provider_type TEXT,
        started_at TEXT NOT NULL,
        ended_at TEXT NOT NULL,
        local_date TEXT NOT NULL,
        time_semantics TEXT NOT NULL,
        completeness TEXT NOT NULL
      )
      """,
      """
      CREATE TABLE health_session_segments (
        id INTEGER PRIMARY KEY,
        session_id INTEGER NOT NULL,
        segment_key TEXT NOT NULL,
        segment_kind TEXT NOT NULL,
        canonical_label TEXT,
        provider_label TEXT,
        started_at TEXT NOT NULL,
        ended_at TEXT NOT NULL
      )
      """,
      """
      CREATE TABLE health_ingest_batches (
        id INTEGER PRIMARY KEY,
        status TEXT NOT NULL,
        transport_kind TEXT NOT NULL
      )
      """,
      """
      CREATE TABLE health_ingest_batch_objects (
        batch_id INTEGER NOT NULL,
        source_object_id INTEGER NOT NULL
      )
      """,
      """
      CREATE INDEX idx_health_ingest_batch_objects_source_batch
      ON health_ingest_batch_objects (source_object_id, batch_id)
      """
    ]

    try do
      Enum.each(statements, fn statement ->
        assert :ok = Exqlite.Sqlite3.execute(database, statement)
      end)
    after
      Exqlite.Sqlite3.close(database)
    end
  end

  defp start_snapshot_repo(name, database_path) do
    options = [
      name: name,
      database: database_path,
      pool_size: 2,
      pool: DBConnection.ConnectionPool,
      journal_mode: nil,
      busy_timeout: 5_000,
      telemetry_prefix: [:mcp, :repo],
      log: false
    ]

    start_supervised!(Supervisor.child_spec({Repo, options}, id: name))
  end

  defp seed_snapshot_database(repo_name) do
    statements = [
      """
      INSERT INTO health_source_instances (id, source_ref, connector)
      VALUES (1, '00000000000000000000000000000000', 'apple_health')
      """,
      """
      INSERT INTO health_source_objects (
        id, source_instance_id, resource_kind, revision, mapping_version, external_id,
        producer, device_id, lineage_key, is_current, projection_state
      ) VALUES (
        1, 1, 'workout', 1, 1, 'snapshot-workout',
        'apple', 'watch', 'snapshot-lineage', 1, 'projected'
      )
      """,
      """
      INSERT INTO health_ingest_batches (id, status, transport_kind)
      VALUES (1, 'projected', 'device_push')
      """,
      """
      INSERT INTO health_ingest_batch_objects (batch_id, source_object_id)
      VALUES (1, 1)
      """,
      """
      INSERT INTO health_sessions (
        id, source_object_id, session_key, session_kind, canonical_type, provider_type,
        started_at, ended_at, local_date, time_semantics, completeness
      ) VALUES (
        1, 1, 'workout', 'workout', 'running', 'running',
        '2026-08-01T08:00:00Z', '2026-08-01T09:00:00Z',
        '2026-08-01', 'session', 'complete'
      )
      """,
      """
      INSERT INTO health_session_segments (
        id, session_id, segment_key, segment_kind, canonical_label, provider_label,
        started_at, ended_at
      ) VALUES (
        1, 1, 'before', 'phase', 'before', 'before',
        '2026-08-01T08:00:00Z', '2026-08-01T08:30:00Z'
      )
      """
    ]

    Enum.each(statements, &Ecto.Adapters.SQL.query!(repo_name, &1))
  end

  defp with_dynamic_repo(name, fun) do
    previous_repo = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(name)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous_repo)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
