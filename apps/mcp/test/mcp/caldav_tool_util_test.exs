defmodule Mcp.Caldav.ToolUtilTest do
  @moduledoc "Datetime parsing for cal.get_events bounds — a bare-date END means end-of-day."
  use ExUnit.Case, async: true

  alias Mcp.Caldav.ToolUtil

  test "a bare-date END resolves to end-of-day (not midnight)" do
    {:ok, dt} = ToolUtil.parse_end_dt("2026-07-01", nil)
    assert {dt.year, dt.month, dt.day} == {2026, 7, 1}
    assert {dt.hour, dt.minute, dt.second} == {23, 59, 59}
  end

  test "a bare-date START stays at start-of-day" do
    {:ok, dt} = ToolUtil.parse_dt("2026-07-01", nil)
    assert {dt.hour, dt.minute, dt.second} == {0, 0, 0}
  end

  test "a full ISO datetime passes through unchanged for END" do
    {:ok, dt} = ToolUtil.parse_end_dt("2026-07-01T09:30:00Z", nil)
    assert {dt.hour, dt.minute} == {9, 30}
  end

  test "an absent END falls back to the default" do
    default = ~U[2026-01-01 00:00:00Z]
    assert {:ok, ^default} = ToolUtil.parse_end_dt(nil, default)
  end
end
