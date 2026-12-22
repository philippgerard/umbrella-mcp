defmodule Mcp.Caldav.ICal do
  @moduledoc """
  Minimal iCalendar (RFC 5545) reader: pulls VEVENTs out of `calendar-data` and
  returns plain maps. Handles line unfolding, `NAME;PARAMS:VALUE` properties,
  the three DTSTART/DTEND forms (UTC `...Z`, `TZID=...` local via the tz db, and
  all-day `VALUE=DATE`), and TEXT unescaping.

  With a `window` ({win_start, win_end} UTC DateTimes), recurring events (RRULE)
  are expanded client-side via `Mcp.Caldav.Recur` (some servers ignore server-side
  `<c:expand>`), and every instance is clipped to the window. Without a window the
  master event is returned as-is.
  """
  alias Mcp.Caldav.Recur

  @doc """
  Parse VEVENTs into maps (string keys: uid, summary, start ISO UTC, end ISO UTC,
  location, description, all_day, status, transp, start_tzid, recurring,
  recurrence_id, geo, attendee_partstats). With `window`, recurrences are expanded
  and all instances clipped to [win_start, win_end].
  """
  def parse_events(ical, window \\ nil)

  def parse_events(ical, window) when is_binary(ical) do
    ical
    |> unfold()
    |> String.split("\n")
    |> vevent_blocks()
    |> Enum.map(&parse_vevent/1)
    |> Enum.flat_map(&materialize(&1, window))
  end

  def parse_events(_, _), do: []

  @doc """
  Parse VTODO components into maps with string keys. This is intentionally
  non-recurring: recurrence is retained as RRULE text for task clients to handle,
  while sync identity stays on the VTODO master.
  """
  def parse_todos(ical) when is_binary(ical) do
    ical
    |> unfold()
    |> String.split("\n")
    |> component_blocks("VTODO")
    |> Enum.map(&parse_vtodo/1)
  end

  def parse_todos(_), do: []

  @doc """
  Strict VTODO parser for sync. Invalid VCALENDAR wrappers, unterminated VTODOs,
  missing UID, or invalid date properties return `{:error, reason}`.
  """
  def parse_todos_strict(ical) when is_binary(ical) do
    lines = ical |> unfold() |> String.split("\n")

    with :ok <- validate_calendar_wrapper(lines),
         {:ok, blocks} <- component_blocks_strict(lines, "VTODO"),
         {:ok, todos} <- parse_vtodos_strict(blocks) do
      {:ok, todos}
    end
  rescue
    error -> {:error, "iCalendar parse failed: #{Exception.message(error)}"}
  catch
    kind, reason -> {:error, "iCalendar parse failed: #{kind}: #{inspect(reason)}"}
  end

  def parse_todos_strict(_), do: {:error, "iCalendar data must be text"}

  @doc """
  Parse calendar data for state-changing inference without silently dropping
  malformed VEVENTs. A structurally invalid VCALENDAR, an unterminated event,
  or an event with an invalid DTSTART/DTEND returns `{:error, reason}`.

  The public calendar read keeps using `parse_events/2` and remains best-effort;
  this strict form is for background reconciliation that must fail closed.
  """
  def parse_events_strict(ical, window \\ nil)

  def parse_events_strict(ical, window) when is_binary(ical) do
    lines = ical |> unfold() |> String.split("\n")

    with :ok <- validate_calendar_wrapper(lines),
         {:ok, blocks} <- vevent_blocks_strict(lines),
         {:ok, events} <- parse_vevents_strict(blocks) do
      {:ok, Enum.flat_map(events, &materialize(&1, window))}
    end
  rescue
    error -> {:error, "iCalendar parse failed: #{Exception.message(error)}"}
  catch
    kind, reason -> {:error, "iCalendar parse failed: #{kind}: #{inspect(reason)}"}
  end

  def parse_events_strict(_ical, _window), do: {:error, "iCalendar data must be text"}

  defp materialize(ev, nil), do: [shape(ev, ev.start_iso, ev.end_iso)]

  defp materialize(ev, {win_start, win_end}) do
    cond do
      ev.start_dt == nil ->
        []

      ev.rrule ->
        duration = if ev.end_dt, do: DateTime.diff(ev.end_dt, ev.start_dt, :second), else: 0

        ev.start_dt
        |> Recur.expand(duration, ev.rrule, ev.exdates, win_start, win_end)
        |> Enum.map(fn {s, e} -> shape(ev, DateTime.to_iso8601(s), DateTime.to_iso8601(e)) end)

      true ->
        end_dt = ev.end_dt || ev.start_dt

        if DateTime.compare(ev.start_dt, win_end) == :lt and
             DateTime.compare(end_dt, win_start) == :gt,
           do: [shape(ev, ev.start_iso, ev.end_iso)],
           else: []
    end
  end

  defp shape(ev, start_iso, end_iso) do
    %{
      "uid" => ev.uid,
      "summary" => ev.summary,
      "start" => start_iso,
      "end" => end_iso || start_iso,
      "location" => ev.location,
      "description" => ev.description,
      "all_day" => ev.all_day,
      "status" => ev.status,
      "transp" => ev.transp,
      "start_tzid" => ev.start_tzid,
      "recurring" => ev.recurring,
      "recurrence_id" => ev.recurrence_id,
      "geo" => ev.geo,
      "attendee_partstats" => ev.attendee_partstats
    }
  end

  # RFC 5545 line folding: a CRLF (or LF) followed by a space/tab continues the
  # previous line. Normalize CRLF first, then splice folds out.
  defp unfold(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.replace(~r/\n[ \t]/, "")
  end

  defp vevent_blocks(lines) do
    component_blocks(lines, "VEVENT")
  end

  defp component_blocks(lines, component) do
    begin_token = "BEGIN:" <> component
    end_token = "END:" <> component

    {blocks, _cur} =
      Enum.reduce(lines, {[], nil}, fn line, {blocks, cur} ->
        cond do
          String.trim(line) |> String.upcase() == begin_token ->
            {blocks, []}

          String.trim(line) |> String.upcase() == end_token and is_list(cur) ->
            {[Enum.reverse(cur) | blocks], nil}

          is_list(cur) ->
            {blocks, [line | cur]}

          true ->
            {blocks, cur}
        end
      end)

    Enum.reverse(blocks)
  end

  defp validate_calendar_wrapper(lines) do
    tokens = Enum.map(lines, &(String.trim(&1) |> String.upcase()))

    if "BEGIN:VCALENDAR" in tokens and "END:VCALENDAR" in tokens,
      do: :ok,
      else: {:error, "iCalendar data is missing its VCALENDAR wrapper"}
  end

  defp vevent_blocks_strict(lines) do
    component_blocks_strict(lines, "VEVENT")
  end

  defp component_blocks_strict(lines, component) do
    begin_token = "BEGIN:" <> component
    end_token = "END:" <> component

    result =
      Enum.reduce_while(lines, {:ok, [], nil}, fn line, {:ok, blocks, current} ->
        case String.trim(line) |> String.upcase() do
          ^begin_token when is_nil(current) ->
            {:cont, {:ok, blocks, []}}

          ^begin_token ->
            {:halt, {:error, "iCalendar contains a nested #{component}"}}

          ^end_token when is_list(current) ->
            {:cont, {:ok, [Enum.reverse(current) | blocks], nil}}

          ^end_token ->
            {:halt, {:error, "iCalendar contains an unmatched END:#{component}"}}

          _other when is_list(current) ->
            {:cont, {:ok, blocks, [line | current]}}

          _other ->
            {:cont, {:ok, blocks, current}}
        end
      end)

    case result do
      {:ok, _blocks, current} when is_list(current) ->
        {:error, "iCalendar contains an unterminated #{component}"}

      {:ok, blocks, nil} ->
        {:ok, Enum.reverse(blocks)}

      {:error, _reason} = error ->
        error
    end
  end

  defp parse_vevents_strict(blocks) do
    Enum.reduce_while(blocks, {:ok, []}, fn lines, {:ok, events} ->
      event = parse_vevent(lines)

      case validate_parsed_event(event, lines) do
        :ok -> {:cont, {:ok, [event | events]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, events} -> {:ok, Enum.reverse(events)}
      error -> error
    end
  end

  defp parse_vtodos_strict(blocks) do
    Enum.reduce_while(blocks, {:ok, []}, fn lines, {:ok, todos} ->
      todo = parse_vtodo(lines)

      case validate_parsed_todo(todo, lines) do
        :ok -> {:cont, {:ok, [todo | todos]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, todos} -> {:ok, Enum.reverse(todos)}
      error -> error
    end
  end

  defp validate_parsed_event(event, lines) do
    props = Enum.flat_map(lines, &parse_line/1)
    end_present? = find(props, "DTEND") != nil

    cond do
      is_nil(event.start_dt) ->
        {:error, "VEVENT has a missing or invalid DTSTART"}

      end_present? and is_nil(event.end_dt) ->
        {:error, "VEVENT has an invalid DTEND"}

      event.end_dt != nil and DateTime.compare(event.end_dt, event.start_dt) == :lt ->
        {:error, "VEVENT ends before it starts"}

      true ->
        :ok
    end
  end

  defp validate_parsed_todo(todo, lines) do
    props = Enum.flat_map(lines, &parse_line/1)

    cond do
      todo["uid"] in [nil, ""] ->
        {:error, "VTODO has a missing UID"}

      invalid_todo_datetime?(props) ->
        {:error, "VTODO has an invalid date property"}

      invalid_todo_status?(props) ->
        {:error, "VTODO has an invalid STATUS"}

      invalid_todo_integer?(props, "PRIORITY") ->
        {:error, "VTODO has an invalid PRIORITY"}

      invalid_todo_integer?(props, "SEQUENCE") ->
        {:error, "VTODO has an invalid SEQUENCE"}

      true ->
        :ok
    end
  end

  defp invalid_todo_status?(props) do
    case value_of(props, "STATUS") |> normalize_token() do
      nil -> false
      status -> status not in ["NEEDS-ACTION", "COMPLETED", "IN-PROCESS", "CANCELLED"]
    end
  end

  defp invalid_todo_integer?(props, name) do
    case value_of(props, name) do
      nil -> false
      value -> not valid_todo_integer?(name, value)
    end
  end

  defp invalid_todo_datetime?(props) do
    Enum.any?(["DUE", "DTSTART", "COMPLETED"], fn name ->
      prop = find(props, name)
      prop != nil and not valid_strict_dt?(prop)
    end)
  end

  defp valid_todo_integer?("PRIORITY", value) do
    case parse_strict_int(value) do
      {:ok, priority} -> priority >= 1 and priority <= 9
      :error -> false
    end
  end

  defp valid_todo_integer?("SEQUENCE", value) do
    case parse_strict_int(value) do
      {:ok, sequence} -> sequence >= 0
      :error -> false
    end
  end

  defp valid_todo_integer?(_name, value), do: match?({:ok, _integer}, parse_strict_int(value))

  defp parse_vevent(lines) do
    props = Enum.flat_map(lines, &parse_line/1)
    start_prop = find(props, "DTSTART")
    recurrence_prop = find(props, "RECURRENCE-ID")
    {start_iso, start_all_day, start_dt} = parse_dt(start_prop)
    {end_iso, _, end_dt} = parse_dt(find(props, "DTEND"))
    rrule = parse_rrule(value_of(props, "RRULE"))
    recurrence_id = parse_recurrence_id(recurrence_prop)

    %{
      uid: value_of(props, "UID"),
      summary: value_of(props, "SUMMARY") |> unescape(),
      location: value_of(props, "LOCATION") |> unescape(),
      description: value_of(props, "DESCRIPTION") |> unescape(),
      start_iso: start_iso,
      end_iso: end_iso,
      start_dt: start_dt,
      end_dt: end_dt,
      all_day: start_all_day,
      status: value_of(props, "STATUS") |> normalize_token(),
      transp: value_of(props, "TRANSP") |> normalize_token(),
      start_tzid: param_of(start_prop, "TZID"),
      recurring: rrule != nil or recurrence_prop != nil,
      recurrence_id: recurrence_id,
      geo: parse_geo(props),
      attendee_partstats: attendee_partstats(props),
      rrule: rrule,
      exdates: parse_exdates(props)
    }
  end

  defp parse_vtodo(lines) do
    props = Enum.flat_map(lines, &parse_line/1)
    {due_iso, _due_all_day, _due_dt} = parse_dt(find(props, "DUE"))
    {defer_iso, _defer_all_day, _defer_dt} = parse_dt(find(props, "DTSTART"))
    {completed_iso, _completed_all_day, _completed_dt} = parse_dt(find(props, "COMPLETED"))

    %{
      "uid" => value_of(props, "UID"),
      "title" => value_of(props, "SUMMARY") |> unescape(),
      "description" => value_of(props, "DESCRIPTION") |> unescape(),
      "status" => value_of(props, "STATUS") |> normalize_token(),
      "priority" => parse_int(value_of(props, "PRIORITY")),
      "defer_at" => defer_iso,
      "due_at" => due_iso,
      "completed_at" => completed_iso,
      "project" => value_of(props, "X-MCP-PROJECT") |> unescape(),
      "parent_id" => value_of(props, "RELATED-TO"),
      "tags" => parse_categories(value_of(props, "CATEGORIES")),
      "recurrence" => value_of(props, "RRULE"),
      "sequence" => parse_int(value_of(props, "SEQUENCE")) || 0
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] or v == [] end)
    |> Map.new()
  end

  # One property -> [{NAME, params_map, value}] (or [] for structural lines).
  defp parse_line(line) do
    case split_name_value(line) do
      {name_params, value} ->
        [name | params] = String.split(name_params, ";")
        [{String.upcase(name), parse_params(params), value}]

      :none ->
        []
    end
  end

  # Split on the first colon that is NOT inside a quoted param value.
  defp split_name_value(line), do: split_name_value(line, "", false)
  defp split_name_value("", _acc, _q), do: :none

  defp split_name_value(<<?", rest::binary>>, acc, q),
    do: split_name_value(rest, acc <> "\"", not q)

  defp split_name_value(<<?:, rest::binary>>, acc, false), do: {acc, rest}

  defp split_name_value(<<c::utf8, rest::binary>>, acc, q),
    do: split_name_value(rest, acc <> <<c::utf8>>, q)

  defp parse_params(params) do
    Map.new(params, fn p ->
      case String.split(p, "=", parts: 2) do
        [k, v] -> {String.upcase(k), String.trim(v, "\"")}
        [k] -> {String.upcase(k), ""}
      end
    end)
  end

  defp find(props, name), do: Enum.find(props, fn {n, _p, _v} -> n == name end)

  defp value_of(props, name) do
    case find(props, name) do
      {_n, _p, v} -> v
      nil -> nil
    end
  end

  defp param_of({_name, params, _value}, name), do: params[name]
  defp param_of(nil, _name), do: nil

  defp normalize_token(nil), do: nil

  defp normalize_token(value) do
    case value |> String.trim() |> String.upcase() do
      "" -> nil
      token -> token
    end
  end

  defp parse_recurrence_id(nil), do: nil

  defp parse_recurrence_id({_name, _params, raw} = prop) do
    case parse_dt(prop) do
      {nil, _all_day, _dt} -> raw
      {iso, _all_day, _dt} -> iso
    end
  end

  defp attendee_partstats(props) do
    values =
      props
      |> Enum.filter(fn {name, _params, _value} -> name == "ATTENDEE" end)
      |> Enum.map(fn {_name, params, _value} -> normalize_token(params["PARTSTAT"]) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if values == [], do: nil, else: values
  end

  # RFC 5545 GEO is `latitude;longitude`. Apple Calendar commonly supplies the
  # equivalent as `X-APPLE-STRUCTURED-LOCATION:geo:latitude,longitude` instead.
  # Normalize both to the same small coordinate map and retain only the property
  # name as provenance (not attendee identities or other structured parameters).
  defp parse_geo(props) do
    with nil <- geo_property(find(props, "GEO"), "GEO") do
      geo_property(find(props, "X-APPLE-STRUCTURED-LOCATION"), "X-APPLE-STRUCTURED-LOCATION")
    end
  end

  defp geo_property(nil, _source), do: nil

  defp geo_property({_name, _params, value}, "GEO") do
    case String.split(String.trim(value), ";", parts: 2) do
      [latitude, longitude] -> coordinate_map(latitude, longitude, "GEO")
      _ -> nil
    end
  end

  defp geo_property({_name, _params, value}, source) do
    case Regex.run(
           ~r/^geo:([+-]?(?:\d+(?:\.\d+)?|\.\d+)),([+-]?(?:\d+(?:\.\d+)?|\.\d+))(?:[;?].*)?$/i,
           String.trim(value),
           capture: :all_but_first
         ) do
      [latitude, longitude] -> coordinate_map(latitude, longitude, source)
      _ -> nil
    end
  end

  defp coordinate_map(latitude, longitude, source) do
    with {lat, ""} <- Float.parse(String.trim(latitude)),
         {lon, ""} <- Float.parse(String.trim(longitude)),
         true <- lat >= -90.0 and lat <= 90.0,
         true <- lon >= -180.0 and lon <= 180.0 do
      %{"latitude" => lat, "longitude" => lon, "source" => source}
    else
      _ -> nil
    end
  end

  defp parse_rrule(nil), do: nil
  defp parse_rrule(""), do: nil
  defp parse_rrule(raw), do: parse_params(String.split(raw, ";"))

  defp parse_int(nil), do: nil

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {i, _} -> i
      _ -> nil
    end
  end

  defp parse_strict_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {i, ""} -> {:ok, i}
      _ -> :error
    end
  end

  defp parse_categories(nil), do: []

  defp parse_categories(raw) do
    raw
    |> String.split(",")
    |> Enum.map(&(unescape(&1) |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  # EXDATE may repeat and each may carry comma-separated dates. Collect them all
  # as UTC DateTimes (matching how Recur compares instance starts).
  defp parse_exdates(props) do
    props
    |> Enum.filter(fn {n, _p, _v} -> n == "EXDATE" end)
    |> Enum.flat_map(fn {_n, params, value} ->
      value
      |> String.split(",")
      |> Enum.map(fn v -> elem(parse_dt({"EXDATE", params, v}), 2) end)
    end)
    |> Enum.reject(&is_nil/1)
  end

  # ── datetime forms -> {iso, all_day?, DateTime|nil} ────────────────────────────

  defp parse_dt(nil), do: {nil, false, nil}

  defp parse_dt({_name, params, value}) do
    cond do
      params["VALUE"] == "DATE" -> from_date(value)
      String.ends_with?(value, "Z") -> from_utc(value)
      params["TZID"] -> from_tzid(value, params["TZID"])
      true -> from_utc(value <> "Z")
    end
  end

  defp valid_strict_dt?({_name, params, value}) do
    cond do
      params["VALUE"] == "DATE" ->
        strict_date(value) != nil

      params["TZID"] ->
        strict_tzid(value, params["TZID"]) != nil

      String.ends_with?(value, "Z") ->
        strict_utc(value) != nil

      true ->
        strict_utc(value <> "Z") != nil
    end
  end

  defp from_date(<<y::binary-4, mo::binary-2, d::binary-2, _::binary>>) do
    case Date.from_iso8601("#{y}-#{mo}-#{d}") do
      {:ok, date} ->
        dt = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
        {DateTime.to_iso8601(dt), true, dt}

      _ ->
        {nil, true, nil}
    end
  end

  defp from_date(_), do: {nil, true, nil}

  defp from_utc(value) do
    case naive(value) do
      nil ->
        {nil, false, nil}

      ndt ->
        dt = DateTime.from_naive!(ndt, "Etc/UTC")
        {DateTime.to_iso8601(dt), false, dt}
    end
  end

  defp from_tzid(value, tzid) do
    with ndt when not is_nil(ndt) <- naive(value),
         {:ok, dt} <- to_utc(DateTime.from_naive(ndt, tzid)) do
      {DateTime.to_iso8601(dt), false, dt}
    else
      _ -> from_utc(value <> "Z")
    end
  end

  defp to_utc({:ok, dt}), do: {:ok, DateTime.shift_zone!(dt, "Etc/UTC")}
  defp to_utc({:ambiguous, dt, _}), do: {:ok, DateTime.shift_zone!(dt, "Etc/UTC")}
  defp to_utc({:gap, _, dt}), do: {:ok, DateTime.shift_zone!(dt, "Etc/UTC")}
  defp to_utc(_), do: :error

  defp strict_date(<<y::binary-4, mo::binary-2, d::binary-2>>) do
    case Date.from_iso8601("#{y}-#{mo}-#{d}") do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp strict_date(_), do: nil

  defp strict_utc(value) do
    with ndt when not is_nil(ndt) <- strict_naive_utc(value) do
      DateTime.from_naive!(ndt, "Etc/UTC")
    end
  end

  defp strict_tzid(value, tzid) do
    with ndt when not is_nil(ndt) <- strict_naive(value),
         {:ok, dt} <- to_utc(DateTime.from_naive(ndt, tzid)) do
      dt
    else
      _ -> nil
    end
  end

  defp strict_naive_utc(
         <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           "Z">>
       ) do
    strict_naive_parts(y, mo, d, h, mi, s)
  end

  defp strict_naive_utc(_), do: nil

  defp strict_naive(
         <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2>>
       ) do
    strict_naive_parts(y, mo, d, h, mi, s)
  end

  defp strict_naive(_), do: nil

  defp strict_naive_parts(y, mo, d, h, mi, s) do
    with {yy, ""} <- Integer.parse(y),
         {mm, ""} <- Integer.parse(mo),
         {dd, ""} <- Integer.parse(d),
         {hh, ""} <- Integer.parse(h),
         {min, ""} <- Integer.parse(mi),
         {ss, ""} <- Integer.parse(s),
         {:ok, ndt} <- NaiveDateTime.new(yy, mm, dd, hh, min, ss) do
      ndt
    else
      _ -> nil
    end
  end

  defp naive(
         <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           _::binary>>
       ) do
    with {yy, _} <- Integer.parse(y),
         {mm, _} <- Integer.parse(mo),
         {dd, _} <- Integer.parse(d),
         {hh, _} <- Integer.parse(h),
         {min, _} <- Integer.parse(mi),
         {ss, _} <- Integer.parse(s),
         {:ok, ndt} <- NaiveDateTime.new(yy, mm, dd, hh, min, ss) do
      ndt
    else
      _ -> nil
    end
  end

  defp naive(_), do: nil

  # ── TEXT unescaping ───────────────────────────────────────────────────────────

  defp unescape(nil), do: nil

  defp unescape(s) do
    s
    |> String.replace(~r/\\[nN]/, "\n")
    |> String.replace("\\,", ",")
    |> String.replace("\\;", ";")
    |> String.replace("\\\\", "\\")
  end

  # ── serialize (write path) ─────────────────────────────────────────────────────

  @doc """
  Build a single-VEVENT VCALENDAR document from a field map (atom keys: `:uid`,
  `:summary`, `:start_dt`/`:end_dt` DateTimes, `:location`, `:description`,
  `:all_day`). Returns `{uid, ical_string}` (CRLF line endings, RFC 5545 folding +
  TEXT escaping). Timed events serialize DTSTART/DTEND in UTC; all-day events use
  `VALUE=DATE` with an exclusive DTEND (the day after the last day).
  """
  def build_vevent(ev) do
    all_day = ev[:all_day] == true

    # Sanitize the UID: it is interpolated raw into a content line, so a CR/LF in
    # an agent-supplied uid (on update) could inject spoofed VEVENT components.
    uid =
      case ev[:uid] do
        u when is_binary(u) and u != "" -> String.replace(u, ["\r", "\n"], "")
        _ -> Ecto.UUID.generate() <> "@mcp-umbrella"
      end

    body =
      [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//mcp-umbrella//caldav//EN",
        "CALSCALE:GREGORIAN",
        "BEGIN:VEVENT",
        "UID:#{uid}",
        "DTSTAMP:#{utc_stamp(DateTime.utc_now())}",
        dtstart_line(ev[:start_dt], all_day),
        dtend_line(ev[:end_dt], all_day)
      ] ++
        prop("SUMMARY", ev[:summary]) ++
        prop("LOCATION", ev[:location]) ++
        prop("DESCRIPTION", ev[:description]) ++
        ["END:VEVENT", "END:VCALENDAR"]

    ical = body |> Enum.map(&fold/1) |> Enum.join("\r\n") |> Kernel.<>("\r\n")
    {uid, ical}
  end

  @doc """
  Build a single-VTODO VCALENDAR document. Atom keys mirror the Todos context:
  `:uid`, `:title`, `:description`, `:status`, `:priority`, `:defer_at`,
  `:due_at`, `:completed_at`, `:project`, `:parent_id`, `:tags`, `:recurrence`,
  and `:sequence`.
  """
  def build_vtodo(todo) do
    uid =
      case todo[:uid] do
        u when is_binary(u) and u != "" -> String.replace(u, ["\r", "\n"], "")
        _ -> Ecto.UUID.generate() <> "@mcp-umbrella"
      end

    body =
      [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//mcp-umbrella//caldav//EN",
        "CALSCALE:GREGORIAN",
        "BEGIN:VTODO",
        "UID:#{uid}",
        "DTSTAMP:#{utc_stamp(DateTime.utc_now())}",
        "SEQUENCE:#{todo[:sequence] || 0}"
      ] ++
        prop("SUMMARY", todo[:title] || todo[:summary]) ++
        prop("DESCRIPTION", todo[:description]) ++
        prop("STATUS", todo_status(todo[:status])) ++
        int_prop("PRIORITY", todo[:priority]) ++
        dt_prop("DTSTART", todo[:defer_at]) ++
        dt_prop("DUE", todo[:due_at]) ++
        dt_prop("COMPLETED", todo[:completed_at]) ++
        prop("X-MCP-PROJECT", todo[:project]) ++
        prop("RELATED-TO", todo[:parent_id]) ++
        categories_prop(todo[:tags]) ++
        recurrence_prop(todo[:recurrence]) ++
        ["END:VTODO", "END:VCALENDAR"]

    ical = body |> Enum.map(&fold/1) |> Enum.join("\r\n") |> Kernel.<>("\r\n")
    {uid, ical}
  end

  defp todo_status(nil), do: nil
  defp todo_status("open"), do: "NEEDS-ACTION"
  defp todo_status("proposed"), do: "NEEDS-ACTION"
  defp todo_status("in_progress"), do: "IN-PROCESS"
  defp todo_status("completed"), do: "COMPLETED"
  defp todo_status("cancelled"), do: "CANCELLED"
  defp todo_status(other) when is_binary(other), do: other |> String.trim() |> String.upcase()

  defp int_prop(_name, nil), do: []
  defp int_prop(name, val) when is_integer(val), do: ["#{name}:#{val}"]
  defp int_prop(name, val) when is_binary(val), do: ["#{name}:#{val}"]

  defp dt_prop(_name, nil), do: []
  defp dt_prop(name, %DateTime{} = dt), do: ["#{name}:#{utc_stamp(dt)}"]

  defp categories_prop(tags) when is_list(tags) and tags != [],
    do: ["CATEGORIES:" <> (tags |> Enum.map(&escape_text/1) |> Enum.join(","))]

  defp categories_prop(_), do: []

  defp recurrence_prop(nil), do: []
  defp recurrence_prop(""), do: []
  defp recurrence_prop(raw), do: ["RRULE:#{String.replace(to_string(raw), ["\r", "\n"], "")}"]

  defp dtstart_line(%DateTime{} = dt, true),
    do: "DTSTART;VALUE=DATE:#{date_stamp(DateTime.to_date(dt))}"

  defp dtstart_line(%DateTime{} = dt, false), do: "DTSTART:#{utc_stamp(dt)}"

  defp dtend_line(%DateTime{} = dt, true),
    do: "DTEND;VALUE=DATE:#{date_stamp(dt |> DateTime.to_date() |> Date.add(1))}"

  defp dtend_line(%DateTime{} = dt, false), do: "DTEND:#{utc_stamp(dt)}"

  defp utc_stamp(%DateTime{} = dt),
    do: dt |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y%m%dT%H%M%SZ")

  defp date_stamp(%Date{} = d), do: Calendar.strftime(d, "%Y%m%d")

  defp prop(_name, nil), do: []
  defp prop(_name, ""), do: []
  defp prop(name, val), do: ["#{name}:#{escape_text(val)}"]

  defp escape_text(s) do
    s
    |> to_string()
    |> String.replace("\\", "\\\\")
    # Collapse every newline form (incl. a bare CR) to an escaped "\n" so no raw
    # CR/LF survives into the content line — our own unfold/1 treats CR as a line
    # boundary, so an un-escaped CR would let injected text spoof VEVENTs.
    |> String.replace(["\r\n", "\r", "\n"], "\\n")
    |> String.replace(",", "\\,")
    |> String.replace(";", "\\;")
  end

  # RFC 5545 line folding: split into <=73-byte chunks at grapheme boundaries,
  # joined with CRLF + a leading space (the continuation marker, +1 byte <= 75).
  defp fold(line) do
    if byte_size(line) <= 75 do
      line
    else
      line |> chunk_by_bytes(73) |> Enum.join("\r\n ")
    end
  end

  defp chunk_by_bytes(str, max) do
    {chunks, cur, _n} =
      str
      |> String.graphemes()
      |> Enum.reduce({[], "", 0}, fn g, {chunks, cur, n} ->
        gb = byte_size(g)
        if n + gb > max, do: {[cur | chunks], g, gb}, else: {chunks, cur <> g, n + gb}
      end)

    Enum.reverse([cur | chunks])
  end
end
