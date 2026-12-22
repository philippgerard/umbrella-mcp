defmodule Mcp.AlpacaHttpTest do
  @moduledoc """
  HTTP-layer coverage for the Alpaca client + tools via the injected
  `:alpaca_request` seam (no network/credentials). Credentials are set so
  `auth_headers` passes; the stub returns canned `Finch.Response`s so we exercise
  the JSON→map shaping, non-2xx/error branches, the approval EXECUTE path for a
  trade, and the read tool wrappers. Fail-closed + pure helpers live in
  `alpaca_test.exs` and are not duplicated here.
  """
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers

  alias Mcp.Alpaca
  alias Mcp.Approvals.Executor

  setup do
    Application.put_env(:mcp, :alpaca_api_key, "key-test")
    Application.put_env(:mcp, :alpaca_secret_key, "secret-test")
    Application.put_env(:mcp, :alpaca_paper, true)

    on_exit(fn ->
      Application.delete_env(:mcp, :alpaca_api_key)
      Application.delete_env(:mcp, :alpaca_secret_key)
      Application.delete_env(:mcp, :alpaca_paper)
      Application.delete_env(:mcp, :alpaca_request)
    end)

    :ok
  end

  defp stub(fun), do: Application.put_env(:mcp, :alpaca_request, fun)

  defp ok(status, body), do: {:ok, %Finch.Response{status: status, body: body}}

  # ── read endpoints (alpaca.ex) ───────────────────────────────────────────────

  test "account decodes the trading JSON body on 200" do
    stub(fn :get, url, nil ->
      assert url == "https://paper-api.alpaca.markets/v2/account"
      ok(200, ~s({"buying_power":"1000","status":"ACTIVE"}))
    end)

    assert {:ok, %{"buying_power" => "1000", "status" => "ACTIVE"}} = Alpaca.account()
  end

  test "positions decodes a JSON array on 200" do
    stub(fn :get, _url, nil -> ok(200, ~s([{"symbol":"AAPL","qty":"3"}])) end)
    assert {:ok, [%{"symbol" => "AAPL", "qty" => "3"}]} = Alpaca.positions()
  end

  test "orders folds query params into the URL and decodes the body" do
    stub(fn :get, url, nil ->
      assert url =~ "https://paper-api.alpaca.markets/v2/orders?"
      assert url =~ "status=open"
      assert url =~ "symbols=AAPL%2CMSFT"
      ok(200, ~s([{"id":"o1"}]))
    end)

    assert {:ok, [%{"id" => "o1"}]} =
             Alpaca.orders(%{"status" => "open", "symbols" => ["AAPL", "MSFT"]})
  end

  test "stock_bars hits the market-data base with symbols" do
    stub(fn :get, url, nil ->
      assert url =~ "https://data.alpaca.markets/v2/stocks/bars?"
      assert url =~ "symbols=AAPL"
      assert url =~ "timeframe=1Day"
      ok(200, ~s({"bars":{"AAPL":[{"c":190.0}]}}))
    end)

    assert {:ok, %{"bars" => %{"AAPL" => [%{"c" => 190.0}]}}} =
             Alpaca.stock_bars(%{"symbols" => ["AAPL"]})
  end

  test "stock_latest_quote decodes the latest-quote payload" do
    stub(fn :get, url, nil ->
      assert url =~ "https://data.alpaca.markets/v2/stocks/quotes/latest?"
      ok(200, ~s({"quotes":{"AAPL":{"bp":189.9,"ap":190.1}}}))
    end)

    assert {:ok, %{"quotes" => %{"AAPL" => %{"bp" => 189.9}}}} =
             Alpaca.stock_latest_quote(%{"symbols" => "AAPL"})
  end

  test "stock_snapshot decodes the snapshot payload" do
    stub(fn :get, _url, nil -> ok(200, ~s({"AAPL":{"latestTrade":{"p":190.0}}})) end)

    assert {:ok, %{"AAPL" => %{"latestTrade" => %{"p" => 190.0}}}} =
             Alpaca.stock_snapshot(%{"symbols" => "AAPL"})
  end

  test "non-2xx surfaces the shaped Alpaca error envelope" do
    stub(fn :get, _url, nil -> ok(403, ~s({"code":40110000,"message":"forbidden"})) end)
    assert {:error, "Alpaca 403: [40110000] forbidden"} = Alpaca.account()
  end

  test "transport error surfaces a failed-request message" do
    stub(fn :get, _url, nil -> {:error, %RuntimeError{message: "connection refused"}} end)
    assert {:error, "Alpaca request failed: connection refused"} = Alpaca.positions()
  end

  # ── trade EXECUTE path (approval executor → stubbed POST) ─────────────────────

  test "place_stock_order execute path posts the order body and decodes success" do
    stub(fn :post, url, body ->
      assert url == "https://paper-api.alpaca.markets/v2/orders"

      assert body == %{
               "symbol" => "AAPL",
               "side" => "buy",
               "type" => "market",
               "time_in_force" => "day",
               "qty" => "1"
             }

      ok(200, ~s({"id":"ord-1","status":"accepted"}))
    end)

    assert {:ok, %{"id" => "ord-1", "status" => "accepted"}} =
             Executor.run("alpaca.place_stock_order", %{
               "symbol" => "AAPL",
               "side" => "buy",
               "qty" => 1
             })
  end

  test "place_stock_order execute path surfaces the Alpaca error envelope on rejection" do
    stub(fn :post, _url, _body ->
      ok(422, ~s({"code":40310000,"message":"insufficient buying power"}))
    end)

    assert {:error, "Alpaca 422: [40310000] insufficient buying power"} =
             Executor.run("alpaca.place_stock_order", %{
               "symbol" => "AAPL",
               "side" => "buy",
               "qty" => 1
             })
  end

  # ── read tools (alpaca_tools.ex) via the execute/2 wrapper ────────────────────

  test "get_account tool decodes the account response" do
    stub(fn :get, _url, nil -> ok(200, ~s({"equity":"5000"})) end)
    assert {:ok, %{"equity" => "5000"}} = call_tool(Mcp.Tools.AlpacaGetAccount, %{})
  end

  test "get_positions tool decodes the positions array" do
    stub(fn :get, _url, nil -> ok(200, ~s([{"symbol":"MSFT"}])) end)
    assert {:ok, [%{"symbol" => "MSFT"}]} = call_tool(Mcp.Tools.AlpacaGetPositions, %{})
  end

  test "get_stock_bars tool decodes the bars response" do
    stub(fn :get, url, nil ->
      assert url =~ "data.alpaca.markets/v2/stocks/bars"
      ok(200, ~s({"bars":{"AAPL":[{"o":1.0}]}}))
    end)

    assert {:ok, %{"bars" => %{"AAPL" => [%{"o" => 1.0}]}}} =
             call_tool(Mcp.Tools.AlpacaGetStockBars, %{symbols: ["AAPL"]})
  end

  test "get_account tool surfaces a non-2xx error envelope" do
    stub(fn :get, _url, nil -> ok(500, ~s({"message":"boom"})) end)
    assert {:error, msg} = call_tool(Mcp.Tools.AlpacaGetAccount, %{})
    assert msg =~ "Alpaca 500"
  end
end
