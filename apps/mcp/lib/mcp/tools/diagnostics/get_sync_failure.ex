defmodule Mcp.Tools.DiagnosticsGetSyncFailure do
  @moduledoc """
  Get one retained sync-failure row by the integer id returned from
  diagnostics_list_sync_failures. The result contains only centrally redacted,
  allowlisted component errors and bounded metadata. Expired rows, successful
  runs, raw provider payloads, request logs, and runtime logs are unavailable.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["diagnostics:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "diagnostics.get_sync_failure"

  @impl Mcp.Tool
  def scopes, do: ["diagnostics:read"]

  schema do
    field :id, :integer,
      required: true,
      description: "Retained failure id returned by diagnostics_list_sync_failures."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Diagnostics.get_sync_failure(params.id) do
      {:ok, failure} ->
        {:reply, Response.json(Response.tool(), failure), frame}

      {:error, :not_found} ->
        {:reply, Response.error(Response.tool(), "diagnostic_failure_not_found"), frame}

      {:error, _reason} ->
        {:reply, Response.error(Response.tool(), "diagnostics_unavailable"), frame}
    end
  end
end
