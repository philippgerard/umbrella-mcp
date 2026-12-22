defmodule Mcp.Environment.AirportsTest do
  use ExUnit.Case, async: true

  alias Mcp.Environment.Airports

  test "codes the geocoder misses resolve to their airport coordinates" do
    for {code, country_code, latitude, longitude} <- [
          {"BER", "DE", 52.36, 13.50},
          {"TXL", "DE", 52.56, 13.29},
          {"SXF", "DE", 52.38, 13.52},
          {"MAN", "GB", 53.35, -2.28},
          {"BSL", "FR", 47.60, 7.52}
        ] do
      assert {:ok, airport} = Airports.lookup(code)
      assert airport.feature_code == "AIRP"
      assert airport.country_code == country_code
      assert_in_delta airport.latitude, latitude, 0.01
      assert_in_delta airport.longitude, longitude, 0.01
    end
  end

  test "lookup ignores case and surrounding whitespace and rejects unknown codes" do
    assert {:ok, %{provider_id: "BER"}} = Airports.lookup(" ber ")
    assert Airports.lookup("QXZ") == :error
    assert Airports.lookup(nil) == :error
  end
end
