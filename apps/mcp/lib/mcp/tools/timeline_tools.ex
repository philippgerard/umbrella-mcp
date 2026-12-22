# Timeline tools — DERIVED cross-context day reads (timeline:read). Federates
# the health/food/bank/logbook/zettel/calendar contexts' PUBLIC reads into one
# per-day view; owns no data. Every source is fetched defensively — a failing
# source lands in sources_skipped and never breaks the response.

defmodule Mcp.Tools.TimelineGetDay do
  @moduledoc """
  Everything that happened on one local day, federated across the umbrella's contexts in a
  single call: health (activity events + the daily biometric row), food entries
  (label/kcal/time), bank transactions, logbook entries, zettel notes created that day, calendar
  events (when CalDAV is configured), and the persisted environment record (inferred location
  segments, weather, air quality, pollen). Rows are compact summaries — no raw payloads and no
  live weather call. A logbook row carries corrected: "full" or "partial" when a later logbook
  entry corrected it (the whole entry, or only quoted wording): treat that wording as history.
  A row has no entry id; to read the later entry, find the row's entry with logbook_search
  for its agent, then fetch the ids in its corrected_by with logbook_get. Uncorrected rows
  omit the key and corrected rows are never hidden. A source that fails is reported under
  sources_skipped with its reason and never breaks the others (an empty list under sources
  means no data OR skipped — check sources_skipped). This is a DERIVED cross-context read:
  granting timeline:read exposes these summaries even without the underlying contexts' own
  scopes. date is YYYY-MM-DD in LOCAL_TZ (default: today). Use timeline_get_range for several
  days at once; use the per-context tools to drill into any row.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["timeline:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "timeline.get_day"
  @impl Mcp.Tool
  def scopes, do: ["timeline:read"]

  schema do
    field :date, :string,
      required: false,
      description: "YYYY-MM-DD in LOCAL_TZ (default: today)."
  end

  @impl true
  def execute(p, frame) do
    case parse_date(Map.get(p, :date)) do
      {:ok, date} ->
        {:reply, Response.json(Response.tool(), Mcp.Timeline.day(date)), frame}

      {:error, msg} ->
        {:reply, Response.error(Response.tool(), msg), frame}
    end
  end

  defp parse_date(v) when v in [nil, ""], do: {:ok, Mcp.Timeline.today_local()}

  defp parse_date(s) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "Invalid date (expected YYYY-MM-DD): #{s}"}
    end
  end
end

defmodule Mcp.Tools.TimelineGetRange do
  @moduledoc """
  The timeline_get_day view for every local day in [from, to] (both YYYY-MM-DD in LOCAL_TZ,
  inclusive, max 31 days per call), oldest first. per_source_limit caps the rows PER SOURCE PER
  DAY (default 20, max 100) — raise it if a busy day looks truncated. Same shape and same
  caveats as timeline_get_day: compact rows, per-day sources_skipped for failing sources, and
  logbook rows flagged corrected: "full" or "partial" when a later entry corrected them (find
  such a row's entry with logbook_search, then fetch its corrected_by ids with logbook_get).
  This DERIVED read includes the persisted inferred-location/weather/air-quality/pollen record
  and exposes source summaries even without the underlying contexts' own scopes.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["timeline:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "timeline.get_range"
  @impl Mcp.Tool
  def scopes, do: ["timeline:read"]

  schema do
    field :from, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."
    field :to, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."

    field :per_source_limit, :integer,
      required: false,
      description: "Max rows per source per day (default 20, max 100)."
  end

  @impl true
  def execute(p, frame) do
    with {:ok, from} <- date(p.from),
         {:ok, to} <- date(p.to),
         {:ok, result} <- Mcp.Timeline.range(from, to, limit(p)) do
      {:reply, Response.json(Response.tool(), result), frame}
    else
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end

  defp date(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "Invalid date (expected YYYY-MM-DD): #{s}"}
    end
  end

  defp limit(p) do
    case Map.get(p, :per_source_limit) do
      n when is_integer(n) and n > 0 -> min(n, 100)
      _ -> 20
    end
  end
end
