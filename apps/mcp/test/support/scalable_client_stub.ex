defmodule Mcp.Test.ScalableClientStub do
  @moduledoc false

  def list_tools(max_pages), do: dispatch({:list_tools, max_pages})
  def call_tool(tool, arguments), do: dispatch({:call_tool, tool, arguments})

  defp dispatch(call) do
    :mcp
    |> Application.fetch_env!(:scalable_client_stub)
    |> then(& &1.(call))
  end
end
