# CalDAV tools — reads (cal:read) and writes (cal:write). cal.create_event
# applies immediately; cal.update_event and cal.delete_event are sensitive and
# never execute inline: they stage through the owner approval gate
# (Mcp.Approvals) and cal.check_approval_status reports the outcome. All calls
# go to the configured CalDAV server via Mcp.Caldav; with no CALDAV_* config
# they return a clear "not configured" error.

defmodule Mcp.Caldav.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}

  def local_tz, do: Application.get_env(:mcp, :local_tz, "Etc/UTC")

  # Parse a user-supplied ISO datetime, a bare YYYY-MM-DD (-> start-of-day local),
  # or fall back to `default`. Returns {:ok, DateTime} | {:error, msg}.
  def parse_dt(nil, default), do: {:ok, default}
  def parse_dt("", default), do: {:ok, default}

  def parse_dt(str, _default) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(String.slice(str, 0, 10)) do
          {:ok, date} -> {:ok, DateTime.new!(date, ~T[00:00:00], local_tz())}
          _ -> {:error, "Invalid datetime (expected ISO 8601 or YYYY-MM-DD): #{str}"}
        end
    end
  end

  # Like parse_dt, but for an END bound: a bare YYYY-MM-DD resolves to the END of
  # that day (23:59:59 local), NOT midnight. So `start=end=<date>` queries that
  # whole day instead of a zero-width window (a common stumbling block, since the
  # range end is exclusive at the underlying CalDAV REPORT).
  def parse_end_dt(v, default) when v in [nil, ""], do: {:ok, default}

  def parse_end_dt(str, _default) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(String.slice(str, 0, 10)) do
          {:ok, date} -> {:ok, DateTime.new!(date, ~T[23:59:59], local_tz())}
          _ -> {:error, "Invalid datetime (expected ISO 8601 or YYYY-MM-DD): #{str}"}
        end
    end
  end

  # An optional datetime: absent -> {:ok, nil}; present -> parse (or {:error, msg}).
  def parse_opt_dt(v) when v in [nil, ""], do: {:ok, nil}
  def parse_opt_dt(str), do: parse_dt(str, nil)

  # Build a partial-change map: skip nil values so absent fields keep their value.
  def put_if(map, _k, nil), do: map
  def put_if(map, k, v), do: Map.put(map, k, v)
end

