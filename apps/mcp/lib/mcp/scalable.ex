defmodule Mcp.Scalable do
  @moduledoc """
  Read-only, broker-scoped gateway to Scalable Capital's hosted MCP server.

  Scalable publishes tool identifiers but not their JSON schemas. This context
  therefore exposes the published read operations through a fixed allowlist and
  discovers the account's live schemas at runtime. Remote annotations never add
  authority: every mutation and every order operation remains withheld.
  """

  @read_tools ~w(
    get_account_profile
    list_accessible_portfolios
    get_portfolio_overview
    get_portfolio_holdings
    get_portfolio_cash_breakdown
    get_portfolio_performance
    list_portfolio_transactions
    get_transaction_details
    get_overnight_summary
    search_securities
    search_derivatives
    get_security_quote
    get_security_chart
    get_security_news
    list_watchlist_items
    list_price_alerts
    list_savings_plans
    get_savings_plan_config
  )

  @withheld_tools ~w(
    add_watchlist_item
    remove_watchlist_item
    create_price_alert
    remove_price_alert
    upsert_savings_plan
    remove_savings_plan
    preview_buy_order
    submit_buy_order
    preview_sell_order
    submit_sell_order
    cancel_order
  )

  @max_tool_pages 20

  def read_tools, do: @read_tools
  def withheld_tools, do: @withheld_tools

  @doc "Discover live schemas for the fixed read allowlist; never widens that allowlist."
  def list_capabilities do
    with {:ok, remote_tools} <- client().list_tools(@max_tool_pages),
         :ok <- validate_remote_tools(remote_tools) do
      by_name = Map.new(remote_tools, &{&1["name"], &1})
      available = Enum.flat_map(@read_tools, &present_tool(by_name, &1))
      available_names = MapSet.new(available, & &1["name"])

      {:ok,
       %{
         "available_reads" => available,
         "unavailable_reads" => Enum.reject(@read_tools, &MapSet.member?(available_names, &1)),
         "withheld_mutations" => @withheld_tools,
         "note" =>
           "Runtime availability varies by account and rollout. Only the code-owned read allowlist can be called; remote metadata cannot grant additional authority."
       }}
    end
  end

  @doc "Call one code-owned Scalable read operation with its runtime-discovered arguments."
  def read(tool, arguments \\ %{})

  def read(tool, arguments) when tool in @read_tools and is_map(arguments) do
    client().call_tool(tool, arguments)
  end

  def read(tool, _arguments) when tool in @read_tools,
    do: {:error, "Scalable operation and arguments must be valid"}

  def read(tool, _arguments) when is_binary(tool),
    do: {:error, "Scalable operation is not in the local read allowlist"}

  def read(_tool, _arguments), do: {:error, "Scalable operation and arguments must be valid"}

  defp validate_remote_tools(tools) when is_list(tools) do
    if Enum.all?(tools, &valid_remote_tool?/1) do
      names = Enum.map(tools, & &1["name"])

      if Enum.uniq(names) == names,
        do: :ok,
        else: {:error, "Scalable tools/list returned an unexpected payload"}
    else
      {:error, "Scalable tools/list returned an unexpected payload"}
    end
  end

  defp validate_remote_tools(_),
    do: {:error, "Scalable tools/list returned an unexpected payload"}

  defp valid_remote_tool?(%{"name" => name, "inputSchema" => schema})
       when is_binary(name) and name != "" and is_map(schema),
       do: true

  defp valid_remote_tool?(_), do: false

  defp present_tool(by_name, name) do
    case by_name[name] do
      %{} = tool -> [Map.take(tool, ~w(name description inputSchema outputSchema annotations))]
      _ -> []
    end
  end

  defp client, do: Application.get_env(:mcp, :scalable_client, Mcp.Scalable.Client)
end
