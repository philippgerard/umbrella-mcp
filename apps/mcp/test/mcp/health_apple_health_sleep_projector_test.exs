defmodule Mcp.HealthAppleHealthSleepProjectorTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @tz "Europe/Berlin"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Application.get_env(:mcp, :health_sleep_projector_max_group_samples)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mcp, :health_sleep_projector_max_group_samples),
        else: Application.put_env(:mcp, :health_sleep_projector_max_group_samples, previous)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "a group larger than the projector ceiling fails closed instead of truncating" do
    ingest(
      [
        sample(
          "keep-a",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-01T21:00:00Z",
          "2026-08-01T23:00:00Z"
        ),
        sample(
          "keep-b",
          "HKCategoryValueSleepAnalysisAsleepDeep",
          "2026-08-01T23:00:00Z",
          "2026-08-02T05:00:00Z"
        )
      ],
      "first-night"
    )

    assert {:ok, %{"sessions" => [existing]}} = sessions("2026-08-01", "2026-08-03")
    assert existing["input_count"] == 2

    # Truncating the loaded sample set would delete this session and rebuild it
    # short, so the projection must fail instead.
    Application.put_env(:mcp, :health_sleep_projector_max_group_samples, 2)

    assert {:error, %{"code" => "sleep_group_too_large"}} =
             Ingest.ingest_batch(%{
               "source" => source(),
               "idempotency_key" => "overflow",
               "schema_version" => 1,
               "objects" => [
                 %{
                   "resource_kind" => "apple_health.sleep_sample",
                   "external_id" => "overflow",
                   "revision" => 1,
                   "producer" => "apple",
                   "device_id" => "watch",
                   "lineage_key" => "healthkit-overflow",
                   "local_date" => "2026-08-01",
                   "timezone" => @tz,
                   "time_semantics" => "interval",
                   "started_at" => "2026-08-01T20:00:00Z",
                   "ended_at" => "2026-08-01T21:00:00Z",
                   "payload" => %{
                     "kind" => "sleep_sample",
                     "value" => "HKCategoryValueSleepAnalysisAwake"
                   }
                 }
               ]
             })

    # The previously projected session survives untouched.
    assert {:ok, %{"sessions" => [unchanged]}} = sessions("2026-08-01", "2026-08-03")
    assert unchanged["input_count"] == 2
    assert unchanged["input_hash"] == existing["input_hash"]
  end

  test "tool is read-scoped and wired" do
    assert Tools.HealthGetSleepSessions.scopes() == ["health:read"]
    assert Tools.HealthGetSleepSessions.name() == "health.get_sleep_sessions"
    assert MapSet.member?(MapSet.new(Mcp.Registry.tools()), Tools.HealthGetSleepSessions)

    assert Enum.any?(
             Mcp.Server.__components__(:tool),
             &(&1.handler == Tools.HealthGetSleepSessions and
                 &1.name == "health_get_sleep_sessions")
           )
  end

  test "sleep across midnight is dated by wake day, not by the calendar day it started on" do
    ingest([
      sample(
        "bed",
        "HKCategoryValueSleepAnalysisInBed",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      ),
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T01:00:00Z"
      ),
      sample(
        "deep",
        "HKCategoryValueSleepAnalysisAsleepDeep",
        "2026-08-02T01:00:00Z",
        "2026-08-02T05:00:00Z"
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    assert session["sleep_day"] == "2026-08-02"
    assert session["dating_state"] == "wake_day"
    assert session["timezone"] == @tz
    assert session["container_state"] == "anchored"
    assert session["stage_state"] == "disjoint"
    assert session["coverage_state"] == "anchored_full"
    assert session["completeness"] == "complete"
    assert session["in_bed_duration_s"] == 8 * 3600
    assert session["asleep_duration_s"] == 8 * 3600
    assert session["awake_duration_s"] == 0
    assert session["segment_count"] == 2
    assert session["gap_count"] == 0
    assert Enum.map(session["segments"], & &1["canonical_label"]) == ["core", "deep"]
    assert Enum.all?(session["segments"], & &1["contained_in_anchor"])

    assert session["source"]["device_ref"] =~ ~r/\A[0-9a-f]{64}\z/
    assert session["lineage_group"] =~ ~r/\A[0-9a-f]{64}\z/

    encoded = Jason.encode!(session)

    for leaked <- ~w(envelope_json payload external_id device_id lineage_key
                     transport_ref source_object_id HKCategoryValue) do
      refute String.contains?(encoded, leaked)
    end
  end

  test "durations use elapsed instants across both daylight-saving transitions" do
    # Spring forward: 00:00 to 07:00 local is only six real hours.
    ingest(
      [
        sample(
          "spring",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-03-28T23:00:00Z",
          "2026-03-29T05:00:00Z"
        )
      ],
      "spring-batch"
    )

    assert {:ok, %{"sessions" => [spring]}} = sessions("2026-03-28", "2026-03-30")
    assert spring["sleep_day"] == "2026-03-29"
    assert spring["asleep_duration_s"] == 6 * 3600

    # Fall back: 00:00 to 07:00 local is eight real hours.
    ingest(
      [
        sample(
          "autumn",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-10-24T22:00:00Z",
          "2026-10-25T06:00:00Z"
        )
      ],
      "autumn-batch"
    )

    assert {:ok, %{"sessions" => [autumn]}} = sessions("2026-10-24", "2026-10-26")
    assert autumn["sleep_day"] == "2026-10-25"
    assert autumn["asleep_duration_s"] == 8 * 3600
  end

  test "partial stage coverage of an in-bed anchor is reported, not filled in" do
    # Apple documents that stage samples need not reach the beginning or end of
    # an in-bed interval.
    ingest([
      sample(
        "bed",
        "HKCategoryValueSleepAnalysisInBed",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      ),
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T22:00:00Z",
        "2026-08-02T02:00:00Z"
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    assert session["coverage_state"] == "anchored_partial"
    assert session["completeness"] == "partial"
    assert session["in_bed_duration_s"] == 8 * 3600
    assert session["asleep_duration_s"] == 4 * 3600
  end

  test "overlapping stage samples stay visible as a conflict and suppress derived durations" do
    ingest([
      sample(
        "bed",
        "HKCategoryValueSleepAnalysisInBed",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      ),
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T02:00:00Z"
      ),
      sample(
        "rem",
        "HKCategoryValueSleepAnalysisAsleepREM",
        "2026-08-02T01:00:00Z",
        "2026-08-02T05:00:00Z"
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    assert session["stage_state"] == "overlapping"
    assert session["coverage_state"] == "unknown"
    assert session["completeness"] == "unknown"
    assert session["overlap_conflict_count"] == 1
    # Summing overlapping intervals would double count, so nothing is derived.
    assert session["asleep_duration_s"] == nil
    assert session["awake_duration_s"] == nil
    # The real intervals are kept rather than trimmed to fit.
    assert length(session["segments"]) == 2
  end

  test "an unknown sleep category is never guessed to be asleep" do
    ingest([
      sample(
        "bed",
        "HKCategoryValueSleepAnalysisInBed",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      ),
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T01:00:00Z"
      ),
      sample(
        "future",
        "HKCategoryValueSleepAnalysisAsleepFutureStage",
        "2026-08-02T01:00:00Z",
        "2026-08-02T05:00:00Z"
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    assert session["unmapped_segment_count"] == 1
    assert session["asleep_duration_s"] == nil
    assert "unmapped" in Enum.map(session["segments"], & &1["canonical_label"])
  end

  test "awake and unspecified stages are labelled and never merged into asleep" do
    ingest([
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-01T23:00:00Z"
      ),
      sample(
        "awake",
        "HKCategoryValueSleepAnalysisAwake",
        "2026-08-01T23:00:00Z",
        "2026-08-01T23:30:00Z"
      ),
      sample(
        "unspec",
        "HKCategoryValueSleepAnalysisAsleepUnspecified",
        "2026-08-01T23:30:00Z",
        "2026-08-02T03:00:00Z"
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    assert session["container_state"] == "stages_only"
    assert session["coverage_state"] == "stages_only"
    assert session["in_bed_duration_s"] == nil
    assert session["awake_duration_s"] == 1800
    assert session["asleep_duration_s"] == 2 * 3600 + 3 * 3600 + 1800

    assert Enum.map(session["segments"], & &1["canonical_label"]) ==
             ["core", "awake", "asleep_unspecified"]
  end

  test "two devices recording the same night stay separate and are marked as competing lineages" do
    ingest(
      [
        sample(
          "watch",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-01T21:00:00Z",
          "2026-08-02T05:00:00Z"
        )
      ],
      "watch-batch",
      device_id: "watch"
    )

    ingest(
      [
        sample(
          "ring",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-01T21:30:00Z",
          "2026-08-02T04:30:00Z"
        )
      ],
      "ring-batch",
      device_id: "ring",
      producer: "healthkit.othervendor"
    )

    assert {:ok, %{"sessions" => sessions, "count" => 2}} = sessions("2026-08-01", "2026-08-03")

    # Never fused, and never presented as additive.
    assert Enum.all?(sessions, &(&1["resolution_state"] == "lineage_conflict"))
    assert Enum.all?(sessions, &(&1["lineage_conflict_group_count"] == 1))
    assert sessions |> Enum.map(& &1["lineage_group"]) |> Enum.uniq() |> length() == 2

    assert sessions |> Enum.map(&get_in(&1, ["source", "producer"])) |> Enum.sort() ==
             ["apple", "healthkit.othervendor"]
  end

  test "a session the location timeline covers is dated, and says it was derived" do
    put_timezone_source(fn _at -> {:ok, "America/New_York", :location} end)

    ingest([
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T20:00:00Z",
        "2026-08-02T02:00:00Z",
        timezone: nil
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    # 02:00Z is 22:00 the previous evening in New York, so the wake day is the
    # 1st there and the 2nd in UTC. Dating from the wrong zone is not a rounding
    # error, it is a different day — which is the whole reason the basis is
    # recorded rather than assumed.
    assert session["sleep_day"] == "2026-08-01"
    assert session["dating_state"] == "inferred_from_location"
    assert session["timezone"] == "America/New_York"
  end

  test "a home-zone assumption is recorded as an assumption, and can be switched off" do
    put_timezone_source(fn _at -> {:ok, @tz, :home} end)

    ingest([
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z",
        timezone: nil
      )
    ])

    assert {:ok, %{"sessions" => [assumed]}} = sessions("2026-08-01", "2026-08-03")
    assert assumed["sleep_day"] == "2026-08-02"
    assert assumed["dating_state"] == "assumed_home_zone"

    # A reader who does not want guesses excludes the basis, with nothing
    # rebuilt and nothing lost.
    assert {:ok, %{"sessions" => []}} =
             sessions("2026-08-01", "2026-08-03", %{dating_state: "wake_day"})

    assert {:ok, %{"sessions" => [^assumed]}} =
             sessions("2026-08-01", "2026-08-03", %{dating_state: "assumed_home_zone"})
  end

  test "the home-zone assumption is off unless configured, even when one is available" do
    put_timezone_source(fn _at -> {:ok, @tz, :home} end)
    previous = Application.get_env(:mcp, :health_assume_home_timezone)
    Application.put_env(:mcp, :health_assume_home_timezone, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mcp, :health_assume_home_timezone),
        else: Application.put_env(:mcp, :health_assume_home_timezone, previous)
    end)

    ingest([
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z",
        timezone: nil
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")
    assert session["sleep_day"] == nil
    assert session["dating_state"] == "timezone_unknown"
  end

  test "an evidenced timezone always wins over a derived one" do
    # The location timeline is deliberately wrong here. A sample that dates
    # itself must never be overridden by inference about where the owner was.
    put_timezone_source(fn _at -> {:ok, "America/New_York", :location} end)

    ingest([
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z",
        timezone: @tz
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")
    assert session["dating_state"] == "wake_day"
    assert session["timezone"] == @tz
    assert session["sleep_day"] == "2026-08-02"
  end

  test "a sample without a canonical timezone makes no day claim" do
    ingest([
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z",
        timezone: nil
      )
    ])

    assert {:ok, %{"sessions" => [session]}} = sessions("2026-08-01", "2026-08-03")

    assert session["sleep_day"] == nil
    assert session["dating_state"] == "timezone_unknown"
    assert session["timezone"] == nil
    # Elapsed duration is timezone independent and stays available.
    assert session["asleep_duration_s"] == 8 * 3600
  end

  test "reprojection is idempotent and follows corrections and deletions" do
    ingest([
      sample(
        "bed",
        "HKCategoryValueSleepAnalysisInBed",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      ),
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T01:00:00Z"
      ),
      sample(
        "deep",
        "HKCategoryValueSleepAnalysisAsleepDeep",
        "2026-08-02T01:00:00Z",
        "2026-08-02T05:00:00Z"
      )
    ])

    assert {:ok, %{"sessions" => [before]}} = sessions("2026-08-01", "2026-08-03")
    assert before["input_count"] == 3
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_sessions").rows

    # Replaying the same evidence must not duplicate the session.
    ingest(
      [
        sample(
          "bed",
          "HKCategoryValueSleepAnalysisInBed",
          "2026-08-01T21:00:00Z",
          "2026-08-02T05:00:00Z"
        ),
        sample(
          "core",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-01T21:00:00Z",
          "2026-08-02T01:00:00Z"
        ),
        sample(
          "deep",
          "HKCategoryValueSleepAnalysisAsleepDeep",
          "2026-08-02T01:00:00Z",
          "2026-08-02T05:00:00Z"
        )
      ],
      "replay"
    )

    assert {:ok, %{"sessions" => [replayed]}} = sessions("2026-08-01", "2026-08-03")
    assert replayed["input_hash"] == before["input_hash"]
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_sessions").rows

    # Deleting a stage must shrink the session rather than leave it standing.
    assert {:ok, _} = Ingest.ingest_batch(tombstone("deep", "delete-deep"))

    assert {:ok, %{"sessions" => [after_delete]}} = sessions("2026-08-01", "2026-08-03")
    assert after_delete["input_count"] == 2
    assert after_delete["coverage_state"] == "anchored_partial"
    assert after_delete["input_hash"] != before["input_hash"]

    # Deleting everything must leave no orphan session behind.
    assert {:ok, _} = Ingest.ingest_batch(tombstone("core", "delete-core"))
    assert {:ok, _} = Ingest.ingest_batch(tombstone("bed", "delete-bed"))

    assert {:ok, %{"sessions" => [], "count" => 0}} = sessions("2026-08-01", "2026-08-03")
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_sessions").rows
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_session_segments").rows
  end

  test "a chain longer than the fixed rebuild window is still recomposed correctly" do
    # Ten back-to-back samples chain into one cluster spanning five days, which
    # is longer than the fixed load pad. Correcting the last one must recompute
    # the whole chain rather than truncate it at the window edge or leave the
    # previous session standing.
    base = ~U[2026-08-01 00:00:00Z]

    chain =
      Enum.map(0..9, fn index ->
        started = DateTime.add(base, index * 12 * 3600, :second)
        ended = DateTime.add(base, (index + 1) * 12 * 3600, :second)

        sample(
          "chain-#{index}",
          "HKCategoryValueSleepAnalysisAsleepCore",
          DateTime.to_iso8601(started),
          DateTime.to_iso8601(ended)
        )
      end)

    ingest(chain, "chain-batch")

    assert {:ok, %{"sessions" => [whole]}} = sessions("2026-08-01", "2026-08-10")
    assert whole["input_count"] == 10
    assert whole["started_at"] == "2026-08-01T00:00:00Z"

    assert {:ok, _} =
             Ingest.ingest_batch(%{
               "source" => source(),
               "idempotency_key" => "chain-delete",
               "schema_version" => 1,
               "objects" => [
                 %{
                   "resource_kind" => "apple_health.sleep_sample",
                   "external_id" => "chain-9",
                   "revision" => 2,
                   "operation" => "delete",
                   "producer" => "apple",
                   "device_id" => "watch",
                   "local_date" => "2026-08-05",
                   "time_semantics" => "interval",
                   "started_at" => "2026-08-05T12:00:00Z",
                   "ended_at" => "2026-08-06T00:00:00Z"
                 }
               ]
             })

    assert {:ok, %{"sessions" => [shortened], "count" => 1}} =
             sessions("2026-08-01", "2026-08-10")

    assert shortened["input_count"] == 9
    assert shortened["started_at"] == "2026-08-01T00:00:00Z"
    assert shortened["ended_at"] == "2026-08-05T12:00:00Z"
    assert [[1]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_sessions").rows
  end

  test "an anchor longer than the rebuild window survives an unrelated later correction" do
    # A five-day in-bed anchor starts before any window a later touch would open.
    # Selecting samples by start containment would delete this session without
    # reloading the anchor, permanently losing it with no marker.
    ingest(
      [
        sample(
          "bed",
          "HKCategoryValueSleepAnalysisInBed",
          "2026-08-01T00:00:00Z",
          "2026-08-06T00:00:00Z"
        ),
        sample(
          "core",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-04T00:00:00Z",
          "2026-08-04T01:00:00Z"
        )
      ],
      "long-anchor"
    )

    assert {:ok, %{"sessions" => [anchored]}} = sessions("2026-08-01", "2026-08-10")
    assert anchored["container_state"] == "anchored"
    assert anchored["in_bed_duration_s"] == 5 * 86_400

    ingest(
      [
        sample(
          "later",
          "HKCategoryValueSleepAnalysisAsleepCore",
          "2026-08-04T12:00:00Z",
          "2026-08-04T13:00:00Z"
        )
      ],
      "later-stage"
    )

    assert {:ok, %{"sessions" => [still_anchored], "count" => 1}} =
             sessions("2026-08-01", "2026-08-10")

    assert still_anchored["container_state"] == "anchored"
    assert still_anchored["in_bed_duration_s"] == 5 * 86_400
    assert still_anchored["input_count"] == 3

    # No source object may be left attached to no derived session.
    assert [[0]] =
             Repo.query!("""
             SELECT COUNT(*) FROM health_source_objects so
             WHERE so.resource_kind = 'apple_health.sleep_sample'
               AND so.is_current = 1 AND so.projection_state = 'projected'
               AND NOT EXISTS (
                 SELECT 1 FROM health_apple_sleep_session_inputs i
                 WHERE i.source_object_id = so.id)
             """).rows
  end

  test "composed sleep emits no metric and leaves the provider session surface untouched" do
    ingest([
      sample(
        "bed",
        "HKCategoryValueSleepAnalysisInBed",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      ),
      sample(
        "core",
        "HKCategoryValueSleepAnalysisAsleepCore",
        "2026-08-01T21:00:00Z",
        "2026-08-02T05:00:00Z"
      )
    ])

    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_observations").rows
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_sessions").rows
    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_daily_projections").rows

    for metric <- ~w(sleep.duration sleep.efficiency sleep.in_bed_duration) do
      assert {:ok, %{"observations" => []}} =
               call_tool(Tools.HealthGetObservations, %{
                 metric_id: metric,
                 from: "2026-08-01",
                 to: "2026-08-03"
               })
    end

    assert {:ok, %{"sessions" => []}} =
             call_tool(Tools.HealthGetSessions, %{from: "2026-08-01", to: "2026-08-03"})
  end

  test "pagination and parameters fail closed" do
    for index <- 0..5 do
      day = Date.add(~D[2026-08-01], index) |> Date.to_iso8601()

      ingest(
        [
          sample(
            "core-#{index}",
            "HKCategoryValueSleepAnalysisAsleepCore",
            "#{day}T21:00:00Z",
            "#{day}T23:00:00Z"
          )
        ],
        "night-#{index}"
      )
    end

    assert {:ok, %{"count" => 2, "next_cursor" => cursor}} =
             sessions("2026-08-01", "2026-08-10", %{limit: 2})

    assert {:ok, %{"count" => 2}} =
             sessions("2026-08-01", "2026-08-10", %{limit: 2, cursor: cursor})

    assert {:error, "invalid_cursor"} =
             sessions("2026-08-01", "2026-08-09", %{limit: 2, cursor: cursor})

    assert {:error, "invalid_limit: 1..200"} = sessions("2026-08-01", "2026-08-10", %{limit: 0})

    assert {:error, "invalid_coverage_state"} =
             sessions("2026-08-01", "2026-08-10", %{coverage_state: "complete"})

    assert {:error, "date_range_too_large"} = sessions("2025-01-01", "2026-08-10")
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp sessions(from, to, extra \\ %{}) do
    call_tool(Tools.HealthGetSleepSessions, Map.merge(%{from: from, to: to}, extra))
  end

  # The environment read is :disabled by default in test config so composing a
  # session never needs that repo checked out; dating tests opt in here.
  defp put_timezone_source(resolver) do
    previous = Application.get_env(:mcp, :health_capture_timezone_source)
    Application.put_env(:mcp, :health_capture_timezone_source, resolver)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mcp, :health_capture_timezone_source),
        else: Application.put_env(:mcp, :health_capture_timezone_source, previous)
    end)
  end

  defp ingest(objects, idempotency_key \\ "sleep-batch", opts \\ []) do
    producer = Keyword.get(opts, :producer, "apple")
    device_id = Keyword.get(opts, :device_id, "watch")

    objects =
      Enum.map(objects, fn object ->
        object
        |> Map.put("producer", producer)
        |> Map.put("device_id", device_id)
      end)

    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => source(),
               "idempotency_key" => idempotency_key,
               "schema_version" => 1,
               "objects" => objects
             })
  end

  defp sample(external_id, value, started_at, ended_at, opts \\ []) do
    timezone = Keyword.get(opts, :timezone, @tz)

    %{
      "resource_kind" => "apple_health.sleep_sample",
      "external_id" => external_id,
      "revision" => 1,
      "producer" => "apple",
      "device_id" => "watch",
      "lineage_key" => "healthkit-#{external_id}",
      "local_date" => String.slice(started_at, 0, 10),
      "timezone" => timezone,
      "time_semantics" => "interval",
      "started_at" => started_at,
      "ended_at" => ended_at,
      "payload" => %{"kind" => "sleep_sample", "value" => value}
    }
  end

  defp tombstone(external_id, idempotency_key) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "apple_health.sleep_sample",
          "external_id" => external_id,
          "revision" => 2,
          "operation" => "delete",
          "producer" => "apple",
          "device_id" => "watch",
          "local_date" => "2026-08-01",
          "time_semantics" => "interval",
          "started_at" => "2026-08-01T21:00:00Z",
          "ended_at" => "2026-08-02T05:00:00Z"
        }
      ]
    }
  end

  defp source do
    %{
      "connector" => "apple_health",
      "connection_id" => "apple-health-test",
      "transport_kind" => "device_push"
    }
  end
end