defmodule Mcp.Tools.CaldavListCalendars do
  @moduledoc "List the calendars (VEVENT-capable) on the CalDAV server. Use this first to discover the calendar name or URL/ID to pass as the `calendar` arg of the other cal tools. Takes no parameters."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:read"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.list_calendars"
  @impl Mcp.Tool
  def scopes, do: ["cal:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    case Mcp.Caldav.list_calendars() do
      {:ok, cals} -> {:reply, json(%{"calendars" => cals}), frame}
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CaldavGetEvents do
  @moduledoc "Get calendar events overlapping a time range (default: today), across all calendars or one named/identified calendar. Use this when you have an explicit start/end window or want a full day; use cal_get_upcoming for a quick look-ahead of the next N events. Set detailed=true for an authoritative read: the result then includes complete plus one status/error entry per selected calendar. If complete is false because a provider response exceeded a bound, retry a narrower date range or one calendar; do not treat the returned events as the complete calendar view. The default detailed=false preserves the compact events-only response. Each event carries its href + etag (needed to call cal_update_event / cal_delete_event)."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:read"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.get_events"
  @impl Mcp.Tool
  def scopes, do: ["cal:read"]

  schema do
    field :start, :string,
      required: false,
      description: "Start datetime (ISO 8601 or YYYY-MM-DD). Default: today 00:00 local."

    field :end, :string,
      required: false,
      description:
        "End datetime (ISO 8601 or YYYY-MM-DD). A bare date means the END of that day, so start and end set to the same date returns that whole day. Default: today 23:59 local."

    field :calendar, :string,
      required: false,
      description: "Calendar name or URL/ID. Default: all calendars."

    field :detailed, :boolean,
      required: false,
      description:
        "Return completeness and per-calendar status/error details. Default false preserves the compact events-only response; use true for authoritative reads."
  end

  @impl true
  def execute(params, frame) do
    tz = local_tz()
    today = DateTime.utc_now() |> DateTime.shift_zone!(tz) |> DateTime.to_date()
    default_start = DateTime.new!(today, ~T[00:00:00], tz)
    default_end = DateTime.new!(today, ~T[23:59:59], tz)

    with {:ok, start_dt} <- parse_dt(Map.get(params, :start), default_start),
         {:ok, end_dt} <- parse_end_dt(Map.get(params, :end), default_end) do
      opts = %{
        start: start_dt,
        end: end_dt,
        calendar: Map.get(params, :calendar)
      }

      reply(
        get_events(opts, Map.get(params, :detailed, false)),
        frame
      )
    else
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end

  defp get_events(opts, true),
    do: Mcp.Caldav.get_events_detailed(opts) |> wrap_detailed_events()

  defp get_events(opts, _detailed),
    do: Mcp.Caldav.get_events(opts) |> wrap_events()

  defp wrap_events({:ok, events}), do: {:ok, %{"events" => events}}
  defp wrap_events(other), do: other

  defp wrap_detailed_events(
         {:ok, %{events: events, complete?: complete?, calendar_results: calendar_results}}
       ) do
    {:ok,
     %{
       "events" => events,
       "complete" => complete?,
       "calendar_results" => Enum.map(calendar_results, &public_calendar_result/1)
     }}
  end

  defp wrap_detailed_events(other), do: other

  defp public_calendar_result(%{
         calendar: calendar,
         status: :ok,
         event_count: event_count
       }) do
    %{
      "calendar" => calendar,
      "status" => "ok",
      "event_count" => event_count
    }
  end

  defp public_calendar_result(%{calendar: calendar, status: :error, error: error}) do
    %{
      "calendar" => calendar,
      "status" => "error",
      "error" => error
    }
  end
end

defmodule Mcp.Tools.CaldavGetUpcoming do
  @moduledoc "Get the next N upcoming events (default 5, max 20) from now across the next 7 days, soonest first. Use this for a quick look-ahead; use cal_get_events when you need a specific start/end window or a full day. Each event carries its href + etag (needed to call cal_update_event / cal_delete_event)."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:read"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.get_upcoming"
  @impl Mcp.Tool
  def scopes, do: ["cal:read"]

  schema do
    field :count, :integer,
      required: false,
      description: "Number of events to return (default 5, max 20)."

    field :calendar, :string,
      required: false,
      description: "Calendar name or URL/ID. Default: all calendars."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Caldav.get_upcoming(Map.get(params, :count, 5), Map.get(params, :calendar)) do
      {:ok, events} -> {:reply, json(%{"events" => events}), frame}
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

# ── write tools (gated by the §13.5 approval substrate) ───────────────────────

defmodule Mcp.Tools.CaldavDeleteEvent do
  @moduledoc "Delete a calendar event. MUTATES data and is SENSITIVE / approval-gated: it does NOT delete inline — it routes through the owner approval gate, returning a pending_approval status with a request_id; the owner confirms via passkey (or it auto-executes under a delegated policy). Poll cal_check_approval_status with that request_id for the outcome. Pass the href AND etag from cal_get_events so a concurrent change is caught (etag is sent as If-Match)."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:write"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.delete_event"
  @impl Mcp.Tool
  def scopes, do: ["cal:write"]

  @impl Mcp.Tool
  def policy,
    do: %Mcp.Approvals.ToolPolicy{sensitive: true, auto_grantable: true, approval_ttl: 86_400}

  schema do
    field :href, :string, required: true, description: "Absolute event href from cal_get_events."

    field :etag, :string,
      required: false,
      description:
        "ETag from cal_get_events (sent as If-Match; prevents deleting a changed event)."

    field :summary, :string,
      required: false,
      description: "Event title, shown in the approval echo-back."
  end

  @impl true
  def execute(params, frame) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    effect = %{"href" => p["href"], "etag" => p["etag"], "summary" => p["summary"]}

    result =
      Mcp.Approvals.submit("cal.delete_event", effect, connection_id: Mcp.Tools.Conn.id(frame))

    Mcp.Tools.ApprovalReply.reply(result, frame, "cal.check_approval_status")
  end
end

defmodule Mcp.Tools.CaldavCreateEvent do
  @moduledoc "Create a calendar event. Direct write (cal:write) that applies IMMEDIATELY — NOT approval-gated (unlike cal_update_event / cal_delete_event, which stage owner approval). Pick a calendar from cal_list_calendars (by name or URL). start/end are ISO 8601, or YYYY-MM-DD for an all-day event; end defaults to start + 1 hour. Returns the new event's href + etag — keep them for a later cal_update_event / cal_delete_event."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:write"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.create_event"
  @impl Mcp.Tool
  def scopes, do: ["cal:write"]

  schema do
    field :calendar, :string,
      required: true,
      description: "Target calendar name or URL/ID (from cal_list_calendars)."

    field :summary, :string, required: true, description: "Event title."

    field :start, :string,
      required: true,
      description: "Start datetime (ISO 8601, or YYYY-MM-DD for an all-day event)."

    field :end, :string,
      required: false,
      description: "End datetime (ISO 8601 or YYYY-MM-DD). Default: start + 1 hour."

    field :location, :string, required: false, description: "Event location."
    field :description, :string, required: false, description: "Event description / notes."

    field :all_day, :boolean,
      required: false,
      description: "All-day event (DTEND is exclusive: the day after the last day)."
  end

  @impl true
  def execute(params, frame) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    with {:ok, start_dt} <- parse_dt(p["start"], nil),
         {:ok, end_dt} <- parse_opt_dt(p["end"]) do
      Mcp.Caldav.create_event(%{
        calendar: p["calendar"],
        summary: p["summary"],
        start_dt: start_dt,
        end_dt: end_dt,
        location: p["location"],
        description: p["description"],
        all_day: p["all_day"]
      })
      |> reply(frame)
    else
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CaldavUpdateEvent do
  @moduledoc "Update an existing event (partial — omitted fields keep their current value). MUTATES data and is SENSITIVE / approval-gated: it does NOT update inline — it routes through the owner approval gate, returning a pending_approval status with a request_id; the owner confirms via passkey (or it auto-executes under a delegated policy). Poll cal_check_approval_status with that request_id. Pass the href (and ideally etag) from cal_get_events so a concurrent change is caught (etag is sent as If-Match)."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:write"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.update_event"
  @impl Mcp.Tool
  def scopes, do: ["cal:write"]

  @impl Mcp.Tool
  def policy,
    do: %Mcp.Approvals.ToolPolicy{sensitive: true, auto_grantable: true, approval_ttl: 86_400}

  schema do
    field :href, :string, required: true, description: "Absolute event href from cal_get_events."

    field :etag, :string,
      required: false,
      description:
        "ETag from cal_get_events (sent as If-Match; prevents overwriting a changed event)."

    field :summary, :string, required: false, description: "New event title."

    field :start, :string,
      required: false,
      description: "New start datetime (ISO 8601 or YYYY-MM-DD)."

    field :end, :string,
      required: false,
      description: "New end datetime (ISO 8601 or YYYY-MM-DD)."

    field :location, :string, required: false, description: "New location."
    field :description, :string, required: false, description: "New description / notes."
    field :all_day, :boolean, required: false, description: "Whether the event is all-day."
  end

  @impl true
  def execute(params, frame) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    with {:ok, start_dt} <- parse_opt_dt(p["start"]),
         {:ok, end_dt} <- parse_opt_dt(p["end"]) do
      changes =
        %{}
        |> put_if(:summary, p["summary"])
        |> put_if(:location, p["location"])
        |> put_if(:description, p["description"])
        |> put_if(:etag, p["etag"])
        |> put_if(:all_day, p["all_day"])
        |> put_if(:start_dt, start_dt)
        |> put_if(:end_dt, end_dt)

      case Mcp.Caldav.prepare_update(p["href"], changes) do
        {:ok, effect} ->
          result =
            Mcp.Approvals.submit("cal.update_event", effect,
              connection_id: Mcp.Tools.Conn.id(frame)
            )

          Mcp.Tools.ApprovalReply.reply(result, frame, "cal.check_approval_status")

        {:error, msg} ->
          {:reply, err(msg), frame}
      end
    else
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CaldavCheckApprovalStatus do
  @moduledoc "Check the status of a staged sensitive action by its request_id. Returns status (pending|approved|denied|expired|executed) and, once executed, the outcome."
  use Anubis.Server.Component, type: :tool, scopes: ["cal:read"]
  use Mcp.Tool
  import Mcp.Caldav.ToolUtil
  @impl Mcp.Tool
  def name, do: "cal.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["cal:read"]

  schema do
    field :request_id, :string,
      required: true,
      description: "The request_id returned when the action was staged."
  end

  @impl true
  def execute(params, frame) do
    id = Map.new(params, fn {k, v} -> {to_string(k), v} end)["request_id"]

    case Mcp.Approvals.public_status_for_connection(
           id,
           Mcp.Tools.Conn.id(frame),
           approval_tools()
         ) do
      nil -> {:reply, err("No such request_id: #{id}"), frame}
      status -> {:reply, json(status), frame}
    end
  end

  defp approval_tools,
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "cal."))
end
