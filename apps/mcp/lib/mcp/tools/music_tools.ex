defmodule Mcp.Music.ToolUtil do
  @moduledoc false

  def today do
    Application.get_env(:mcp, :local_tz, "Etc/UTC")
    |> DateTime.now!()
    |> DateTime.to_date()
  end

  def date_range(params, default_days) do
    today = today()
    default_from = Date.add(today, -(default_days - 1))

    {
      Map.get(params, :from, Date.to_iso8601(default_from)),
      Map.get(params, :to, Date.to_iso8601(today))
    }
  end

  def reply({:ok, value}, frame),
    do: {:reply, Anubis.Server.Response.json(Anubis.Server.Response.tool(), value), frame}

  def reply({:error, reason}, frame),
    do:
      {:reply,
       Anubis.Server.Response.error(
         Anubis.Server.Response.tool(),
         "invalid_request: #{format_reason(reason)}"
       ), frame}

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)
end

defmodule Mcp.Tools.MusicGetScrobbles do
  @moduledoc "List completed Last.fm scrobbles newest-first from the local archive. Filter by half-open UTC epoch-second bounds (from_uts inclusive, to_uts exclusive) and/or inclusive local dates; paginate with the opaque next_cursor. Currently-playing rows are never stored."
  use Anubis.Server.Component, type: :tool, scopes: ["music:read"]
  use Mcp.Tool

  @impl Mcp.Tool
  def name, do: "music.get_scrobbles"
  @impl Mcp.Tool
  def scopes, do: ["music:read"]

  schema do
    field :from_uts, :integer, required: false, description: "Inclusive UTC epoch seconds."
    field :to_uts, :integer, required: false, description: "Exclusive UTC epoch seconds."
    field :from_date, :string, required: false, description: "Inclusive local date, YYYY-MM-DD."
    field :to_date, :string, required: false, description: "Inclusive local date, YYYY-MM-DD."
    field :limit, :integer, required: false, description: "Rows per page, 1..200 (default 50)."

    field :cursor, :string,
      required: false,
      description: "Opaque next_cursor from the prior page."

    field :include_raw, :boolean,
      required: false,
      description: "Include the stored provider payload (default false)."
  end

  @impl true
  def execute(params, frame) do
    opts = %{
      from_s: Map.get(params, :from_uts),
      to_s: Map.get(params, :to_uts),
      from_date: Map.get(params, :from_date),
      to_date: Map.get(params, :to_date),
      limit: Map.get(params, :limit),
      cursor: Map.get(params, :cursor),
      include_raw: Map.get(params, :include_raw, false)
    }

    Mcp.Music.ToolUtil.reply(Mcp.Music.list_scrobbles(opts), frame)
  end
end

defmodule Mcp.Tools.MusicGetDailySummary do
  @moduledoc "Return one row per local date with scrobble count, distinct artists/tracks, and first/last listening timestamps. from/to are inclusive YYYY-MM-DD dates and both default to today."
  use Anubis.Server.Component, type: :tool, scopes: ["music:read"]
  use Mcp.Tool

  @impl Mcp.Tool
  def name, do: "music.get_daily_summary"
  @impl Mcp.Tool
  def scopes, do: ["music:read"]

  schema do
    field :from, :string, required: false, description: "Inclusive local date, YYYY-MM-DD."
    field :to, :string, required: false, description: "Inclusive local date, YYYY-MM-DD."
  end

  @impl true
  def execute(params, frame) do
    {from, to} = Mcp.Music.ToolUtil.date_range(params, 1)

    result =
      case Mcp.Music.daily_summaries(from, to) do
        {:ok, rows} -> {:ok, %{from: from, to: to, rows: rows}}
        error -> error
      end

    Mcp.Music.ToolUtil.reply(result, frame)
  end
end

defmodule Mcp.Tools.MusicGetTopItems do
  @moduledoc "Rank locally stored Last.fm artists, tracks, or albums by completed scrobble count over an inclusive local-date range. The range defaults to the last 30 days; this is archive aggregation, not Last.fm's remote chart endpoint."
  use Anubis.Server.Component, type: :tool, scopes: ["music:read"]
  use Mcp.Tool

  @impl Mcp.Tool
  def name, do: "music.get_top_items"
  @impl Mcp.Tool
  def scopes, do: ["music:read"]

  schema do
    field :kind, :string, required: true, description: "artist | track | album"
    field :from, :string, required: false, description: "Inclusive local date, YYYY-MM-DD."
    field :to, :string, required: false, description: "Inclusive local date, YYYY-MM-DD."
    field :limit, :integer, required: false, description: "Items to return, 1..200 (default 20)."
  end

  @impl true
  def execute(%{kind: kind} = params, frame) do
    {from, to} = Mcp.Music.ToolUtil.date_range(params, 30)
    limit = Map.get(params, :limit, 20)

    result =
      case Mcp.Music.top_items(kind, from, to, limit) do
        {:ok, rows} -> {:ok, %{kind: kind, from: from, to: to, rows: rows}}
        error -> error
      end

    Mcp.Music.ToolUtil.reply(result, frame)
  end
end

defmodule Mcp.Tools.MusicGetSyncStatus do
  @moduledoc "Read Last.fm synchronization status without triggering a write: configuration/enabled state, local archive coverage, hourly incremental outcome, and resumable historical-backfill progress. Never returns the API key."
  use Anubis.Server.Component, type: :tool, scopes: ["music:read"]
  use Mcp.Tool

  @impl Mcp.Tool
  def name, do: "music.get_sync_status"
  @impl Mcp.Tool
  def scopes, do: ["music:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    {:reply, Anubis.Server.Response.json(Anubis.Server.Response.tool(), Mcp.Music.Sync.status()),
     frame}
  end
end
