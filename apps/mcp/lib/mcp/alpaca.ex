defmodule Mcp.Alpaca do
  @moduledoc """
  Alpaca context — a NATIVE REST client (replaces an earlier proxy that shelled
  out to Alpaca's upstream Python server via uvx). Stateless; calls
  go out via `Mcp.Finch` with the `APCA-API-KEY-ID` / `APCA-API-SECRET-KEY`
  headers. Credentials + paper/live selection come from app env (ALPACA_* env);
  when unset, tools return a clear "not set" error rather than calling out.

  This module exposes the READ surface (account / positions / orders / market
  data) and the trading writes. Order placement, cancellation and position
  closing are the sensitive tier (`alpaca:trade`): the tools only stage them, and
  the approval executor (`Mcp.Approvals.Executor`) is the sole caller of the
  write functions below.
  """
  @data_base "https://data.alpaca.markets"
  @timeout 30_000

  defp api_key, do: Application.get_env(:mcp, :alpaca_api_key)
  defp secret_key, do: Application.get_env(:mcp, :alpaca_secret_key)
  defp paper?, do: Application.get_env(:mcp, :alpaca_paper, true)

  @doc "Trading API base — paper vs live (market data is shared, so the data base is fixed)."
  def trading_base(paper? \\ paper?())
  def trading_base(true), do: "https://paper-api.alpaca.markets"
  def trading_base(false), do: "https://api.alpaca.markets"

  # ── trading API (account / positions / orders) ───────────────────────────────

  def account, do: trading_get("/v2/account")
  def positions, do: trading_get("/v2/positions")
  def position(symbol), do: trading_get("/v2/positions/#{URI.encode(to_string(symbol))}")
  def clock, do: trading_get("/v2/clock")
  def asset(symbol), do: trading_get("/v2/assets/#{URI.encode(to_string(symbol))}")
  def order(id), do: trading_get("/v2/orders/#{URI.encode(to_string(id))}")
  def watchlists, do: trading_get("/v2/watchlists")

  def orders(args) do
    query =
      drop_nil(%{
        "status" => args["status"],
        "limit" => args["limit"],
        "direction" => args["direction"],
        "nested" => args["nested"],
        "symbols" => join_list(args["symbols"])
      })

    trading_get("/v2/orders", query)
  end

  def calendar(args) do
    query = drop_nil(%{"start" => args["start"], "end" => args["end"]})
    trading_get("/v2/calendar", query)
  end

  def portfolio_history(args) do
    query =
      drop_nil(%{
        "period" => args["period"],
        "timeframe" => args["timeframe"],
        "intraday_reporting" => args["intraday_reporting"]
      })

    trading_get("/v2/account/portfolio/history", query)
  end

  # ── market data API (shared across paper/live) ────────────────────────────────

  def stock_bars(args) do
    query =
      bars_query(args)
      |> Map.put("symbols", require_symbols(args))

    data_get("/v2/stocks/bars", query)
  end

  def stock_snapshot(args),
    do: data_get("/v2/stocks/snapshots", %{"symbols" => require_symbols(args)})

  def stock_latest_quote(args),
    do: data_get("/v2/stocks/quotes/latest", %{"symbols" => require_symbols(args)})

  def stock_latest_trade(args),
    do: data_get("/v2/stocks/trades/latest", %{"symbols" => require_symbols(args)})

  def crypto_bars(args) do
    query =
      bars_query(args)
      |> Map.put("symbols", require_symbols(args))

    data_get("/v1beta3/crypto/us/bars", query)
  end

  # ── trading writes (executed ONLY via the §13.5 approval executor) ────────────

  @doc "Place an order. `params` is the resolved order map (string-keyed)."
  def place_order(params), do: post_trading("/v2/orders", build_order_body(params))

  @doc "Cancel an open order by id."
  def cancel_order(id), do: delete_trading("/v2/orders/#{URI.encode(to_string(id))}", %{})

  @doc "Liquidate a position (full, or partial via qty/percentage)."
  def close_position(symbol, opts) do
    query = drop_nil(%{"qty" => to_str(opts["qty"]), "percentage" => to_str(opts["percentage"])})
    delete_trading("/v2/positions/#{URI.encode(to_string(symbol))}", query)
  end

  @doc "Build the Alpaca order request body (numbers -> strings, nils dropped)."
  def build_order_body(p) do
    drop_nil(%{
      "symbol" => p["symbol"],
      "side" => p["side"],
      "type" => p["type"] || "market",
      "time_in_force" => p["time_in_force"] || "day",
      "qty" => to_str(p["qty"]),
      "notional" => to_str(p["notional"]),
      "limit_price" => to_str(p["limit_price"]),
      "stop_price" => to_str(p["stop_price"]),
      "extended_hours" => p["extended_hours"],
      "client_order_id" => p["client_order_id"]
    })
  end

  defp to_str(nil), do: nil
  defp to_str(v) when is_binary(v), do: v
  defp to_str(v), do: to_string(v)

  # ── pure query helpers (testable) ─────────────────────────────────────────────

  @doc "Common bars query (timeframe/start/end/limit/adjustment/feed), dropping nils."
  def bars_query(args) do
    drop_nil(%{
      "timeframe" => args["timeframe"] || "1Day",
      "start" => args["start"],
      "end" => args["end"],
      "limit" => args["limit"],
      "adjustment" => args["adjustment"],
      "feed" => args["feed"]
    })
  end

  defp require_symbols(args), do: join_list(args["symbols"]) || args["symbol"] || ""

  defp join_list(nil), do: nil
  defp join_list(l) when is_list(l), do: Enum.join(l, ",")
  defp join_list(s) when is_binary(s), do: s

  defp drop_nil(map) do
    map |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end) |> Map.new()
  end

  # ── HTTP + error shaping ──────────────────────────────────────────────────────

  defp trading_get(path, query \\ %{}),
    do: request(:get, with_query(trading_base() <> path, query), nil)

  defp data_get(path, query), do: request(:get, with_query(@data_base <> path, query), nil)
  defp post_trading(path, body), do: request(:post, trading_base() <> path, body)

  defp delete_trading(path, query),
    do: request(:delete, with_query(trading_base() <> path, query), nil)

  defp with_query(url, query) do
    if map_size(query) > 0, do: url <> "?" <> URI.encode_query(query), else: url
  end

  defp request(method, url, body) do
    with {:ok, _headers} <- auth_headers() do
      fun = Application.get_env(:mcp, :alpaca_request, &__MODULE__.default_request/3)

      case fun.(method, url, body) do
        {:ok, %Finch.Response{status: s, body: rb}} ->
          parsed = decode(rb)

          if s in 200..299,
            do: {:ok, parsed},
            else: {:error, "Alpaca #{s}: #{format_alpaca_error(parsed)}"}

        {:error, e} ->
          {:error, "Alpaca request failed: #{Exception.message(e)}"}
      end
    end
  end

  @doc false
  def default_request(method, url, body) do
    {:ok, headers} = auth_headers()
    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers
    payload = if body, do: Jason.encode!(body), else: ""

    Finch.build(method, url, headers, payload)
    |> Finch.request(Mcp.Finch, receive_timeout: @timeout)
  end

  defp auth_headers do
    case {api_key(), secret_key()} do
      {k, s} when is_binary(k) and k != "" and is_binary(s) and s != "" ->
        {:ok,
         [
           {"apca-api-key-id", k},
           {"apca-api-secret-key", s},
           {"accept", "application/json"}
         ]}

      _ ->
        {:error, "ALPACA_API_KEY / ALPACA_SECRET_KEY are not set"}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, v} -> v
      _ -> body
    end
  end

  @doc "Format an Alpaca error body ({code, message}) compactly."
  def format_alpaca_error(%{"message" => m} = e) when is_binary(m) do
    case e["code"] do
      nil -> m
      code -> "[#{code}] #{m}"
    end
  end

  def format_alpaca_error(body) when is_binary(body), do: body
  def format_alpaca_error(body), do: Jason.encode!(body)
end
