defmodule Mcp.Environment.OpenMeteo do
  @moduledoc """
  Small, API-key-free client for Open-Meteo's geocoding, weather, and air-quality
  APIs.

  All hourly requests explicitly use GMT and Unix timestamps. The returned row
  maps therefore carry unambiguous UTC epoch seconds in `:timestamp`, independent
  of the inferred place's local timezone. HTTP is injectable through
  `:mcp, :open_meteo_request` for hermetic tests. Transient transport, HTTP 408,
  HTTP 429, and 5xx failures retry with bounded backoff; sleeping is injectable
  through `:mcp, :open_meteo_sleep`.
  """

  @geocoding_url "https://geocoding-api.open-meteo.com/v1/search"
  @weather_url "https://api.open-meteo.com/v1/forecast"
  @air_quality_url "https://air-quality-api.open-meteo.com/v1/air-quality"

  @weather_fields ~w(
    temperature_2m
    apparent_temperature
    relative_humidity_2m
    precipitation
    cloud_cover
    is_day
    sunshine_duration
  )a

  @air_quality_fields ~w(
    european_aqi
    pm2_5
    pm10
    nitrogen_dioxide
    ozone
    alder_pollen
    birch_pollen
    grass_pollen
    mugwort_pollen
    olive_pollen
    ragweed_pollen
  )a

  @timeout 15_000
  @pool_timeout 5_000
  @default_geocoding_count 10
  @max_geocoding_count 100
  @default_max_attempts 3
  @max_attempts_ceiling 5
  @default_retry_base_delay_ms 250
  @default_retry_max_delay_ms 60_000

  @doc "Stable provider id stored with imported environmental records."
  def provider, do: "open_meteo"

  @doc "Human-readable attribution required for records and client responses."
  def attribution do
    "Weather data by Open-Meteo.com (https://open-meteo.com/, CC BY 4.0); air-quality and pollen data from CAMS ENSEMBLE via Open-Meteo.com (https://ads.atmosphere.copernicus.eu/)."
  end

  @doc "Resolve a place name to canonical Open-Meteo location candidates."
  def geocode(query, country_code \\ nil)

  def geocode(query, country_code), do: geocode(query, country_code, [])

  @doc """
  Resolve a place name with geocoding options.

  The `:count` option accepts an integer and is clamped to Open-Meteo's supported
  range of 1 to #{@max_geocoding_count}. It defaults to #{@default_geocoding_count}.
  """
  def geocode(query, country_code, opts) when is_binary(query) do
    query = String.trim(query)

    if query == "" do
      {:error, "Open-Meteo geocoding requires a non-empty query"}
    else
      with {:ok, count} <- geocoding_count(opts),
           params =
             %{
               "name" => query,
               "count" => Integer.to_string(count),
               "language" => "en",
               "format" => "json"
             }
             |> put_country_code(country_code),
           {:ok, json} <- get_json(:geocoding, @geocoding_url, params),
           {:ok, results} <- geocoding_results(json) do
        {:ok, Enum.flat_map(results, &canonical_place/1)}
      end
    end
  end

  def geocode(_query, _country_code, _opts),
    do: {:error, "Open-Meteo geocoding requires a string query"}

  @doc "Fetch hourly weather rows for the inclusive UTC date range."
  def fetch_weather(latitude, longitude, %Date{} = from, %Date{} = to) do
    with :ok <- validate_coordinates(latitude, longitude),
         :ok <- validate_range(from, to),
         {:ok, json} <-
           get_json(
             :weather,
             @weather_url,
             hourly_params(latitude, longitude, from, to, @weather_fields)
           ),
         {:ok, rows} <- hourly_rows(json, @weather_fields, :weather) do
      {:ok, rows}
    end
  end

  @doc "Fetch hourly air-quality and pollen rows for the inclusive UTC date range."
  def fetch_air_quality(latitude, longitude, %Date{} = from, %Date{} = to) do
    with :ok <- validate_coordinates(latitude, longitude),
         :ok <- validate_range(from, to),
         {:ok, json} <-
           get_json(
             :air_quality,
             @air_quality_url,
             hourly_params(latitude, longitude, from, to, @air_quality_fields)
           ),
         {:ok, rows} <- hourly_rows(json, @air_quality_fields, :air_quality) do
      {:ok, rows}
    end
  end

  defp hourly_params(latitude, longitude, from, to, fields) do
    %{
      "latitude" => to_string(latitude),
      "longitude" => to_string(longitude),
      "start_date" => Date.to_iso8601(from),
      "end_date" => Date.to_iso8601(to),
      "hourly" => Enum.map_join(fields, ",", &Atom.to_string/1),
      "timezone" => "GMT",
      "timeformat" => "unixtime"
    }
  end

  defp put_country_code(params, country_code) when is_binary(country_code) do
    case country_code |> String.trim() |> String.upcase() do
      "" -> params
      code -> Map.put(params, "countryCode", code)
    end
  end

  defp put_country_code(params, _country_code), do: params

  defp geocoding_count(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.keys(opts) -- [:count] do
        [] -> validate_geocoding_count(Keyword.get(opts, :count, @default_geocoding_count))
        unsupported -> unsupported_geocoding_options(unsupported)
      end
    else
      {:error, "Open-Meteo geocoding options must be a keyword list"}
    end
  end

  defp geocoding_count(_opts),
    do: {:error, "Open-Meteo geocoding options must be a keyword list"}

  defp validate_geocoding_count(count) when is_integer(count) do
    {:ok, count |> max(1) |> min(@max_geocoding_count)}
  end

  defp validate_geocoding_count(_count),
    do: {:error, "Open-Meteo geocoding count must be an integer"}

  defp unsupported_geocoding_options(options) do
    names = options |> Enum.uniq() |> Enum.map_join(", ", &inspect/1)
    {:error, "Open-Meteo geocoding received unsupported options: #{names}"}
  end

  defp geocoding_results(%{"results" => results}) when is_list(results), do: {:ok, results}
  defp geocoding_results(%{"results" => nil}), do: {:ok, []}

  defp geocoding_results(json) when is_map(json) and not is_map_key(json, "results"),
    do: {:ok, []}

  defp geocoding_results(_json),
    do: {:error, "Open-Meteo geocoding returned malformed results"}

  defp canonical_place(
         %{
           "name" => name,
           "latitude" => latitude,
           "longitude" => longitude
         } = place
       )
       when is_binary(name) and is_number(latitude) and is_number(longitude) do
    canonical = %{
      provider: provider(),
      provider_id: place["id"],
      name: name,
      display_name: display_name(place),
      latitude: latitude,
      longitude: longitude,
      elevation: numeric_or_nil(place["elevation"]),
      timezone: string_or_nil(place["timezone"]),
      country_code: string_or_nil(place["country_code"]),
      country: string_or_nil(place["country"]),
      admin1: string_or_nil(place["admin1"]),
      feature_code: string_or_nil(place["feature_code"]),
      population: numeric_or_nil(place["population"])
    }

    [canonical]
  end

  defp canonical_place(_place), do: []

  defp display_name(place) do
    [place["name"], place["admin1"], place["country"] || place["country_code"]]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp hourly_rows(%{"hourly" => %{"time" => times} = hourly}, fields, kind)
       when is_list(times) do
    if Enum.all?(times, &is_integer/1) do
      rows =
        times
        |> Enum.with_index()
        |> Enum.map(fn {timestamp, index} ->
          Enum.reduce(fields, %{timestamp: timestamp}, fn field, row ->
            Map.put(row, field, hourly_value(hourly[Atom.to_string(field)], index, field))
          end)
        end)

      {:ok, rows}
    else
      {:error, "Open-Meteo #{kind_label(kind)} returned non-Unix hourly timestamps"}
    end
  end

  defp hourly_rows(_json, _fields, kind),
    do: {:error, "Open-Meteo #{kind_label(kind)} returned malformed hourly data"}

  defp hourly_value(values, index, :is_day) when is_list(values) do
    case Enum.at(values, index) do
      1 -> true
      0 -> false
      true -> true
      false -> false
      _ -> nil
    end
  end

  defp hourly_value(values, index, _field) when is_list(values) do
    case Enum.at(values, index) do
      value when is_number(value) -> value
      _ -> nil
    end
  end

  defp hourly_value(_values, _index, _field), do: nil

  defp validate_coordinates(latitude, longitude)
       when is_number(latitude) and latitude >= -90 and latitude <= 90 and
              is_number(longitude) and longitude >= -180 and longitude <= 180,
       do: :ok

  defp validate_coordinates(_latitude, _longitude),
    do: {:error, "Open-Meteo coordinates are invalid"}

  defp validate_range(from, to) do
    if Date.compare(from, to) in [:lt, :eq],
      do: :ok,
      else: {:error, "Open-Meteo date range is inverted"}
  end

  defp get_json(kind, base_url, params) do
    url = base_url <> "?" <> URI.encode_query(params)
    do_get_json(kind, url, 1, max_attempts())
  end

  defp do_get_json(kind, url, attempt, max_attempts) do
    result =
      request_json(kind, url)

    case result do
      {:error, %{retryable: true} = error} when attempt < max_attempts ->
        error
        |> retry_delay_ms(attempt)
        |> sleep()

        do_get_json(kind, url, attempt + 1, max_attempts)

      result ->
        result
    end
  end

  defp request_json(kind, url) do
    case request(url, [{"accept", "application/json"}]) do
      {:ok, %Finch.Response{status: status, body: body}} when status in 200..299 ->
        decode_success(kind, body)

      {:ok, %Finch.Response{status: status, headers: headers, body: body}} ->
        request_error(
          :http,
          "Open-Meteo #{kind_label(kind)} request failed (HTTP #{status}): #{error_body(body)}",
          retryable: retryable_http_status?(status),
          status: status,
          retry_after: retry_after(headers)
        )

      {:error, reason} ->
        request_error(
          :transport,
          "Open-Meteo #{kind_label(kind)} request failed: #{transport_reason(reason)}",
          retryable: true
        )

      other ->
        request_error(
          :transport,
          "Open-Meteo #{kind_label(kind)} request returned an invalid transport response: #{inspect(other)}",
          retryable: true
        )
    end
  end

  defp decode_success(kind, body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => true} = error} ->
        request_error(
          :provider,
          "Open-Meteo #{kind_label(kind)} provider rejected request: #{provider_reason(error)}"
        )

      {:ok, json} ->
        {:ok, json}

      {:error, _reason} ->
        request_error(
          :decode,
          "Open-Meteo #{kind_label(kind)} returned malformed JSON"
        )
    end
  end

  defp decode_success(kind, _body),
    do: request_error(:decode, "Open-Meteo #{kind_label(kind)} returned malformed JSON")

  defp error_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = error} -> provider_reason(error)
      _ -> String.slice(body, 0, 200)
    end
  end

  defp error_body(body), do: body |> inspect() |> String.slice(0, 200)

  defp provider_reason(%{"reason" => reason}) when is_binary(reason), do: reason
  defp provider_reason(body), do: body |> Jason.encode!() |> String.slice(0, 200)

  defp request(url, headers) do
    fun = Application.get_env(:mcp, :open_meteo_request, &__MODULE__.default_request/2)
    fun.(url, headers)
  end

  defp max_attempts do
    :open_meteo_max_attempts
    |> configured_positive_integer(@default_max_attempts)
    |> min(@max_attempts_ceiling)
  end

  defp retry_delay_ms(error, attempt) do
    base =
      configured_positive_integer(:open_meteo_retry_base_delay_ms, @default_retry_base_delay_ms)

    ceiling =
      configured_positive_integer(:open_meteo_retry_max_delay_ms, @default_retry_max_delay_ms)

    exponential = base * Integer.pow(2, max(attempt - 1, 0))
    retry_after_ms = (error.retry_after || 0) * 1_000
    min(max(exponential, retry_after_ms), ceiling)
  end

  defp configured_positive_integer(key, default) do
    case Application.get_env(:mcp, key, default) do
      value when is_integer(value) and value > 0 -> value
      _ -> default
    end
  end

  defp sleep(delay_ms) do
    sleeper = Application.get_env(:mcp, :open_meteo_sleep, &Process.sleep/1)
    sleeper.(delay_ms)
  end

  defp retryable_http_status?(status),
    do: status in [408, 429] or status >= 500

  defp retry_after(headers) do
    headers
    |> header_value("retry-after")
    |> parse_retry_after()
  end

  defp header_value(headers, wanted) when is_list(headers) do
    Enum.find_value(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == wanted, do: value

      _ ->
        nil
    end)
  end

  defp header_value(_headers, _wanted), do: nil

  defp parse_retry_after(nil), do: nil

  defp parse_retry_after(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> seconds
      _ -> retry_after_http_date(value)
    end
  end

  defp retry_after_http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{year, month, day}, {hour, minute, second}} ->
        with {:ok, date} <- Date.new(year, month, day),
             {:ok, time} <- Time.new(hour, minute, second),
             {:ok, naive} <- NaiveDateTime.new(date, time) do
          deadline = DateTime.from_naive!(naive, "Etc/UTC")
          max(DateTime.diff(deadline, DateTime.utc_now(), :second), 0)
        else
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp request_error(kind, message, opts \\ []) do
    {:error,
     %{
       source: :open_meteo,
       kind: kind,
       message: message,
       retryable: Keyword.get(opts, :retryable, false),
       status: Keyword.get(opts, :status),
       retry_after: Keyword.get(opts, :retry_after)
     }}
  end

  @doc false
  def default_request(url, headers) do
    Finch.build(:get, url, headers)
    |> Finch.request(Mcp.Finch, receive_timeout: @timeout, pool_timeout: @pool_timeout)
  end

  defp transport_reason(%{__exception__: true} = exception), do: Exception.message(exception)
  defp transport_reason(reason) when is_binary(reason), do: reason
  defp transport_reason(reason), do: inspect(reason)

  defp numeric_or_nil(value) when is_number(value), do: value
  defp numeric_or_nil(_value), do: nil

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  defp kind_label(:geocoding), do: "geocoding"
  defp kind_label(:weather), do: "weather"
  defp kind_label(:air_quality), do: "air-quality"
end
