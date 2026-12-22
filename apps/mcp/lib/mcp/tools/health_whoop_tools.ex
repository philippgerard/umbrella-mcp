# Whoop adapter diagnostics (ported from the earlier TypeScript server). oauth_status / unmapped_sports
# are health:read; force_sync writes health rows so it is health:write.

defmodule Mcp.Tools.HealthWhoopOauthStatus do
  @moduledoc "Whoop connection status: configured?, connected?, token scope/expiry, whether a fresh authorization awaits verification (`sync_pending`), and last sync run/success/error per resource. Pending resource errors are marked non-current."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "health.whoop_oauth_status"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_p, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Health.Whoop.status()), frame}
end

defmodule Mcp.Tools.HealthWhoopForceSync do
  @moduledoc "Trigger a Whoop sync now (sliding window). Returns upsert counts. Fails clearly if Whoop is not configured/connected."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "health.whoop_force_sync"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :lookback_days, :integer,
      required: false,
      description: "Days back to re-sync (default the configured lookback, ~14)."
  end

  @impl true
  def execute(p, frame) do
    opts = if d = Map.get(p, :lookback_days), do: [lookback_days: d], else: []

    case Mcp.Health.Whoop.force_sync(opts) do
      {:ok, counts} -> {:reply, Response.json(Response.tool(), counts), frame}
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end
end

defmodule Mcp.Tools.HealthWhoopUnmappedSports do
  @moduledoc "Whoop sport_names seen in stored workouts that are NOT yet in the activity-kind dictionary (they fall back to 'other'). Report these so the mapping can be extended."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "health.whoop_unmapped_sports"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_p, frame),
    do:
      {:reply,
       Response.json(Response.tool(), %{"unmapped" => Mcp.Health.Whoop.unmapped_sports()}), frame}
end
