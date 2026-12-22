defmodule Mcp.Tools.DiagnosticsListSyncFailures do
  @moduledoc """
  List newest retained failed or partial sync runs for one registered provider.
  Pass the `mcp` and `source_id` returned by diagnostics_list_sources; optionally
  narrow to an exact resource. Results contain only centrally redacted summaries
  and run metadata. Use diagnostics_get_sync_failure to inspect a row's bounded
  structured component errors. Successful runs and raw logs are not available.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["diagnostics:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "diagnostics.list_sync_failures"

  @impl Mcp.Tool
  def scopes, do: ["diagnostics:read"]

  schema do
    field :mcp, :string,
      required: true,
      description: "Canonical provider context returned by diagnostics_list_sources."

    field :source_id, :string,
      required: true,
      description: "Stable provider id returned by diagnostics_list_sources."

    field :resource, :string,
      required: false,
      description: "Optional exact resource lane, for example cycles_workouts."

    field :limit, :integer,
      required: false,
      description: "Newest rows to return (default 20, clamped to 1..20)."
  end

  @impl true
  def execute(params, frame) do
    opts = [resource: Map.get(params, :resource), limit: Map.get(params, :limit, 20)]

    case Mcp.Diagnostics.list_sync_failures(params.mcp, params.source_id, opts) do
      {:ok, result} ->
        {:reply, Response.json(Response.tool(), result), frame}

      {:error, :not_found} ->
        {:reply, Response.error(Response.tool(), "diagnostic_source_not_found"), frame}

      {:error, _reason} ->
        {:reply, Response.error(Response.tool(), "diagnostics_unavailable"), frame}
    end
  end
end
