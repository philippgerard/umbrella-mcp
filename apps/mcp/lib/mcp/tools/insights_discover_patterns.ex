defmodule Mcp.Tools.InsightsDiscoverPatterns do
  @moduledoc """
  Queue a persistent cross-domain pattern discovery scan over an inclusive
  local-date window (default: the 365 completed days ending yesterday; max 366
  days). It returns a durable scan id immediately. Use
  insights_get_pattern_scan to poll delivery and insights_get_pattern_run to
  inspect terminal readiness and aggregate evidence. Only an unfiltered, ready,
  source-complete canonical scan can update cards; custom windows and source
  pins are diagnostic and isolated. Source pins are exact 1..80-byte lower-case code-safe
  identifiers. At most one diagnostic is active globally; exact active retries
  reuse its receipt. Console and MCP requests share a six-scan rolling-hour
  admission budget across canonical and diagnostic lanes; scheduled canonical
  work keeps its independent cadence. On MCP 2026-07-28, clients advertising
  Tasks with both insights:write and insights:read receive a caller-bound task
  instead. Poll tasks/get for the terminal scan and run ID. Cancelling stops
  following this caller’s task; coalesced scans continue.
  This is observational ASSOCIATION, never causation. insights:write is sensitive
  because the resulting ledger federates health, mood, and other private context.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["insights:write"]
  use Mcp.Tool

  alias Anubis.Server.{Frame, Response}
  alias Mcp.Insights.{PatternDiscovery, Patterns, ScanTasks}

  @impl Mcp.Tool
  def name, do: "insights.discover_patterns"

  @impl Mcp.Tool
  def scopes, do: ["insights:write"]

  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => false, "idempotentHint" => false}

  schema do
    field :from, :string,
      required: false,
      description: "Optional first factor date, YYYY-MM-DD in LOCAL_TZ (inclusive)."

    field :to, :string,
      required: false,
      description:
        "Optional last factor date, YYYY-MM-DD in LOCAL_TZ (inclusive). Defaults to yesterday."

    field :source, :string,
      required: false,
      description:
        "Optional exact 1..80-byte lower-case biometric source slug starting with a letter or digit and then using letters, digits, underscore, period, colon, or hyphen. Omit to keep each biometric metric source-pure using its dominant source."
  end

  @impl true
  def execute(params, frame) do
    discovery_params =
      %{
        "from" => Map.get(params, :from),
        "to" => Map.get(params, :to),
        "source" => Map.get(params, :source)
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    options = [origin: "mcp", task_owner: ScanTasks.negotiated_owner(frame)]

    with {:ok, _window} <- PatternDiscovery.validate_params(discovery_params),
         {:ok, result} <- Patterns.request_scan(discovery_params, options) do
      case result do
        %{"resultType" => "task"} ->
          {:reply, Response.tool(), Frame.assign(frame, :native_scan_task, result)}

        receipt ->
          {:reply, Response.json(Response.tool(), receipt), frame}
      end
    else
      {:error, message} -> {:reply, Response.error(Response.tool(), message), frame}
    end
  end
end
