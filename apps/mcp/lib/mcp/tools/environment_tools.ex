defmodule Mcp.Tools.EnvironmentGetDay do
  @moduledoc "Read the persisted location, weather, air-quality, and pollen summary for one local day. date is YYYY-MM-DD in LOCAL_TZ (default: today). The result is served only from the local SQLite record: this tool never waits for CalDAV, geocoding, or Open-Meteo. A day that has not been materialized returns record:null. Weather includes sunshine, temperature, apparent temperature, and precipitation; air quality and pollen remain absent when the provider had no modeled values. Open-Meteo/CAMS attribution is included on every stored record. Use environment_get_range for up to 31 days."
  use Anubis.Server.Component, type: :tool, scopes: ["environment:read"]
  use Mcp.Tool

  alias Anubis.Server.Response
  alias Mcp.Environment.Presenter

  @impl Mcp.Tool
  def name, do: "environment.get_day"

  @impl Mcp.Tool
  def scopes, do: ["environment:read"]

  schema do
    field :date, :string,
      required: false,
      description: "YYYY-MM-DD in LOCAL_TZ (default: today)."
  end

  @impl true
  def execute(params, frame) do
    with {:ok, date} <- parse_date(Map.get(params, :date)) do
      result = %{"date" => Date.to_iso8601(date), "record" => Presenter.day(date)}
      {:reply, Response.json(Response.tool(), result), frame}
    else
      {:error, reason} -> {:reply, Response.error(Response.tool(), reason), frame}
    end
  end

  defp parse_date(value) when value in [nil, ""], do: {:ok, Mcp.Environment.today_local()}

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, "Invalid date (expected YYYY-MM-DD): #{value}"}
    end
  end

  defp parse_date(value), do: {:error, "Invalid date (expected YYYY-MM-DD): #{inspect(value)}"}
end

defmodule Mcp.Tools.EnvironmentGetRange do
  @moduledoc "Read persisted location/environment summaries for the inclusive local-date range [from, to], oldest first. from and to are YYYY-MM-DD in LOCAL_TZ and the range is limited to 31 days. Reads are SQLite-only and return only materialized records; an absent date is not synthesized. Each record contains compact location segments, weather, air quality, pollen, coverage/missing markers, modeled/provider metadata, and the required Open-Meteo/CAMS attribution."
  use Anubis.Server.Component, type: :tool, scopes: ["environment:read"]
  use Mcp.Tool

  alias Anubis.Server.Response
  alias Mcp.Environment.Presenter

  @max_days 31

  @impl Mcp.Tool
  def name, do: "environment.get_range"

  @impl Mcp.Tool
  def scopes, do: ["environment:read"]

  schema do
    field :from, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."
    field :to, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."
  end

  @impl true
  def execute(params, frame) do
    with {:ok, from} <- parse_date(params.from, "from"),
         {:ok, to} <- parse_date(params.to, "to"),
         :ok <- validate_range(from, to) do
      result = %{
        "from" => Date.to_iso8601(from),
        "to" => Date.to_iso8601(to),
        "days" => Presenter.range(from, to)
      }

      {:reply, Response.json(Response.tool(), result), frame}
    else
      {:error, reason} -> {:reply, Response.error(Response.tool(), reason), frame}
    end
  end

  defp parse_date(value, name) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, "Invalid #{name} (expected YYYY-MM-DD): #{value}"}
    end
  end

  defp parse_date(value, name),
    do: {:error, "Invalid #{name} (expected YYYY-MM-DD): #{inspect(value)}"}

  defp validate_range(from, to) do
    cond do
      Date.compare(from, to) == :gt ->
        {:error, "from must be <= to"}

      Date.diff(to, from) + 1 > @max_days ->
        {:error, "range too large: max #{@max_days} days per call"}

      true ->
        :ok
    end
  end
end

defmodule Mcp.Tools.LocationSet do
  @moduledoc "Correct the inferred location for a bounded interval. location is a geocodable city/place name; country_code can disambiguate it. from and to accept YYYY-MM-DD or offset-bearing ISO 8601 datetimes and default to today in LOCAL_TZ. A date-valued to is inclusive; a datetime-valued to is the exact exclusive end. The correction is persisted for every UTC hour it overlaps with manual precedence, so later calendar reconciliation cannot overwrite it. set_as_home also makes the resolved place the continuity fallback. This tool geocodes once and queues a local background refresh; it never fetches weather inline. Returns the canonical place, materialized half-open UTC-hour range, exact requested range, number of pinned hours, and whether refresh was queued."
  use Anubis.Server.Component, type: :tool, scopes: ["location:write"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "location.set"

  @impl Mcp.Tool
  def scopes, do: ["location:write"]

  schema do
    field :location, :string,
      required: true,
      description: "City or place name to resolve, e.g. Vienna or Wien."

    field :country_code, :string,
      required: false,
      description: "Optional two-letter ISO country code, e.g. AT."

    field :from, :string,
      required: false,
      description: "YYYY-MM-DD or ISO 8601 datetime with offset; default today at local midnight."

    field :to, :string,
      required: false,
      description:
        "YYYY-MM-DD inclusive, or an exact exclusive ISO 8601 datetime; default end of from's local day."

    field :set_as_home, :boolean,
      required: false,
      description:
        "Also use this place as the home fallback for future continuity (default false)."

    field :reason, :string,
      required: false,
      description: "Short audit explanation for the correction."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Environment.LocationOverride.set(params) do
      {:ok, result} -> {:reply, Response.json(Response.tool(), result), frame}
      {:error, reason} -> {:reply, Response.error(Response.tool(), reason), frame}
    end
  end
end
