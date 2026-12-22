defmodule Mcp.Finance.Source.Alpaca do
  @moduledoc """
  Alpaca brokerage as a finance account source. Net worth = the account equity in
  the account's own currency (USD); holdings = open positions; balances = the cash
  / buying-power lines. Read-only — trading stays behind the `alpaca:trade` gate.
  Unavailable (not an error) when `ALPACA_*` credentials are unset.
  """
  @behaviour Mcp.Finance.AccountSource

  @impl true
  def source_id, do: "alpaca"

  @impl true
  def label, do: "Alpaca brokerage"

  @impl true
  def available? do
    present(Application.get_env(:mcp, :alpaca_api_key)) and
      present(Application.get_env(:mcp, :alpaca_secret_key))
  end

  @impl true
  def net_worth(_opts) do
    with_account(fn acct ->
      ccy = acct["currency"] || "USD"

      {:ok,
       %{
         currencies: %{ccy => num(acct["equity"])},
         detail: %{
           cash: num(acct["cash"]),
           long_market_value: num(acct["long_market_value"]),
           account_status: acct["status"]
         },
         note: "Alpaca account equity in #{ccy} (read-only)."
       }}
    end)
  end

  @impl true
  def balances do
    with_account(fn acct ->
      ccy = acct["currency"] || "USD"

      {:ok,
       [
         %{"type" => "cash", "amount" => num(acct["cash"]), "currency" => ccy},
         %{"type" => "buying_power", "amount" => num(acct["buying_power"]), "currency" => ccy}
       ]}
    end)
  end

  @impl true
  def holdings do
    # Resolve the real account currency (USD for US accounts, but don't assume) so
    # holdings are labeled consistently with net_worth/balances.
    with_account(fn acct ->
      ccy = acct["currency"] || "USD"

      case Mcp.Alpaca.positions() do
        {:ok, positions} when is_list(positions) ->
          {:ok,
           Enum.map(positions, fn p ->
             %{
               "symbol" => p["symbol"],
               "qty" => num(p["qty"]),
               "market_value" => num(p["market_value"]),
               "currency" => ccy,
               "unrealized_pl" => num(p["unrealized_pl"])
             }
           end)}

        {:error, msg} ->
          {:error, to_string(msg)}

        _ ->
          {:ok, []}
      end
    end)
  end

  # Run `fun` with the fetched account map, mapping the not-configured case to
  # :unavailable (not :error) so the aggregator renders it honestly.
  defp with_account(fun) do
    if available?() do
      case Mcp.Alpaca.account() do
        {:ok, acct} when is_map(acct) -> fun.(acct)
        {:error, msg} -> {:error, to_string(msg)}
        _ -> {:error, "Alpaca returned an unexpected account payload"}
      end
    else
      {:unavailable, "Alpaca credentials not set"}
    end
  end

  defp present(v), do: is_binary(v) and v != ""

  defp num(nil), do: 0.0
  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp num(_), do: 0.0
end
