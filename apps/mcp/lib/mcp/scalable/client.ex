defmodule Mcp.Scalable.Client do
  @moduledoc "Authenticated client boundary for Scalable Capital's hosted MCP server."

  alias Mcp.Scalable.OAuth

  def list_tools(max_pages \\ 20) do
    with {:ok, token} <- OAuth.valid_access_token() do
      upstream().list_tools(token, max_pages)
    end
  end

  def call_tool(tool, arguments) when is_binary(tool) and is_map(arguments) do
    with {:ok, token} <- OAuth.valid_access_token() do
      upstream().call_tool(token, tool, arguments)
    end
  end

  defp upstream,
    do: Application.get_env(:mcp, :scalable_upstream_client, Mcp.Scalable.Upstream)
end
