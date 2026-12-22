defmodule Mcp.Tools.DiagnosticsGetSourceSnapshot do
  @moduledoc """
  Get one registered provider's current privacy-safe lifecycle snapshot and its
  newest retained failed or partial run. Pass the `mcp` and `source_id` returned
  by diagnostics_list_sources. Use diagnostics_list_sync_failures for history
  and diagnostics_get_sync_failure for bounded component errors. This tool never
  returns raw provider responses, account labels, credentials, or runtime logs.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["diagnostics:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "diagnostics.get_source_snapshot"

  @impl Mcp.Tool
  def scopes, do: ["diagnostics:read"]

  schema do
    field :mcp, :string,
      required: true,
      description: "Canonical provider context returned by diagnostics_list_sources."

    field :source_id, :string,
      required: true,
      description: "Stable provider id returned by diagnostics_list_sources."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Diagnostics.get_source_snapshot(params.mcp, params.source_id) do
      {:ok, snapshot} ->
        {:reply, Response.json(Response.tool(), snapshot), frame}

      {:error, :not_found} ->
        {:reply, Response.error(Response.tool(), "diagnostic_source_not_found"), frame}

      {:error, _reason} ->
        {:reply, Response.error(Response.tool(), "diagnostics_unavailable"), frame}
    end
  end
end
