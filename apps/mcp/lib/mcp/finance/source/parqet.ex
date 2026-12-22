defmodule Mcp.Finance.Source.Parqet do
  @moduledoc """
  Parqet as a finance account source. Its net worth IS the live, FX-converted
  managed total across every Parqet portfolio (including read-only broker-synced
  ones), via `Mcp.Parqet.Sync.net_worth/3` — which already falls back to the local
  store and says so when Parqet is unreachable. Holdings/balances come from the
  authoritative LOCAL store (no network).
  """
  @behaviour Mcp.Finance.AccountSource

  @impl true
  def source_id, do: "parqet"

  @impl true
  def label, do: "Parqet (portfolios + broker-synced)"

  # The local store always exists; net worth degrades to local on a Parqet outage.
  @impl true
  def available?, do: true

  @impl true
  def net_worth(opts) do
    currency = Keyword.get(opts, :currency, "EUR")

    case Mcp.Parqet.Sync.net_worth(currency, false, false) do
      # Live Parqet valuation: one FX-converted grand total in `currency`.
      {:ok, %{grand_total: total} = m} when is_number(total) ->
        {:ok,
         %{
           currencies: %{currency => total},
           detail: %{
             valuation_source: m[:source],
             portfolio_count: length(m[:portfolios] || [])
           },
           note:
             "Managed total across all Parqet portfolios, FX-converted to #{currency} by Parqet (includes read-only broker-synced accounts)."
         }}

      # Parqet unreachable → local store only, already grouped per base currency.
      {:ok, %{net_worth_by_currency: by_ccy} = m} when is_map(by_ccy) ->
        {:ok,
         %{
           currencies: by_ccy,
           detail: %{valuation_source: m[:source], reason: m[:reason]},
           note:
             "Parqet was unreachable — LOCAL store only (managed holdings this MCP created; understates reality). Reconnect Parqet for the authoritative figure."
         }}

      {:ok, _other} ->
        {:error, "Parqet returned no recognizable net worth"}
    end
  end

  @impl true
  def balances do
    cash =
      Mcp.Parqet.list_portfolios(false)
      |> Enum.flat_map(fn pf ->
        Mcp.Parqet.compute_holding_equity(pf["id"])["cash_accounts"]
        |> Enum.map(&Map.put(&1, "portfolio", pf["name"]))
      end)

    {:ok, cash}
  end

  @impl true
  def holdings do
    rows =
      Mcp.Parqet.list_portfolios(false)
      |> Enum.flat_map(fn pf ->
        Mcp.Parqet.list_holdings(pf["id"])
        |> Enum.map(fn h ->
          %{
            "portfolio" => pf["name"],
            "name" => h["name"],
            "kind" => h["kind"],
            "symbol" => h["symbol"],
            "isin" => h["isin"],
            "currency" => h["currency"]
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()
        end)
      end)

    {:ok, rows}
  end
end
