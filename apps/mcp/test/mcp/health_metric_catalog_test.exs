defmodule Mcp.Health.MetricCatalogTest do
  use ExUnit.Case, async: true

  alias Mcp.Health.MetricCatalog

  test "the catalog is closed and separates HRV methods" do
    assert {:ok, rmssd} = MetricCatalog.fetch_metric("hrv.rmssd")
    assert {:ok, sdnn} = MetricCatalog.fetch_metric("hrv.sdnn")
    assert rmssd.methods == %{"rmssd" => "latest"}
    assert sdnn.methods == %{"sdnn" => "latest"}

    assert {:ok, _} =
             MetricCatalog.validate_observation(observation("hrv.rmssd", "rmssd", 42.5))

    assert {:error, :invalid_method} =
             MetricCatalog.validate_observation(observation("hrv.rmssd", "sdnn", 42.5))

    assert {:error, :invalid_method} =
             MetricCatalog.validate_observation(observation("hrv.sdnn", "rmssd", 42.5))

    assert {:error, :unknown_metric} =
             MetricCatalog.validate_observation(observation("provider.raw_metric", "sample", 1))
  end

  test "all controlled observations reject magnitudes that can overflow aggregate storage" do
    assert {:error, :value_out_of_range} =
             MetricCatalog.validate_observation(
               observation(
                 "heart_rate.sample",
                 "device_sample",
                 1.0e308,
                 "bpm",
                 "calendar_day"
               )
             )
  end

  test "units, ranges, and time semantics are catalog-owned" do
    assert {:error, :invalid_unit} =
             MetricCatalog.validate_observation(
               observation("sleep.efficiency", "provider_summary", 0.92, "percent")
             )

    assert {:error, :value_out_of_range} =
             MetricCatalog.validate_observation(
               observation("sleep.efficiency", "provider_summary", 92, "ratio")
             )

    assert {:error, :invalid_time_semantics} =
             MetricCatalog.validate_observation(
               observation("sleep.duration", "provider_summary", 430, "min", "calendar_day")
             )

    assert {:ok, _} =
             MetricCatalog.validate_observation(
               observation("sleep.duration", "provider_summary", 0, "min", "sleep_day")
             )
  end

  test "provider assessments stay namespaced and only value-bearing states accept scores" do
    ids = MetricCatalog.assessments() |> Map.keys()

    assert "whoop.recovery_score" in ids
    assert "oura.readiness_score" in ids
    assert "garmin.body_battery" in ids
    assert "withings.sleep_score" in ids
    refute "recovery_score" in ids
    refute "readiness_score" in ids

    assert {:ok, _} =
             MetricCatalog.validate_assessment(assessment("whoop.recovery_score", 85))

    assert {:ok, _} =
             MetricCatalog.validate_assessment(
               assessment("whoop.recovery_score", 85),
               "whoop"
             )

    assert {:error, :invalid_assessment_producer} =
             MetricCatalog.validate_assessment(
               assessment("whoop.recovery_score", 85),
               "oura"
             )

    assert {:error, :value_out_of_range} =
             MetricCatalog.validate_assessment(assessment("whoop.strain", 22))

    assert {:ok, _} =
             MetricCatalog.validate_assessment(assessment("oura.readiness_score", nil, "pending"))

    assert {:ok, _} =
             MetricCatalog.validate_assessment(
               assessment("whoop.recovery_score", 44, "calibrating")
             )

    assert {:error, :invalid_assessment_value} =
             MetricCatalog.validate_assessment(assessment("oura.readiness_score", 80, "pending"))

    assert {:error, :invalid_numeric_value} =
             MetricCatalog.validate_assessment(
               assessment("whoop.recovery_score", nil, "calibrating")
             )
  end

  test "instant samples require a point while intervals require ordered endpoints" do
    instant =
      observation("heart_rate.sample", "device_sample", 72, "bpm", "instant")
      |> Map.put("started_at", "2026-08-01T10:00:00+02:00")
      |> Map.put("ended_at", "2026-08-01T08:00:00Z")

    assert {:ok, _} = MetricCatalog.validate_observation(instant)

    assert {:error, :invalid_instant} =
             MetricCatalog.validate_observation(
               observation("heart_rate.sample", "device_sample", 72, "bpm", "instant")
             )

    assert {:error, :invalid_interval} =
             MetricCatalog.validate_observation(%{
               instant
               | "time_semantics" => "interval",
                 "started_at" => "2026-08-01T08:00:00Z",
                 "ended_at" => "2026-08-01T08:00:00Z"
             })
  end

  test "sleep and workout sessions use controlled types and bounded segments" do
    sleep = %{
      "key" => "night",
      "session_kind" => "sleep",
      "canonical_type" => "sleep",
      "started_at" => "2026-07-31T22:00:00Z",
      "ended_at" => "2026-08-01T06:00:00Z",
      "local_date" => "2026-08-01",
      "time_semantics" => "sleep_day",
      "completeness" => "complete",
      "segments" => [
        %{
          "key" => "deep-1",
          "segment_kind" => "sleep_stage",
          "canonical_label" => "deep",
          "started_at" => "2026-07-31T23:00:00Z",
          "ended_at" => "2026-08-01T00:00:00Z"
        }
      ]
    }

    assert {:ok, _} = MetricCatalog.validate_session(sleep)
    assert {:ok, _} = MetricCatalog.validate_session(sleep, "Europe/Berlin")

    assert {:error, :invalid_sleep_day} =
             MetricCatalog.validate_session(
               %{sleep | "local_date" => "2026-07-31"},
               "Europe/Berlin"
             )

    assert {:error, :invalid_time_semantics} =
             MetricCatalog.validate_session(%{sleep | "time_semantics" => "calendar_day"})

    assert {:error, :invalid_segment_label} =
             MetricCatalog.validate_session(
               put_in(sleep, ["segments", Access.at(0), "canonical_label"], "lightish")
             )

    overlapping =
      update_in(sleep, ["segments"], fn segments ->
        segments ++
          [
            %{
              "key" => "rem-overlap",
              "segment_kind" => "sleep_stage",
              "canonical_label" => "rem",
              "started_at" => "2026-07-31T23:30:00Z",
              "ended_at" => "2026-08-01T00:30:00Z"
            }
          ]
      end)

    assert {:error, :overlapping_segments} = MetricCatalog.validate_session(overlapping)
  end

  defp observation(metric_id, method, value, unit \\ "ms", semantics \\ "sleep_day") do
    %{
      "key" => "value",
      "metric_id" => metric_id,
      "value" => value,
      "unit" => unit,
      "method" => method,
      "local_date" => "2026-08-01",
      "time_semantics" => semantics,
      "completeness" => "complete"
    }
  end

  defp assessment(id, value, state \\ "available") do
    %{
      "key" => "score",
      "assessment_id" => id,
      "state" => state,
      "value" => value,
      "unit" => "score",
      "local_date" => "2026-08-01",
      "time_semantics" => "sleep_day",
      "completeness" => "complete"
    }
  end
end
