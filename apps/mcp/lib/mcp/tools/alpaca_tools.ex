# Alpaca tools — native REST. The READ surface (alpaca:read): account, positions,
# orders, market data. All call out via Mcp.Finch with the ALPACA_* credentials;
# with no keys set they return a clear "not set" error. Order placement / cancel /
# close are the sensitive tier (alpaca:trade): they never execute inline but
# stage through the owner approval gate (Mcp.Approvals), and
# alpaca.check_approval_status reports the outcome.

defmodule Mcp.Alpaca.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)
  def reply({:ok, data}, frame), do: {:reply, Response.json(Response.tool(), data), frame}
  def reply({:error, msg}, frame), do: {:reply, Response.error(Response.tool(), msg), frame}
end

defmodule Mcp.Tools.AlpacaGetAccount do
  @moduledoc "Current Alpaca account state: buying power, cash, equity, status, paper/live mode, and provider-reported trading blocks. Retired day-trading account fields are not reconstructed."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_account"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: reply(Mcp.Alpaca.account(), frame)
end

defmodule Mcp.Tools.AlpacaGetPositions do
  @moduledoc "All open positions with quantity, market value, cost basis, and unrealized P/L."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_positions"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: reply(Mcp.Alpaca.positions(), frame)
end

defmodule Mcp.Tools.AlpacaGetPosition do
  @moduledoc "A single open position by ticker symbol (quantity, market value, cost basis, unrealized P/L); use get_positions to fetch all at once."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_position"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbol, :string, required: true, description: "Ticker symbol, e.g. AAPL."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.position(s(params)["symbol"]), frame)
end

