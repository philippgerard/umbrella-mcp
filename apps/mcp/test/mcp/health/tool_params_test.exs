defmodule Mcp.Health.ToolParamsTest do
  use ExUnit.Case, async: true

  alias Mcp.Health.ToolParams

  @date_profiles ~w(
    activity_events
    biometric_daily
    body_composition
    vital_measurements
    daily_summary
    weight_series
    symptoms
    symptom_summary
  )a

  @range_profiles ~w(
    activity_events
    biometric_daily
    body_composition
    vital_measurements
    blood_panels
    blood_markers
    weight_series
    symptoms
  )a

  @limit_profiles %{
    activity_events: 1000,
    biometric_daily: 1000,
    body_composition: 1000,
    vital_measurements: 1000,
    blood_panels: 500,
    blood_markers: 1000,
    weight_series: 366,
    symptoms: 500,
    medications: 1000,
    supplements: 1000
  }

  test "date profiles reject impossible and blank calendar dates" do
    for profile <- @date_profiles do
      field = if profile in [:daily_summary, :symptom_summary], do: :date, else: :from

      assert {:error, message} = ToolParams.validate(profile, %{field => "2026-02-30"})
      assert message == "#{field} must be a valid YYYY-MM-DD date"

      assert {:error, message} = ToolParams.validate(profile, %{field => ""})
      assert message == "#{field} must be a valid YYYY-MM-DD date"
    end

    for profile <- @range_profiles -- [:blood_panels, :blood_markers] do
      assert {:error, message} = ToolParams.validate(profile, %{to: "2026-02-30"})
      assert message == "to must be a valid YYYY-MM-DD date"
    end
  end

  test "timestamp profiles require real dates or offset-bearing ISO timestamps" do
    for profile <- [:blood_panels, :blood_markers] do
      for invalid <- ["2026-02-30", "", " ", "2026-06-01T12:00:00"] do
        assert {:error, message} = ToolParams.validate(profile, %{from: invalid})

        assert message ==
                 "from must be a valid YYYY-MM-DD date or ISO 8601 timestamp with an offset"
      end
    end
  end

  test "all ranges reject a reversed interval" do
    for profile <- @range_profiles do
      assert {:error, "from must be <= to"} =
               ToolParams.validate(profile, %{from: "2026-06-02", to: "2026-06-01"})
    end
  end

  test "explicit limits are never silently defaulted or clamped" do
    for {profile, max} <- @limit_profiles do
      for invalid <- [0, -1, max + 1, "1"] do
        assert {:error, message} = ToolParams.validate(profile, %{limit: invalid})
        assert message == "limit must be an integer between 1 and #{max}"
      end

      assert {:ok, %{limit: 1}} = ToolParams.validate(profile, %{limit: 1})
      assert {:ok, %{limit: ^max}} = ToolParams.validate(profile, %{limit: max})
      assert {:ok, _params} = ToolParams.validate(profile, %{})
    end
  end

  test "optional ranges continue to accept either bound on its own" do
    for profile <-
          [
            :body_composition,
            :vital_measurements,
            :blood_panels,
            :blood_markers,
            :weight_series,
            :symptoms
          ] do
      assert {:ok, _params} = ToolParams.validate(profile, %{from: "2026-06-01"})
      assert {:ok, _params} = ToolParams.validate(profile, %{to: "2026-06-01"})
    end
  end

  test "valid leap days survive normalization" do
    assert {:ok, %{from: "2024-02-29", to: "2024-02-29", limit: 366}} =
             ToolParams.validate(:weight_series, %{
               from: "2024-02-29",
               to: "2024-02-29",
               limit: 366
             })
  end

  test "date-only blood bounds normalize to the complete UTC day" do
    assert {:ok, params} =
             ToolParams.validate(:blood_panels, %{
               from: "2026-06-01",
               to: "2026-06-01"
             })

    assert params.from == "2026-06-01T00:00:00Z"
    assert params.to == "2026-06-01T23:59:59.999999Z"
  end

  test "activity and biometric defaults remain an explicit one-day range" do
    for profile <- [:activity_events, :biometric_daily] do
      assert {:ok, %{from: from, to: to}} = ToolParams.validate(profile, %{})
      assert from == to
      assert {:ok, _date} = Date.from_iso8601(from)
    end
  end
end
