defmodule Mcp.Health.WithingsCursorTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.{Providers, Withings}
  alias Mcp.Health.Withings.SourceIdentity
  alias Mcp.Repos.Health, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    Application.put_env(:mcp, :withings_client_id, "client")
    Application.put_env(:mcp, :withings_client_secret, "secret")

    {:ok, connection_id} = SourceIdentity.from_oauth(%{"userid" => 10_129})

    {:ok, _authorization} =
      Providers.save_authorization_tokens(:withings, %{
        access_token: "access",
        refresh_token: "refresh",
        expires_at: Providers.now_ms() + 3_600_000,
        scope: "user.metrics,user.activity",
        connection_id: connection_id
      })

    on_exit(fn ->
      Application.delete_env(:mcp, :withings_client_id)
      Application.delete_env(:mcp, :withings_client_secret)
      Application.delete_env(:mcp, :withings_api_post)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    %{connection_id: connection_id}
  end

  test "durable per-resource lastupdate cursors capture old corrections and advance only after projection",
       %{connection_id: connection_id} do
    run = :counters.new(1, [])
    caller = self()

    Application.put_env(:mcp, :withings_api_post, fn url, form, _token ->
      cond do
        String.ends_with?(url, "/measure") ->
          :counters.add(run, 1, 1)
          current_run = :counters.get(run, 1)
          send(caller, {:measure_form, current_run, form})

          group =
            case current_run do
              1 -> measure_group(72_500, 100)
              2 -> measure_group(73_000, 200)
              3 -> invalid_measure_group(300)
            end

          response(%{
            "timezone" => "America/Los_Angeles",
            "measuregrps" => [group],
            "more" => 0
          })

        String.ends_with?(url, "/v2/sleep") ->
          current_run = :counters.get(run, 1)
          send(caller, {:sleep_form, current_run, form})

          summaries =
            case current_run do
              1 -> [sleep_summary(70, 110)]
              2 -> [sleep_summary(80, 210)]
              3 -> []
            end

          response(%{
            "timezone" => "America/Los_Angeles",
            "series" => summaries,
            "more" => 0
          })
      end
    end)

    assert {:ok, %{errors: 0}} =
             Withings.force_sync(now_ms: unix_ms!("2026-08-01T12:00:00Z"), lookback_days: 30)

    assert_receive {:measure_form, 1, first_measure_form}
    assert first_measure_form["startdate"]
    refute Map.has_key?(first_measure_form, "lastupdate")

    assert_receive {:sleep_form, 1, first_sleep_form}
    assert first_sleep_form["startdateymd"]
    refute Map.has_key?(first_sleep_form, "lastupdate")
    assert first_sleep_form["data_fields"] =~ "asleepduration"

    assert cursors(connection_id) == [
             ["withings.measure_group", 100],
             ["withings.sleep_summary", 110]
           ]

    assert {:ok, %{errors: 0}} =
             Withings.force_sync(now_ms: unix_ms!("2026-08-01T13:00:00Z"), lookback_days: 30)

    assert_receive {:measure_form, 2, second_measure_form}
    assert second_measure_form["lastupdate"] == "100"
    refute Map.has_key?(second_measure_form, "startdate")
    refute Map.has_key?(second_measure_form, "enddate")

    assert_receive {:sleep_form, 2, second_sleep_form}
    assert second_sleep_form["lastupdate"] == "110"
    refute Map.has_key?(second_sleep_form, "startdateymd")
    refute Map.has_key?(second_sleep_form, "enddateymd")

    assert [[73.0, "2024-12-31"]] =
             Repo.query!("""
             SELECT weight_kg, local_date
             FROM body_composition
             WHERE source_event_id = 'withings-grp-old-measure'
             """).rows

    assert [[80, "2025-01-02"]] =
             Repo.query!("""
             SELECT sleep_minutes, local_date
             FROM biometric_daily
             WHERE source_event_id = 'withings-sleep-old-sleep'
             """).rows

    assert [[1, 0], [2, 1]] =
             Repo.query!("""
             SELECT revision, is_current
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = 'old-measure'
             ORDER BY revision
             """).rows

    assert cursors(connection_id) == [
             ["withings.measure_group", 200],
             ["withings.sleep_summary", 210]
           ]

    assert {:ok, %{errors: 1}} =
             Withings.force_sync(now_ms: unix_ms!("2026-08-01T14:00:00Z"), lookback_days: 30)

    assert_receive {:measure_form, 3, third_measure_form}
    assert third_measure_form["lastupdate"] == "200"

    assert cursors(connection_id) == [
             ["withings.measure_group", 200],
             ["withings.sleep_summary", 210]
           ]

    assert [[2]] =
             Repo.query!("""
             SELECT revision
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = 'old-measure'
               AND is_current = 1
             """).rows
  end

  test "legacy cutover performs a gap-free correction sweep before advancing the cursor",
       %{connection_id: connection_id} do
    legacy = measure_group(72_500, 100)

    Mcp.Health.upsert_body_composition(
      %{
        "source" => "withings",
        "source_event_id" => "withings-grp-old-measure",
        "measured_at" => iso!(legacy["date"]),
        "local_date" => "2025-01-01",
        "weight_kg" => 72.5,
        "body_fat_pct" => nil,
        "fat_free_mass_kg" => nil,
        "fat_mass_kg" => nil,
        "muscle_mass_kg" => nil,
        "bone_mass_kg" => nil,
        "hydration_kg" => nil,
        "raw_payload" => legacy
      },
      suppress_events: true,
      provider_compatibility: true
    )

    caller = self()

    Application.put_env(:mcp, :withings_api_post, fn url, form, _token ->
      cond do
        String.ends_with?(url, "/measure") ->
          send(caller, {:cutover_measure_form, form})

          response(%{
            "timezone" => "Europe/Berlin",
            "measuregrps" => [measure_group(73_000, 150)],
            "more" => 0
          })

        String.ends_with?(url, "/v2/sleep") ->
          response(%{"timezone" => "Europe/Berlin", "series" => [], "more" => 0})
      end
    end)

    assert {:ok, %{errors: 0}} =
             Withings.force_sync(
               now_ms: unix_ms!("2026-08-01T12:00:00Z"),
               lookback_days: 30,
               tz: "Europe/Berlin"
             )

    assert_receive {:cutover_measure_form, form}
    assert form["lastupdate"] == "0"
    refute Map.has_key?(form, "startdate")

    assert [[73.0]] =
             Repo.query!(
               "SELECT weight_kg FROM body_composition WHERE source_event_id = 'withings-grp-old-measure'"
             ).rows

    assert [
             [1, "100", "superseded", 0],
             [2, "150", "projected", 1]
           ] =
             Repo.query!("""
             SELECT revision, provider_revision, projection_state, is_current
             FROM health_source_objects
             WHERE resource_kind = 'withings.measure_group' AND external_id = 'old-measure'
             ORDER BY revision
             """).rows

    assert [["recovery_backfill"]] =
             Repo.query!("""
             SELECT batch.projection_mode
             FROM health_source_objects object
             JOIN health_ingest_batches batch ON batch.id = object.accepted_batch_id
             WHERE object.resource_kind = 'withings.measure_group'
               AND object.external_id = 'old-measure' AND object.revision = 2
             """).rows

    assert ["withings.measure_group", 150] in cursors(connection_id)
  end

  defp measure_group(weight, modified) do
    %{
      "grpid" => "old-measure",
      "date" => unix!("2025-01-01T01:30:00Z"),
      "modified" => modified,
      "attrib" => 0,
      "hash_deviceid" => "device-hash",
      "measures" => [%{"type" => 1, "value" => weight, "unit" => -3}]
    }
  end

  defp invalid_measure_group(modified) do
    measure_group(74_000, modified)
    |> Map.put("grpid", "invalid-measure")
    |> Map.put("measures", [
      %{"type" => 1, "value" => 74_000, "unit" => -3},
      %{"type" => 1, "value" => 75_000, "unit" => -3}
    ])
  end

  defp sleep_summary(minutes, modified) do
    %{
      "id" => "old-sleep",
      "date" => "2025-01-02",
      "modified" => modified,
      "completed" => true,
      "startdate" => unix!("2025-01-02T05:00:00Z"),
      "enddate" => unix!("2025-01-02T13:00:00Z"),
      "hash_deviceid" => "sleep-device-hash",
      "data" => %{
        "asleepduration" => minutes * 60,
        "sleep_efficiency" => 90,
        "sleep_score" => 75
      }
    }
  end

  defp cursors(connection_id) do
    Repo.query!(
      """
      SELECT resource_kind, cursor_value
      FROM health_sync_cursors
      WHERE connector = 'withings' AND connection_id = ?
      ORDER BY resource_kind
      """,
      [connection_id]
    ).rows
  end

  defp response(body),
    do: {:ok, 200, Jason.encode!(%{"status" => 0, "body" => body})}

  defp unix!(iso) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(iso)
    DateTime.to_unix(datetime)
  end

  defp unix_ms!(iso), do: unix!(iso) * 1_000

  defp iso!(unix) do
    {:ok, datetime} = DateTime.from_unix(unix)
    DateTime.to_iso8601(datetime)
  end
end
