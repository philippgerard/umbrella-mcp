defmodule Mcp.Scalable.Provider do
  @moduledoc "Scalable Capital's hosted MCP connection as a Console data-source adapter."

  @behaviour Mcp.Provider

  alias Mcp.Provider
  alias Mcp.Scalable.OAuth

  @impl true
  def group, do: Provider.group(:finance)

  @impl true
  def mcp, do: "scalable"

  @impl true
  def id, do: "scalable"

  @impl true
  def source do
    status = OAuth.connection_status()

    %{
      mcp: mcp(),
      id: id(),
      name: "Scalable Capital",
      blurb: "Live portfolio and market-data reads through Scalable's hosted MCP.",
      source_type: :oauth,
      configured: status.configured,
      schedule: "live on demand",
      direction: :inbound,
      status_tracked: false,
      connected: status.connected,
      token_expired: status.token_expired,
      token_expires_at: status.expires_at,
      scope: status.scope,
      last_run_at: status.last_error_at,
      last_success_at: status.obtained_at,
      last_error: status.last_error,
      details: [
        %{label: "transport", value: "hosted MCP · OAuth + PKCE"},
        %{label: "local access", value: "published read operations only"}
      ],
      manage_url: OAuth.connect_url(),
      status_label: "connection",
      reauthorize_supported: false
    }
  end

  @impl true
  def disconnect, do: OAuth.disconnect()
end
