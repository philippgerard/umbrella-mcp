# Withings adapter diagnostics (ported from the earlier TypeScript server). oauth_status is
# health:read; force_sync writes health rows so it is health:write.

defmodule Mcp.Tools.HealthWithingsOauthStatus do
  @moduledoc "Withings connection status: configured?, connected?, token scope/expiry, whether a fresh authorization awaits verification (`sync_pending`), and last sync run/success/error. Pending resource errors are marked non-current."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "health.withings_oauth_status"
  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
  end

  @impl true
  def execute(_p, frame),
    do: {:reply, Response.json(Response.tool(), Mcp.Health.Withings.status()), frame}
end

defmodule Mcp.Tools.HealthWithingsForceSync do
  @moduledoc "Trigger a Withings sync now (measures + sleep). Returns upsert counts. Fails clearly if Withings is not configured/connected."
  use Anubis.Server.Component, type: :tool, scopes: ["health:write"]
  use Mcp.Tool
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "health.withings_force_sync"
  @impl Mcp.Tool
  def scopes, do: ["health:write"]

  schema do
    field :lookback_days, :integer,
      required: false,
      description: "Days back to re-sync (default the configured lookback, ~30)."
  end

  @impl true
  def execute(p, frame) do
    opts = if d = Map.get(p, :lookback_days), do: [lookback_days: d], else: []

    case Mcp.Health.Withings.force_sync(opts) do
      {:ok, counts} -> {:reply, Response.json(Response.tool(), counts), frame}
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end
end
