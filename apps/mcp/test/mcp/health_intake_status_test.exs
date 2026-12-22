defmodule Mcp.HealthIntakeStatusTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Health.AppleHealth.ScanReport
  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @date "2026-08-01"
  @installation "3f2504e0-4f89-41d3-9a0c-0305e82c3301"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Application.get_env(:mcp, :health_read_limits)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mcp, :health_read_limits),
        else: Application.put_env(:mcp, :health_read_limits, previous)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "tool is read-scoped and wired" do
    assert Tools.HealthGetIntakeStatus.scopes() == ["health:read"]
    assert Tools.HealthGetIntakeStatus.name() == "health.get_intake_status"

    advertised = Mcp.Server.__components__(:tool) |> Enum.map(& &1.handler) |> MapSet.new()
    assert MapSet.member?(advertised, Tools.HealthGetIntakeStatus)
    assert MapSet.member?(MapSet.new(Mcp.Registry.tools()), Tools.HealthGetIntakeStatus)
  end

  test "every pipeline stage is reported separately and only projection may claim completeness" do
    assert {:ok, %{"status" => "projected"}} = Ingest.ingest_batch(sample("done", 1, 40.0))

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert source["intake"]["claim_basis"] == "server_authoritative"

    assert source["intake"]["batches"] == %{
             "accepted" => 0,
             "projected" => 1,
             "failed" => 0,
             "total" => 1
           }

    assert source["projection"]["state"] == "complete"
    assert source["projection"]["pending_batches"] == 0
    assert source["projection"]["terminal_failures"] == false
    assert source["revisions"]["current_objects"] == 1
    assert source["revisions"]["accepted_objects"] == 0

    # An accepted-but-unprojected batch must move the claim off "complete".
    assert {:ok, %{"status" => "accepted"}} = Ingest.accept_batch(sample("pending", 2, 41.0))

    assert {:ok, %{"sources" => [pending]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert pending["projection"]["state"] == "pending"
    assert pending["projection"]["pending_batches"] == 1
    assert pending["projection"]["pending_objects"] == 1
    assert pending["revisions"]["accepted_objects"] == 1
    assert pending["intake"]["batches"]["accepted"] == 1
  end

  test "a failed batch is terminal, keeps the claim off complete, and reports a privacy-safe code" do
    assert {:ok, %{"status" => "projected"}} = Ingest.ingest_batch(sample("initial", 1, 40.0))

    invalid =
      sample("bad", 2, 99.0)
      |> put_in(["objects", Access.at(0), "observations", Access.at(0), "method"], "rmssd")

    assert {:ok, accepted} = Ingest.accept_batch(invalid)
    assert {:error, %{"code" => "invalid_method"}} = Ingest.project_batch(accepted["id"])

    assert {:ok, %{"sources" => [source]} = response} =
             call_tool(Tools.HealthGetIntakeStatus, %{})

    assert source["projection"]["state"] == "failed"
    assert source["projection"]["terminal_failures"] == true

    assert [%{"failure_phase" => "validation", "failure_code" => code, "count" => 1}] =
             source["projection"]["failed_batches"]

    assert code == "invalid_method"
    assert code =~ ~r/\A[a-z0-9_]{1,80}\z/

    # No batch identifier, payload, or provider value leaks through the status.
    encoded = Jason.encode!(response)
    refute String.contains?(encoded, "99.0")
    refute String.contains?(encoded, "idempotency")
  end

  test "revisions, tombstones, and evidence-only records stay distinguishable" do
    assert {:ok, _} = Ingest.ingest_batch(sample("rev-1", 1, 40.0))
    assert {:ok, _} = Ingest.ingest_batch(sample("rev-2", 2, 41.0))

    assert {:ok, %{"sources" => [revised]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert revised["revisions"]["current_objects"] == 1
    assert revised["revisions"]["superseded_objects"] == 1
    assert revised["revisions"]["tombstoned_objects"] == 0

    assert {:ok, _} = Ingest.ingest_batch(tombstone("rev-3"))

    assert {:ok, %{"sources" => [deleted]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert deleted["revisions"]["tombstoned_objects"] == 1
    assert deleted["revisions"]["current_objects"] == 0
    assert deleted["revisions"]["superseded_objects"] == 2
    assert deleted["read_visibility"]["observations"] == 0
  end

  test "coverage reports the observed range per type and metric and never claims more" do
    assert {:ok, _} = Ingest.ingest_batch(sample("early", 1, 40.0, "2026-07-15"))
    assert {:ok, _} = Ingest.ingest_batch(sample("late", 1, 44.0, "2026-08-03", "second"))

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert [type] = source["types"]
    assert type["resource_kind"] == "apple_health.quantity_sample"
    assert type["earliest_local_date"] == "2026-07-15"
    assert type["latest_local_date"] == "2026-08-03"
    assert type["coverage_claim"] == "observed_range_only"

    assert [metric] = type["metrics"]
    assert metric["metric_id"] == "hrv.sdnn"
    assert metric["visible_observations"] == 2
    assert metric["earliest_local_date"] == "2026-07-15"
    assert metric["latest_local_date"] == "2026-08-03"
    assert metric["coverage_claim"] == "observed_range_only"

    assert source["read_visibility"]["observations"] == 2
    assert source["read_visibility"]["claim_basis"] == "server_authoritative"
    assert source["history_coverage"]["claim"] == "not_provable"

    assert "read_authorization_not_observable" in source["history_coverage"]["reasons"]
    assert "deletion_records_are_temporary" in source["history_coverage"]["reasons"]
  end

  test "retained evidence that produces no typed fact is visibly marked, not silently absent" do
    assert {:ok, _} = Ingest.ingest_batch(raw_sleep_sample("sleep"))

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert [type] = source["types"]
    assert type["resource_kind"] == "apple_health.sleep_sample"
    assert type["current_objects"] == 1
    assert type["metrics"] == []
    assert type["visible_sessions"] == 0
    assert type["projection_note"] == "composed_into_derived_sleep_sessions"
  end

  test "an undatable object says whether its producer supplied a timezone at all" do
    # Populations that the single timezone_unknown count conflates. Only one is
    # recoverable without inventing a local date: the producer did supply a zone,
    # it just was not a known IANA identifier, so the raw string is still
    # retained in the stored envelope. The others carried nothing at all.
    assert {:ok, _} =
             Ingest.ingest_batch(
               zone_sample("dated", "z-1", timezone: "Europe/Berlin", raw_zone: "Europe/Berlin")
             )

    # mapping_version 2 is what a real raw-zone object carries, so this is the
    # true positive AND is indistinguishable from z-4 to a mapping_version-based
    # count — which is precisely why that count is wrong.
    assert {:ok, _} =
             Ingest.ingest_batch(
               zone_sample("raw-only", "z-2", raw_zone: "PST", mapping_version: 2)
             )

    assert {:ok, _} = Ingest.ingest_batch(zone_sample("nothing", "z-3", []))

    # mapping_version is NOT a usable proxy: `maybe_put_quantity_series/3` bumps
    # it for series and manifest evidence with no relation to a timezone, so an
    # undatable object can carry a high mapping_version and no retained zone.
    # Counting off that column would report this one as recoverable.
    assert {:ok, _} =
             Ingest.ingest_batch(zone_sample("series-bumped", "z-4", mapping_version: 3))

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    evidence = source["evidence_only"]

    assert evidence["timezone_unknown_objects"] == 3
    assert evidence["timezone_unknown_with_raw_zone"] == 1

    # The subset must never exceed the total it is drawn from, and a dated
    # object must not be counted as undatable however its producer recorded it.
    assert evidence["timezone_unknown_with_raw_zone"] <= evidence["timezone_unknown_objects"]
  end

  test "the status never claims a complete device scan and says so without a client report" do
    assert {:ok, _} = Ingest.ingest_batch(sample("only", 1, 40.0))

    assert {:ok, %{"sources" => [source]} = response} =
             call_tool(Tools.HealthGetIntakeStatus, %{})

    assert source["device_scan"] == %{
             "claim_basis" => "unreported",
             "state" => "unknown",
             "reason" => "no_client_scan_report_received"
           }

    # "complete" may appear only as a projection state, nowhere else.
    complete_paths = complete_value_paths(response)
    assert complete_paths == [["sources", 0, "projection", "state"]]
  end

  test "a client scan report stays an unverified claim and never says complete" do
    assert {:ok, _} = Ingest.ingest_batch(sample("only", 1, 40.0))

    assert {:ok, %{"lanes" => [%{"disposition" => "recorded", "report_seq" => 1}]}} =
             ScanReport.put_report(report(catch_up: true), @installation)

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    scan = source["device_scan"]
    assert scan["claim_basis"] == "client_reported"
    assert scan["unverified"] == true
    assert scan["state"] == "caught_up_claimed"
    refute scan["state"] == "complete"

    assert [lane] = scan["lanes"]
    assert lane["lane"] == "v2.quantity.heart-rate"
    assert lane["catch_up_complete"] == true
    assert lane["discovered_record_count"] == 10

    # Excluding claims leaves only server-authoritative statements.
    assert {:ok, %{"sources" => [without]}} =
             call_tool(Tools.HealthGetIntakeStatus, %{include_client_claims: false})

    refute Map.has_key?(without, "device_scan")
  end

  test "scan reports are idempotent, monotonic, and bounded" do
    assert {:ok, %{"lanes" => [%{"disposition" => "recorded", "report_seq" => 1}]}} =
             ScanReport.put_report(report(), @installation)

    assert {:ok, %{"lanes" => [%{"disposition" => "duplicate", "report_seq" => 1}]}} =
             ScanReport.put_report(report(), @installation)

    assert {:ok, %{"lanes" => [%{"disposition" => "recorded", "report_seq" => 2}]}} =
             ScanReport.put_report(
               report(discovered: 25, at: "2026-08-01T10:00:00Z"),
               @installation
             )

    # An out-of-order delivery must not rewrite newer device state.
    assert {:ok, %{"lanes" => [%{"disposition" => "stale", "report_seq" => 2}]}} =
             ScanReport.put_report(
               report(discovered: 1, at: "2026-08-01T08:00:00Z"),
               @installation
             )

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert [%{"discovered_record_count" => 25, "report_seq" => 2}] =
             source["device_scan"]["lanes"]
  end

  test "scan reports fail closed on unknown fields, bad lanes, and oversized batches" do
    assert {:error, %{"code" => "unknown_scan_report_field"}} =
             ScanReport.put_report(Map.put(report(), "extra", 1), @installation)

    assert {:error, %{"code" => "invalid_scan_report"}} =
             ScanReport.put_report(Map.put(report(), "schema_version", 2), @installation)

    assert {:error, %{"code" => "invalid_reported_at"}} =
             ScanReport.put_report(Map.put(report(), "reported_at", "2026-08-01"), @installation)

    assert {:error, %{"code" => "invalid_scan_lane"}} =
             ScanReport.put_report(put_lane(report(), "scan_state", "complete"), @installation)

    assert {:error, %{"code" => "invalid_scan_lane"}} =
             ScanReport.put_report(
               put_lane(report(), "discovered_record_count", -1),
               @installation
             )

    assert {:error, %{"code" => "unknown_scan_lane_field"}} =
             ScanReport.put_report(put_lane(report(), "surprise", true), @installation)

    many = Map.put(report(), "lanes", Enum.map(1..17, &lane("lane-#{&1}", 0, false)))

    assert {:error, %{"code" => "too_many_scan_lanes"}} =
             ScanReport.put_report(many, @installation)

    duplicated = Map.put(report(), "lanes", [lane("dup", 1, false), lane("dup", 2, false)])

    assert {:error, %{"code" => "duplicate_scan_lane"}} =
             ScanReport.put_report(duplicated, @installation)

    assert {:error, "invalid_installation_id"} = ScanReport.put_report(report(), "not-a-uuid")
  end

  test "many installations can neither disable the status nor grow without bound" do
    assert {:ok, _} = Ingest.ingest_batch(sample("only", 1, 40.0))

    # The scan-status channel is written under a shared bearer, so an unbounded
    # number of installation ids must not take the operator's view down with it.
    for index <- 1..20 do
      installation = "3f2504e0-4f89-41d3-9a0c-0305e82c3#{String.pad_leading("#{index}", 3, "0")}"

      lanes =
        Enum.map(1..5, fn lane ->
          %{
            "lane" => "v2.lane-#{lane}",
            "scan_state" => "scanning",
            "baseline_available" => true,
            "discovered_record_count" => index,
            "confirmed_record_count" => 0,
            "open_record_count" => 0,
            "resolved_without_confirmation_count" => 0,
            "catch_up_complete" => false
          }
        end)

      assert {:ok, _} =
               ScanReport.put_report(
                 %{
                   "schema_version" => 1,
                   "reported_at" => "2026-08-01T09:00:00Z",
                   "lanes" => lanes
                 },
                 installation
               )
    end

    assert [[stored]] = Repo.query!("SELECT COUNT(*) FROM health_intake_scan_reports").rows
    assert stored <= 8 * 5

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert source["projection"]["state"] == "complete"
    assert source["device_scan"]["claim_basis"] == "client_reported"
    assert source["device_scan"]["unverified"] == true
    refute source["device_scan"]["state"] == "complete"
  end

  test "counts are omitted rather than approximated above the scan budget" do
    assert {:ok, _} = Ingest.ingest_batch(sample("only", 1, 40.0))

    Application.put_env(:mcp, :health_read_limits, %{sources: 1})

    assert {:ok, %{"counts_state" => "exact"}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert {:error, "invalid_filter: connector"} =
             call_tool(Tools.HealthGetIntakeStatus, %{connector: "Not Valid"})

    assert {:ok, %{"sources" => []}} =
             call_tool(Tools.HealthGetIntakeStatus, %{connector: "withings"})
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp complete_value_paths(term), do: complete_value_paths(term, [], [])

  defp complete_value_paths("complete", path, acc), do: [Enum.reverse(path) | acc]

  defp complete_value_paths(term, path, acc) when is_map(term) do
    Enum.reduce(term, acc, fn {key, value}, acc ->
      complete_value_paths(value, [key | path], acc)
    end)
  end

  defp complete_value_paths(term, path, acc) when is_list(term) do
    term
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {value, index}, acc ->
      complete_value_paths(value, [index | path], acc)
    end)
  end

  defp complete_value_paths(_term, _path, acc), do: acc

  defp report(opts \\ []) do
    %{
      "schema_version" => 1,
      "reported_at" => Keyword.get(opts, :at, "2026-08-01T09:00:00Z"),
      "lanes" => [
        lane(
          "v2.quantity.heart-rate",
          Keyword.get(opts, :discovered, 10),
          Keyword.get(opts, :catch_up, false)
        )
      ]
    }
  end

  defp lane(name, discovered, catch_up) do
    %{
      "lane" => name,
      "scan_state" => if(catch_up, do: "caught_up", else: "scanning"),
      "baseline_available" => true,
      "discovered_record_count" => discovered,
      "confirmed_record_count" => 0,
      "open_record_count" => 0,
      "resolved_without_confirmation_count" => 0,
      "catch_up_complete" => catch_up
    }
  end

  defp put_lane(report, key, value) do
    update_in(report, ["lanes", Access.at(0)], &Map.put(&1, key, value))
  end

  defp sample(idempotency_key, revision, value, date \\ @date, external_id \\ "sdnn-object") do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "apple_health.quantity_sample",
          "external_id" => external_id,
          "revision" => revision,
          "producer" => "apple",
          "device_id" => "watch",
          "local_date" => date,
          "timezone" => "Europe/Berlin",
          "time_semantics" => "instant",
          "started_at" => "#{date}T05:14:00Z",
          "observations" => [
            %{
              "key" => "sdnn",
              "metric_id" => "hrv.sdnn",
              "method" => "sdnn",
              "value" => value,
              "unit" => "ms",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp tombstone(idempotency_key) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "apple_health.quantity_sample",
          "external_id" => "sdnn-object",
          "revision" => 3,
          "operation" => "delete",
          "producer" => "apple",
          "device_id" => "watch",
          "local_date" => @date,
          "time_semantics" => "instant",
          "started_at" => "#{@date}T05:14:00Z"
        }
      ]
    }
  end

  defp raw_sleep_sample(idempotency_key) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "apple_health.sleep_sample",
          "external_id" => "sleep-1",
          "revision" => 1,
          "producer" => "apple",
          "device_id" => "watch",
          "local_date" => @date,
          "time_semantics" => "interval",
          "started_at" => "#{@date}T22:00:00Z",
          "ended_at" => "#{@date}T22:30:00Z",
          "payload" => %{"value" => "HKCategoryValueSleepAnalysisAsleepCore"}
        }
      ]
    }
  end

  defp zone_sample(idempotency_key, external_id, opts) do
    timezone = Keyword.get(opts, :timezone)
    raw_zone = Keyword.get(opts, :raw_zone)
    mapping_version = Keyword.get(opts, :mapping_version, 1)

    metadata = if raw_zone, do: %{"raw_time_zone" => raw_zone}, else: %{}

    object =
      %{
        "resource_kind" => "apple_health.sleep_sample",
        "external_id" => external_id,
        "revision" => 1,
        "mapping_version" => mapping_version,
        "producer" => "apple",
        "device_id" => "watch",
        "local_date" => @date,
        "time_semantics" => "interval",
        "started_at" => "#{@date}T22:00:00Z",
        "ended_at" => "#{@date}T22:30:00Z",
        "payload" => %{
          "value" => "HKCategoryValueSleepAnalysisAsleepCore",
          "metadata" => metadata
        }
      }
      |> then(fn object ->
        if timezone, do: Map.put(object, "timezone", timezone), else: object
      end)

    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [object]
    }
  end

  defp source do
    %{
      "connector" => "apple_health",
      "connection_id" => Mcp.Health.AppleHealth.SourceIdentity.connection_id(),
      "transport_kind" => "device_push"
    }
  end
end
