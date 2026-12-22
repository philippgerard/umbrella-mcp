defmodule Mcp.ScalableTest do
  use ExUnit.Case, async: false

  alias Mcp.Scalable
  alias Mcp.Tools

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

  setup do
    previous_client = Application.get_env(:mcp, :scalable_client)
    previous_stub = Application.get_env(:mcp, :scalable_client_stub)
    Application.put_env(:mcp, :scalable_client, Mcp.Test.ScalableClientStub)

    on_exit(fn ->
      restore_env(:scalable_client, previous_client)
      restore_env(:scalable_client_stub, previous_stub)
    end)

    :ok
  end

  test "the local read and withheld-operation sets are fixed" do
    assert Scalable.read_tools() == @read_tools
    assert Scalable.withheld_tools() == @withheld_tools
    assert MapSet.disjoint?(MapSet.new(@read_tools), MapSet.new(@withheld_tools))
  end

  test "capability discovery exposes only allowlisted schema fields" do
    stub_client(fn
      {:list_tools, 20} ->
        {:ok,
         [
           %{
             "name" => "get_account_profile",
             "description" => "Account profile",
             "inputSchema" => %{"type" => "object"},
             "outputSchema" => %{"type" => "object"},
             "annotations" => %{"readOnlyHint" => true},
             "privateProviderField" => "must-not-cross"
           },
           %{
             "name" => "submit_buy_order",
             "description" => "withheld order",
             "inputSchema" => %{"type" => "object"}
           },
           %{
             "name" => "future_remote_read",
             "description" => "not code-owned",
             "inputSchema" => %{"type" => "object"}
           },
           %{
             "name" => "get_security_quote",
             "description" => "Security quote",
             "inputSchema" => %{
               "type" => "object",
               "properties" => %{"isin" => %{"type" => "string"}}
             }
           }
         ]}
    end)

    assert {:ok, capabilities} = Scalable.list_capabilities()

    assert Enum.map(capabilities["available_reads"], & &1["name"]) == [
             "get_account_profile",
             "get_security_quote"
           ]

    profile = hd(capabilities["available_reads"])

    assert Map.keys(profile) |> Enum.sort() ==
             ~w(annotations description inputSchema name outputSchema)

    refute Map.has_key?(profile, "privateProviderField")
    refute Enum.any?(capabilities["available_reads"], &(&1["name"] == "submit_buy_order"))
    refute Enum.any?(capabilities["available_reads"], &(&1["name"] == "future_remote_read"))
    assert capabilities["withheld_mutations"] == @withheld_tools

    assert capabilities["unavailable_reads"] ==
             @read_tools -- ["get_account_profile", "get_security_quote"]
  end

  test "capability pagination errors are preserved" do
    stub_client(fn {:list_tools, 20} ->
      {:error, "Scalable tools/list exceeded the pagination limit"}
    end)

    assert Scalable.list_capabilities() ==
             {:error, "Scalable tools/list exceeded the pagination limit"}
  end

  test "malformed remote tool entries fail closed" do
    stub_client(fn {:list_tools, 20} ->
      {:ok, [%{"name" => "get_account_profile"}, 7]}
    end)

    assert Scalable.list_capabilities() ==
             {:error, "Scalable tools/list returned an unexpected payload"}
  end

  test "duplicate remote names fail closed instead of selecting an ambiguous schema" do
    tool = %{"name" => "get_account_profile", "inputSchema" => %{"type" => "object"}}
    stub_client(fn {:list_tools, 20} -> {:ok, [tool, tool]} end)

    assert Scalable.list_capabilities() ==
             {:error, "Scalable tools/list returned an unexpected payload"}
  end

  test "every published mutation and order name is rejected locally without an upstream call" do
    stub_client(fn call -> flunk("withheld operation reached upstream: #{inspect(call)}") end)

    for operation <- @withheld_tools do
      assert Scalable.read(operation, %{}) ==
               {:error, "Scalable operation is not in the local read allowlist"}
    end

    assert Scalable.read("future_remote_tool", %{}) ==
             {:error, "Scalable operation is not in the local read allowlist"}

    assert Scalable.read(:get_account_profile, %{}) ==
             {:error, "Scalable operation and arguments must be valid"}

    assert Scalable.read("get_account_profile", []) ==
             {:error, "Scalable operation and arguments must be valid"}
  end

  test "an allowlisted read forwards only the selected operation and argument map" do
    test_pid = self()

    stub_client(fn {:call_tool, "get_security_quote", %{"isin" => "DE000TEST123"}} ->
      send(test_pid, :called)
      {:ok, %{"price" => 12.34, "currency" => "EUR"}}
    end)

    assert Scalable.read("get_security_quote", %{"isin" => "DE000TEST123"}) ==
             {:ok, %{"price" => 12.34, "currency" => "EUR"}}

    assert_received :called
  end

  test "Scalable tools have exact scopes and Registry/Server wiring" do
    expected = %{
      Tools.ScalableStatus => {"scalable.status", "scalable_status", ["scalable:read"]},
      Tools.ScalableConnectUrl =>
        {"scalable.connect_url", "scalable_connect_url", ["scalable:write"]},
      Tools.ScalableListCapabilities =>
        {"scalable.list_capabilities", "scalable_list_capabilities", ["scalable:read"]},
      Tools.ScalableRead => {"scalable.read", "scalable_read", ["scalable:read"]}
    }

    advertised = Map.new(Mcp.Server.__components__(:tool), &{&1.handler, &1.name})

    for {module, {canonical_name, wire_name, scopes}} <- expected do
      assert module in Mcp.Registry.tools()
      assert module.name() == canonical_name
      assert module.scopes() == scopes
      assert module.__scopes__() == scopes
      assert advertised[module] == wire_name
    end

    assert "scalable:read" in Mcp.Auth.Config.scopes_supported()
    assert "scalable:write" in Mcp.Auth.Config.scopes_supported()
    refute "scalable:trade" in Mcp.Auth.Config.scopes_supported()
  end

  defp stub_client(fun), do: Application.put_env(:mcp, :scalable_client_stub, fun)

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