defmodule Mcp.Tools.AlpacaGetOrders do
  @moduledoc "List Alpaca orders. Filter by status (open|closed|all), direction, symbols, and limit. status=closed means terminal orders, not fills only: results can also include canceled, rejected, or expired orders. Pending MCP approval requests have not reached Alpaca and never appear here."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_orders"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :status, :string, required: false, description: "open|closed|all (default open)."
    field :limit, :integer, required: false, description: "Max orders (default 50, max 500)."

    field :direction, :string,
      required: false,
      description: "asc|desc by submitted_at (default desc)."

    field :symbols, {:list, :string}, required: false, description: "Restrict to these symbols."
    field :nested, :boolean, required: false, description: "Roll up multi-leg orders under legs."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.orders(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetOrder do
  @moduledoc "A single order by its Alpaca order UUID; use get_orders to list or filter orders."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_order"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :order_id, :string, required: true, description: "Alpaca order UUID."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.order(s(params)["order_id"]), frame)
end

defmodule Mcp.Tools.AlpacaGetClock do
  @moduledoc "Market clock: is the market open, next open/close timestamps."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_clock"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: reply(Mcp.Alpaca.clock(), frame)
end

defmodule Mcp.Tools.AlpacaGetCalendar do
  @moduledoc "Market calendar (trading days + session times) over an optional date range."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_calendar"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :start, :string, required: false, description: "Start date YYYY-MM-DD."
    field :end, :string, required: false, description: "End date YYYY-MM-DD."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.calendar(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetAsset do
  @moduledoc "Asset reference data (tradability, fractionable, exchange, class) by symbol."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_asset"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbol, :string, required: true, description: "Ticker symbol, e.g. AAPL."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.asset(s(params)["symbol"]), frame)
end

defmodule Mcp.Tools.AlpacaGetWatchlists do
  @moduledoc "List the account's watchlists (id, name, asset count)."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_watchlists"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: reply(Mcp.Alpaca.watchlists(), frame)
end

defmodule Mcp.Tools.AlpacaGetPortfolioHistory do
  @moduledoc "Account-wide portfolio equity/P-L time series over a period (e.g. 1M @ 1D). This aggregate series does not provide realized P/L for individual closed positions."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_portfolio_history"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :period, :string, required: false, description: "e.g. 1D, 1W, 1M, 3M, 1A (default 1M)."
    field :timeframe, :string, required: false, description: "1Min|5Min|15Min|1H|1D bar size."

    field :intraday_reporting, :string,
      required: false,
      description: "market_hours|extended_hours|continuous."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.portfolio_history(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetStockBars do
  @moduledoc "Historical OHLCV stock bars for one or more symbols over a timeframe/range."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_stock_bars"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbols, {:list, :string},
      required: true,
      description: ~s(Ticker symbols, e.g. ["AAPL","MSFT"].)

    field :timeframe, :string,
      required: false,
      description: "e.g. 1Min, 5Min, 1Hour, 1Day (default 1Day)."

    field :start, :string, required: false, description: "RFC3339 / YYYY-MM-DD start."
    field :end, :string, required: false, description: "RFC3339 / YYYY-MM-DD end."
    field :limit, :integer, required: false, description: "Max bars per symbol."
    field :adjustment, :string, required: false, description: "raw|split|dividend|all."
    field :feed, :string, required: false, description: "iex|sip|otc (default iex on free data)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.stock_bars(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetStockSnapshot do
  @moduledoc "Snapshot per symbol: latest trade, latest quote, minute/daily/prev-daily bars."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_stock_snapshot"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbols, {:list, :string}, required: true, description: "Ticker symbols."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.stock_snapshot(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetStockLatestQuote do
  @moduledoc "Latest NBBO quote (bid/ask) per symbol."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_stock_latest_quote"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbols, {:list, :string}, required: true, description: "Ticker symbols."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.stock_latest_quote(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetStockLatestTrade do
  @moduledoc "Latest trade (price/size) per symbol."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_stock_latest_trade"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbols, {:list, :string}, required: true, description: "Ticker symbols."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.stock_latest_trade(s(params)), frame)
end

defmodule Mcp.Tools.AlpacaGetCryptoBars do
  @moduledoc "Historical OHLCV crypto bars (US feed). Symbols look like BTC/USD, ETH/USD."
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.get_crypto_bars"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :symbols, {:list, :string},
      required: true,
      description: ~s(Crypto pairs, e.g. ["BTC/USD"].)

    field :timeframe, :string,
      required: false,
      description: "e.g. 1Min, 1Hour, 1Day (default 1Day)."

    field :start, :string, required: false, description: "RFC3339 / YYYY-MM-DD start."
    field :end, :string, required: false, description: "RFC3339 / YYYY-MM-DD end."
    field :limit, :integer, required: false, description: "Max bars per symbol."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Alpaca.crypto_bars(s(params)), frame)
end

# ── trading tools (sensitive: alpaca:trade, gated by the §13.5 approval substrate) ──
# These do NOT trade inline. They STAGE the resolved order/effect and return a
# request_id; the owner approves in the Console with a passkey, and only then does
# the executor submit it to Alpaca. Poll with alpaca_check_approval_status.

defmodule Mcp.Alpaca.TradeUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)

  def client_order_id,
    do: "mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

  def err(msg), do: Response.error(Response.tool(), msg)
end

defmodule Mcp.Tools.AlpacaPlaceStockOrder do
  @moduledoc """
  Stage a stock buy/sell order (market, limit, stop, or stop_limit); provide qty
  OR notional, never both. Without delegated authority this returns
  pending_approval plus request_id, approval_url, poll_with, and expires_at.
  A delegated success instead returns status=executed, auto=true, and the Alpaca
  outcome with no request_id. A delegated failure is an MCP tool error with no
  request_id and is not retried automatically. Poll a pending request with
  alpaca_check_approval_status. Polling publishes executed only after the Alpaca
  executor returned and its outcome was recorded; it does not mean the order is
  filled. Verify the returned order with alpaca_get_order. An approved response
  with no outcome can be an in-flight or interrupted claim; do not retry it
  blindly. Record request_id before doing anything else; if you lose this
  response, recover the request_id with alpaca_list_approval_requests rather
  than calling this tool again, which would stage a separate second order.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:trade"]
  use Mcp.Tool
  import Mcp.Alpaca.TradeUtil
  @impl Mcp.Tool
  def name, do: "alpaca.place_stock_order"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:trade"]

  @impl Mcp.Tool
  def policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "symbol",
      target_placeholder: "e.g. AAPL, MSFT",
      target_help: "Use exact stock symbols; matching is case-insensitive.",
      amount_fn: &__MODULE__.policy_amount/1,
      target_fn: &__MODULE__.policy_target/1
    }
  end

  @doc false
  # Order notional: explicit `notional`, else qty × the worst-case price — the
  # max of the latest trade price and any limit/stop price on the order, so a
  # stop/limit qty order is valued at its highest possible exposure.
  def policy_amount(effect) do
    cond do
      is_number(num(effect["notional"])) -> {:ok, num(effect["notional"])}
      is_number(num(effect["qty"])) -> qty_notional(effect, num(effect["qty"]))
      true -> :unknown
    end
  end

  @doc false
  def policy_target(effect), do: effect["symbol"]

  # The policy target is just the ticker, so two pending buys of the same symbol
  # are indistinguishable in the recovery listing. This covers EVERY field the
  # caller can vary — side, size, type, TIF, prices, extended hours — so two
  # requests differing in any intent-defining way get different descriptors, and
  # nothing that defines the order is silently omitted. All of it is the
  # connection's own staged input, returned only to that same connection; the
  # server-minted client_order_id is deliberately not included.
  @impl Mcp.Tool
  def listing_descriptor(effect) do
    size =
      cond do
        not is_nil(effect["qty"]) -> to_string(effect["qty"])
        not is_nil(effect["notional"]) -> "$" <> to_string(effect["notional"])
        true -> "?"
      end

    [
      effect["side"] || "?",
      size,
      effect["symbol"] || "?",
      effect["type"],
      effect["time_in_force"],
      effect["limit_price"] && "@#{effect["limit_price"]}",
      effect["stop_price"] && "stop #{effect["stop_price"]}",
      effect["extended_hours"] == true && "ext"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s),
    do:
      case(Float.parse(s),
        do: (
          {f, _} -> f
          :error -> nil
        )
      )

  defp num(_), do: nil

  defp qty_notional(%{"symbol" => symbol} = effect, qty) when is_binary(symbol) do
    case Mcp.Alpaca.stock_latest_trade(%{"symbols" => symbol}) do
      {:ok, %{"trades" => %{^symbol => %{"p" => price}}}} when is_number(price) ->
        candidates =
          [price, num(effect["limit_price"]), num(effect["stop_price"])]
          |> Enum.filter(&is_number/1)

        {:ok, qty * Enum.max(candidates)}

      _ ->
        :unknown
    end
  end

  defp qty_notional(_effect, _qty), do: :unknown

  schema do
    field :symbol, :string, required: true, description: "Ticker, e.g. AAPL."
    field :side, :string, required: true, description: "buy or sell."

    field :qty, {:either, {:float, :integer}},
      required: false,
      description: "Share quantity (fractional allowed). Provide qty OR notional."

    field :notional, {:either, {:float, :integer}},
      required: false,
      description: "Dollar amount instead of qty."

    field :type, :string,
      required: false,
      description: "market|limit|stop|stop_limit (default market)."

    field :time_in_force, :string,
      required: false,
      description: "day|gtc|opg|cls|ioc|fok (default day)."

    field :limit_price, {:either, {:float, :integer}},
      required: false,
      description: "Required for limit/stop_limit."

    field :stop_price, {:either, {:float, :integer}},
      required: false,
      description: "Required for stop/stop_limit."

    field :extended_hours, :boolean,
      required: false,
      description: "Allow extended-hours execution."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    cond do
      is_nil(p["qty"]) and is_nil(p["notional"]) ->
        {:reply, err("Provide either qty or notional."), frame}

      not (p["qty"] in [nil] or p["notional"] in [nil]) ->
        {:reply, err("Provide qty OR notional, not both."), frame}

      true ->
        effect =
          %{
            "symbol" => p["symbol"],
            "side" => p["side"],
            "type" => p["type"] || "market",
            "time_in_force" => p["time_in_force"] || "day",
            "qty" => p["qty"],
            "notional" => p["notional"],
            "limit_price" => p["limit_price"],
            "stop_price" => p["stop_price"],
            "extended_hours" => p["extended_hours"],
            "client_order_id" => client_order_id()
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        result =
          Mcp.Approvals.submit("alpaca.place_stock_order", effect,
            connection_id: Mcp.Tools.Conn.id(frame)
          )

        Mcp.Tools.ApprovalReply.reply(result, frame, "alpaca.check_approval_status")
    end
  end
end

defmodule Mcp.Tools.AlpacaCancelOrder do
  @moduledoc """
  Stage cancellation of an open Alpaca order by order_id. Without delegated
  authority this returns pending_approval plus request_id and polling details; a
  delegated success returns status=executed, auto=true, and the Alpaca outcome
  with no request_id. A delegated failure is an MCP tool error and is not retried
  automatically. Poll pending requests with alpaca_check_approval_status. Status
  executed is published only after the Alpaca executor returned with a recorded
  outcome, not as a filled-order state; use alpaca_get_order for the current
  provider order status. An approved response with no outcome can be an in-flight
  or interrupted claim and must not be retried blindly. If you lose this
  response, recover the request_id with alpaca_list_approval_requests rather
  than staging the cancellation again.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:trade"]
  use Mcp.Tool
  import Mcp.Alpaca.TradeUtil
  @impl Mcp.Tool
  def name, do: "alpaca.cancel_order"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:trade"]

  # No notional / target dimension — canceling only reduces exposure. The
  # Automation form gives it a separate profile, and grant validation rejects
  # notional or target constraints rather than storing ineffective limits.
  @impl Mcp.Tool
  def policy, do: %Mcp.Approvals.ToolPolicy{sensitive: true, auto_grantable: true}

  # Declaring no target keeps cancels out of grant allow/deny matching, but it
  # also leaves `target` nil here, so several lost cancellations staged in the
  # same second would be indistinguishable. The order_id is the caller's own
  # staged input and readable via alpaca_get_order, so echoing it back to the
  # SAME connection separates them without widening the delegation contract.
  @impl Mcp.Tool
  def listing_descriptor(effect), do: "cancel #{effect["order_id"] || "?"}"

  schema do
    field :order_id, :string, required: true, description: "Alpaca order UUID to cancel."
  end

  @impl true
  def execute(params, frame) do
    result =
      Mcp.Approvals.submit("alpaca.cancel_order", %{"order_id" => s(params)["order_id"]},
        connection_id: Mcp.Tools.Conn.id(frame)
      )

    Mcp.Tools.ApprovalReply.reply(result, frame, "alpaca.check_approval_status")
  end
end

defmodule Mcp.Tools.AlpacaClosePosition do
  @moduledoc """
  Stage liquidation of an open position by symbol, fully or partially via exactly
  one of qty or percentage. Invalid quantities/percentages fail before approval.
  Delegated policy evaluation uses the current position to estimate absolute
  notional; an unavailable or unparseable estimate always falls back to manual
  approval. Without delegated authority this returns pending_approval plus
  request_id and polling details; a delegated success returns status=executed,
  auto=true, and the Alpaca outcome with no request_id. A delegated failure is an
  MCP tool error and is not retried automatically. Poll pending requests with
  alpaca_check_approval_status. Polling publishes executed only after the Alpaca
  executor returned with a recorded outcome; it is not a fill. Verify the returned
  order with alpaca_get_order. An approved response with no outcome can be an
  in-flight or interrupted claim and must not be retried blindly. If you lose
  this response, recover the request_id with alpaca_list_approval_requests
  rather than staging the liquidation again. This tool takes no order id: it is
  a position liquidation, not an order submission, so never gate it on one.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:trade"]
  use Mcp.Tool
  import Mcp.Alpaca.TradeUtil
  @impl Mcp.Tool
  def name, do: "alpaca.close_position"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:trade"]

  # A close can be allow/deny-listed by symbol and constrained by its estimated
  # absolute position notional. An unresolved current position is :unknown, which
  # always falls back to fresh manual approval.
  @impl Mcp.Tool
  def policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "symbol",
      target_placeholder: "e.g. AAPL, MSFT",
      target_help: "Use exact stock symbols; matching is case-insensitive.",
      amount_fn: &__MODULE__.policy_amount/1,
      target_fn: &__MODULE__.policy_target/1
    }
  end

  @doc false
  def policy_amount(effect) when is_map(effect) do
    symbol = effect["symbol"]

    with {:ok, mode} <- close_mode(effect),
         true <- is_binary(symbol) and String.trim(symbol) != "",
         {:ok, position} when is_map(position) <- Mcp.Alpaca.position(symbol),
         {:ok, amount} <- close_notional(mode, position) do
      {:ok, abs(amount)}
    else
      _ -> :unknown
    end
  end

  def policy_amount(_effect), do: :unknown

  @doc false
  def policy_target(effect), do: effect["symbol"]

  # Two closes of the same symbol differ only by close mode, which the policy
  # target does not carry; without it the recovery listing cannot separate them.
  @impl Mcp.Tool
  def listing_descriptor(effect) do
    mode =
      cond do
        not is_nil(effect["qty"]) -> to_string(effect["qty"])
        not is_nil(effect["percentage"]) -> to_string(effect["percentage"]) <> "%"
        true -> "all"
      end

    "close #{mode} #{effect["symbol"] || "?"}"
  end

  schema do
    field :symbol, :string, required: true, description: "Ticker of the position to close."

    field :qty, {:either, {:float, :integer}},
      required: false,
      description: "Shares to liquidate (default: all)."

    field :percentage, {:either, {:float, :integer}},
      required: false,
      description: "Percent to liquidate; greater than 0 and at most 100."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    cond do
      not is_nil(p["qty"]) and not is_nil(p["percentage"]) ->
        {:reply, err("Provide qty OR percentage, not both."), frame}

      not is_nil(p["qty"]) and not positive_number?(p["qty"]) ->
        {:reply, err("qty must be greater than 0."), frame}

      not is_nil(p["percentage"]) and not valid_percentage?(p["percentage"]) ->
        {:reply, err("percentage must be greater than 0 and at most 100."), frame}

      true ->
        effect =
          %{"symbol" => p["symbol"], "qty" => p["qty"], "percentage" => p["percentage"]}
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        result =
          Mcp.Approvals.submit("alpaca.close_position", effect,
            connection_id: Mcp.Tools.Conn.id(frame)
          )

        Mcp.Tools.ApprovalReply.reply(result, frame, "alpaca.check_approval_status")
    end
  end

  defp close_mode(effect) do
    case {effect["qty"], effect["percentage"]} do
      {nil, nil} ->
        {:ok, :full}

      {qty, nil} ->
        with {:ok, parsed} <- parse_number(qty),
             true <- parsed > 0 do
          {:ok, {:qty, parsed}}
        else
          _ -> :error
        end

      {nil, percentage} ->
        with {:ok, parsed} <- parse_number(percentage),
             true <- parsed > 0 and parsed <= 100 do
          {:ok, {:percentage, parsed}}
        else
          _ -> :error
        end

      {_qty, _percentage} ->
        :error
    end
  end

  defp close_notional(:full, position) do
    with {:ok, market_value} <- parse_number(position["market_value"]),
         true <- abs(market_value) > 0 do
      {:ok, abs(market_value)}
    else
      _ -> :error
    end
  end

  defp close_notional({:qty, qty}, position) do
    with {:ok, current_price} <- parse_number(position["current_price"]),
         true <- current_price > 0 do
      {:ok, abs(qty) * current_price}
    else
      _ -> :error
    end
  end

  defp close_notional({:percentage, percentage}, position) do
    with {:ok, market_value} <- parse_number(position["market_value"]),
         true <- abs(market_value) > 0 do
      {:ok, abs(market_value) * percentage / 100}
    else
      _ -> :error
    end
  end

  defp positive_number?(value) do
    match?({:ok, number} when number > 0, parse_number(value))
  end

  defp valid_percentage?(value) do
    match?({:ok, number} when number > 0 and number <= 100, parse_number(value))
  end

  defp parse_number(value) when is_integer(value) or is_float(value), do: {:ok, value}

  defp parse_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> {:ok, number}
      _ -> :error
    end
  end

  defp parse_number(_value), do: :error
end

defmodule Mcp.Tools.AlpacaCheckApprovalStatus do
  @moduledoc """
  Poll one known Alpaca approval request_id; this tool does not list requests —
  if you no longer hold the request_id, call alpaca_list_approval_requests
  instead of re-staging the order.
  Status is pending, approved, denied, expired, or executed. Pending repeats the
  approval_url. Executed is published after the Alpaca executor returned and its
  result was recorded; it does not mean an order is filled. Inspect outcome.ok:
  success places the Alpaca response under outcome.outcome, while failure places
  the error under outcome.error. Approved with no outcome can represent an
  in-flight or interrupted single-use execution claim; do not retry it blindly
  and reconcile provider state if it does not settle. For an order returned by a
  successful attempt, call alpaca_get_order to verify its actual fill status.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil
  @impl Mcp.Tool
  def name, do: "alpaca.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :request_id, :string,
      required: true,
      description: "The request_id returned when the action was staged."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Approvals.public_status_for_connection(
           s(params)["request_id"],
           Mcp.Tools.Conn.id(frame),
           approval_tools()
         ) do
      nil ->
        {:reply,
         Anubis.Server.Response.error(Anubis.Server.Response.tool(), "No such request_id"), frame}

      status ->
        reply({:ok, status}, frame)
    end
  end

  defp approval_tools,
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "alpaca."))
end

