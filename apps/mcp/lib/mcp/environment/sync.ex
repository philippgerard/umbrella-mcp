defmodule Mcp.Environment.Sync do
  @moduledoc """
  Maintains the stored location timeline and its matching environmental history.

  `run/1` refreshes weather, air quality, pollen, and daily summaries exclusively
  from stored location hours. `reconcile_locations/1` independently updates the
  calendar-derived location forecast. A CalDAV failure therefore cannot change
  the Weather sync outcome, while existing location rows remain available.

  Both operations share one process-wide lock. Manual and live-observation rows
  keep their normal precedence over calendar, carry-forward, and home rows.
  """

  alias Mcp.Environment
  alias Mcp.Environment.Aggregator
  alias Mcp.Environment.CityNormalizer
  alias Mcp.Environment.Home
  alias Mcp.Environment.LocationResolver
  alias Mcp.Environment.OpenMeteo

  @history_days 90
  @hour 3_600

  @doc "Refresh stored environmental data from stored location hours."
  def run(opts \\ []), do: run(:weather, opts, System.monotonic_time(:millisecond))

  @doc false
  def retryable_error?(%{retryable: retryable}) when is_boolean(retryable), do: retryable

  def retryable_error?(error) when is_binary(error) do
    cond do
      reason = geocoding_provider_reason(error) ->
        retryable_provider_error?(reason)

      reason = home_provider_reason(error) ->
        retryable_provider_error?(reason)

      permanent_location_resolution_error?(error) ->
        false

      String.starts_with?(error, "CalDAV") ->
        retryable_caldav_error?(error)

      String.starts_with?(error, "Open-Meteo") ->
        retryable_provider_error?(error)

      String.contains?(String.downcase(error), [
        "provider rejected",
        "malformed",
        "invalid response",
        "coordinates are invalid",
        "date range is inverted",
        "could not be resolved",
        "references missing place"
      ]) ->
        false

      String.contains?(String.downcase(error), [
        "persistence",
        "cleanup",
        "lock could not be acquired"
      ]) ->
        true

      String.contains?(String.downcase(error), [
        "timeout",
        "timed out",
        "unavailable",
        "outage",
        "temporary"
      ]) ->
        true

      true ->
        false
    end
  end

  def retryable_error?(_error), do: false

  defp retryable_provider_error?(error) do
    status = provider_http_status(error)
    downcased = String.downcase(error)

    cond do
      is_integer(status) ->
        status in [408, 429] or status >= 500

      String.contains?(downcased, [
        "provider rejected",
        "malformed",
        "invalid response",
        "coordinates are invalid",
        "date range is inverted"
      ]) ->
        false

      String.contains?(downcased, [
        "request failed:",
        "connection refused",
        "connection closed",
        "timeout",
        "timed out",
        "unavailable",
        "outage",
        "temporary"
      ]) ->
        true

      true ->
        false
    end
  end

  defp retryable_caldav_error?(error) do
    reason = caldav_failure_reason(error)
    status = caldav_http_status(reason)
    downcased = String.downcase(reason)

    cond do
      is_integer(status) ->
        status in [408, 429] or status >= 500

      String.starts_with?(downcased, "caldav is not configured") or
          String.starts_with?(downcased, "caldav calendar parse failed") ->
        false

      downcased == "caldav calendar fetch timed out or exited" ->
        true

      downcased == "caldav calendar fetch exited" ->
        true

      Regex.match?(~r/^CalDAV (?:GET|REPORT|PROPFIND) \S+ failed:/u, reason) ->
        true

      true ->
        false
    end
  end

  @doc """
  Reduce an arbitrary failure reason to the privacy-safe sentence used in
  diagnostics.

  Raw reasons quote calendar content and provider responses — venue names, street
  addresses, request URLs — so anything persisted or rendered has to come through
  this allowlist rather than from `inspect/1` on the reason itself.
  """
  def summarize_error(reason), do: reason |> message() |> diagnostic_summary_line()

  @doc "Reconcile CalDAV evidence into the stored location forecast."
  def reconcile_locations(opts \\ []),
    do: run(:location, opts, System.monotonic_time(:millisecond))

  defp run(kind, opts, started_ms) do
    if enabled?(kind, opts) do
      lock_id = {{__MODULE__, :environment_sync}, self()}
      lock_trans = Keyword.get(opts, :lock_trans, &:global.trans/2)

      case lock_trans.(lock_id, fn -> do_run(kind, opts, started_ms) end) do
        :aborted ->
          now = DateTime.utc_now()
          reason = "#{sync_label(kind)} lock could not be acquired"
          errors = [reason]

          # A caller that opted out of status recording means it is not the
          # scheduled sync. A historical backfill chunk losing this lock to the
          # live forecast is the backfill's problem, and reporting it here would
          # mark the forecast as failed at the exact moment it is running fine.
          if Keyword.get(opts, :record_status, true) do
            record_sync(kind, now, errors, 0)
            record_failure(kind, now, errors, 0, started_ms)
          end

          {:error, reason}

        result ->
          result
      end
    else
      {:ok, disabled_result(kind)}
    end
  end

  defp do_run(:weather, opts, started_ms) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, {from, to, from_at, to_at, tz, today}} <- sync_window(:weather, now, opts),
         future_cleanup =
           cleanup_result(
             Environment.delete_environment_from(local_midnight(today, tz), today),
             "future environment cleanup"
           ),
         {:ok, home} <- ensure_home(opts),
         {:ok, location_result} <- preserve_and_extend(from_at, to_at, home, []),
         hour_cleanup =
           cleanup_result(
             Environment.delete_unassigned_environment_hours(from_at, to_at),
             "stale environment-hour cleanup"
           ),
         {:ok, observation_result} <- import_observations(from_at, to_at, opts),
         {:ok, aggregate_result} <-
           aggregate_days(
             from,
             to,
             from_at,
             to_at,
             tz,
             observation_result.stale_by_place,
             opts
           ),
         place_cleanup =
           cleanup_result(
             Environment.prune_unreferenced_calendar_geo_places(),
             "obsolete calendar-place cleanup"
           ) do
      errors =
        future_cleanup.errors ++
          location_result.errors ++
          hour_cleanup.errors ++
          observation_result.errors ++ aggregate_result.errors ++ place_cleanup.errors

      other_errors =
        future_cleanup.errors ++
          location_result.errors ++
          hour_cleanup.errors ++ aggregate_result.errors ++ place_cleanup.errors

      retryable? =
        observation_result.retryable? or Enum.any?(other_errors, &retryable_error?/1)

      row_count = observation_result.rows
      record_sync(:weather, now, errors, row_count)

      diagnostic_row_count =
        future_cleanup.rows + location_result.written_rows + hour_cleanup.rows +
          observation_result.rows + aggregate_result.rows + place_cleanup.rows

      record_failure(:weather, now, errors, diagnostic_row_count, started_ms)

      {:ok,
       %{
         status: if(errors == [], do: :ok, else: :partial),
         from: from,
         to: to,
         location_hours: location_result.covered_rows,
         location_hours_written: location_result.written_rows,
         environment_hours: row_count,
         days: aggregate_result.rows,
         discarded_future_environment_rows: future_cleanup.rows,
         discarded_environment_hours: hour_cleanup.rows,
         pruned_places: place_cleanup.rows,
         stale: observation_result.stale,
         retryable?: retryable?,
         errors: errors
       }}
    else
      {:empty, {from, to, tz, today}} ->
        future_cleanup =
          cleanup_result(
            Environment.delete_environment_from(local_midnight(today, tz), today),
            "future environment cleanup"
          )

        errors = future_cleanup.errors
        record_sync(:weather, now, errors, 0)
        record_failure(:weather, now, errors, future_cleanup.rows, started_ms)

        {:ok,
         %{
           status: if(errors == [], do: :ok, else: :partial),
           from: from,
           to: to,
           location_hours: 0,
           location_hours_written: 0,
           environment_hours: 0,
           days: 0,
           discarded_future_environment_rows: future_cleanup.rows,
           discarded_environment_hours: 0,
           pruned_places: 0,
           stale: [],
           retryable?: Enum.any?(errors, &retryable_error?/1),
           errors: errors
         }}

      {:error, reason} = error ->
        errors = [message(reason)]
        record_sync(:weather, now, errors, 0)
        record_failure(:weather, now, errors, 0, started_ms)
        error
    end
  rescue
    error ->
      reason = Exception.message(error)
      failed_at = DateTime.utc_now()
      record_sync(:weather, failed_at, [reason], nil)
      record_failure(:weather, failed_at, [reason], nil, started_ms)
      {:error, reason}
  end

  defp do_run(:location, opts, started_ms) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    # A caller reconciling a historical window is not the scheduled forecast and
    # must not overwrite its bookkeeping: doing so would report an old window's
    # outcome as the current forecast's, hiding a live failure or inventing one.
    record? = Keyword.get(opts, :record_status, true)

    with {:ok, {from, to, from_at, to_at, _tz, _today}} <- sync_window(:location, now, opts),
         {:ok, home} <- ensure_home(opts),
         {:ok, location_result} <-
           reconcile_calendar_locations(from_at, to_at, home, opts) do
      errors = location_result.errors
      retryable? = Enum.any?(errors, &retryable_error?/1)

      if record? do
        record_sync(:location, now, errors, location_result.written_rows)
        record_failure(:location, now, errors, location_result.written_rows, started_ms)
      end

      {:ok,
       %{
         status: if(errors == [], do: :ok, else: :partial),
         from: from,
         to: to,
         location_hours: location_result.covered_rows,
         location_hours_written: location_result.written_rows,
         retryable?: retryable?,
         errors: errors
       }}
    else
      {:error, reason} = error ->
        errors = [message(reason)]

        if record? do
          record_sync(:location, now, errors, 0)
          record_failure(:location, now, errors, 0, started_ms)
        end

        error
    end
  rescue
    error ->
      reason = Exception.message(error)
      failed_at = DateTime.utc_now()

      if Keyword.get(opts, :record_status, true) do
        record_sync(:location, failed_at, [reason], nil)
        record_failure(:location, failed_at, [reason], nil, started_ms)
      end

      {:error, reason}
  end

  defp sync_window(kind, now, opts) do
    tz = Keyword.get(opts, :timezone, Application.get_env(:mcp, :local_tz, "Etc/UTC"))
    today = now |> DateTime.shift_zone!(tz) |> DateTime.to_date()

    from =
      Keyword.get_lazy(opts, :from, fn ->
        Date.add(today, -Application.get_env(:mcp, :environment_reconcile_days_back, 7))
      end)

    requested_to =
      Keyword.get_lazy(opts, :to, fn ->
        default_window_end(kind, today)
      end)

    to = window_end(kind, requested_to, today)

    case valid_range(from, to) do
      :ok ->
        {from_at, to_at} = utc_window(from, to, tz)
        {:ok, {from, to, from_at, to_at, tz, today}}

      {:error, _reason} when kind == :weather ->
        {:empty, {from, to, tz, today}}

      {:error, _reason} = error ->
        error
    end
  end

  defp default_window_end(:weather, today), do: Date.add(today, -1)

  defp default_window_end(:location, today) do
    Date.add(today, Application.get_env(:mcp, :environment_reconcile_days_forward, 4))
  end

  defp window_end(:weather, requested_to, today) do
    yesterday = Date.add(today, -1)
    if Date.compare(requested_to, yesterday) == :gt, do: yesterday, else: requested_to
  end

  defp window_end(:location, requested_to, _today), do: requested_to

  defp enabled?(kind, opts) do
    Keyword.get(opts, :force, false) or
      (Application.get_env(:mcp, :environment_sync_enabled, false) and configured?(kind))
  end

  defp configured?(:weather), do: Home.configured?()

  defp configured?(:location) do
    configured?(:weather) and
      present?(Application.get_env(:mcp, :caldav_base_url)) and
      present?(Application.get_env(:mcp, :caldav_username)) and
      present?(Application.get_env(:mcp, :caldav_password))
  end

  defp valid_range(%Date{} = from, %Date{} = to) do
    if Date.compare(from, to) in [:lt, :eq], do: :ok, else: {:error, "from must be <= to"}
  end

  defp valid_range(_, _), do: {:error, "environment sync requires Date bounds"}

  defp ensure_home(opts), do: Home.ensure(Keyword.take(opts, [:geocode]))

  defp reconcile_calendar_locations(from_at, to_at, home, opts) do
    calendar = Keyword.get(opts, :calendar, &Mcp.Caldav.get_events_detailed/1)
    history_at = DateTime.add(from_at, -@history_days * 86_400, :second)

    case calendar.(%{start: history_at, end: to_at}) do
      {:ok, %{complete?: true, events: events}} ->
        replace_from_events(events, history_at, from_at, to_at, home, opts)

      {:ok, %{complete?: false} = result} ->
        errors = calendar_errors(result)
        preserve_and_extend(from_at, to_at, home, errors)

      {:error, reason} ->
        preserve_and_extend(from_at, to_at, home, [
          "CalDAV calendar request failed: #{message(reason)}"
        ])

      other ->
        preserve_and_extend(from_at, to_at, home, ["invalid CalDAV response: #{inspect(other)}"])
    end
  end

  defp replace_from_events(events, history_at, from_at, to_at, home, opts) do
    geocode = Keyword.get(opts, :geocode, &OpenMeteo.geocode/2)
    normalize_city = Keyword.get(opts, :normalize_city, &CityNormalizer.normalize/1)

    geocode_geo =
      Keyword.get_lazy(opts, :geocode_geo, fn ->
        if Keyword.has_key?(opts, :geocode) do
          geocode
        else
          fn query, country_code -> OpenMeteo.geocode(query, country_code, count: 100) end
        end
      end)

    travel_calendars = Application.get_env(:mcp, :environment_travel_calendars, [])

    case resolve_anchors(
           events,
           from_at,
           to_at,
           geocode,
           geocode_geo,
           normalize_city,
           travel_calendars,
           home
         ) do
      {:ok, resolved} ->
        with {:ok, anchors} <- persist_anchors(resolved),
             rows <- materialize(anchors, history_at, from_at, to_at, home),
             {:ok, stored} <-
               Environment.replace_automatic_location_hours(from_at, to_at, rows) do
          {:ok,
           %{
             covered_rows: length(stored),
             written_rows: Enum.count(stored, &automatic_location_row?/1),
             errors: []
           }}
        else
          {:error, reason} ->
            preserve_and_extend(from_at, to_at, home, [
              "calendar location reconciliation failed: #{message(reason)}"
            ])
        end

      {:error, reason} ->
        preserve_and_extend(from_at, to_at, home, [reason])
    end
  end

  # A calendar can contain many recurring copies of the same travel event. Cache
  # identical geocoder lookups within one reconciliation without retaining any
  # cross-run state or place query history.
  defp resolve_anchors(
         events,
         from_at,
         to_at,
         geocode,
         geocode_geo,
         normalize_city,
         travel_calendars,
         home_place
       ) do
    cache_key = {__MODULE__, :geocode_cache, make_ref()}
    normalization_cache_key = {__MODULE__, :normalization_cache, make_ref()}

    cached = fn mode, geocoder ->
      fn query, country_code ->
        cache = Process.get(cache_key, %{})
        key = {mode, query, country_code}

        case Map.fetch(cache, key) do
          {:ok, result} ->
            result

          :error ->
            result = geocoder.(query, country_code)
            Process.put(cache_key, Map.put(cache, key, result))
            result
        end
      end
    end

    cached_geocode = cached.(:standard, geocode)
    cached_geocode_geo = cached.(:geo, geocode_geo)

    cached_normalize_city = fn input ->
      cache = Process.get(normalization_cache_key, %{})
      key = {Map.get(input, :candidate), Map.get(input, :kind)}

      case Map.fetch(cache, key) do
        {:ok, result} ->
          result

        :error ->
          result = normalize_city.(input)
          Process.put(normalization_cache_key, Map.put(cache, key, result))
          result
      end
    end

    try do
      LocationResolver.resolve_window_strict(events, from_at, to_at,
        geocode: cached_geocode,
        geocode_geo: cached_geocode_geo,
        normalize_city: cached_normalize_city,
        travel_calendars: travel_calendars,
        home_place: home_place
      )
    after
      Process.delete(cache_key)
      Process.delete(normalization_cache_key)
    end
  end

  defp persist_anchors(anchors) do
    Enum.reduce_while(anchors, {:ok, []}, fn anchor, {:ok, stored} ->
      case Environment.upsert_place(normalize_place(anchor.place)) do
        {:ok, place} -> {:cont, {:ok, [Map.put(anchor, :place_id, place.id) | stored]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, stored} -> {:ok, Enum.reverse(stored)}
      error -> error
    end
  end

  defp materialize(anchors, history_at, from_at, to_at, home) do
    history_epoch = DateTime.to_unix(history_at)
    from_epoch = DateTime.to_unix(from_at)
    to_epoch = DateTime.to_unix(to_at)

    seed = continuity_seed(from_at, history_epoch, home)

    prepared =
      anchors
      |> Enum.map(&prepare_anchor(&1, from_epoch))
      |> Enum.filter(&(&1.first_hour < to_epoch))
      |> Enum.sort_by(& &1.first_hour)

    {rows, _active, _remaining} =
      Enum.reduce(hour_range(from_epoch, to_epoch), {[], seed, prepared}, fn hour,
                                                                             {rows, active,
                                                                              remaining} ->
        {active, remaining} = advance_anchors(hour, active, remaining)
        row = location_attrs(hour, active)
        {[row | rows], active, remaining}
      end)

    Enum.reverse(rows)
  end

  # An old automatic anchor outside the evidence lookback can legitimately
  # describe a long trip. A row whose anchor falls inside the authoritative
  # lookback is deliberately not reused: if its calendar event was deleted, the
  # complete re-read should remove it.
  defp continuity_seed(from_at, history_epoch, home) do
    case Environment.latest_automatic_location_hour_before(from_at) do
      row when not is_nil(row) ->
        anchor_at = row.anchor_at

        if is_integer(anchor_at) and anchor_at < history_epoch do
          %{
            place_id: row.place_id,
            first_hour: row.hour_at,
            anchor_at: anchor_at,
            confidence: row.confidence || "medium",
            reason: row.reason || "carried from earlier calendar evidence",
            evidence_uid: row.evidence_uid,
            evidence_href: row.evidence_href,
            evidence_etag: row.evidence_etag,
            kind: :calendar
          }
        else
          home_seed(home)
        end

      _ ->
        home_seed(home)
    end
  end

  defp home_seed(home) do
    %{
      place_id: home.id,
      first_hour: -9_223_372_036_854_775_808,
      anchor_at: nil,
      confidence: "high",
      reason: "configured home location",
      kind: :home
    }
  end

  defp prepare_anchor(anchor, grid_origin_epoch) do
    effective = DateTime.to_unix(anchor.effective_at)

    anchor
    |> Map.put(:anchor_at, effective)
    |> Map.put(
      :first_hour,
      LocationResolver.activation_epoch(anchor.effective_at, grid_origin_epoch)
    )
    |> Map.put(:confidence, confidence(anchor.confidence))
    |> Map.put(:kind, :calendar)
  end

  defp advance_anchors(hour, _active, [next | rest]) when next.first_hour <= hour,
    do: advance_anchors(hour, next, rest)

  defp advance_anchors(_hour, active, remaining), do: {active, remaining}

  defp location_attrs(hour, active) do
    source =
      cond do
        active.kind == :home -> "home"
        active.first_hour == hour -> "calendar"
        true -> "carry_forward"
      end

    %{
      hour_at: hour,
      place_id: active.place_id,
      source: source,
      confidence: active.confidence,
      reason: active.reason,
      evidence_uid: Map.get(active, :evidence_uid),
      evidence_href: Map.get(active, :evidence_href),
      evidence_etag: Map.get(active, :evidence_etag),
      anchor_at: active.anchor_at,
      manual: false
    }
  end

  defp preserve_and_extend(from_at, to_at, home, errors) do
    existing = Environment.list_location_hours(from_at, to_at)
    by_hour = Map.new(existing, &{&1.hour_at, &1})
    start_epoch = DateTime.to_unix(from_at)
    end_epoch = DateTime.to_unix(to_at)
    previous = Environment.latest_automatic_location_hour_before(from_at)

    {rows, _previous, write_result} =
      Enum.reduce(
        hour_range(start_epoch, end_epoch),
        {[], previous, %{failures: 0, first_error: nil, rows: 0}},
        fn hour, {rows, last_automatic, write_result} ->
          case by_hour[hour] do
            nil ->
              active = last_automatic || home
              home? = is_nil(last_automatic)

              attrs = %{
                hour_at: hour,
                place_id: active_place_id(active),
                source: if(home?, do: "home", else: "carry_forward"),
                confidence: if(home?, do: "high", else: active.confidence || "medium"),
                reason:
                  if(home?,
                    do: "configured home location",
                    else: active.reason || "retained last known location"
                  ),
                evidence_uid: Map.get(active, :evidence_uid),
                evidence_href: Map.get(active, :evidence_href),
                evidence_etag: Map.get(active, :evidence_etag),
                anchor_at: Map.get(active, :anchor_at),
                manual: false
              }

              case Environment.upsert_location_hour(attrs) do
                {:ok, stored} ->
                  automatic? = automatic_location_row?(stored)

                  write_result =
                    if automatic?,
                      do: %{write_result | rows: write_result.rows + 1},
                      else: write_result

                  {[stored | rows], if(automatic?, do: stored, else: last_automatic),
                   write_result}

                {:error, reason} ->
                  failure =
                    "#{DateTime.from_unix!(hour) |> DateTime.to_iso8601()}: #{message(reason)}"

                  {rows, last_automatic, note_failure(write_result, failure)}
              end

            %{manual: true} = stored ->
              {[stored | rows], last_automatic, write_result}

            stored ->
              {[stored | rows], stored, write_result}
          end
        end
      )

    {:ok,
     %{
       covered_rows: length(rows),
       written_rows: write_result.rows,
       errors: errors ++ failure_errors(write_result, "location-hour persistence")
     }}
  end

  defp automatic_location_row?(row) do
    Map.get(row, :source) in ["calendar", "carry_forward", "home"]
  end

  defp active_place_id(active), do: Map.get(active, :id) || Map.fetch!(active, :place_id)

  defp import_observations(from_at, to_at, opts) do
    location_hours = Environment.list_location_hours(from_at, to_at)
    provider = OpenMeteo.provider()
    fetch_weather = Keyword.get(opts, :fetch_weather, &OpenMeteo.fetch_weather/4)
    fetch_air = Keyword.get(opts, :fetch_air_quality, &OpenMeteo.fetch_air_quality/4)

    result =
      location_hours
      |> Enum.group_by(& &1.place_id)
      |> Enum.reduce(
        %{rows: 0, errors: [], stale: [], stale_by_place: %{}, retryable?: false},
        fn
          {place_id, assignments}, acc ->
            place = Environment.get_place(place_id)

            if place do
              allowed_hours = MapSet.new(assignments, & &1.hour_at)

              existing_by_hour =
                place_id
                |> Environment.list_environment_hours(from_at, to_at)
                |> Enum.filter(&(&1.provider == provider))
                |> Map.new(&{&1.observed_at, &1})

              missing_weather =
                missing_provider_hours(allowed_hours, existing_by_hour, :raw_weather)

              missing_air = missing_provider_hours(allowed_hours, existing_by_hour, :raw_air)

              weather = fetch_missing(fetch_weather, place, missing_weather)
              air = fetch_missing(fetch_air, place, missing_air)

              {rows, errors, stale, retryable?} =
                persist_observations(
                  place_id,
                  provider,
                  missing_weather,
                  missing_air,
                  weather,
                  air
                )

              %{
                rows: acc.rows + rows,
                errors: acc.errors ++ errors,
                stale: Enum.uniq(acc.stale ++ stale),
                stale_by_place: put_stale(acc.stale_by_place, place_id, stale),
                retryable?: acc.retryable? or retryable?
              }
            else
              stale = ["weather_stale", "air_quality_stale", "pollen_stale"]

              %{
                acc
                | errors: acc.errors ++ ["location references missing place #{place_id}"],
                  stale: Enum.uniq(acc.stale ++ stale),
                  stale_by_place: put_stale(acc.stale_by_place, place_id, stale)
              }
            end
        end
      )

    {:ok, result}
  end

  defp missing_provider_hours(allowed_hours, existing_by_hour, raw_field) do
    Enum.reject(allowed_hours, fn hour ->
      case Map.get(existing_by_hour, hour) do
        nil -> false
        existing -> is_map(Map.get(existing, raw_field))
      end
    end)
    |> MapSet.new()
  end

  defp fetch_missing(fetch, place, missing) do
    if MapSet.size(missing) == 0 do
      :complete
    else
      dates = Enum.map(missing, &(&1 |> DateTime.from_unix!() |> DateTime.to_date()))
      first_date = Enum.min_by(dates, &Date.to_gregorian_days/1)
      last_date = Enum.max_by(dates, &Date.to_gregorian_days/1)

      fetch.(place.latitude, place.longitude, first_date, last_date)
    end
  end

  defp persist_observations(
         place_id,
         provider,
         missing_weather,
         missing_air,
         weather_result,
         air_result
       ) do
    {weather, weather_errors, weather_stale, weather_retryable?} =
      provider_rows(weather_result, "weather", ["weather_stale"])

    {air, air_errors, air_stale, air_retryable?} =
      provider_rows(air_result, "air quality", ["air_quality_stale", "pollen_stale"])

    weather_by_hour = requested_provider_rows(weather, missing_weather)
    air_by_hour = requested_provider_rows(air, missing_air)

    {weather_errors, weather_stale, weather_incomplete?} =
      ensure_coverage(
        weather_by_hour,
        missing_weather,
        "weather",
        ["weather_stale"],
        weather_errors,
        weather_stale
      )

    {air_errors, air_stale, air_incomplete?} =
      ensure_coverage(
        air_by_hour,
        missing_air,
        "air quality",
        ["air_quality_stale", "pollen_stale"],
        air_errors,
        air_stale
      )

    timestamps =
      Map.keys(weather_by_hour)
      |> Kernel.++(Map.keys(air_by_hour))
      |> Enum.uniq()

    fetched_at = System.system_time(:millisecond)

    write_result =
      Enum.reduce(
        timestamps,
        %{rows: 0, failures: 0, first_error: nil, stale: []},
        fn timestamp, acc ->
          weather_row = weather_by_hour[timestamp]
          air_row = air_by_hour[timestamp]

          attrs =
            %{
              place_id: place_id,
              observed_at: timestamp,
              provider: provider,
              fetched_at: fetched_at
            }
            |> merge_provider_row(weather_row)
            |> merge_provider_row(air_row)
            |> maybe_put_raw(:raw_weather, weather_row)
            |> maybe_put_raw(:raw_air, air_row)

          case Environment.upsert_environment_hour(attrs) do
            {:ok, _row} ->
              %{acc | rows: acc.rows + 1}

            {:error, reason} ->
              first_error =
                acc.first_error ||
                  "place #{place_id} at #{DateTime.from_unix!(timestamp) |> DateTime.to_iso8601()}: #{message(reason)}"

              %{
                acc
                | failures: acc.failures + 1,
                  first_error: first_error,
                  stale: Enum.uniq(acc.stale ++ row_stale(weather_row, air_row))
              }
          end
        end
      )

    write_errors =
      if write_result.failures == 0 do
        []
      else
        [
          "environment observation persistence failed for #{write_result.failures} hour(s); first failure: #{write_result.first_error}"
        ]
      end

    {
      write_result.rows,
      weather_errors ++ air_errors ++ write_errors,
      Enum.uniq(weather_stale ++ air_stale ++ write_result.stale),
      weather_retryable? or air_retryable? or weather_incomplete? or air_incomplete? or
        write_result.failures > 0
    }
  end

  defp requested_provider_rows(rows, missing) do
    rows
    |> Map.new(&{&1.timestamp, &1})
    |> Map.take(MapSet.to_list(missing))
  end

  defp provider_rows(:complete, _label, _stale), do: {[], [], [], false}

  defp provider_rows({:ok, rows}, label, stale) when is_list(rows) do
    {valid, invalid} = Enum.split_with(rows, &valid_provider_row?/1)

    if invalid == [] do
      {valid, [], [], false}
    else
      {valid, ["Open-Meteo #{label}: #{length(invalid)} malformed hourly row(s)"], stale, false}
    end
  end

  defp provider_rows({:error, reason}, label, stale),
    do: {[], ["Open-Meteo #{label}: #{message(reason)}"], stale, retryable_error?(reason)}

  defp provider_rows(other, label, stale),
    do: {[], ["Open-Meteo #{label}: invalid response #{inspect(other)}"], stale, false}

  defp valid_provider_row?(%{timestamp: timestamp})
       when is_integer(timestamp) and rem(timestamp, @hour) == 0,
       do: true

  defp valid_provider_row?(_row), do: false

  defp ensure_coverage(_rows, _allowed_hours, _label, _markers, errors, stale)
       when stale != [],
       do: {errors, stale, false}

  defp ensure_coverage(rows, allowed_hours, label, markers, errors, stale) do
    available = rows |> Map.keys() |> MapSet.new()
    missing_count = allowed_hours |> MapSet.difference(available) |> MapSet.size()

    if missing_count == 0 do
      {errors, stale, false}
    else
      {
        errors ++
          [
            "Open-Meteo #{label}: incomplete hourly response (missing #{missing_count} of #{MapSet.size(allowed_hours)} assigned hour(s))"
          ],
        markers,
        true
      }
    end
  end

  defp row_stale(weather_row, air_row) do
    []
    |> maybe_stale(weather_row != nil, "weather_stale")
    |> maybe_stale(air_row != nil, "air_quality_stale")
    |> maybe_stale(air_row != nil, "pollen_stale")
  end

  defp maybe_stale(markers, true, marker), do: [marker | markers]
  defp maybe_stale(markers, false, _marker), do: markers

  defp put_stale(stale_by_place, _place_id, []), do: stale_by_place

  defp put_stale(stale_by_place, place_id, stale) do
    Map.update(stale_by_place, place_id, Enum.uniq(stale), fn existing ->
      Enum.uniq(existing ++ stale)
    end)
  end

  defp merge_provider_row(attrs, nil), do: attrs
  defp merge_provider_row(attrs, row), do: Map.merge(attrs, Map.delete(row, :timestamp))

  defp maybe_put_raw(attrs, _key, nil), do: attrs
  defp maybe_put_raw(attrs, key, row), do: Map.put(attrs, key, Map.delete(row, :timestamp))

  defp aggregate_days(from, to, from_at, to_at, tz, stale_by_place, opts) do
    location_hours = Environment.list_location_hours(from_at, to_at)
    places = Environment.list_places()
    upsert_day = Keyword.get(opts, :upsert_day, &Environment.upsert_environment_day/1)

    environment_hours =
      location_hours
      |> Enum.map(& &1.place_id)
      |> Enum.uniq()
      |> Enum.flat_map(&Environment.list_environment_hours(&1, from_at, to_at))

    result =
      Enum.reduce(
        Date.range(from, to),
        %{rows: 0, failures: 0, first_error: nil},
        fn date, result ->
          case Aggregator.build(date, location_hours, environment_hours, places,
                 timezone: tz,
                 stale_by_place: stale_by_place
               ) do
            {:ok, attrs} ->
              case upsert_day.(attrs) do
                {:ok, _day} ->
                  %{result | rows: result.rows + 1}

                {:error, reason} ->
                  note_failure(result, "#{date}: #{message(reason)}")
              end

            :empty ->
              note_failure(result, "#{date}: no location hours were available")
          end
        end
      )

    {:ok,
     %{
       rows: result.rows,
       errors: failure_errors(result, "environment-day persistence")
     }}
  end

  defp note_failure(result, error) do
    %{
      result
      | failures: result.failures + 1,
        first_error: result.first_error || error
    }
  end

  defp failure_errors(%{failures: 0}, _label), do: []

  defp failure_errors(result, label) do
    ["#{label} failed for #{result.failures} row(s); first failure: #{result.first_error}"]
  end

  defp record_sync(kind, now, errors, row_count) do
    now_ms = DateTime.to_unix(now, :millisecond)

    attrs = %{
      last_run_at: now_ms,
      last_error:
        if(errors == [],
          do: nil,
          else:
            errors
            |> Enum.map(&diagnostic_summary_line/1)
            |> Enum.join("; ")
            |> String.slice(0, 2_000)
        ),
      last_row_count: row_count
    }

    attrs = if errors == [], do: Map.put(attrs, :last_success_at, now_ms), else: attrs
    _ = Environment.record_sync_state(sync_state_name(kind), attrs)
    :ok
  rescue
    _ -> :ok
  end

  defp record_failure(_kind, _now, [], _row_count, _started_ms), do: :ok

  defp record_failure(kind, now, errors, row_count, started_ms) do
    rows_written? = is_integer(row_count) and row_count > 0

    persist_failure(%{
      mcp: "environment",
      source_id: source_id(kind),
      resource: failure_resource(kind),
      outcome: if(rows_written?, do: "partial", else: "failed"),
      summary:
        if(rows_written?,
          do: "#{sync_title(kind)} completed with #{length(errors)} error(s)",
          else: "#{sync_title(kind)} failed with #{length(errors)} error(s)"
        ),
      errors: Enum.map(errors, &diagnostic_error/1),
      row_count: row_count,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: DateTime.to_unix(now, :millisecond)
    })
  rescue
    _ -> :ok
  end

  defp disabled_result(:weather),
    do: %{
      status: :disabled,
      location_hours: 0,
      location_hours_written: 0,
      environment_hours: 0,
      days: 0
    }

  defp disabled_result(:location),
    do: %{status: :disabled, location_hours: 0, location_hours_written: 0, retryable?: false}

  defp sync_state_name(:weather), do: "weather"
  defp sync_state_name(:location), do: "location"

  defp source_id(:weather), do: "weather"
  defp source_id(:location), do: "location-forecast"

  defp failure_resource(:weather), do: "weather_refresh"
  defp failure_resource(:location), do: "calendar_reconciliation"

  defp sync_label(:weather), do: "weather sync"
  defp sync_label(:location), do: "location sync"

  defp sync_title(:weather), do: "Weather sync"
  defp sync_title(:location), do: "Location forecast sync"

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp diagnostic_error(error) do
    message = diagnostic_message(error)

    %{
      phase: diagnostic_phase(error),
      kind: diagnostic_kind(error),
      message: message,
      http_status: diagnostic_http_status(error),
      retryable: retryable_error?(error)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp diagnostic_phase(error) do
    cond do
      String.starts_with?(error, "CalDAV") -> "calendar"
      String.starts_with?(error, "Open-Meteo") -> "provider_fetch"
      String.contains?(error, "persistence") -> "persistence"
      String.contains?(error, "cleanup") -> "cleanup"
      location_resolution_error?(error) -> "location_resolution"
      true -> "sync"
    end
  end

  defp diagnostic_kind(error) do
    cond do
      String.contains?(error, "incomplete") ->
        "incomplete_response"

      String.contains?(String.downcase(error), "timeout") ->
        "timeout"

      String.contains?(error, "unavailable") or String.contains?(error, "outage") ->
        "upstream_unavailable"

      String.contains?(error, "invalid") or String.contains?(error, "malformed") ->
        "invalid_response"

      location_resolution_error?(error) ->
        "unresolved_location"

      String.contains?(error, "failed") ->
        "operation_failed"

      true ->
        "sync_error"
    end
  end

  defp diagnostic_message(error) do
    error
    |> base_diagnostic_message()
    |> append_event_reference(error)
  end

  # `LocationResolver` reports why one calendar event could not become a location
  # anchor, and a single such event aborts the whole reconciliation. Its raw
  # errors quote calendar content (venue names, street addresses), so only these
  # fixed sentences may reach the diagnostics store. Without them every one of
  # these failures collapsed into the generic catch-all below, which named
  # neither the phase nor the cause.
  @location_resolution_messages [
    {"geocoding result is not a populated place",
     "A calendar route destination could not be reduced to a city"},
    {"no airport geocoding match for", "No airport matched a calendar route destination code"},
    {"no geocoding match for", "A calendar travel destination had no geocoding match"},
    {"ambiguous geocoding matches",
     "A calendar travel destination matched several equally near places"},
    {"geocoding matches are too far",
     "A calendar travel destination matched only places far from the event coordinates"},
    {"calendar coordinates and geocoded address do not agree",
     "Calendar coordinates and the geocoded address do not agree"},
    {"geocoder returned an invalid response",
     "The geocoder returned an invalid response for a calendar travel destination"},
    {"geocoder returned invalid places",
     "The geocoder returned invalid places for a calendar travel destination"},
    {"geocoding failed for", "Geocoding failed for a calendar travel destination"},
    {"cannot be safely reduced",
     "A calendar location could not be safely reduced to a place name"},
    {"requires a country code",
     "A calendar address needs a country code or a matching home town"},
    {"travel destination is missing", "A calendar travel event carries no usable destination"},
    {"strong travel evidence has an invalid time",
     "A calendar travel event carries an invalid time"},
    {"conflicting calendar locations have equal confidence at the same time",
     "Calendar travel evidence conflicts at the same time"},
    {"calendar location resolution requires a valid materialization window",
     "Calendar location resolution received an invalid materialization window"}
  ]

  @permanent_location_resolution_fragments [
    "geocoding result is not a populated place",
    "no airport geocoding match for",
    "no geocoding match for",
    "ambiguous geocoding matches",
    "geocoding matches are too far",
    "postcode and locality do not agree",
    "calendar coordinates and geocoded address do not agree",
    "geocoder returned an invalid response",
    "geocoder returned invalid places",
    "geocoder returned an invalid place",
    "cannot be safely reduced",
    "requires a country code",
    "travel destination is missing",
    "strong travel evidence has an invalid time",
    "conflicting calendar locations have equal confidence at the same time",
    "calendar location resolution requires a valid materialization window"
  ]

  @geocoding_provider_error ~r/^geocoding failed for "(?:\\.|[^"])*": (.*?)(?: \((?:calendar event [0-9a-f]{6,64}|unidentified calendar event)\))?$/us

  # The resolver already fingerprints the offending event as a one-way hash, so
  # re-attaching it stays within the allowlist while making a repeatedly failing
  # event distinguishable from a different one failing each run.
  @event_reference ~r/\((calendar event [0-9a-f]{6,64}|unidentified calendar event)\)/

  defp location_resolution_message(error) do
    if geocoding_provider_reason(error) do
      "Geocoding failed for a calendar travel destination"
    else
      Enum.find_value(@location_resolution_messages, fn {fragment, message} ->
        if String.contains?(error, fragment), do: message
      end)
    end
  end

  defp location_resolution_error?(error), do: location_resolution_message(error) != nil

  defp permanent_location_resolution_error?(error) do
    Enum.any?(@permanent_location_resolution_fragments, &String.contains?(error, &1))
  end

  defp geocoding_provider_reason(error) do
    case Regex.run(@geocoding_provider_error, error, capture: :all_but_first) do
      [reason] -> reason
      _ -> nil
    end
  end

  defp home_provider_reason("home location could not be resolved: " <> reason) do
    if String.starts_with?(reason, "Open-Meteo"), do: reason
  end

  defp home_provider_reason(_error), do: nil

  defp append_event_reference(message, error) do
    case Regex.run(@event_reference, error, capture: :all_but_first) do
      [reference] -> "#{message} (#{reference})"
      _ -> message
    end
  end

  defp base_diagnostic_message(error) do
    cond do
      String.contains?(error, "home location could not") ->
        "Configured home location could not be resolved or stored"

      String.contains?(error, "calendar location reconciliation failed") ->
        "Calendar location reconciliation failed"

      String.contains?(error, "location references missing place") ->
        "A location hour referenced a missing place"

      String.contains?(error, "invalid CalDAV response") ->
        "CalDAV returned an invalid response"

      String.starts_with?(error, "CalDAV ") ->
        "CalDAV calendar request failed"

      String.starts_with?(error, "Open-Meteo") and String.contains?(error, "incomplete") ->
        "Open-Meteo returned an incomplete hourly response"

      String.starts_with?(error, "Open-Meteo") and String.contains?(error, "malformed") ->
        "Open-Meteo returned malformed data"

      String.contains?(error, "invalid response") and String.starts_with?(error, "Open-Meteo") ->
        "Open-Meteo returned an invalid response"

      String.starts_with?(error, "Open-Meteo") ->
        "Open-Meteo request failed"

      String.contains?(error, "persistence") ->
        "Environment persistence failed"

      String.contains?(error, "cleanup") ->
        "Environment cleanup failed"

      message = location_resolution_message(error) ->
        message

      true ->
        "Environment sync failed"
    end
  end

  defp diagnostic_http_status(error) do
    cond do
      reason = geocoding_provider_reason(error) ->
        provider_http_status(reason)

      reason = home_provider_reason(error) ->
        provider_http_status(reason)

      permanent_location_resolution_error?(error) ->
        nil

      String.starts_with?(error, "CalDAV") ->
        error |> caldav_failure_reason() |> caldav_http_status()

      String.starts_with?(error, "Open-Meteo") ->
        provider_http_status(error)

      true ->
        raw_http_status(error)
    end
  end

  defp provider_http_status(error) do
    case Regex.run(~r/(?:\(|->\s*)HTTP\s+(\d{3})\)?/, error, capture: :all_but_first) do
      [status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp raw_http_status(error) do
    error
    |> then(&Regex.scan(~r/HTTP\s+(\d{3})/, &1, capture: :all_but_first))
    |> List.last()
    |> case do
      [status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp caldav_http_status(error) do
    case Regex.run(
           ~r/^CalDAV (?:GET|REPORT|PROPFIND) \S+ -> HTTP\s+(\d{3})(?::|$)/u,
           error,
           capture: :all_but_first
         ) do
      [status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp caldav_failure_reason("CalDAV calendar request failed: " <> reason), do: reason
  defp caldav_failure_reason(error), do: error

  defp diagnostic_summary_line(error) do
    case diagnostic_http_status(error) do
      nil -> diagnostic_message(error)
      status -> "#{diagnostic_message(error)} (HTTP #{status})"
    end
  end

  defp cleanup_result({:ok, rows}, _label) when is_integer(rows),
    do: %{rows: rows, errors: []}

  defp cleanup_result({:error, reason}, label),
    do: %{rows: 0, errors: ["#{label} failed: #{message(reason)}"]}

  defp calendar_errors(result) do
    result
    |> Map.get(:calendar_results, [])
    |> Enum.filter(&(&1.status == :error))
    |> Enum.map(fn entry ->
      "CalDAV calendar request failed: #{message(entry.error)}"
    end)
    |> case do
      [] -> ["CalDAV returned a partial calendar view"]
      errors -> errors
    end
  end

  defp utc_window(from, to, tz) do
    from_at = DateTime.new!(from, ~T[00:00:00], tz) |> DateTime.shift_zone!("Etc/UTC")

    to_at =
      DateTime.new!(Date.add(to, 1), ~T[00:00:00], tz)
      |> DateTime.shift_zone!("Etc/UTC")

    {from_at, to_at}
  end

  defp local_midnight(date, tz) do
    DateTime.new!(date, ~T[00:00:00], tz) |> DateTime.shift_zone!("Etc/UTC")
  end

  defp hour_range(from_epoch, to_epoch) when from_epoch < to_epoch,
    do: Stream.iterate(from_epoch, &(&1 + @hour)) |> Stream.take_while(&(&1 < to_epoch))

  defp hour_range(_from_epoch, _to_epoch), do: []

  defp confidence(value) when is_number(value) and value >= 0.8, do: "high"
  defp confidence(value) when is_number(value) and value >= 0.5, do: "medium"
  defp confidence(value) when is_number(value), do: "low"
  defp confidence(value) when value in ["high", "medium", "low"], do: value
  defp confidence(_value), do: "medium"

  defp normalize_place(attrs) do
    attrs
    |> Map.update(:provider_id, fallback_provider_id(attrs), fn
      nil -> fallback_provider_id(attrs)
      value -> to_string(value)
    end)
    |> Map.update(:timezone, fallback_timezone(), fn
      nil -> fallback_timezone()
      "" -> fallback_timezone()
      value -> value
    end)
  end

  defp fallback_provider_id(attrs) do
    latitude = Map.get(attrs, :latitude) || Map.get(attrs, "latitude")
    longitude = Map.get(attrs, :longitude) || Map.get(attrs, "longitude")
    "#{latitude},#{longitude}"
  end

  defp fallback_timezone,
    do: Application.get_env(:mcp, :local_tz, "Etc/UTC")

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp message(%Ecto.Changeset{} = changeset), do: inspect(changeset.errors)
  defp message(%{__exception__: true} = exception), do: Exception.message(exception)
  defp message(%{message: message}) when is_binary(message), do: message
  defp message(reason) when is_binary(reason), do: reason
  defp message(reason), do: inspect(reason)
end
