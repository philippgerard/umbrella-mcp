defmodule Mcp.EnvironmentOpenMeteoTest do
  @moduledoc "Open-Meteo client tests over the injected transport; no network calls."
  use ExUnit.Case, async: false

  alias Mcp.Environment.OpenMeteo

  setup do
    keys = [
      :open_meteo_request,
      :open_meteo_sleep,
      :open_meteo_max_attempts,
      :open_meteo_retry_base_delay_ms,
      :open_meteo_retry_max_delay_ms
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:mcp, &1)})
    Application.put_env(:mcp, :open_meteo_sleep, fn _delay_ms -> :ok end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)
    end)

    :ok
  end

  defp stub_request(fun), do: Application.put_env(:mcp, :open_meteo_request, fun)

  defp response(status, body, headers \\ []) do
    {:ok, %Finch.Response{status: status, headers: headers, body: body}}
  end

  defp query(url) do
    url
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
  end

  describe "geocode/2" do
    test "returns ordered canonical candidates for an ambiguous place query" do
      parent = self()

      stub_request(fn url, headers ->
        send(parent, {:request, url, headers})

        response(
          200,
          Jason.encode!(%{
            "results" => [
              %{
                "id" => 2_760_022,
                "name" => "Vienna",
                "latitude" => 48.20849,
                "longitude" => 16.37208,
                "elevation" => 171.0,
                "feature_code" => "PPLC",
                "country_code" => "AT",
                "country" => "Austria",
                "admin1" => "Vienna",
                "timezone" => "Europe/Vienna",
                "population" => 1_691_468
              },
              %{
                "id" => 505_146,
                "name" => "Vienna",
                "latitude" => 38.90122,
                "longitude" => -77.26526,
                "country_code" => "US",
                "country" => "United States",
                "admin1" => "Virginia",
                "timezone" => "America/New_York"
              }
            ]
          })
        )
      end)

      assert {:ok, [austria, virginia]} = OpenMeteo.geocode(" Vienna ", "at")

      assert %{
               provider: "open_meteo",
               provider_id: 2_760_022,
               name: "Vienna",
               display_name: "Vienna, Austria",
               latitude: 48.20849,
               longitude: 16.37208,
               elevation: 171.0,
               timezone: "Europe/Vienna",
               country_code: "AT",
               country: "Austria",
               admin1: "Vienna",
               feature_code: "PPLC",
               population: 1_691_468
             } = austria

      assert virginia.display_name == "Vienna, Virginia, United States"
      assert virginia.elevation == nil
      assert virginia.population == nil

      assert_receive {:request, url, [{"accept", "application/json"}]}
      assert URI.parse(url).host == "geocoding-api.open-meteo.com"

      assert %{
               "name" => "Vienna",
               "countryCode" => "AT",
               "count" => "10",
               "language" => "en",
               "format" => "json"
             } = query(url)
    end

    test "returns an empty list when the API omits results" do
      stub_request(fn _url, _headers -> response(200, ~s({"generationtime_ms":0.1})) end)
      assert {:ok, []} = OpenMeteo.geocode("Atlantis")
    end

    test "rejects a non-list results shape" do
      stub_request(fn _url, _headers -> response(200, ~s({"results":{"name":"Vienna"}})) end)

      assert {:error, "Open-Meteo geocoding returned malformed results"} =
               OpenMeteo.geocode("Vienna")
    end

    test "does not call HTTP for a blank query" do
      stub_request(fn _url, _headers -> flunk("transport must not be called") end)

      assert {:error, "Open-Meteo geocoding requires a non-empty query"} =
               OpenMeteo.geocode("  ")
    end

    test "supports an extended candidate count for alternate-name searches" do
      parent = self()

      stub_request(fn url, _headers ->
        send(parent, {:url, url})
        response(200, ~s({"results":[]}))
      end)

      assert {:ok, []} = OpenMeteo.geocode("BER", nil, count: 100)
      assert_receive {:url, url}
      assert query(url)["count"] == "100"
    end

    test "clamps candidate counts to the provider range" do
      parent = self()

      stub_request(fn url, _headers ->
        send(parent, {:url, url})
        response(200, ~s({"results":[]}))
      end)

      assert {:ok, []} = OpenMeteo.geocode("BER", nil, count: 1_000)
      assert_receive {:url, maximum_url}
      assert query(maximum_url)["count"] == "100"

      assert {:ok, []} = OpenMeteo.geocode("BER", nil, count: 0)
      assert_receive {:url, minimum_url}
      assert query(minimum_url)["count"] == "1"
    end

    test "rejects invalid geocoding options without calling HTTP" do
      stub_request(fn _url, _headers -> flunk("transport must not be called") end)

      assert {:error, "Open-Meteo geocoding count must be an integer"} =
               OpenMeteo.geocode("BER", nil, count: "100")

      assert {:error, "Open-Meteo geocoding received unsupported options: :language"} =
               OpenMeteo.geocode("BER", nil, language: "de")

      assert {:error, "Open-Meteo geocoding options must be a keyword list"} =
               OpenMeteo.geocode("BER", nil, %{count: 100})
    end
  end

  describe "fetch_weather/4" do
    test "requests UTC Unix hours and preserves nil and short metric arrays" do
      parent = self()

      stub_request(fn url, _headers ->
        send(parent, {:url, url})

        response(
          200,
          Jason.encode!(%{
            "hourly" => %{
              "time" => [1_720_656_000, 1_720_659_600],
              "temperature_2m" => [21.5, nil],
              "apparent_temperature" => [22.0],
              "relative_humidity_2m" => [55, 58],
              "precipitation" => [0, 0.4],
              "cloud_cover" => [10, 70],
              "is_day" => [1, 0],
              "sunshine_duration" => [3_600, nil]
            }
          })
        )
      end)

      assert {:ok, [first, second]} =
               OpenMeteo.fetch_weather(48.20849, 16.37208, ~D[2024-07-11], ~D[2024-07-11])

      assert first == %{
               timestamp: 1_720_656_000,
               temperature_2m: 21.5,
               apparent_temperature: 22.0,
               relative_humidity_2m: 55,
               precipitation: 0,
               cloud_cover: 10,
               is_day: true,
               sunshine_duration: 3_600
             }

      assert second == %{
               timestamp: 1_720_659_600,
               temperature_2m: nil,
               apparent_temperature: nil,
               relative_humidity_2m: 58,
               precipitation: 0.4,
               cloud_cover: 70,
               is_day: false,
               sunshine_duration: nil
             }

      assert_receive {:url, url}
      assert URI.parse(url).host == "api.open-meteo.com"

      params = query(url)
      assert params["timezone"] == "GMT"
      assert params["timeformat"] == "unixtime"
      assert params["start_date"] == "2024-07-11"
      assert params["end_date"] == "2024-07-11"

      assert String.split(params["hourly"], ",") == [
               "temperature_2m",
               "apparent_temperature",
               "relative_humidity_2m",
               "precipitation",
               "cloud_cover",
               "is_day",
               "sunshine_duration"
             ]
    end

    test "missing requested arrays become nil instead of zero" do
      stub_request(fn _url, _headers ->
        response(200, Jason.encode!(%{"hourly" => %{"time" => [1_720_656_000]}}))
      end)

      assert {:ok, [row]} =
               OpenMeteo.fetch_weather(52.52, 13.41, ~D[2024-07-11], ~D[2024-07-11])

      assert row.temperature_2m == nil
      assert row.precipitation == nil
      assert row.is_day == nil
      assert row.sunshine_duration == nil
    end
  end

  describe "fetch_air_quality/4" do
    test "maps pollutants and every requested pollen species by timestamp" do
      parent = self()

      stub_request(fn url, _headers ->
        send(parent, {:url, url})

        response(
          200,
          Jason.encode!(%{
            "hourly" => %{
              "time" => [1_720_656_000],
              "european_aqi" => [42],
              "pm2_5" => [7.1],
              "pm10" => [12.4],
              "nitrogen_dioxide" => [15.0],
              "ozone" => [60.2],
              "alder_pollen" => [nil],
              "birch_pollen" => [0],
              "grass_pollen" => [4.5],
              "mugwort_pollen" => [1.0],
              "olive_pollen" => [nil],
              "ragweed_pollen" => [0.2]
            }
          })
        )
      end)

      assert {:ok, [row]} =
               OpenMeteo.fetch_air_quality(48.2, 16.3, ~D[2024-07-11], ~D[2024-07-11])

      assert row == %{
               timestamp: 1_720_656_000,
               european_aqi: 42,
               pm2_5: 7.1,
               pm10: 12.4,
               nitrogen_dioxide: 15.0,
               ozone: 60.2,
               alder_pollen: nil,
               birch_pollen: 0,
               grass_pollen: 4.5,
               mugwort_pollen: 1.0,
               olive_pollen: nil,
               ragweed_pollen: 0.2
             }

      assert_receive {:url, url}
      assert URI.parse(url).host == "air-quality-api.open-meteo.com"

      assert String.split(query(url)["hourly"], ",") == [
               "european_aqi",
               "pm2_5",
               "pm10",
               "nitrogen_dioxide",
               "ozone",
               "alder_pollen",
               "birch_pollen",
               "grass_pollen",
               "mugwort_pollen",
               "olive_pollen",
               "ragweed_pollen"
             ]
    end
  end

  describe "HTTP and payload errors" do
    test "ordinary 4xx responses are permanent and are not retried" do
      counter = start_supervised!({Agent, fn -> 0 end})
      owner = self()

      stub_request(fn _url, _headers ->
        Agent.update(counter, &(&1 + 1))
        response(400, ~s({"error":true,"reason":"Latitude must be in range of -90 to 90°"}))
      end)

      Application.put_env(:mcp, :open_meteo_sleep, fn delay_ms ->
        send(owner, {:sleep, delay_ms})
      end)

      assert {:error,
              %{
                kind: :http,
                retryable: false,
                status: 400,
                retry_after: nil,
                message: message
              }} =
               OpenMeteo.fetch_weather(48.2, 16.3, ~D[2024-07-11], ~D[2024-07-11])

      assert message =~ "HTTP 400"
      assert message =~ "Latitude must be in range"
      assert Agent.get(counter, & &1) == 1
      refute_receive {:sleep, _delay_ms}
    end

    test "transient transport and HTTP failures recover within the configured bound" do
      counter = start_supervised!({Agent, fn -> 0 end})
      owner = self()

      Application.put_env(:mcp, :open_meteo_max_attempts, 3)
      Application.put_env(:mcp, :open_meteo_retry_base_delay_ms, 100)
      Application.put_env(:mcp, :open_meteo_retry_max_delay_ms, 5_000)

      Application.put_env(:mcp, :open_meteo_sleep, fn delay_ms ->
        send(owner, {:sleep, delay_ms})
      end)

      stub_request(fn _url, _headers ->
        attempt = Agent.get_and_update(counter, fn count -> {count + 1, count + 1} end)

        case attempt do
          1 -> {:error, :timeout}
          2 -> response(429, ~s({"reason":"rate limited"}), [{"Retry-After", "2"}])
          3 -> response(200, ~s({"hourly":{"time":[]}}))
        end
      end)

      assert {:ok, []} =
               OpenMeteo.fetch_weather(48.2, 16.3, ~D[2024-07-11], ~D[2024-07-11])

      assert Agent.get(counter, & &1) == 3
      assert_receive {:sleep, 100}
      assert_receive {:sleep, 2_000}
    end

    test "returns a clear error for malformed JSON" do
      stub_request(fn _url, _headers -> response(200, "not-json") end)

      assert {:error,
              %{
                kind: :decode,
                retryable: false,
                message: "Open-Meteo weather returned malformed JSON"
              }} =
               OpenMeteo.fetch_weather(48.2, 16.3, ~D[2024-07-11], ~D[2024-07-11])
    end

    test "wraps a transport exception without raising" do
      stub_request(fn _url, _headers ->
        {:error, %RuntimeError{message: "connection refused"}}
      end)

      assert {:error,
              %{
                kind: :transport,
                retryable: true,
                message: "Open-Meteo air-quality request failed: connection refused"
              }} =
               OpenMeteo.fetch_air_quality(48.2, 16.3, ~D[2024-07-11], ~D[2024-07-11])
    end

    test "rejects malformed hourly timestamps" do
      stub_request(fn _url, _headers ->
        response(200, Jason.encode!(%{"hourly" => %{"time" => ["2024-07-11T00:00"]}}))
      end)

      assert {:error, "Open-Meteo weather returned non-Unix hourly timestamps"} =
               OpenMeteo.fetch_weather(48.2, 16.3, ~D[2024-07-11], ~D[2024-07-11])
    end
  end

  test "provider attribution is explicit" do
    attribution = OpenMeteo.attribution()

    assert OpenMeteo.provider() == "open_meteo"
    assert attribution =~ "Open-Meteo.com"
    assert attribution =~ "https://open-meteo.com/"
    assert attribution =~ "CAMS ENSEMBLE"
    assert attribution =~ "https://ads.atmosphere.copernicus.eu/"
  end
end