defmodule Mcp.Tools.AlpacaListApprovalRequests do
  @moduledoc """
  List THIS connection's recent Alpaca approval requests, newest first — the
  recovery path when a staging call's response was lost and you no longer hold
  its request_id. Call this BEFORE re-staging such an order: staging is not
  deduplicated, so a retry creates an independent second request that the owner
  can approve separately, and a still-pending request has not reached Alpaca, so
  it never appears in alpaca_get_orders and its absence there is not evidence
  that nothing was staged. Returns only requests this connection staged itself
  and never the staged payload; each entry carries request_id, tool, the target
  symbol, status, timestamps, and the recorded outcome, in the shape
  alpaca_check_approval_status returns. Terminal requests are included, so an
  already-executed order is distinguishable from one that was never staged.
  Status approved with a null outcome is an in-flight or interrupted single-use
  claim: reconcile it against alpaca_get_orders, do not re-stage it. Match a
  request to your intent on descriptor, which summarises everything that was
  staged — "buy 2 AAPL limit day @150", "close 50% EWJ", "cancel <order_id>" —
  so two requests differing in side, size, type, time in force, price or
  extended hours never share one; target carries only the ticker. Because
  terminal requests are
  retained, a busy connection accumulates history: page with offset rather than
  concluding a request does not exist just because it is not on the first page.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["alpaca:read"]
  use Mcp.Tool
  import Mcp.Alpaca.ToolUtil

  @default_limit 20
  @max_limit 100

  @impl Mcp.Tool
  def name, do: "alpaca.list_approval_requests"
  @impl Mcp.Tool
  def scopes, do: ["alpaca:read"]

  schema do
    field :limit, :integer,
      required: false,
      description: "Max requests to return, newest first (default 20, max 100)."

    field :offset, :integer,
      required: false,
      description: "Skip this many newer requests, to page further back (default 0)."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Tools.Conn.id(frame) do
      nil ->
        reply(
          {:error, "No connection identity on this request; a listing cannot be scoped safely."},
          frame
        )

      connection_id ->
        p = s(params)
        offset = offset(p["offset"])

        requests =
          Mcp.Approvals.list_for_connection(
            gated_tools(),
            connection_id,
            limit(p["limit"]),
            offset
          )

        reply(
          {:ok, %{"requests" => requests, "count" => length(requests), "offset" => offset}},
          frame
        )
    end
  end

  defp limit(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp limit(_), do: @default_limit

  defp offset(n) when is_integer(n) and n > 0, do: n
  defp offset(_), do: 0

  # Derived from each tool's `policy/0`, never a hardcoded list: a future
  # approval-gated alpaca.* tool is covered without touching this module. Both
  # current trade policies expose a pure `target_fn` (the ticker), which is what
  # `list_for_connection/3` requires.
  defp gated_tools,
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "alpaca."))
end
