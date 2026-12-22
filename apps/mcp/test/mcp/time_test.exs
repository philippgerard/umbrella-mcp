defmodule Mcp.TimeTest do
  use ExUnit.Case, async: true

  alias Mcp.Time

  describe "current_time/1" do
    test "returns zone info with an offset-bearing datetime + dst flag" do
      {:ok, info} = Time.current_time("Europe/Berlin")
      assert info.timezone == "Europe/Berlin"
      assert info.datetime =~ ~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$/
      assert is_boolean(info.is_dst)
    end

    test "defaults to the server local zone and rejects an unknown zone" do
      {:ok, info} = Time.current_time(nil)
      assert info.timezone == Time.local_tz()
      assert {:error, msg} = Time.current_time("Not/AZone")
      assert msg =~ "Invalid IANA timezone"
    end
  end

  describe "convert/3" do
    test "interprets HH:MM as today in the source zone and shifts to the target" do
      {:ok, r} = Time.convert("Europe/Berlin", "14:30", "America/New_York")
      assert r.source.timezone == "Europe/Berlin"
      assert r.target.timezone == "America/New_York"
      assert r.source.datetime =~ "T14:30:00"
      # New York is hours behind Berlin
      assert String.ends_with?(r.time_difference, "h")
      assert String.starts_with?(r.time_difference, "-")
    end

    test "rejects a malformed time" do
      assert {:error, msg} = Time.convert("Europe/Berlin", "9pm", "UTC")
      assert msg =~ "Invalid time format"
    end

    test "rejects an unknown target zone" do
      assert {:error, msg} = Time.convert("Europe/Berlin", "10:00", "Not/AZone")
      assert msg =~ "Invalid IANA timezone"
    end
  end
end
