defmodule Mcp.Tools.DiagnosticsListSources do
  @moduledoc """
  List registered external providers and their current privacy-safe lifecycle
  status. This is the discovery entry point for provider troubleshooting; use
  diagnostics_get_source_snapshot for one provider and the sync-failure tools
  for retained failed or partial runs. Account labels, credentials, raw provider
  payloads, URL queries, request logs, and runtime logs are never returned.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["diagnostics:read"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "diagnostics.list_sources"

  @impl Mcp.Tool
  def scopes, do: ["diagnostics:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    case Mcp.Diagnostics.list_sources() do
      {:ok, sources} ->
        {:reply,
         Response.json(Response.tool(), %{"count" => length(sources), "sources" => sources}),
         frame}

      {:error, _reason} ->
        {:reply, Response.error(Response.tool(), "diagnostics_unavailable"), frame}
    end
  end
end
