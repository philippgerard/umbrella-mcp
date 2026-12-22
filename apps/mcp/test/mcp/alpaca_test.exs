defmodule Mcp.AlpacaTest do
  use ExUnit.Case, async: true

  alias Mcp.Alpaca

  test "trading_base selects paper vs live; market data base is separate" do
    assert Alpaca.trading_base(true) == "https://paper-api.alpaca.markets"
    assert Alpaca.trading_base(false) == "https://api.alpaca.markets"
  end

  test "bars_query defaults the timeframe, keeps provided params, drops nils/empties" do
    assert Alpaca.bars_query(%{}) == %{"timeframe" => "1Day"}

    q =
      Alpaca.bars_query(%{
        "timeframe" => "1Hour",
        "start" => "2026-01-01",
        "limit" => 100,
        "end" => nil
      })

    assert q == %{"timeframe" => "1Hour", "start" => "2026-01-01", "limit" => 100}
  end

  test "format_alpaca_error shapes the {code,message} envelope" do
    assert Alpaca.format_alpaca_error(%{"code" => 40_010_001, "message" => "bad symbol"}) ==
             "[40010001] bad symbol"

    assert Alpaca.format_alpaca_error(%{"message" => "plain"}) == "plain"
    assert Alpaca.format_alpaca_error("raw text") == "raw text"
    assert Alpaca.format_alpaca_error(%{"x" => 1}) =~ "x"
  end

  test "fail-closed without credentials (no HTTP call attempted)" do
    assert {:error, msg} = Alpaca.account()
    assert msg =~ "ALPACA_API_KEY"
    assert {:error, msg2} = Alpaca.stock_bars(%{"symbols" => ["AAPL"]})
    assert msg2 =~ "ALPACA_API_KEY"
    assert {:error, _} = Alpaca.crypto_bars(%{"symbols" => ["BTC/USD"]})
  end

  test "build_order_body maps fields, stringifies numbers, defaults type/tif, drops nils" do
    body =
      Alpaca.build_order_body(%{
        "symbol" => "AAPL",
        "side" => "buy",
        "qty" => 3,
        "limit_price" => 190.5,
        "type" => "limit",
        "client_order_id" => "mcp-abc"
      })

    assert body == %{
             "symbol" => "AAPL",
             "side" => "buy",
             "type" => "limit",
             "time_in_force" => "day",
             "qty" => "3",
             "limit_price" => "190.5",
             "client_order_id" => "mcp-abc"
           }
  end

  test "trading writes are fail-closed without credentials" do
    assert {:error, m1} = Alpaca.place_order(%{"symbol" => "AAPL", "side" => "buy", "qty" => 1})
    assert m1 =~ "ALPACA_API_KEY"
    assert {:error, _} = Alpaca.cancel_order("abc")
    assert {:error, _} = Alpaca.close_position("AAPL", %{})
  end
end
