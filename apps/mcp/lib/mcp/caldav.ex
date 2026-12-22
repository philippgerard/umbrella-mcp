defmodule Mcp.Caldav do
  @moduledoc """
  CalDAV context (ported from the earlier TypeScript server). A hand-rolled client: Basic-auth
  PROPFIND discovery, REPORT reads, and ETag-preconditioned VEVENT/VTODO writes
  over `Mcp.Finch`. Replay-safe reads get one immediate retry when the transport
  reports a closed socket; writes never retry because their remote outcome may
  be uncertain. Multistatus parsing uses `Mcp.Caldav.Xml` and
  `Mcp.Caldav.ICal` calendar parsing/building. Stateless (no repo).

  Config comes from `:mcp, :caldav_*` (CALDAV_BASE_URL/USERNAME/PASSWORD, optional
  CALDAV_REQUEST_TIMEOUT_MS, CALDAV_MAX_RESPONSE_BYTES,
  CALDAV_XML_MAX_TEXT_BYTES, CALDAV_XML_MAX_HEAP_WORDS, and
  CALDAV_XML_PARSE_TIMEOUT_MS); when unset, calls return a clear "not
  configured" error. The tool layer approval-gates sensitive VEVENT
  update/delete effects; the Todos context owns VTODO sync policy and local
  durability.
  """
  alias Mcp.Caldav.Xml
  alias Mcp.Caldav.ICal

  @default_timeout 15_000
  @default_max_response_bytes 25 * 1024 * 1024
  @default_max_xml_text_bytes 256 * 1024
  @default_max_xml_heap_words 4_000_000
  @default_xml_parse_timeout_ms 5_000
  @dav_read_concurrency 4
  @task_scheduling_margin_ms 1_000

  # ── public API ────────────────────────────────────────────────────────────────

  @doc "List VEVENT-capable calendars. Returns {:ok, [%{id,name,url,color}]} | {:error, msg}."
  def list_calendars do
    with {:ok, home} <- calendar_home(),
         {:ok, xml} <- propfind(home, "1", calendars_propfind_body()),
         {:ok, responses} <- Xml.parse_multistatus_strict(xml) do
      cals =
        responses
        |> Enum.filter(&calendar?/1)
        |> Enum.map(fn r ->
          url = resolve(home, r.href)
          %{"id" => url, "name" => r.displayname || url, "url" => url, "color" => r.color}
        end)
        |> drop_nil_fields()

      {:ok, cals}
    end
  end

  @doc "List VTODO-capable calendars. Same shape as list_calendars/0."
  def list_todo_calendars do
    with {:ok, home} <- calendar_home(),
         {:ok, xml} <- propfind(home, "1", calendars_propfind_body()),
         {:ok, responses} <- Xml.parse_multistatus_strict(xml) do
      cals =
        responses
        |> Enum.filter(&todo_calendar?/1)
        |> Enum.map(fn r ->
          url = resolve(home, r.href)
          %{"id" => url, "name" => r.displayname || url, "url" => url, "color" => r.color}
        end)
        |> drop_nil_fields()

      {:ok, cals}
    end
  end

  @doc """
  Events overlapping [start, end] across all (or one) calendar, sorted by start.
  `opts`: %{start: DateTime, end: DateTime, calendar: name|url|nil}.
  """
  def get_events(%{start: _start_dt, end: _end_dt} = opts) do
    with {:ok, %{events: events}} <- get_events_detailed(opts) do
      {:ok, events}
    end
  end

  @doc """
  Event read with explicit per-calendar outcomes.

  Takes the same options as `get_events/1` and returns:

      {:ok,
       %{
         events: [event],
         calendar_results: [
           %{calendar: calendar, status: :ok, event_count: non_neg_integer} |
             %{calendar: calendar, status: :error, error: String.t()}
         ],
         complete?: boolean
       }}

  Unlike `get_events/1`, a failed calendar is therefore distinguishable from a
  genuinely empty calendar. Discovery/configuration failures remain top-level
  errors. This is intended for background inference jobs which must not rewrite
  state from a partial CalDAV view. The MCP read tool exposes this result when
  `detailed=true`; its default mode keeps the existing best-effort
  `get_events/1` response for compatibility.
  """
  def get_events_detailed(%{start: start_dt, end: end_dt} = opts) do
    with {:ok, cals} <- list_calendars() do
      cal_filter = opts[:calendar]

      targets =
        if cal_filter,
          do: Enum.filter(cals, &(&1["url"] == cal_filter or &1["name"] == cal_filter)),
          else: cals

      results = event_results(targets, start_dt, end_dt)

      events =
        results
        |> Enum.flat_map(& &1.events)
        |> Enum.sort_by(& &1["start"])

      calendar_results = Enum.map(results, &Map.drop(&1, [:events, :range_limited?]))

      {:ok,
       %{
         events: events,
         calendar_results: calendar_results,
         # An empty discovery result is not authoritative enough for destructive
         # location reconciliation: a transient DAV response that lists no
         # calendars must not masquerade as "no travel events".
         complete?: targets != [] and Enum.all?(results, &(&1.status == :ok))
       }}
    end
  end

  @doc """
  Read a timeline's ordered daily windows with one discovery and one range
  REPORT per calendar. Subdivide only a collection whose range exceeds a
  provider or local response limit, stopping at the caller's single-day windows.
  """
  def get_events_for_days([_ | _] = windows) do
    with {:ok, calendars} <- list_calendars() do
      {:ok, calendar_reports(calendars, windows)}
    end
  end

  defp calendar_reports(calendars, [{start_dt, _} | _] = windows) do
    {_, end_dt} = List.last(windows)

    calendars
    |> event_results(start_dt, end_dt)
    |> Enum.flat_map(fn result ->
      if length(windows) > 1 and result[:range_limited?] == true do
        {left, right} = Enum.split(windows, div(length(windows), 2))

        reports =
          calendar_reports([result.calendar], left) ++ calendar_reports([result.calendar], right)

        reconcile_split_reports(reports, result.events)
      else
        [%{windows: windows, events: result.events, complete?: result.status == :ok}]
      end
    end)
  end

  defp reconcile_split_reports(reports, parent_events) do
    # Use the most recently observed version of an occurrence spanning REPORTs.
    # A complete child also establishes absence: it never inherits parent rows.
    latest =
      Map.new(parent_events ++ Enum.flat_map(reports, & &1.events), &{occurrence_key(&1), &1})

    Enum.map(reports, fn report ->
      events = if report.complete?, do: report.events, else: report.events ++ parent_events
      keys = Enum.uniq(Enum.map(events, &occurrence_key/1))
      %{report | events: Enum.map(keys, &Map.fetch!(latest, &1))}
    end)
  end

  defp occurrence_key(%{"href" => href, "uid" => uid} = event)
       when is_binary(uid) and uid != "" do
    # A changed ETag or title still describes the same occurrence. Server-
    # expanded overrides have a RECURRENCE-ID; locally expanded rules use DTSTART.
    instance = event["recurrence_id"] || if(event["recurring"], do: event["start"])
    {href, uid, instance}
  end

  defp occurrence_key(event), do: event

  defp event_results(targets, start_dt, end_dt) do
    targets
    |> Task.async_stream(fn c -> fetch_events_strict(c, start_dt, end_dt) end,
      max_concurrency: @dav_read_concurrency,
      timeout: dav_task_budget_ms(),
      on_timeout: :kill_task
    )
    |> Enum.zip(targets)
    |> Enum.map(fn
      {{:ok, {:ok, events}}, cal} ->
        %{calendar: cal, status: :ok, event_count: length(events), events: events}

      {{:ok, {:range_limit, events, error}}, cal} ->
        %{calendar: cal, status: :error, error: error, events: events, range_limited?: true}

      {{:ok, {:partial, events, error}}, cal} ->
        %{calendar: cal, status: :error, error: error, events: events}

      {{:ok, {:error, error}}, cal} ->
        %{calendar: cal, status: :error, error: error, events: []}

      {{:exit, _reason}, cal} ->
        %{
          calendar: cal,
          status: :error,
          error: "CalDAV calendar fetch timed out or exited",
          events: []
        }
    end)
  end

  @doc "The next `count` events (<=20) from now across the next 7 days."
  def get_upcoming(count, calendar) do
    limit = count |> min(20) |> max(0)
    now = DateTime.utc_now()
    week_out = DateTime.add(now, 7 * 24 * 3600, :second)

    with {:ok, events} <- get_events(%{start: now, end: week_out, calendar: calendar}) do
      {:ok, Enum.take(events, limit)}
    end
  end

  @doc """
  Delete an event by its (absolute) href. `etag` is sent as `If-Match` so a
  concurrent change is caught: a 412 (precondition failed) or 404 (already gone)
  is reported as `{:error, :drift}` — the §13.5 executor re-stage signal. Only
  ever called from the approved-action executor, never inline from the tool.
  """
  def delete_event(href, etag) when is_binary(href) do
    with :ok <- ensure_on_base_origin(href),
         {:ok, user, pass} <- credentials() do
      base = [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]
      headers = if etag in [nil, ""], do: base, else: [{"if-match", quote_etag(etag)} | base]

      case caldav_request(:delete, href, headers, nil) do
        {:ok, %Finch.Response{status: s}} when s in 200..299 ->
          {:ok, %{"deleted" => true, "href" => href, "status" => s}}

        {:ok, %Finch.Response{status: s}} when s in [404, 412] ->
          {:error, :drift}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CalDAV DELETE -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CalDAV DELETE failed: #{Exception.message(e)}"}
      end
    else
      :error -> {:error, "CalDAV is not configured."}
      {:error, _} = err -> err
    end
  end

  @doc """
  Detailed VTODO read across all VTODO-capable calendars or one calendar.
  Returns complete?: false when any calendar fails or discovery finds no targets.
  """
  def get_todos_detailed(opts \\ %{}) do
    with {:ok, cals} <- list_todo_calendars() do
      cal_filter = opts[:calendar] || opts["calendar"]

      targets =
        if cal_filter,
          do: Enum.filter(cals, &(&1["url"] == cal_filter or &1["name"] == cal_filter)),
          else: cals

      results =
        targets
        |> Task.async_stream(&fetch_todos_strict/1,
          max_concurrency: @dav_read_concurrency,
          timeout: dav_task_budget_ms(),
          on_timeout: :kill_task
        )
        |> Enum.zip(targets)
        |> Enum.map(fn
          {{:ok, {:ok, todos}}, cal} ->
            %{calendar: cal, status: :ok, todo_count: length(todos), todos: todos}

          {{:ok, {:partial, todos, error}}, cal} ->
            %{calendar: cal, status: :error, error: error, todos: todos}

          {{:ok, {:error, error}}, cal} ->
            %{calendar: cal, status: :error, error: error, todos: []}

          {{:exit, _reason}, cal} ->
            %{
              calendar: cal,
              status: :error,
              error: "CalDAV VTODO fetch timed out or exited",
              todos: []
            }
        end)

      todos = Enum.flat_map(results, & &1.todos)
      calendar_results = Enum.map(results, &Map.delete(&1, :todos))

      {:ok,
       %{
         todos: todos,
         calendar_results: calendar_results,
         complete?: targets != [] and Enum.all?(results, &(&1.status == :ok))
       }}
    end
  end

  @doc """
  Resolve a VTODO create at staging time. The returned action contains the exact
  href and serialized iCalendar bytes that the approval executor will PUT with
  `If-None-Match: *`.
  """
  def prepare_create_todo(%{} = todo, calendars \\ nil) do
    with {:ok, cal} <- resolve_todo_calendar(todo[:calendar] || todo["calendar"], calendars),
         {uid, ical} <- ICal.build_vtodo(todo),
         href = todo_resource_href(cal["url"], uid) do
      {:ok,
       %{
         "operation" => "create",
         "href" => href,
         "if_none_match" => "*",
         "ical" => ical,
         "uid" => uid,
         "calendar" => cal["name"],
         "calendar_url" => cal["url"],
         "sequence" => todo[:sequence] || todo["sequence"] || 0
       }}
    end
  end

  @doc """
  Create a VTODO in a VTODO-capable calendar. Uses PUT with If-None-Match: *.
  """
  def create_todo(%{} = todo) do
    with {:ok, action} <- prepare_create_todo(todo) do
      case execute_todo_action(action) do
        {:ok, remote} ->
          {:ok,
           %{
             "uid" => action["uid"],
             "href" => remote["href"] || action["href"],
             "etag" => remote["etag"],
             "calendar" => action["calendar"],
             "calendar_url" => action["calendar_url"],
             "sequence" => action["sequence"]
           }}

        {:precondition, s} ->
          {:error, "could not create todo (precondition failed: HTTP #{s})"}

        {:error, msg} ->
          {:error, msg}
      end
    end
  end

  @doc """
  Resolve a VTODO update at staging time. The returned action contains the exact
  iCalendar bytes and ETag that the executor will PUT with `If-Match`.
  """
  def prepare_update_todo(href, %{} = todo, etag)
      when is_binary(href) and is_binary(etag) and etag != "" do
    with :ok <- ensure_on_base_origin(href),
         current_sequence = todo[:sequence] || todo["sequence"] || 0,
         todo = Map.put(todo, :sequence, current_sequence + 1),
         {uid, ical} <- ICal.build_vtodo(todo) do
      {:ok,
       %{
         "operation" => "update",
         "href" => href,
         "if_match" => etag,
         "ical" => ical,
         "uid" => uid,
         "calendar" =>
           todo[:calendar_name] || todo["calendar_name"] || todo[:calendar] || todo["calendar"],
         "calendar_url" => todo[:calendar_url] || todo["calendar_url"],
         "sequence" => current_sequence + 1
       }}
    end
  end

  def prepare_update_todo(href, %{}, etag) when is_binary(href) and etag in [nil, ""],
    do: {:error, :missing_etag}

  @doc "Update a VTODO with If-Match. 404/412 returns {:error, :drift}."
  def update_todo(href, %{} = todo, etag)
      when is_binary(href) and is_binary(etag) and etag != "" do
    with {:ok, action} <- prepare_update_todo(href, todo, etag) do
      case execute_todo_action(action) do
        {:ok, remote} ->
          {:ok,
           %{
             "updated" => true,
             "uid" => action["uid"],
             "href" => remote["href"] || action["href"],
             "etag" => remote["etag"],
             "calendar" => action["calendar"],
             "calendar_url" => action["calendar_url"],
             "sequence" => action["sequence"]
           }}

        {:precondition, _s} ->
          {:error, :drift}

        {:error, msg} ->
          {:error, msg}
      end
    end
  end

  def update_todo(href, %{}, etag) when is_binary(href) and etag in [nil, ""],
    do: {:error, :missing_etag}

  @doc """
  Resolve a VTODO delete at staging time. The returned action contains the exact
  href and ETag that the executor will DELETE with `If-Match`.
  """
  def prepare_delete_todo(href, etag) when is_binary(href) and is_binary(etag) and etag != "" do
    with :ok <- ensure_on_base_origin(href) do
      {:ok, %{"operation" => "delete", "href" => href, "if_match" => etag}}
    end
  end

  def prepare_delete_todo(href, etag) when is_binary(href) and etag in [nil, ""],
    do: {:error, :missing_etag}

  @doc "Delete a VTODO with If-Match. 404 is idempotent success; 412 is drift."
  def delete_todo(href, etag) when is_binary(href) and is_binary(etag) and etag != "" do
    with {:ok, action} <- prepare_delete_todo(href, etag),
         {:ok, user, pass} <- credentials() do
      base = [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]
      headers = [{"if-match", quote_etag(action["if_match"])} | base]

      case caldav_request(:delete, action["href"], headers, nil) do
        {:ok, %Finch.Response{status: s}} when s in 200..299 ->
          {:ok, %{"deleted" => true, "href" => action["href"], "status" => s}}

        {:ok, %Finch.Response{status: 404}} ->
          {:ok,
           %{"deleted" => true, "href" => action["href"], "status" => 404, "idempotent" => true}}

        {:ok, %Finch.Response{status: 412}} ->
          {:error, :drift}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CalDAV DELETE todo -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CalDAV DELETE todo failed: #{Exception.message(e)}"}
      end
    else
      :error -> {:error, "CalDAV is not configured."}
      {:error, _} = err -> err
    end
  end

  def delete_todo(href, etag) when is_binary(href) and etag in [nil, ""],
    do: {:error, :missing_etag}

  @doc """
  Execute a staged VTODO action. The action must already contain the full href,
  serialized bytes, and precondition headers prepared before approval.
  """
  def execute_todo_action(%{"operation" => "create", "href" => href, "ical" => ical} = action)
      when is_binary(href) and is_binary(ical) do
    with :ok <- ensure_on_base_origin(href) do
      put_todo(href, ical, [{"if-none-match", "*"}], action["calendar_url"])
    end
  end

  def execute_todo_action(
        %{
          "operation" => "update",
          "href" => href,
          "ical" => ical,
          "if_match" => etag
        } = action
      )
      when is_binary(href) and is_binary(ical) do
    with :ok <- ensure_on_base_origin(href) do
      put_todo(href, ical, [{"if-match", quote_etag(etag)}], action["calendar_url"])
    end
  end

  def execute_todo_action(%{"operation" => "delete", "href" => href, "if_match" => etag})
      when is_binary(href) and is_binary(etag) do
    with :ok <- ensure_on_base_origin(href),
         {:ok, user, pass} <- credentials() do
      headers = [
        {"if-match", quote_etag(etag)},
        {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}
      ]

      case caldav_request(:delete, href, headers, nil) do
        {:ok, %Finch.Response{status: s}} when s in 200..299 ->
          {:ok, %{"deleted" => true, "href" => href, "status" => s}}

        {:ok, %Finch.Response{status: 404}} ->
          {:ok, %{"deleted" => true, "href" => href, "status" => 404, "idempotent" => true}}

        {:ok, %Finch.Response{status: 412}} ->
          {:precondition, 412}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CalDAV DELETE todo -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CalDAV DELETE todo failed: #{Exception.message(e)}"}
      end
    else
      :error -> {:error, "CalDAV is not configured."}
      {:error, _} = err -> err
    end
  end

  @doc false
  def fetch_todo_resource(href) when is_binary(href) do
    with :ok <- ensure_on_base_origin(href),
         {:ok, user, pass} <- credentials() do
      headers = [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]

      case caldav_request(:get, href, headers, nil) do
        {:ok, %Finch.Response{status: status, body: body, headers: response_headers}}
        when status in 200..299 ->
          {:ok, %{"ical" => body, "etag" => etag_header(response_headers)}}

        {:ok, %Finch.Response{status: status, body: body}} ->
          {:error,
           "CalDAV GET todo #{href} -> HTTP #{status}: #{String.slice(body || "", 0, 200)}"}

        {:error, error} ->
          {:error, "CalDAV GET todo failed: #{Exception.message(error)}"}
      end
    else
      :error -> {:error, "CalDAV is not configured."}
      {:error, _} = error -> error
    end
  end

  @doc false
  def find_todo_resource(calendar_url, uid)
      when is_binary(calendar_url) and is_binary(uid) and uid != "" do
    with :ok <- ensure_on_base_origin(calendar_url),
         {:ok, todos} <- fetch_todos_strict(%{"name" => nil, "url" => calendar_url}) do
      case Enum.filter(todos, &(&1["uid"] == uid)) do
        [todo] -> validate_found_todo(todo, calendar_url)
        [] -> {:error, :not_found}
        _many -> {:error, :ambiguous}
      end
    else
      {:partial, _todos, _reason} -> {:error, :partial}
      {:error, _reason} -> {:error, :provider}
    end
  end

  def find_todo_resource(_calendar_url, _uid), do: {:error, :invalid_target}

  @doc false
  def todo_resource_href(calendar_url, uid)
      when is_binary(calendar_url) and is_binary(uid) and uid != "" do
    segment = URI.encode(uid, &todo_path_char?/1)
    String.trim_trailing(calendar_url, "/") <> "/" <> segment <> ".ics"
  end

  defp quote_etag(etag) do
    t = String.trim(etag)
    if String.starts_with?(t, "\"") or String.starts_with?(t, "W/"), do: t, else: "\"#{t}\""
  end

  # ── create (cal:write, direct — not approval-gated) ───────────────────────────

  @doc """
  Create a new event in `calendar` (name or URL). `o`: %{calendar, summary,
  start_dt, end_dt, location, description, all_day}. End defaults to start + 1h.
  PUT with `If-None-Match: *` (create-only). Returns
  `{:ok, %{uid, href, etag, calendar}}` | `{:error, msg}`.
  """
  def create_event(%{} = o) do
    with {:ok, cal} <- resolve_event_calendar(o[:calendar]),
         {:ok, start_dt} <- require_start(o[:start_dt]),
         end_dt = o[:end_dt] || DateTime.add(start_dt, 3600, :second),
         :ok <- check_order(start_dt, end_dt) do
      slug = Ecto.UUID.generate()
      uid = slug <> "@mcp-umbrella"

      {^uid, ical} =
        ICal.build_vevent(%{
          uid: uid,
          summary: o[:summary],
          start_dt: start_dt,
          end_dt: end_dt,
          location: o[:location],
          description: o[:description],
          all_day: o[:all_day] == true
        })

      href = String.trim_trailing(cal["url"], "/") <> "/" <> slug <> ".ics"

      case put(href, ical, [{"if-none-match", "*"}]) do
        {:ok, etag} ->
          {:ok, %{"uid" => uid, "href" => href, "etag" => etag, "calendar" => cal["name"]}}

        {:precondition, s} ->
          {:error, "could not create event (precondition failed: HTTP #{s})"}

        {:error, msg} ->
          {:error, msg}
      end
    end
  end

  # ── update (cal:write + SENSITIVE — staged through the §13.5 gate) ────────────

  @doc """
  Resolve the full effect for a gated update at STAGE time: fetch the current
  event, merge the partial `changes` (atom keys; only provided fields change),
  re-serialize the complete VEVENT, and capture the ETag for the execute-time
  `If-Match`. Returns `{:ok, %{"href","etag","ical","summary"}}` (the resolved
  effect to stage) | `{:error, msg}`. Drift between stage and execute is caught at
  PUT (`put_update/3` → `{:error, :drift}`).
  """
  def prepare_update(href, changes) when is_binary(href) do
    with {:ok, %{ical: cur_ical, etag: cur_etag}} <- fetch_event(href),
         [cur | _] <- ICal.parse_events(cur_ical),
         fields = merge_event_fields(cur, changes),
         {:ok, start_dt} <- require_start(fields.start_dt),
         end_dt = fields.end_dt || DateTime.add(start_dt, 3600, :second),
         :ok <- check_order(start_dt, end_dt) do
      {_uid, ical} = ICal.build_vevent(%{fields | start_dt: start_dt, end_dt: end_dt})

      {:ok,
       %{
         "href" => href,
         "etag" => changes[:etag] || cur_etag,
         "ical" => ical,
         "summary" => fields.summary
       }}
    else
      [] -> {:error, "no VEVENT found at #{href}"}
      {:error, msg} -> {:error, msg}
    end
  end

  @doc """
  Execute a staged update: PUT the resolved `ical` with `If-Match: etag`. A 412/404
  (the event changed or vanished since staging) is `{:error, :drift}` — the §13.5
  re-stage signal. Only ever called from the approved-action executor.
  """
  def put_update(href, ical, etag) when is_binary(href) and is_binary(ical) do
    with :ok <- ensure_on_base_origin(href) do
      extra = if etag in [nil, ""], do: [], else: [{"if-match", quote_etag(etag)}]

      case put(href, ical, extra) do
        {:ok, new_etag} -> {:ok, %{"updated" => true, "href" => href, "etag" => new_etag}}
        {:precondition, _s} -> {:error, :drift}
        {:error, msg} -> {:error, msg}
      end
    end
  end

  @doc false
  # Merge partial `changes` (atom keys) onto the current parsed event (string keys).
  def merge_event_fields(cur, changes) do
    %{
      uid: cur["uid"],
      summary: changes[:summary] || cur["summary"],
      start_dt: changes[:start_dt] || parse_iso(cur["start"]),
      end_dt: changes[:end_dt] || parse_iso(cur["end"]),
      location: changes[:location] || cur["location"],
      description: changes[:description] || cur["description"],
      all_day:
        if(is_boolean(changes[:all_day]), do: changes[:all_day], else: cur["all_day"] == true)
    }
  end

  defp require_start(%DateTime{} = dt), do: {:ok, dt}
  defp require_start(_), do: {:error, "a start datetime is required"}

  defp check_order(start_dt, end_dt) do
    if DateTime.compare(end_dt, start_dt) == :gt,
      do: :ok,
      else: {:error, "end must be after start"}
  end

  defp parse_iso(nil), do: nil

  defp parse_iso(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp resolve_event_calendar(nil),
    do: {:error, "calendar is required (use cal.list_calendars to pick one)"}

  defp resolve_event_calendar(target) do
    with {:ok, cals} <- list_calendars() do
      case Enum.find(cals, &(&1["url"] == target or &1["name"] == target)) do
        nil ->
          {:error,
           "calendar not found: #{target}. Available: #{Enum.map_join(cals, ", ", & &1["name"])}"}

        cal ->
          {:ok, cal}
      end
    end
  end

  # GET a single event resource → {:ok, %{ical, etag}} | {:error, msg}.
  defp fetch_event(href) do
    with :ok <- ensure_on_base_origin(href),
         {:ok, user, pass} <- credentials() do
      headers = [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]

      case caldav_request(:get, href, headers, nil) do
        {:ok, %Finch.Response{status: s, body: body, headers: h}} when s in 200..299 ->
          {:ok, %{ical: body, etag: etag_header(h)}}

        {:ok, %Finch.Response{status: 404}} ->
          {:error, "event not found: #{href}"}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CalDAV GET #{href} -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CalDAV GET failed: #{Exception.message(e)}"}
      end
    else
      :error -> {:error, "CalDAV is not configured."}
      {:error, _} = err -> err
    end
  end

  defp put(href, ical, extra_headers) do
    case put_response(href, ical, extra_headers) do
      {:ok, response} -> {:ok, response["etag"]}
      other -> other
    end
  end

  defp put_todo(href, ical, extra_headers, calendar_url) do
    case put_response(href, ical, extra_headers) do
      {:ok, response} ->
        response_href = response_location_href(response["headers"], href, calendar_url)

        {:ok,
         %{
           "etag" => response["etag"],
           "href" => response_href,
           "status" => response["status"]
         }}

      other ->
        other
    end
  end

  defp put_response(href, ical, extra_headers) do
    case credentials() do
      {:ok, user, pass} ->
        headers =
          [
            {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")},
            {"content-type", "text/calendar; charset=utf-8"}
          ] ++ extra_headers

        case caldav_request(:put, href, headers, ical) do
          {:ok, %Finch.Response{status: s, headers: h}} when s in [200, 201, 204] ->
            {:ok, %{"etag" => etag_header(h), "headers" => h, "status" => s}}

          {:ok, %Finch.Response{status: s}} when s in [404, 409, 412] ->
            {:precondition, s}

          {:ok, %Finch.Response{status: s}} when s in 200..299 ->
            {:error, "CalDAV PUT did not complete synchronously (HTTP #{s})"}

          {:ok, %Finch.Response{status: s, body: rb}} ->
            {:error, "CalDAV PUT #{href} -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

          {:error, e} ->
            {:error, "CalDAV PUT failed: #{Exception.message(e)}"}
        end

      :error ->
        {:error, "CalDAV is not configured."}
    end
  end

  defp etag_header(headers) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == "etag", do: v end)
  end

  defp response_location_href(headers, request_href, calendar_url) do
    with location when is_binary(location) and location != "" <- header_value(headers, "location"),
         {:ok, href} <- merge_href(request_href, location),
         true <- resource_in_collection?(href, calendar_url) do
      href
    else
      _ -> request_href
    end
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  defp merge_href(base, href) do
    {:ok, base |> URI.merge(href) |> URI.to_string()}
  rescue
    _error -> {:error, :invalid_href}
  end

  defp validate_found_todo(%{"href" => href, "etag" => etag} = todo, calendar_url)
       when is_binary(etag) and etag != "" do
    if resource_in_collection?(href, calendar_url),
      do: {:ok, todo},
      else: {:error, :unsafe_href}
  end

  defp validate_found_todo(%{"href" => href}, calendar_url) do
    if resource_in_collection?(href, calendar_url),
      do: {:error, :missing_etag},
      else: {:error, :unsafe_href}
  end

  defp validate_found_todo(_todo, _calendar_url), do: {:error, :unsafe_href}

  defp resource_in_collection?(href, calendar_url)
       when is_binary(href) and is_binary(calendar_url) do
    resource = URI.parse(href)
    collection = URI.parse(calendar_url)
    collection_path = String.trim_trailing(collection.path || "", "/") <> "/"
    resource_path = resource.path || ""
    relative = String.replace_prefix(resource_path, collection_path, "")

    same_origin?(resource, collection) and resource.query == nil and resource.fragment == nil and
      relative != resource_path and relative != "" and not String.contains?(relative, ["/", "\\"]) and
      not String.match?(String.downcase(relative), ~r/%(?:2f|5c)/)
  end

  defp resource_in_collection?(_href, _calendar_url), do: false

  defp same_origin?(left, right) do
    left.scheme in ["http", "https"] and is_binary(left.host) and left.host != "" and
      left.scheme == right.scheme and left.host == right.host and
      (left.port || default_port(left.scheme)) == (right.port || default_port(right.scheme))
  end

  defp todo_path_char?(char), do: URI.char_unreserved?(char) or char == ?@

  # ── discovery ─────────────────────────────────────────────────────────────────

  defp calendar_home do
    with {:ok, base} <- base_url(),
         {:ok, xml} <- propfind(base, "0", home_propfind_body()) do
      case Xml.parse_multistatus(xml) do
        [%{home_href: home} | _] when is_binary(home) ->
          {:ok, resolve(base, home)}

        [%{principal_href: principal} | _] when is_binary(principal) ->
          principal_url = resolve(base, principal)

          case propfind(principal_url, "0", home_propfind_body()) do
            {:ok, xml2} ->
              case Xml.parse_multistatus(xml2) do
                [%{home_href: home} | _] when is_binary(home) -> {:ok, resolve(base, home)}
                _ -> {:ok, base}
              end

            _ ->
              {:ok, base}
          end

        _ ->
          # Fall back to treating the configured base as the calendar home.
          {:ok, base}
      end
    end
  end

  # A response is a usable calendar if it's a `calendar` resourcetype and (when the
  # server reports components) supports VEVENT. Lenient when the component set is
  # omitted, so discovery still finds calendars on terser servers.
  defp calendar?(r) do
    "calendar" in (r.resourcetype || []) and supports_component?(r.components, "VEVENT")
  end

  defp todo_calendar?(r) do
    "calendar" in (r.resourcetype || []) and supports_component?(r.components, "VTODO")
  end

  defp supports_component?([], _required), do: true

  defp supports_component?(components, required) when is_list(components) do
    Enum.any?(components, fn
      component when is_binary(component) ->
        component |> String.trim() |> String.upcase() == required

      _other ->
        false
    end)
  end

  defp supports_component?(_components, _required), do: false

  defp resolve_todo_calendar(nil, calendars) do
    case Application.get_env(:mcp, :todos_default_calendar) do
      target when is_binary(target) and target != "" ->
        resolve_todo_calendar(target, calendars)

      _ ->
        {:error, "todo calendar is required (pass calendar or set :todos_default_calendar)"}
    end
  end

  defp resolve_todo_calendar(target, nil) do
    with {:ok, calendars} <- list_todo_calendars(), do: resolve_todo_calendar(target, calendars)
  end

  defp resolve_todo_calendar(target, calendars) do
    case Enum.find(calendars, &(&1["url"] == target or &1["name"] == target)) do
      nil ->
        {:error,
         "todo calendar not found: #{target}. Available: #{Enum.map_join(calendars, ", ", & &1["name"])}"}

      cal ->
        {:ok, cal}
    end
  end

  defp fetch_events_strict(cal, start_dt, end_dt) do
    window = {DateTime.shift_zone!(start_dt, "Etc/UTC"), DateTime.shift_zone!(end_dt, "Etc/UTC")}

    case dav_request("REPORT", cal["url"], "1", events_report_body(start_dt, end_dt)) do
      {:ok, xml} ->
        case strict_report_events(xml, window, cal) do
          {:ok, events} ->
            {:ok, events}

          {:range_limit, error} ->
            {:range_limit, best_effort_events(xml, window, cal), error}

          {:error, error} ->
            # Preserve the pre-existing public best-effort contract: valid
            # sibling VEVENTs remain readable, but detailed callers see the
            # calendar as incomplete and therefore cannot rewrite state.
            {:partial, best_effort_events(xml, window, cal), error}
        end

      {:range_limit, error} ->
        {:range_limit, [], error}

      {:error, _reason} = error ->
        error
    end
  rescue
    # Keep one malformed calendar isolated, but report it to strict callers so
    # an inference job cannot mistake the partial view for an authoritative one.
    error -> {:error, "CalDAV calendar parse failed: #{Exception.message(error)}"}
  catch
    :exit, _ -> {:error, "CalDAV calendar fetch exited"}
  end

  defp fetch_todos_strict(cal) do
    case report(cal["url"], "1", todos_report_body()) do
      {:ok, xml} ->
        case strict_report_todos(xml, cal) do
          {:ok, todos} -> {:ok, todos}
          {:error, error} -> {:partial, best_effort_todos(xml, cal), error}
        end

      {:error, error} ->
        {:error, error}
    end
  rescue
    error -> {:error, "CalDAV VTODO parse failed: #{Exception.message(error)}"}
  catch
    :exit, _ -> {:error, "CalDAV VTODO fetch exited"}
  end

  defp strict_report_events(xml, window, cal) do
    with {:ok, responses} <- Xml.parse_multistatus_classified(xml, max_response_bytes()),
         false <- Enum.any?(responses, & &1[:match_limit?]) do
      Enum.reduce_while(responses, {:ok, []}, fn response, {:ok, events} ->
        if response.calendar_data do
          case ICal.parse_events_strict(response.calendar_data, window) do
            {:ok, parsed} ->
              shaped = Enum.map(parsed, &shape_event(&1, response, cal))
              {:cont, {:ok, events ++ shaped}}

            {:error, reason} ->
              href = response.href || "unknown calendar object"
              {:halt, {:error, "CalDAV calendar-data at #{href} is invalid: #{reason}"}}
          end
        else
          href = response.href || "unknown calendar object"

          {:halt,
           {:error, "CalDAV REPORT response at #{href} omitted the requested calendar-data"}}
        end
      end)
    else
      true -> {:range_limit, "CalDAV REPORT exceeded the provider's match limit"}
      error -> error
    end
  end

  defp strict_report_todos(xml, cal) do
    with {:ok, responses} <- Xml.parse_multistatus_strict(xml) do
      Enum.reduce_while(responses, {:ok, []}, fn response, {:ok, todos} ->
        if response.calendar_data do
          case ICal.parse_todos_strict(response.calendar_data) do
            {:ok, parsed} ->
              shaped = Enum.map(parsed, &shape_todo(&1, response, cal))
              {:cont, {:ok, todos ++ shaped}}

            {:error, reason} ->
              href = response.href || "unknown calendar object"
              {:halt, {:error, "CalDAV VTODO calendar-data at #{href} is invalid: #{reason}"}}
          end
        else
          href = response.href || "unknown calendar object"

          {:halt,
           {:error, "CalDAV REPORT response at #{href} omitted the requested calendar-data"}}
        end
      end)
    end
  end

  defp best_effort_events(xml, window, cal) do
    xml
    |> Xml.parse_multistatus()
    |> Enum.flat_map(fn response ->
      if response.calendar_data do
        response.calendar_data
        |> ICal.parse_events(window)
        |> Enum.map(&shape_event(&1, response, cal))
      else
        []
      end
    end)
  rescue
    _error -> []
  catch
    :exit, _reason -> []
  end

  defp best_effort_todos(xml, cal) do
    xml
    |> Xml.parse_multistatus()
    |> Enum.flat_map(fn response ->
      if response.calendar_data do
        response.calendar_data
        |> ICal.parse_todos()
        |> Enum.map(&shape_todo(&1, response, cal))
      else
        []
      end
    end)
  rescue
    _error -> []
  catch
    :exit, _reason -> []
  end

  defp shape_event(ev, response, cal) do
    %{
      "uid" => ev["uid"],
      "href" => resolve(cal["url"], response.href),
      "etag" => strip_quotes(response.etag),
      "summary" => ev["summary"],
      "start" => ev["start"],
      "end" => ev["end"],
      "location" => ev["location"],
      "description" => ev["description"],
      "all_day" => ev["all_day"],
      "status" => ev["status"],
      "transp" => ev["transp"],
      "start_tzid" => ev["start_tzid"],
      "recurring" => ev["recurring"],
      "recurrence_id" => ev["recurrence_id"],
      "geo" => ev["geo"],
      "attendee_partstats" => ev["attendee_partstats"],
      "calendar" => cal["name"]
    }
    |> drop_nils()
  end

  defp shape_todo(todo, response, cal) do
    todo
    |> Map.merge(%{
      "href" => resolve(cal["url"], response.href),
      "etag" => strip_quotes(response.etag),
      "calendar" => cal["name"],
      "calendar_url" => cal["url"]
    })
    |> drop_nils()
  end

  # ── request bodies ────────────────────────────────────────────────────────────

  defp home_propfind_body do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop><d:current-user-principal/><c:calendar-home-set/></d:prop>
    </d:propfind>
    """
  end

  defp calendars_propfind_body do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:cs="http://apple.com/ns/ical/">
      <d:prop>
        <d:resourcetype/>
        <d:displayname/>
        <cs:calendar-color/>
        <c:supported-calendar-component-set/>
      </d:prop>
    </d:propfind>
    """
  end

  defp events_report_body(start_dt, end_dt) do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop>
        <d:getetag/>
        <c:calendar-data>
          <c:expand start="#{caldav_time(start_dt)}" end="#{caldav_time(end_dt)}"/>
        </c:calendar-data>
      </d:prop>
      <c:filter>
        <c:comp-filter name="VCALENDAR">
          <c:comp-filter name="VEVENT">
            <c:time-range start="#{caldav_time(start_dt)}" end="#{caldav_time(end_dt)}"/>
          </c:comp-filter>
        </c:comp-filter>
      </c:filter>
    </c:calendar-query>
    """
  end

  defp todos_report_body do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop>
        <d:getetag/>
        <c:calendar-data/>
      </d:prop>
      <c:filter>
        <c:comp-filter name="VCALENDAR">
          <c:comp-filter name="VTODO"/>
        </c:comp-filter>
      </c:filter>
    </c:calendar-query>
    """
  end

  defp caldav_time(%DateTime{} = dt) do
    dt
    |> DateTime.shift_zone!("Etc/UTC")
    |> Calendar.strftime("%Y%m%dT%H%M%SZ")
  end

  # ── HTTP ──────────────────────────────────────────────────────────────────────

  defp propfind(url, depth, body), do: dav_request("PROPFIND", url, depth, body) |> dav_result()
  defp report(url, depth, body), do: dav_request("REPORT", url, depth, body) |> dav_result()

  defp dav_result({:range_limit, message}), do: {:error, message}
  defp dav_result(result), do: result

  defp dav_request(method, url, depth, body) do
    case credentials() do
      {:ok, user, pass} ->
        headers = [
          {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")},
          {"content-type", "application/xml; charset=utf-8"},
          {"depth", depth}
        ]

        case caldav_request(method, url, headers, body) do
          {:ok, %Finch.Response{status: s, body: rb}} when s in 200..299 ->
            {:ok, rb}

          {:ok, %Finch.Response{status: s, body: rb}} ->
            limit? =
              s in [413, 507] or (s == 403 and method == "REPORT" and Xml.match_limit_error?(rb))

            kind = if limit?, do: :range_limit, else: :error
            {kind, "CalDAV #{method} #{url} -> HTTP #{s}: #{String.slice(rb || "", 0, 300)}"}

          {:error, e} ->
            kind = if match?(%Mcp.Dav.ResponseTooLargeError{}, e), do: :range_limit, else: :error
            {kind, "CalDAV #{method} #{url} failed: #{Exception.message(e)}"}
        end

      :error ->
        {:error,
         "CalDAV is not configured (set CALDAV_BASE_URL, CALDAV_USERNAME, CALDAV_PASSWORD)."}
    end
  end

  # ── injectable HTTP ─────────────────────────────────────────────────────────────

  defp caldav_request(method, url, headers, body) do
    fun = Application.get_env(:mcp, :caldav_request, &__MODULE__.default_request/4)
    result = fun.(method, url, headers, body)

    if replay_safe_dav_read?(method) and socket_closed?(result) do
      fun.(method, url, headers, body)
    else
      result
    end
  end

  defp replay_safe_dav_read?(method) when is_binary(method),
    do: String.upcase(method) in ["GET", "HEAD", "OPTIONS", "PROPFIND", "REPORT"]

  defp replay_safe_dav_read?(method) when is_atom(method),
    do: method in [:get, :head, :options]

  defp replay_safe_dav_read?(_method), do: false

  defp socket_closed?({:error, %Finch.TransportError{reason: :closed}}), do: true
  defp socket_closed?({:error, %Mint.TransportError{reason: :closed}}), do: true
  defp socket_closed?(_result), do: false

  @doc false
  def default_request(method, url, headers, body) do
    Finch.build(method, url, headers, body)
    |> Mcp.Dav.Http.request(max_response_bytes(), receive_timeout: timeout_ms())
  end

  # ── config ────────────────────────────────────────────────────────────────────

  defp base_url do
    case Application.get_env(:mcp, :caldav_base_url) do
      url when is_binary(url) and url != "" -> {:ok, url}
      _ -> {:error, "CalDAV is not configured (set CALDAV_BASE_URL)."}
    end
  end

  defp credentials do
    user = Application.get_env(:mcp, :caldav_username)
    pass = Application.get_env(:mcp, :caldav_password)
    base = Application.get_env(:mcp, :caldav_base_url)

    if is_binary(base) and base != "" and is_binary(user) and user != "" and is_binary(pass) do
      {:ok, user, pass}
    else
      :error
    end
  end

  defp timeout_ms, do: Application.get_env(:mcp, :caldav_timeout_ms) || @default_timeout

  @doc false
  def max_response_bytes do
    case Application.get_env(:mcp, :caldav_max_response_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_response_bytes
    end
  end

  @doc false
  def max_xml_text_bytes do
    case Application.get_env(:mcp, :caldav_xml_max_text_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_xml_text_bytes
    end
  end

  @doc false
  def max_xml_heap_words do
    case Application.get_env(:mcp, :caldav_xml_max_heap_words) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_xml_heap_words
    end
  end

  @doc false
  def xml_parse_timeout_ms do
    case Application.get_env(:mcp, :caldav_xml_parse_timeout_ms) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_xml_parse_timeout_ms
    end
  end

  @doc false
  def dav_task_budget_ms,
    # A replay-safe REPORT can consume a full second HTTP window after the
    # transport reports a closed socket. A strict failure can then be parsed
    # once more for the intentionally best-effort sibling diagnostic.
    do: 2 * timeout_ms() + 2 * xml_parse_timeout_ms() + @task_scheduling_margin_ms

  # ── href resolution + shaping helpers ─────────────────────────────────────────

  @doc false
  def resolve(base, href) do
    cond do
      href == nil ->
        base

      String.starts_with?(href, "http://") or String.starts_with?(href, "https://") ->
        pin_to_base(base, href)

      String.starts_with?(href, "/") ->
        origin(base) <> href

      true ->
        String.trim_trailing(base, "/") <> "/" <> href
    end
  end

  # Never dial a foreign host with the CalDAV Basic-auth credentials: a server- or
  # agent-supplied absolute href that points off the configured base origin is
  # re-anchored to the base origin (path+query kept) — blocking server-driven SSRF
  # / credential leak and any https->http downgrade.
  defp pin_to_base(base, href) do
    h = URI.parse(href)
    b = URI.parse(base)

    if h.scheme == b.scheme and h.host == b.host and
         (h.port || default_port(h.scheme)) == (b.port || default_port(b.scheme)) do
      href
    else
      query = if h.query, do: "?" <> h.query, else: ""
      origin(base) <> (h.path || "/") <> query
    end
  end

  # An agent-supplied write-path href (update/delete) is dialed WITH our CalDAV
  # Basic-auth credentials attached, so it MUST target the configured server. A
  # legitimate href from cal.get_events always does; an off-origin one is an
  # attempt to leak those credentials / SSRF an internal host (e.g. the loopback
  # Console, cloud metadata), so refuse it before any request goes out. The read
  # path already re-anchors via resolve/2; this guards the credentialed writes.
  defp ensure_on_base_origin(href) when is_binary(href) do
    with {:ok, base} <- base_url() do
      b = URI.parse(base)
      h = URI.parse(href)

      same_origin? =
        h.scheme in ["http", "https"] and is_binary(h.host) and h.host != "" and
          h.scheme == b.scheme and h.host == b.host and
          (h.port || default_port(h.scheme)) == (b.port || default_port(b.scheme))

      if same_origin?,
        do: :ok,
        else: {:error, "refusing a CalDAV href that is not on the configured server: #{href}"}
    end
  end

  defp ensure_on_base_origin(_), do: {:error, "CalDAV href must be a string"}

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80
  defp default_port(_), do: nil

  defp origin(url) do
    uri = URI.parse(url)
    port = if uri.port && not default_port?(uri), do: ":#{uri.port}", else: ""
    "#{uri.scheme}://#{uri.host}#{port}"
  end

  defp default_port?(%URI{scheme: "https", port: 443}), do: true
  defp default_port?(%URI{scheme: "http", port: 80}), do: true
  defp default_port?(_), do: false

  defp strip_quotes(nil), do: nil
  defp strip_quotes(s), do: String.trim(s, "\"")

  defp drop_nils(map), do: map |> Enum.reject(fn {_k, v} -> v == nil end) |> Map.new()

  defp drop_nil_fields(list), do: Enum.map(list, &drop_nils/1)
end
