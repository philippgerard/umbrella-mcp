defmodule Mcp.Environment.LocationOverride do
  @moduledoc """
  Applies a bounded manual location correction and schedules background
  re-aggregation for the affected local dates.

  Geocoding and enqueueing are injectable through `:mcp, :environment_geocode`
  and `:mcp, :environment_enqueue`. Weather is never fetched inline.
  """

  alias Mcp.Environment
  alias Mcp.Environment.OpenMeteo

  @max_manual_hours 24 * 366

  @doc "Resolve and pin the requested location interval."
  def set(params) when is_map(params) do
    with {:ok, query} <- query(params),
         {:ok, country_code} <- country_code(params),
         {:ok, interval} <- interval(params),
         {:ok, candidate} <- geocode(query, country_code),
         {:ok, place} <- persist_place(candidate),
         {:ok, hours} <-
           Environment.set_manual_location(
             place,
             interval.materialized_from,
             interval.materialized_to,
             reason: reason(params),
             anchor_at: interval.from,
             set_as_home: truthy?(get(params, :set_as_home))
           ),
         place <- Environment.get_place(place.id) do
      {refresh_queued, refresh_error} = enqueue(interval.refresh_from, interval.refresh_to)

      {:ok,
       compact(%{
         "place" => place_json(place),
         "range" => %{
           "from" => DateTime.to_iso8601(interval.materialized_from),
           "to" => DateTime.to_iso8601(interval.materialized_to),
           "to_exclusive" => true
         },
         "requested_range" => %{
           "from" => DateTime.to_iso8601(interval.from),
           "to" => DateTime.to_iso8601(interval.to),
           "to_exclusive" => true
         },
         "hours" => hours,
         "refresh_queued" => refresh_queued,
         "refresh_error" => refresh_error
       })}
    else
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def set(_params), do: {:error, "location.set parameters must be an object"}

  defp query(params) do
    case get(params, :location) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, "location must not be empty"}
          query -> {:ok, query}
        end

      _ ->
        {:error, "location is required"}
    end
  end

  defp country_code(params) do
    case get(params, :country_code) do
      value when value in [nil, ""] ->
        {:ok, nil}

      value when is_binary(value) ->
        code = value |> String.trim() |> String.upcase()

        if String.match?(code, ~r/^[A-Z]{2}$/),
          do: {:ok, code},
          else: {:error, "country_code must be a two-letter ISO country code"}

      _ ->
        {:error, "country_code must be a two-letter ISO country code"}
    end
  end

  defp geocode(query, country_code) do
    geocode = Application.get_env(:mcp, :environment_geocode, &OpenMeteo.geocode/2)

    case geocode.(query, country_code) do
      {:ok, [candidate | _]} when is_map(candidate) -> {:ok, candidate}
      {:ok, []} -> {:error, "No location matched #{inspect(query)}"}
      {:error, reason} -> {:error, "Location lookup failed: #{message(reason)}"}
      other -> {:error, "Location lookup returned an invalid response: #{inspect(other)}"}
    end
  rescue
    error -> {:error, "Location lookup failed: #{Exception.message(error)}"}
  end

  defp persist_place(candidate) do
    provider = field(candidate, :provider) || OpenMeteo.provider()
    provider_id = field(candidate, :provider_id)

    if is_nil(provider_id) do
      {:error, "The location provider did not return a stable place id"}
    else
      existing = Environment.find_place(provider, provider_id)

      attrs = %{
        canonical_label:
          field(candidate, :display_name) || field(candidate, :canonical_label) ||
            field(candidate, :name),
        country_code: field(candidate, :country_code),
        latitude: field(candidate, :latitude) || field(candidate, :lat),
        longitude: field(candidate, :longitude) || field(candidate, :lon),
        timezone: field(candidate, :timezone),
        provider: to_string(provider),
        provider_id: to_string(provider_id),
        # An ordinary correction must not silently clear an existing home flag.
        home: existing != nil and existing.home
      }

      Environment.upsert_place(attrs)
    end
  end

  defp interval(params) do
    timezone = Application.get_env(:mcp, :local_tz, "Etc/UTC")
    today = Environment.today_local()
    from_input = blank_to_nil(get(params, :from))
    to_input = blank_to_nil(get(params, :to))

    with {:ok, from, from_kind} <- parse_from(from_input, today, timezone),
         {:ok, to} <- parse_to(to_input, from, from_kind, timezone),
         :lt <- DateTime.compare(from, to),
         {:ok, materialized_from, materialized_to, hours} <- materialized_interval(from, to) do
      refresh_from = from |> DateTime.shift_zone!(timezone) |> DateTime.to_date()

      refresh_to =
        to
        |> DateTime.add(-1, :second)
        |> DateTime.shift_zone!(timezone)
        |> DateTime.to_date()

      {:ok,
       %{
         from: from,
         to: to,
         materialized_from: materialized_from,
         materialized_to: materialized_to,
         hours: hours,
         refresh_from: refresh_from,
         refresh_to: refresh_to
       }}
    else
      :eq -> {:error, "from must be before to"}
      :gt -> {:error, "from must be before to"}
      {:error, _} = error -> error
    end
  end

  defp materialized_interval(from, to) do
    first_hour = from |> DateTime.to_unix() |> floor_hour()
    end_hour = to |> DateTime.to_unix() |> ceil_hour()
    hours = div(end_hour - first_hour, 3_600)

    if hours <= @max_manual_hours do
      {:ok, DateTime.from_unix!(first_hour), DateTime.from_unix!(end_hour), hours}
    else
      {:error, "location interval is too large: maximum is 366 days"}
    end
  end

  defp parse_from(nil, today, timezone), do: local_midnight(today, timezone, :date)

  defp parse_from(value, _today, timezone) do
    case parse_bound(value, timezone) do
      {:ok, %Date{} = date} -> local_midnight(date, timezone, :date)
      {:ok, %DateTime{} = datetime} -> {:ok, datetime, :datetime}
      {:error, _} = error -> error
    end
  end

  defp parse_to(nil, from, :date, timezone) do
    from
    |> DateTime.shift_zone!(timezone)
    |> DateTime.to_date()
    |> Date.add(1)
    |> local_midnight(timezone)
  end

  defp parse_to(nil, from, :datetime, timezone) do
    from
    |> DateTime.shift_zone!(timezone)
    |> DateTime.to_date()
    |> Date.add(1)
    |> local_midnight(timezone)
  end

  defp parse_to(value, _from, _from_kind, timezone) do
    case parse_bound(value, timezone) do
      {:ok, %Date{} = date} -> date |> Date.add(1) |> local_midnight(timezone)
      {:ok, %DateTime{} = datetime} -> {:ok, datetime}
      {:error, _} = error -> error
    end
  end

  defp parse_bound(value, _timezone) when not is_binary(value),
    do: {:error, "from and to must be YYYY-MM-DD or ISO 8601 datetimes with an offset"}

  defp parse_bound(value, _timezone) do
    case Date.from_iso8601(value) do
      {:ok, date} ->
        {:ok, date}

      _ ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _offset} ->
            {:ok, datetime}

          _ ->
            {:error,
             "Invalid date/time #{inspect(value)} (expected YYYY-MM-DD or ISO 8601 with an offset)"}
        end
    end
  end

  defp local_midnight(date, timezone, kind \\ nil) do
    case DateTime.new(date, ~T[00:00:00], timezone) do
      {:ok, datetime} when is_nil(kind) ->
        {:ok, datetime}

      {:ok, datetime} ->
        {:ok, datetime, kind}

      {:ambiguous, first, _second} when is_nil(kind) ->
        {:ok, first}

      {:ambiguous, first, _second} ->
        {:ok, first, kind}

      {:gap, _before, after_gap} when is_nil(kind) ->
        {:ok, after_gap}

      {:gap, _before, after_gap} ->
        {:ok, after_gap, kind}

      {:error, reason} ->
        {:error, "Could not resolve local date in #{timezone}: #{inspect(reason)}"}
    end
  end

  defp enqueue(from, to) do
    args = %{
      "force" => true,
      "from" => Date.to_iso8601(from),
      "to" => Date.to_iso8601(to)
    }

    enqueue = Application.get_env(:mcp, :environment_enqueue, &default_enqueue/1)

    case enqueue.(args) do
      :ok -> {true, nil}
      {:ok, _job} -> {true, nil}
      {:error, reason} -> {false, message(reason)}
      other -> {false, "invalid enqueue response: #{inspect(other)}"}
    end
  rescue
    error -> {false, Exception.message(error)}
  end

  defp default_enqueue(args) do
    args
    |> Mcp.Environment.SyncWorker.new()
    |> Oban.insert()
  end

  defp reason(params) do
    case get(params, :reason) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> "manual location correction"
          reason -> String.slice(reason, 0, 500)
        end

      _ ->
        "manual location correction"
    end
  end

  defp floor_hour(epoch), do: Integer.floor_div(epoch, 3_600) * 3_600

  defp ceil_hour(epoch) do
    floor = floor_hour(epoch)
    if floor == epoch, do: epoch, else: floor + 3_600
  end

  defp truthy?(true), do: true
  defp truthy?(_), do: false

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp place_json(place) do
    compact(%{
      "id" => place.id,
      "label" => place.canonical_label,
      "country_code" => place.country_code,
      "latitude" => place.latitude,
      "longitude" => place.longitude,
      "timezone" => place.timezone,
      "home" => place.home,
      "provider" => place.provider,
      "provider_id" => place.provider_id
    })
  end

  defp compact(map), do: :maps.filter(fn _key, value -> value != nil end, map)

  defp message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, options} ->
      Enum.reduce(options, message, fn {key, value}, text ->
        String.replace(text, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.map_join("; ", fn {field, errors} -> "#{field} #{Enum.join(errors, ", ")}" end)
  end

  defp message(reason) when is_binary(reason), do: reason
  defp message(%{message: message}) when is_binary(message), do: message

  defp message(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp message(reason), do: inspect(reason)
end
