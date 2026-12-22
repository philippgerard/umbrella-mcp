defmodule McpWeb.HealthController do
  @moduledoc "Liveness (/health) and readiness (/ready) probes."
  use McpWeb, :controller

  def health(conn, _params), do: json(conn, %{status: "ok"})

  def ready(conn, _params) do
    checks = [
      repo_ok?(Mcp.Repos.Auth),
      repo_ok?(Mcp.Repos.Oban),
      process_alive?(Mcp.Finch),
      Mcp.Registry.count() > 0
    ]

    # These probes are unauthenticated and public. The orchestrator only needs the
    # status code (200/503); the per-component breakdown is internal-architecture
    # detail (repo/process names), so it is NOT serialized to the caller.
    if Enum.all?(checks) do
      json(conn, %{status: "ready"})
    else
      conn |> put_status(503) |> json(%{status: "not_ready"})
    end
  end

  defp repo_ok?(repo) do
    case repo.query("SELECT 1") do
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp process_alive?(name) do
    case Process.whereis(name) do
      nil -> false
      pid -> Process.alive?(pid)
    end
  end
end
