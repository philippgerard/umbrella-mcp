defmodule Mcp.Environment.LocationResolver do
  @moduledoc """
  Converts strong calendar travel evidence into ordered location anchors.

  This module intentionally does not infer a location from ordinary meetings.
  Route-shaped summaries, travel/stay/transport keywords, and explicitly
  configured travel calendars are the only signals that may use a calendar
  `LOCATION`; descriptions are never inspected. The caller remains responsible
  for carrying anchors forward across otherwise uneventful hours and days.
  """

  @transport_pattern ~r/\b(?:flight|fly|flying|train|rail|railway|bus|coach|ferry|drive|driving|airport\s+transfer|arrival|arrive|departure|depart|flug|zug|bahn|fähre|ankunft|abfahrt)\b/iu
  @stay_pattern ~r/\b(?:hotel|hostel|airbnb|lodging|accommodation|check[ -]?in|stay|unterkunft|übernachtung)\b/iu
  @trip_pattern ~r/\b(?:trip|travel|journey|vacation|holiday|city\s+break|reise|urlaub)\b/iu
  @arrow_route_separator ~r/(?:→|->)/u
  @text_route_separator ~r/(?:\s+to\s+|\s+nach\s+)/iu
  @travel_annotation ~r/\h*\((?:mit\h+übernachtung|übernachtung|overnight(?:\h+stay)?|with\h+overnight(?:\h+stay)?)\)\h*\z/iu
  @postal_before_locality ~r/(?:^|\s)(?:([A-Za-z]{2})-)?(\d{4,6})\s+([\p{L}\p{M}][\p{L}\p{M}'’ .-]{1,80})$/u
  @postal_after_locality ~r/^(?:[A-Z]{2}\s+)?(\d{5}(?:-\d{4})?)$/iu
  @geo_match_radius_km 50.0
  @city_geo_match_radius_km 120.0
  @geo_ambiguity_km 1.0
  @hour 3_600
  @unsafe_calendar_location_error "calendar location cannot be safely reduced to a place name or postcode"

  @place_fields ~w(
    provider
    provider_id
    name
    display_name
    country_code
    country
    admin1
    latitude
    longitude
    elevation
    timezone
    feature_code
    population
  )a

  @doc """
  Resolve calendar events to location anchors.

  Options:

    * `:geocode` - a two-argument function returning `{:ok, [place]}`; defaults
      to `Mcp.Environment.OpenMeteo.geocode/2`
    * `:geocode_geo` - a two-argument function returning an extended candidate
      list for coordinate-corroborated events; defaults to `:geocode`
    * `:travel_calendars` - calendar names whose events are travel evidence;
      defaults to `:mcp, :environment_travel_calendars`
    * `:home_place` - the persisted home place; when an address locality matches
      home, its country code safely disambiguates the provider query
    * `:normalize_city` - a one-argument, fallback-only city normalizer. It must
      return `{:ok, %{city: city, country_code: code}}` or `:skip`; its answer is
      always re-geocoded and never supplies coordinates or timezone data
  """
  def resolve(events, opts \\ [])

  def resolve(events, opts) do
    case resolve_strict(events, opts) do
      {:ok, anchors} -> anchors
      {:error, _reason} -> []
    end
  end

  @doc """
  Resolve anchors without conflating ignored events with failed strong evidence.

  A provider failure or an unresolvable strong destination returns
  `{:error, reason}`. Background reconciliation uses this fail-closed form so a
  temporary geocoder outage can never replace an existing trip with the home
  fallback. A configured-travel-calendar event is the weakest signal: a bounded
  long address must reduce to a country-scoped postcode and agree with its
  calendar coordinates, while a semantic miss is ignored because it cannot
  establish a city-level move. Explicit travel evidence and provider failures
  remain strict.
  """
  def resolve_strict(events, opts \\ [])

  def resolve_strict(events, opts) when is_list(events) do
    dependencies = resolver_dependencies(opts)

    events
    |> Enum.reduce_while({:ok, []}, fn event, {:ok, anchors} ->
      case resolve_event(event, dependencies) do
        {:ok, anchor} -> {:cont, {:ok, [anchor | anchors]}}
        :ignore -> {:cont, {:ok, anchors}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, anchors} -> {:ok, normalize_anchors(anchors)}
      error -> error
    end
  end

  def resolve_strict(_events, _opts), do: {:ok, []}

  @doc """
  Resolve only the calendar evidence that can affect a materialization window.

  Every actionable event that can activate before `to_at` remains strict.
  Historical evidence is resolved newest-first until a valid anchor covers the
  first output row; older candidates are then irrelevant and never reach a
  provider. The full event set must come from the caller's current complete
  calendar read so a deleted anchor cannot be reused as proof of supersession.
  """
  def resolve_window_strict(events, from_at, to_at, opts \\ [])

  def resolve_window_strict(
        events,
        %DateTime{} = from_at,
        %DateTime{} = to_at,
        opts
      )
      when is_list(events) do
    dependencies = resolver_dependencies(opts)
    from_epoch = DateTime.to_unix(from_at)
    to_epoch = DateTime.to_unix(to_at)

    if DateTime.compare(from_at, to_at) == :lt do
      with {:ok, prepared} <- prepare_events(events, dependencies),
           {boundary, active, historical} <-
             split_window_candidates(prepared, from_at, from_epoch, to_epoch),
           {:ok, boundary_anchors} <- resolve_candidate_groups(boundary, dependencies),
           {:ok, historical_anchors} <-
             resolve_historical_frontier(
               historical,
               boundary_anchors,
               from_epoch,
               dependencies
             ),
           {:ok, active_anchors} <- resolve_candidate_groups(active, dependencies),
           {:ok, anchors} <-
             normalize_window_anchors(boundary_anchors ++ historical_anchors ++ active_anchors) do
        {:ok, anchors}
      end
    else
      invalid_window_error()
    end
  end

  def resolve_window_strict(_events, _from_at, _to_at, _opts), do: invalid_window_error()

  @doc false
  def activation_epoch(%DateTime{} = effective_at, grid_origin_epoch)
      when is_integer(grid_origin_epoch) do
    effective_epoch = DateTime.to_unix(effective_at)
    remainder = Integer.mod(effective_epoch - grid_origin_epoch, @hour)

    if remainder == 0,
      do: effective_epoch,
      else: effective_epoch + @hour - remainder
  end

  defp invalid_window_error do
    {:error, "calendar location resolution requires a valid materialization window"}
  end

  defp resolver_dependencies(opts) do
    geocode = Keyword.get(opts, :geocode, &Mcp.Environment.OpenMeteo.geocode/2)

    %{
      geocode: geocode,
      geocode_geo: Keyword.get(opts, :geocode_geo, geocode),
      normalize_city: Keyword.get(opts, :normalize_city, fn _input -> :skip end),
      home_place: Keyword.get(opts, :home_place),
      travel_calendars:
        opts
        |> Keyword.get(
          :travel_calendars,
          Application.get_env(:mcp, :environment_travel_calendars, [])
        )
        |> normalize_calendars()
    }
  end

  defp prepare_events(events, dependencies) do
    {prepared, errors} =
      Enum.reduce(events, {[], []}, fn event, {prepared, errors} ->
        case prepare_event(event, dependencies) do
          {:ok, candidate} ->
            {[candidate | prepared], errors}

          :ignore ->
            {prepared, errors}

          {:error, reason} ->
            {prepared, [{event_sort_key(event), reason} | errors]}
        end
      end)

    case Enum.sort_by(errors, fn {sort_key, _reason} -> sort_key end) do
      [] -> {:ok, Enum.reverse(prepared)}
      [{_sort_key, reason} | _remaining] -> {:error, reason}
    end
  end

  defp prepare_event(
         event,
         %{travel_calendars: travel_calendars, home_place: home_place}
       )
       when is_map(event) do
    cond do
      ignored?(event) ->
        :ignore

      true ->
        case signal(event, travel_calendars, home_place) do
          :ignore ->
            :ignore

          {:ok, signal} ->
            case effective_at(event, signal.kind) do
              {:ok, effective_at} ->
                {:ok,
                 %{
                   event: event,
                   signal: signal,
                   effective_at: effective_at,
                   sort_key: event_sort_key(event)
                 }}

              :error ->
                {:error, "strong travel evidence has an invalid time (#{event_ref(event)})"}
            end
        end
    end
  end

  defp prepare_event(_event, _dependencies), do: :ignore

  defp resolve_event(event, dependencies) do
    case prepare_event(event, dependencies) do
      {:ok, prepared} -> resolve_prepared(prepared, dependencies)
      result -> result
    end
  end

  defp resolve_prepared(
         %{event: event, signal: signal, effective_at: effective_at},
         %{
           geocode: geocode,
           geocode_geo: geocode_geo,
           normalize_city: normalize_city,
           home_place: home_place
         }
       ) do
    case resolve_place(
           event,
           signal.candidate,
           signal.kind,
           geocode,
           geocode_geo,
           normalize_city,
           home_place
         ) do
      {:ok, place} ->
        {:ok,
         %{
           effective_at: effective_at,
           place: place,
           source: "calendar",
           confidence: signal.confidence,
           reason: signal.reason,
           evidence_uid: value(event, "uid"),
           evidence_href: value(event, "href"),
           evidence_etag: value(event, "etag")
         }}

      {:error, reason} ->
        if ignorable_travel_calendar_location?(signal, reason) do
          :ignore
        else
          {:error, "#{reason} (#{event_ref(event)})"}
        end
    end
  end

  defp split_window_candidates(prepared, from_at, from_epoch, to_epoch) do
    {active, historical} =
      prepared
      |> Enum.filter(fn candidate ->
        activation_epoch(candidate.effective_at, from_epoch) < to_epoch
      end)
      |> Enum.split_with(fn candidate ->
        DateTime.compare(candidate.effective_at, from_at) != :lt
      end)

    active =
      Enum.sort_by(active, fn candidate ->
        {effective_key(candidate), candidate.sort_key}
      end)

    {boundary, active} =
      Enum.split_with(active, fn candidate ->
        activation_epoch(candidate.effective_at, from_epoch) <= from_epoch
      end)

    {
      candidate_groups(boundary, :asc),
      candidate_groups(active, :asc),
      candidate_groups(historical, :desc)
    }
  end

  defp candidate_groups(candidates, direction) do
    candidates
    |> Enum.group_by(&effective_key/1)
    |> Enum.sort_by(fn {effective_at, _group} -> effective_at end, direction)
    |> Enum.map(fn {_effective_at, group} -> Enum.sort_by(group, & &1.sort_key) end)
  end

  defp resolve_candidates(candidates, dependencies) do
    candidates
    |> Enum.reduce_while({:ok, []}, fn candidate, {:ok, anchors} ->
      case resolve_prepared(candidate, dependencies) do
        {:ok, anchor} -> {:cont, {:ok, [anchor | anchors]}}
        :ignore -> {:cont, {:ok, anchors}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, anchors} -> {:ok, Enum.reverse(anchors)}
      error -> error
    end
  end

  defp resolve_candidate_groups(groups, dependencies) do
    Enum.reduce_while(groups, {:ok, []}, fn group, {:ok, anchors} ->
      case resolve_and_normalize_group(group, dependencies) do
        {:ok, group_anchors} -> {:cont, {:ok, anchors ++ group_anchors}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp resolve_and_normalize_group(group, dependencies) do
    with {:ok, anchors} <- resolve_candidates(group, dependencies),
         {:ok, normalized} <- normalize_window_anchors(anchors) do
      {:ok, normalized}
    end
  end

  defp resolve_historical_frontier(groups, boundary_anchors, from_epoch, dependencies) do
    if Enum.any?(boundary_anchors, &covers_window_start?(&1, from_epoch)) do
      {:ok, []}
    else
      Enum.reduce_while(groups, {:ok, []}, fn group, {:ok, anchors} ->
        case resolve_and_normalize_group(group, dependencies) do
          {:ok, group_anchors} ->
            anchors = group_anchors ++ anchors

            if Enum.any?(group_anchors, &covers_window_start?(&1, from_epoch)) do
              {:halt, {:ok, anchors}}
            else
              {:cont, {:ok, anchors}}
            end

          {:error, _reason} = error ->
            {:halt, error}
        end
      end)
    end
  end

  defp covers_window_start?(anchor, from_epoch) do
    activation_epoch(anchor.effective_at, from_epoch) <= from_epoch
  end

  defp effective_key(candidate),
    do: DateTime.to_unix(candidate.effective_at, :microsecond)

  defp event_sort_key(event) do
    [
      value(event, "calendar"),
      value(event, "href"),
      value(event, "uid"),
      value(event, "recurrence_id"),
      value(event, "start"),
      value(event, "end"),
      value(event, "summary"),
      value(event, "location"),
      value(event, "geo"),
      value(event, "status"),
      value(event, "transp"),
      value(event, "attendee_partstats"),
      value(event, "all_day"),
      value(event, "etag")
    ]
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # A configured travel calendar raises otherwise ordinary locations to the
  # resolver's weakest signal. A semantic miss cannot establish a city-level
  # move, so it is non-actionable rather than a failed move. Explicit route,
  # transport, stay, and trip signals remain strict, as do every provider and
  # invalid-response error.
  defp ignorable_travel_calendar_location?(
         %{kind: :travel_calendar, weak?: true},
         reason
       )
       when is_binary(reason) do
    not infrastructure_error?(reason) and
      Enum.any?(
        [
          @unsafe_calendar_location_error,
          "requires a country code",
          "no geocoding match",
          "ambiguous geocoding matches",
          "geocoding matches are too far",
          "postcode and locality do not agree",
          "calendar coordinates and geocoded address do not agree",
          "geocoding result is not a populated place",
          "travel destination is missing"
        ],
        &String.contains?(reason, &1)
      )
  end

  defp ignorable_travel_calendar_location?(_signal, _reason), do: false

  defp normalize_anchors(anchors) do
    anchors
    |> Enum.sort_by(fn anchor ->
      {DateTime.to_unix(anchor.effective_at, :microsecond), -anchor.confidence}
    end)
    |> Enum.uniq_by(&anchor_identity/1)
    # Conflicting evidence at the exact same instant is resolved by the sort
    # above: keep the strongest anchor instead of letting list order decide.
    |> Enum.uniq_by(&DateTime.to_unix(&1.effective_at, :microsecond))
    |> Enum.sort_by(&DateTime.to_unix(&1.effective_at, :microsecond))
  end

  defp normalize_window_anchors(anchors) do
    anchors
    |> Enum.sort_by(fn anchor ->
      {
        DateTime.to_unix(anchor.effective_at, :microsecond),
        -anchor.confidence,
        anchor_tiebreaker(anchor)
      }
    end)
    |> Enum.uniq_by(&anchor_identity/1)
    |> Enum.group_by(&DateTime.to_unix(&1.effective_at, :microsecond))
    |> Enum.sort_by(fn {effective_at, _anchors} -> effective_at end)
    |> Enum.reduce_while({:ok, []}, fn {_effective_at, group}, {:ok, normalized} ->
      confidence = group |> Enum.map(& &1.confidence) |> Enum.max()
      strongest = Enum.filter(group, &(&1.confidence == confidence))

      case Enum.uniq_by(strongest, &place_identity(&1.place)) do
        [anchor] ->
          {:cont, {:ok, [anchor | normalized]}}

        conflicting ->
          {:halt, {:error, conflicting_anchor_error(conflicting)}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      error -> error
    end
  end

  defp conflicting_anchor_error(anchors) do
    fingerprint =
      anchors
      |> Enum.map(&anchor_tiebreaker/1)
      |> Enum.sort()
      |> Enum.join(":")
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> String.slice(0, 12)

    "conflicting calendar locations have equal confidence at the same time " <>
      "(calendar event #{fingerprint})"
  end

  defp anchor_tiebreaker(anchor) do
    {
      anchor_identity(anchor),
      Map.get(anchor, :evidence_uid),
      Map.get(anchor, :evidence_href),
      Map.get(anchor, :evidence_etag),
      Map.get(anchor, :reason)
    }
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp ignored?(event) do
    normalize_token(value(event, "status")) == "CANCELLED" or
      normalize_token(value(event, "transp")) == "TRANSPARENT" or
      declined_participation?(value(event, "attendee_partstats"))
  end

  # The compact CalDAV read deliberately does not retain attendee identities, so
  # it cannot prove which PARTSTAT belongs to the owner. For location inference,
  # a false move is worse than a missed hint: any declined participation makes
  # the event non-authoritative until owner identity can be matched explicitly.
  defp declined_participation?(partstats) when is_list(partstats) do
    Enum.any?(partstats, &(normalize_token(&1) == "DECLINED"))
  end

  defp declined_participation?(_partstats), do: false

  defp signal(event, travel_calendars, home_place) do
    summary = concise_text(value(event, "summary"))
    location = concise_location(value(event, "location"))
    calendar = calendar_name(value(event, "calendar"))

    cond do
      destination = route_destination(summary, calendar, travel_calendars) ->
        {:ok,
         %{
           kind: :route,
           candidate: destination,
           confidence: 0.98,
           reason: "route in calendar summary"
         }}

      location && matches?(summary, @transport_pattern) ->
        {:ok,
         %{
           kind: :transport,
           candidate: location,
           confidence: 0.93,
           reason: "transport event with concise location"
         }}

      location && matches?(summary, @stay_pattern) ->
        {:ok,
         %{
           kind: :stay,
           candidate: location,
           confidence: 0.90,
           reason: "stay event with concise location"
         }}

      location && matches?(summary, @trip_pattern) ->
        {:ok,
         %{
           kind: :trip,
           candidate: location,
           confidence: 0.87,
           reason: "travel event with concise location"
         }}

      location && travel_calendar?(calendar, travel_calendars) ->
        {:ok,
         %{
           kind: :travel_calendar,
           candidate: location,
           confidence: 0.82,
           reason: "configured travel calendar with concise location",
           weak?: not explicit_travel_summary?(summary)
         }}

      valid_geo?(value(event, "geo")) &&
          strong_without_location?(summary, calendar, travel_calendars) ->
        {kind, confidence, reason} = geo_signal(summary, calendar, travel_calendars)
        candidate = geo_candidate(event, summary, calendar, travel_calendars, kind, home_place)
        weak? = kind == :travel_calendar and not explicit_travel_summary?(summary)

        if is_binary(candidate) or not weak? do
          {:ok,
           %{
             kind: kind,
             candidate: candidate,
             confidence: confidence,
             reason: reason,
             weak?: weak?
           }}
        else
          :ignore
        end

      true ->
        :ignore
    end
  end

  defp geo_candidate(
         event,
         _summary,
         _calendar,
         _travel_calendars,
         :travel_calendar,
         home_place
       ) do
    safely_reducible_bounded_address(value(event, "location"), home_place)
  end

  defp geo_candidate(
         _event,
         summary,
         calendar,
         travel_calendars,
         _kind,
         _home_place
       ) do
    route_destination(summary, calendar, travel_calendars) || summary
  end

  # The concise limit remains the boundary for ordinary provider queries. For
  # weak travel-calendar evidence with GEO corroboration, a value rejected only
  # by that word limit may proceed when the existing reducer proves that its
  # digit-bearing address can be reduced before any provider call.
  defp safely_reducible_bounded_address(value, home_place) do
    with candidate when is_binary(candidate) <- bounded_address_location(value),
         {:ok, {:address, postcode, _locality, country_code}} <-
           candidate_queries(candidate, home_place) do
      append_country(postcode, country_code)
    else
      _ -> nil
    end
  end

  defp explicit_travel_summary?(summary) when is_binary(summary) do
    Regex.match?(@arrow_route_separator, summary) or
      Regex.match?(@text_route_separator, summary) or
      matches?(summary, @transport_pattern) or
      matches?(summary, @stay_pattern) or
      matches?(summary, @trip_pattern)
  end

  defp explicit_travel_summary?(_summary), do: false

  defp geo_signal(summary, calendar, travel_calendars) do
    cond do
      route_destination(summary, calendar, travel_calendars) ->
        {:route, 0.98, "route event with calendar coordinates"}

      matches?(summary, @transport_pattern) ->
        {:transport, 0.93, "transport event with calendar coordinates"}

      matches?(summary, @stay_pattern) ->
        {:stay, 0.90, "stay event with calendar coordinates"}

      matches?(summary, @trip_pattern) ->
        {:trip, 0.87, "travel event with calendar coordinates"}

      travel_calendar?(calendar, travel_calendars) ->
        {:travel_calendar, 0.82, "configured travel calendar with calendar coordinates"}
    end
  end

  defp strong_without_location?(summary, calendar, travel_calendars) do
    route_destination(summary, calendar, travel_calendars) != nil or
      matches?(summary, @transport_pattern) or
      matches?(summary, @stay_pattern) or matches?(summary, @trip_pattern) or
      travel_calendar?(calendar, travel_calendars)
  end

  defp effective_at(event, kind) do
    if value(event, "all_day") == true do
      # iCalendar DATE values carry a calendar date, not a UTC instant. The
      # parser's ISO representation is transport-shaped; reinterpret its date at
      # LOCAL_TZ midnight so an all-day stay doesn't begin 1–2 hours late.
      parse_all_day(value(event, "start"))
    else
      timed_effective_at(event, kind)
    end
  end

  defp timed_effective_at(event, :route), do: parse_datetime(value(event, "end"))
  defp timed_effective_at(event, :transport), do: parse_datetime(value(event, "end"))
  defp timed_effective_at(event, _kind), do: parse_datetime(value(event, "start"))

  defp parse_all_day(value) do
    with {:ok, parsed} <- parse_datetime(value),
         date <- DateTime.to_date(parsed),
         {:ok, local} <- local_midnight(date) do
      {:ok, DateTime.shift_zone!(local, "Etc/UTC")}
    else
      _ -> :error
    end
  end

  defp local_midnight(date) do
    timezone = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    case DateTime.new(date, ~T[00:00:00], timezone) do
      {:ok, datetime} -> {:ok, datetime}
      {:ambiguous, first, _second} -> {:ok, first}
      {:gap, _before, after_gap} -> {:ok, after_gap}
      {:error, _reason} -> :error
    end
  end

  defp parse_datetime(%DateTime{} = datetime),
    do: {:ok, DateTime.shift_zone!(datetime, "Etc/UTC")}

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, DateTime.shift_zone!(datetime, "Etc/UTC")}
      _ -> :error
    end
  end

  defp parse_datetime(_value), do: :error

  defp resolve_place(
         event,
         candidate,
         kind,
         geocode,
         geocode_geo,
         normalize_city,
         home_place
       ) do
    coordinates = geo_coordinates(value(event, "geo"))

    result =
      case {kind, coordinates} do
        # Calendar GEO/LOCATION commonly describes the departure airport. The
        # parsed route destination describes where the person is after the event.
        {:route, _coordinates} ->
          if iata_code?(candidate) do
            geocode_airport_reference(candidate, geocode_geo)
          else
            geocode_place(candidate, geocode, home_place)
          end

        {_kind, {latitude, longitude}} ->
          geocode_place_near_geo(
            candidate,
            {latitude, longitude},
            geocode,
            geocode_geo,
            home_place
          )

        {_kind, nil} ->
          geocode_place(candidate, geocode, home_place)
      end

    city_result(
      result,
      candidate,
      kind,
      coordinates,
      geocode,
      normalize_city,
      home_place
    )
  end

  defp city_result(
         {:ok, place},
         candidate,
         kind,
         _coordinates,
         geocode,
         normalize_city,
         home_place
       )
       when is_map(place) do
    if city_level?(place) do
      {:ok, place}
    else
      normalize_and_verify_city(
        {:error, "geocoding result is not a populated place"},
        candidate,
        kind,
        {place.latitude, place.longitude},
        geocode,
        normalize_city,
        home_place
      )
    end
  end

  defp city_result(
         {:error, reason} = error,
         candidate,
         kind,
         coordinates,
         geocode,
         normalize_city,
         home_place
       ) do
    if normalization_eligible_error?(reason, kind) do
      normalize_and_verify_city(
        error,
        candidate,
        kind,
        coordinates,
        geocode,
        normalize_city,
        home_place
      )
    else
      error
    end
  end

  defp city_result(other, _candidate, _kind, _coordinates, _geocode, _normalizer, _home),
    do: other

  defp normalize_and_verify_city(
         original_error,
         candidate,
         kind,
         coordinates,
         geocode,
         normalize_city,
         home_place
       ) do
    with {:ok, coarse_candidate} <- normalization_candidate(candidate, home_place),
         {:ok, proposal} <- safe_normalize_city(normalize_city, coarse_candidate, kind),
         {:ok, city, country_code} <- normalization_fields(proposal) do
      case geocode_place("#{city}, #{country_code}", geocode, nil) do
        {:ok, place} ->
          validate_normalized_city(place, coordinates, original_error)

        {:error, reason} = verification_error ->
          if infrastructure_error?(reason), do: verification_error, else: original_error
      end
    else
      _ -> original_error
    end
  end

  defp normalization_candidate(candidate, home_place) when is_binary(candidate) do
    {query, country_code} = geocode_query(candidate)

    case postal_locality(query) do
      {_postcode, locality, embedded_country} ->
        country_code = country_code || embedded_country || home_country_hint(locality, home_place)
        {:ok, append_country(locality, country_code)}

      nil ->
        case comma_locality(query) do
          locality when is_binary(locality) ->
            country_code = country_code || home_country_hint(locality, home_place)
            {:ok, append_country(locality, country_code)}

          nil ->
            if address_like?(query),
              do: :error,
              else: {:ok, append_country(query, country_code)}
        end
    end
  end

  defp normalization_candidate(_candidate, _home_place), do: :error

  defp append_country(locality, nil), do: String.trim(locality)
  defp append_country(locality, country_code), do: "#{String.trim(locality)}, #{country_code}"

  defp safe_normalize_city(normalize_city, candidate, kind) when is_function(normalize_city, 1) do
    normalize_city.(%{candidate: candidate, kind: kind})
  rescue
    _error -> :skip
  catch
    _kind, _reason -> :skip
  end

  defp safe_normalize_city(_normalize_city, _candidate, _kind), do: :skip

  defp normalization_fields(proposal) when is_map(proposal) do
    city = value(proposal, "city")
    country_code = value(proposal, "country_code")

    cond do
      not is_binary(city) or String.trim(city) == "" ->
        :error

      String.length(String.trim(city)) > 100 or Regex.match?(~r/\d/u, city) ->
        :error

      not is_binary(country_code) or
          not Regex.match?(~r/^[A-Za-z]{2}$/u, String.trim(country_code)) ->
        :error

      true ->
        {:ok, String.trim(city), country_code |> String.trim() |> String.upcase()}
    end
  end

  defp normalization_fields(_proposal), do: :error

  defp validate_normalized_city(place, coordinates, original_error) do
    cond do
      not city_level?(place) ->
        original_error

      is_nil(coordinates) ->
        {:ok, place}

      distance_km(coordinates, {place.latitude, place.longitude}) <=
          @city_geo_match_radius_km ->
        {:ok, place}

      true ->
        original_error
    end
  end

  # Open-Meteo exposes GeoNames feature codes. PPL* are populated places;
  # nil remains accepted for injected/legacy geocoders that predate the field.
  defp city_level?(place) when is_map(place) do
    case value(place, "feature_code") do
      nil ->
        true

      feature_code when is_binary(feature_code) ->
        feature_code |> String.upcase() |> String.starts_with?("PPL")

      _other ->
        false
    end
  end

  defp city_level?(_place), do: false

  # A route with no deterministic provider match has no trustworthy arrival
  # coordinates: event GEO may be the departure airport. Require a non-city
  # provider result for route normalization so the proposal can be distance-
  # checked against that result.
  defp normalization_eligible_error?(_reason, :route), do: false

  defp normalization_eligible_error?(reason, _kind) when is_binary(reason) do
    String.starts_with?(reason, "no geocoding match") or
      String.starts_with?(reason, "ambiguous geocoding matches") or
      String.starts_with?(reason, "postal calendar location requires a country code") or
      String.starts_with?(reason, "calendar address requires a country code") or
      reason == @unsafe_calendar_location_error
  end

  defp normalization_eligible_error?(_reason, _kind), do: false

  defp infrastructure_error?(reason) when is_binary(reason) do
    String.starts_with?(reason, "geocoding failed for") or
      String.starts_with?(reason, "geocoder returned an invalid response") or
      String.starts_with?(reason, "geocoder returned invalid places") or
      String.starts_with?(reason, "geocoder returned an invalid place")
  end

  defp infrastructure_error?(_reason), do: false

  # Three-letter route destinations are commonly IATA airport codes, but the
  # provider can rank an unrelated populated place first (BER -> Bern). Resolve
  # the airport from the bundled IATA table, or else an actual airport candidate
  # from the extended result set, then let the city normalizer propose its
  # served city and verify that city against the airport.
  defp geocode_airport_reference(candidate, geocode_geo) do
    case Mcp.Environment.Airports.lookup(candidate) do
      {:ok, airport} -> {:ok, airport}
      :error -> geocode_provider_airport(candidate, geocode_geo)
    end
  end

  defp geocode_provider_airport(candidate, geocode_geo) do
    case safe_geocode(geocode_geo, candidate, nil) do
      {:ok, places} when is_list(places) ->
        select_airport_reference(places, candidate)

      {:ok, place} when is_map(place) ->
        select_airport_reference([place], candidate)

      {:error, reason} ->
        {:error, "geocoding failed for #{inspect(candidate)}: #{reason_text(reason)}"}

      other ->
        {:error,
         "geocoder returned an invalid response for #{inspect(candidate)}: #{inspect(other)}"}
    end
  end

  defp select_airport_reference(places, candidate) do
    places
    |> normalized_places()
    |> Enum.filter(&airport?(value(&1, "feature_code")))
    |> Enum.uniq_by(&place_identity/1)
    |> case do
      [airport | _remaining] -> {:ok, airport}
      [] -> {:error, "no airport geocoding match for #{inspect(candidate)}"}
    end
  end

  defp airport?(feature_code) when is_binary(feature_code),
    do: String.upcase(feature_code) == "AIRP"

  defp airport?(_feature_code), do: false

  defp iata_code?(candidate) when is_binary(candidate),
    do: Regex.match?(~r/^[A-Z]{3}$/u, String.trim(candidate))

  defp iata_code?(_candidate), do: false

  defp geocode_place_near_geo(candidate, coordinates, geocode, geocode_geo, home_place)
       when is_binary(candidate) and is_function(geocode, 2) and is_function(geocode_geo, 2) do
    case candidate_queries(candidate, home_place) do
      {:ok, {:address, postcode, locality, country_code}} ->
        with {:ok, place} <- geocode_address(postcode, locality, country_code, geocode),
             :ok <- validate_near_calendar_geo(place, coordinates) do
          {:ok, place}
        end

      {:ok, queries} ->
        try_geocode_geo_queries(queries, queries, geocode_geo, coordinates)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp geocode_place_near_geo(
         _candidate,
         _coordinates,
         _geocode,
         _geocode_geo,
         _home_place
       ),
       do: {:error, "travel destination is missing"}

  defp geocode_place(candidate, geocode, home_place)
       when is_binary(candidate) and is_function(geocode, 2) do
    case candidate_queries(candidate, home_place) do
      {:ok, {:address, postcode, locality, country_code}} ->
        geocode_address(postcode, locality, country_code, geocode)

      {:ok, queries} ->
        try_geocode_queries(queries, queries, geocode)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp geocode_place(_candidate, _geocode, _home_place),
    do: {:error, "travel destination is missing"}

  defp try_geocode_geo_queries(
         [{query, country_code, _selection} | remaining],
         all_queries,
         geocode_geo,
         coordinates
       ) do
    case safe_geocode(geocode_geo, query, country_code) do
      {:ok, []} when remaining != [] ->
        try_geocode_geo_queries(remaining, all_queries, geocode_geo, coordinates)

      {:ok, []} ->
        {:error, "no geocoding match for #{query_label(all_queries)}"}

      {:ok, places} when is_list(places) ->
        geo_selection_result(places, query, country_code, coordinates, all_queries)

      {:ok, place} when is_map(place) ->
        geo_selection_result([place], query, country_code, coordinates, all_queries)

      {:error, reason} ->
        {:error, "geocoding failed for #{inspect(query)}: #{reason_text(reason)}"}

      other ->
        {:error, "geocoder returned an invalid response for #{inspect(query)}: #{inspect(other)}"}
    end
  end

  defp try_geocode_geo_queries([], _all_queries, _geocode_geo, _coordinates),
    do: {:error, "travel destination is missing"}

  defp geo_selection_result(places, query, country_code, coordinates, all_queries) do
    case select_nearest_place(places, country_code, coordinates) do
      {:ok, place} ->
        {:ok, place}

      :ambiguous ->
        {:error, "ambiguous geocoding matches near calendar coordinates for #{inspect(query)}"}

      :distant ->
        {:error, "geocoding matches are too far from calendar coordinates for #{inspect(query)}"}

      :error ->
        {:error, "geocoder returned invalid places for #{query_label(all_queries)}"}
    end
  end

  defp select_nearest_place(places, country_code, coordinates) do
    places =
      places
      |> normalized_places()
      |> filter_country(country_code)

    nearby =
      places
      |> Enum.map(&{&1, distance_km(coordinates, {&1.latitude, &1.longitude})})
      |> Enum.filter(fn {_place, distance} -> distance <= @geo_match_radius_km end)
      |> Enum.sort_by(fn {_place, distance} -> distance end)

    case nearby do
      [] when places == [] ->
        :error

      [] ->
        :distant

      [{place, _distance}] ->
        {:ok, place}

      [{place, nearest}, {_runner_up, second_nearest} | _remaining] ->
        if second_nearest - nearest <= @geo_ambiguity_km,
          do: :ambiguous,
          else: {:ok, place}
    end
  end

  defp validate_near_calendar_geo(place, coordinates) do
    if distance_km(coordinates, {place.latitude, place.longitude}) <= @geo_match_radius_km,
      do: :ok,
      else: {:error, "calendar coordinates and geocoded address do not agree"}
  end

  defp distance_km({latitude_a, longitude_a}, {latitude_b, longitude_b}) do
    latitude_a = degrees_to_radians(latitude_a)
    latitude_b = degrees_to_radians(latitude_b)
    latitude_delta = latitude_b - latitude_a
    longitude_delta = degrees_to_radians(longitude_b - longitude_a)

    haversine =
      :math.sin(latitude_delta / 2) ** 2 +
        :math.cos(latitude_a) * :math.cos(latitude_b) *
          :math.sin(longitude_delta / 2) ** 2

    haversine = haversine |> max(0.0) |> min(1.0)
    6_371.0088 * 2 * :math.atan2(:math.sqrt(haversine), :math.sqrt(1.0 - haversine))
  end

  defp degrees_to_radians(degrees), do: degrees * :math.pi() / 180

  defp try_geocode_queries(
         [{query, country_code, selection} | remaining],
         all_queries,
         geocode
       ) do
    case safe_geocode(geocode, query, country_code) do
      {:ok, []} when remaining != [] ->
        try_geocode_queries(remaining, all_queries, geocode)

      {:ok, []} ->
        {:error, "no geocoding match for #{query_label(all_queries)}"}

      {:ok, places} when is_list(places) ->
        case select_place(places, selection, country_code) do
          {:ok, place} ->
            {:ok, place}

          :ambiguous ->
            {:error, "ambiguous geocoding matches for #{inspect(query)}"}

          :error ->
            {:error, "geocoder returned invalid places for #{query_label(all_queries)}"}
        end

      {:ok, place} when is_map(place) ->
        case select_place([place], selection, country_code) do
          {:ok, normalized} ->
            {:ok, normalized}

          :ambiguous ->
            {:error, "ambiguous geocoding matches for #{inspect(query)}"}

          :error ->
            {:error, "geocoder returned an invalid place for #{query_label(all_queries)}"}
        end

      {:error, reason} ->
        {:error, "geocoding failed for #{inspect(query)}: #{reason_text(reason)}"}

      other ->
        {:error, "geocoder returned an invalid response for #{inspect(query)}: #{inspect(other)}"}
    end
  end

  defp try_geocode_queries([], _all_queries, _geocode),
    do: {:error, "travel destination is missing"}

  defp geocode_address(postcode, locality, country_code, geocode) do
    case safe_geocode(geocode, postcode, country_code) do
      {:ok, []} ->
        geocode_locality(locality, country_code, geocode)

      {:ok, places} when is_list(places) ->
        corroborate_postcode(places, postcode, locality, country_code, geocode)

      {:ok, place} when is_map(place) ->
        corroborate_postcode([place], postcode, locality, country_code, geocode)

      {:error, reason} ->
        {:error, "geocoding failed for #{inspect(postcode)}: #{reason_text(reason)}"}

      other ->
        {:error,
         "geocoder returned an invalid response for #{inspect(postcode)}: #{inspect(other)}"}
    end
  end

  defp geocode_locality(locality, country_code, geocode) do
    query = {locality, country_code, :unique}
    try_geocode_queries([query], [query], geocode)
  end

  defp corroborate_postcode(places, postcode, locality, country_code, geocode) do
    postcode_places =
      places
      |> normalized_places()
      |> Enum.filter(&country_matches?(&1, country_code))

    if postcode_places == [] do
      {:error, "geocoder returned invalid places for #{inspect(postcode)}"}
    else
      corroborate_with_locality(postcode_places, locality, country_code, geocode)
    end
  end

  defp corroborate_with_locality(postcode_places, locality, country_code, geocode) do
    case safe_geocode(geocode, locality, country_code) do
      {:ok, places} when is_list(places) ->
        select_corroborated_place(
          postcode_places,
          locality_candidates(places, locality, country_code),
          locality
        )

      {:ok, place} when is_map(place) ->
        select_corroborated_place(
          postcode_places,
          locality_candidates([place], locality, country_code),
          locality
        )

      {:error, reason} ->
        {:error, "geocoding failed for #{inspect(locality)}: #{reason_text(reason)}"}

      other ->
        {:error,
         "geocoder returned an invalid response for #{inspect(locality)}: #{inspect(other)}"}
    end
  end

  defp select_corroborated_place(postcode_places, locality_places, locality) do
    locality_places
    |> Enum.filter(fn locality_place ->
      Enum.any?(postcode_places, &same_area?(&1, locality_place))
    end)
    |> Enum.uniq_by(&place_identity/1)
    |> case do
      [place] -> {:ok, place}
      [] -> {:error, "postcode and locality do not agree for #{inspect(locality)}"}
      _places -> {:error, "ambiguous geocoding matches for #{inspect(locality)}"}
    end
  end

  # Open-Meteo can include fuzzy, differently named places after the ranked
  # locality result. Those may not corroborate a postcode merely because the
  # same fuzzy candidate also appears in the postcode response.
  defp locality_candidates(places, locality, country_code) do
    places =
      places
      |> normalized_places()
      |> Enum.filter(&country_matches?(&1, country_code))

    case places do
      [ranked | remaining] ->
        [ranked | Enum.filter(remaining, &locality_name_matches?(&1, locality))]
        |> Enum.uniq_by(&place_identity/1)

      [] ->
        []
    end
  end

  defp country_matches?(place, country_code) do
    is_binary(place.country_code) and
      String.upcase(place.country_code) == String.upcase(country_code)
  end

  defp locality_name_matches?(place, locality) do
    normalized_place_name = normalize_place_name(place.name)
    normalized_locality = normalize_place_name(locality)

    normalized_locality != "" and
      (normalized_place_name == normalized_locality or
         String.starts_with?(normalized_place_name, normalized_locality <> " "))
  end

  defp normalize_place_name(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{M}\p{N}]+/u, " ")
    |> String.trim()
  end

  defp safe_geocode(geocode, query, country_code) do
    geocode.(query, country_code)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp select_place(places, selection, country_code) do
    places =
      places
      |> normalized_places()
      |> filter_country(country_code)

    select_places(places, selection)
  end

  defp select_places([place | _remaining], :first), do: {:ok, place}
  defp select_places([], :first), do: :error

  defp select_places(places, :unique) do
    places
    |> case do
      [place] -> {:ok, place}
      [] -> :error
      _places -> :ambiguous
    end
  end

  defp normalized_places(places) do
    places
    |> Enum.flat_map(fn place ->
      case normalize_place(place) do
        {:ok, normalized} -> [normalized]
        :error -> []
      end
    end)
    |> Enum.uniq_by(&place_identity/1)
  end

  defp place_identity(place) do
    {place.provider, place.provider_id, place.latitude, place.longitude}
  end

  defp filter_country(places, nil), do: places

  defp filter_country(places, country_code),
    do: Enum.filter(places, &country_matches?(&1, country_code))

  defp same_area?(left, right), do: same_provider_place?(left, right)

  defp same_provider_place?(left, right) do
    left.provider == right.provider and not is_nil(left.provider_id) and
      left.provider_id == right.provider_id
  end

  defp normalize_place(place) when is_map(place) do
    normalized =
      Map.new(@place_fields, fn field ->
        {field, value(place, Atom.to_string(field))}
      end)
      |> Map.update(:provider, "open_meteo", &(&1 || "open_meteo"))
      |> Map.update(:display_name, nil, fn display_name ->
        display_name || value(place, "name")
      end)

    if is_binary(normalized.name) and normalized.name != "" and
         valid_coordinates?(normalized.latitude, normalized.longitude) do
      {:ok, normalized}
    else
      :error
    end
  end

  defp normalize_place(_place), do: :error

  defp geocode_query(candidate) do
    case Regex.run(~r/^(.*?),\s*([A-Za-z]{2})$/u, candidate, capture: :all_but_first) do
      [query, country_code] when query != "" -> {String.trim(query), String.upcase(country_code)}
      _ -> {candidate, nil}
    end
  end

  # Open-Meteo resolves place names and postcodes, not street addresses. Reduce
  # recognized postal addresses to coarse provider queries and never send an
  # unrecognized digit-bearing address verbatim. A postcode lookup is only
  # attempted when a country is known: unconstrained numeric postcodes are not
  # globally unique (the same five digits can be a postcode in several countries).
  defp candidate_queries(candidate, home_place) do
    {query, country_code} = geocode_query(candidate)

    case postal_locality(query) do
      {postcode, locality, embedded_country} ->
        country_code =
          country_code || embedded_country || home_country_hint(locality, home_place)

        cond do
          is_nil(country_code) ->
            {:error,
             "postal calendar location requires a country code or a matching home locality"}

          unsafe_number_first_postal?(query, locality, embedded_country, home_place) ->
            {:error, @unsafe_calendar_location_error}

          true ->
            {:ok, {:address, postcode, locality, country_code}}
        end

      nil ->
        case comma_locality(query) do
          nil ->
            cond do
              country_code && bare_postcode?(query) ->
                {:ok, [{query, country_code, :unique}]}

              address_like?(query) ->
                {:error, @unsafe_calendar_location_error}

              true ->
                {:ok, [{query, country_code, :first}]}
            end

          locality ->
            country_code = country_code || home_country_hint(locality, home_place)

            if country_code do
              {:ok, [{locality, country_code, :unique}]}
            else
              {:error, "calendar address requires a country code or a matching home locality"}
            end
        end
    end
  end

  defp postal_locality(query) do
    components = address_components(query)
    trailing_postal_locality(components) || leading_postal_locality(components)
  end

  defp trailing_postal_locality(components) when length(components) >= 2 do
    [postal_component, locality | _rest] = Enum.reverse(components)

    with [postcode] <-
           Regex.run(@postal_after_locality, postal_component, capture: :all_but_first),
         true <- locality_component?(locality) do
      {postcode, normalize_locality(locality), nil}
    else
      _ -> nil
    end
  end

  defp trailing_postal_locality(_components), do: nil

  defp leading_postal_locality(components) do
    components
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {component, index} ->
      if index > 0 or length(components) == 1 do
        leading_postal_component(component)
      end
    end)
  end

  defp leading_postal_component(component) do
    case Regex.run(@postal_before_locality, component, capture: :all_but_first) do
      [country, postcode, locality] ->
        country = if(country == "", do: nil, else: String.upcase(country))
        locality = normalize_locality(locality)

        if locality == "", do: nil, else: {postcode, locality, country}

      _ ->
        nil
    end
  end

  defp comma_locality(query) do
    case address_components(query) do
      [first | remaining] when remaining != [] ->
        if Regex.match?(~r/\d/u, first) and is_nil(leading_postal_component(first)) do
          Enum.find_value(remaining, fn component ->
            if locality_component?(component), do: normalize_locality(component)
          end)
        end

      _ ->
        nil
    end
  end

  defp address_components(query) do
    query
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp locality_component?(component) do
    String.length(component) <= 80 and not Regex.match?(~r/\d/u, component) and
      Regex.match?(~r/^[\p{L}\p{M}][\p{L}\p{M}'’ .-]+$/u, component)
  end

  defp address_like?(query), do: Regex.match?(~r/\d/u, query)

  defp bare_postcode?(query), do: Regex.match?(~r/^\d{4,6}$/u, String.trim(query))

  defp unsafe_number_first_postal?(query, locality, embedded_country, home_place) do
    case address_components(query) do
      [component] ->
        Regex.match?(~r/^\d/u, component) and is_nil(embedded_country) and
          is_nil(home_country_hint(locality, home_place))

      _components ->
        false
    end
  end

  defp word_count(text), do: text |> String.split(~r/\s+/u, trim: true) |> length()

  defp normalize_locality(locality) do
    locality |> String.replace(~r/\s+/u, " ") |> String.trim(" -–—|,;")
  end

  defp home_country_hint(locality, home_place) when is_map(home_place) do
    label = Map.get(home_place, :canonical_label) || Map.get(home_place, "canonical_label")
    country = Map.get(home_place, :country_code) || Map.get(home_place, "country_code")

    home_locality =
      if is_binary(label), do: label |> String.split(",", parts: 2) |> hd() |> String.trim()

    if same_place_name?(locality, home_locality) and is_binary(country) and
         String.length(country) == 2,
       do: String.upcase(country)
  end

  defp home_country_hint(_locality, _home_place), do: nil

  defp same_place_name?(left, right) when is_binary(left) and is_binary(right) do
    String.downcase(left) == String.downcase(right)
  end

  defp same_place_name?(_left, _right), do: false

  defp query_label(queries) do
    queries
    |> Enum.map(fn {query, _country_code, _selection} -> inspect(query) end)
    |> Enum.uniq()
    |> Enum.join(" or ")
  end

  defp route_destination(summary, calendar, travel_calendars) when is_binary(summary) do
    arrow_route_destination(summary) ||
      textual_route_destination(summary, calendar, travel_calendars)
  end

  defp route_destination(_summary, _calendar, _travel_calendars), do: nil

  defp arrow_route_destination(summary) do
    destination_after(summary, @arrow_route_separator)
  end

  defp textual_route_destination(summary, calendar, travel_calendars) do
    case Regex.split(@text_route_separator, summary, trim: true) do
      [_single] ->
        nil

      parts ->
        lead = parts |> Enum.drop(-1) |> Enum.join(" ")

        if matches?(lead, @transport_pattern) or travel_calendar?(calendar, travel_calendars),
          do: parts |> List.last() |> concise_location(),
          else: nil
    end
  end

  defp destination_after(summary, separator) do
    case Regex.split(separator, summary, trim: true) do
      [_single] -> nil
      parts -> parts |> List.last() |> concise_location()
    end
  end

  defp concise_location(value) do
    case bounded_location(value) do
      nil ->
        nil

      text ->
        if word_count(text) <= 12, do: text
    end
  end

  defp bounded_address_location(value) do
    case bounded_location(value) do
      text when is_binary(text) ->
        if word_count(text) > 12 and address_like?(text), do: text

      nil ->
        nil
    end
  end

  defp bounded_location(value) do
    case concise_text(value) do
      nil ->
        nil

      text ->
        text =
          text
          |> normalize_postal_lines()
          |> normalize_travel_annotation()
          |> trim_location_delimiters()

        if text != "" and String.length(text) <= 100 and not remote_location?(text),
          do: text
    end
  end

  defp concise_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp concise_text(_value), do: nil

  defp normalize_postal_lines(text) do
    if String.contains?(text, ["\n", "\r"]) and Regex.match?(~r/\d/u, text) do
      text
      |> String.replace(~r/\r\n?|\n/u, ", ")
      |> String.replace(~r/(?:,\s*){2,}/u, ", ")
    else
      text
    end
  end

  defp normalize_travel_annotation(text) do
    String.replace(text, @travel_annotation, "")
  end

  defp trim_location_delimiters(text) do
    Regex.replace(~r/\A[\h\-–—|,;]+|[\h\-–—|,;]+\z/u, text, "")
  end

  defp remote_location?(text) do
    String.contains?(text, ["\n", "\r", "@", "://"]) or
      Regex.match?(~r/\b(?:zoom|microsoft\s+teams|google\s+meet|webex)\b/iu, text)
  end

  defp matches?(nil, _pattern), do: false
  defp matches?(text, pattern), do: Regex.match?(pattern, text)

  defp valid_geo?(geo), do: geo_coordinates(geo) != nil

  defp geo_coordinates(geo) when is_map(geo) do
    latitude = value(geo, "latitude")
    longitude = value(geo, "longitude")

    if valid_coordinates?(latitude, longitude), do: {latitude, longitude}, else: nil
  end

  defp geo_coordinates(_geo), do: nil

  defp valid_coordinates?(latitude, longitude) do
    is_number(latitude) and latitude >= -90 and latitude <= 90 and
      is_number(longitude) and longitude >= -180 and longitude <= 180
  end

  defp calendar_name(calendar) when is_binary(calendar), do: concise_text(calendar)
  defp calendar_name(calendar) when is_map(calendar), do: concise_text(value(calendar, "name"))
  defp calendar_name(_calendar), do: nil

  defp travel_calendar?(nil, _travel_calendars), do: false

  defp travel_calendar?(calendar, travel_calendars) do
    MapSet.member?(travel_calendars, normalize_calendar(calendar))
  end

  defp normalize_calendars(calendars) when is_list(calendars) do
    calendars
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&normalize_calendar/1)
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  defp normalize_calendars(_calendars), do: MapSet.new()

  defp normalize_calendar(calendar), do: calendar |> String.trim() |> String.downcase()

  defp normalize_token(value) when is_atom(value),
    do: value |> Atom.to_string() |> String.upcase()

  defp normalize_token(value) when is_binary(value), do: value |> String.trim() |> String.upcase()
  defp normalize_token(_value), do: nil

  defp anchor_identity(anchor) do
    {
      DateTime.to_unix(anchor.effective_at, :microsecond),
      anchor.place.provider,
      anchor.place.provider_id,
      anchor.place.latitude,
      anchor.place.longitude
    }
  end

  defp event_ref(event) do
    case value(event, "uid") || value(event, "href") do
      reference when is_binary(reference) and reference != "" ->
        fingerprint =
          reference
          |> then(&:crypto.hash(:sha256, &1))
          |> Base.encode16(case: :lower)
          |> String.slice(0, 12)

        "calendar event #{fingerprint}"

      _ ->
        "unidentified calendar event"
    end
  end

  defp reason_text(%{__exception__: true} = exception), do: Exception.message(exception)
  defp reason_text(%{message: message}) when is_binary(message), do: String.slice(message, 0, 500)
  defp reason_text(reason) when is_binary(reason), do: String.slice(reason, 0, 500)
  defp reason_text(reason), do: reason |> inspect() |> String.slice(0, 500)

  defp value(map, string_key) do
    case Map.fetch(map, string_key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(string_key))
    end
  rescue
    ArgumentError -> Map.get(map, string_key)
  end
end
