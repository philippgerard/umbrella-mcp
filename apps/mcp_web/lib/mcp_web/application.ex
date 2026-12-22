defmodule McpWeb.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      McpWeb.Telemetry,
      # Public endpoint (/mcp + OAuth) and the loopback-bound Console endpoint.
      McpWeb.Endpoint,
      McpWeb.ConsoleEndpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: McpWeb.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    McpWeb.Endpoint.config_change(changed, removed)
    McpWeb.ConsoleEndpoint.config_change(changed, removed)
    :ok
  end
end
