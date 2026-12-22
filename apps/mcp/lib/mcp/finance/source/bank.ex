defmodule Mcp.Finance.Source.Bank do
  @moduledoc """
  Bank (PSD2/Enable Banking) as a finance account source. Net worth = the sum of
  each account's latest booked balance, grouped by currency; balances = the
  per-account latest-balance snapshots. Reads the LOCAL AISP cache only. Bank has
  no position-level holdings, so that callback is not implemented. Unavailable
  (not an error) until accounts are synced — the cache is empty by default.
  """
  @behaviour Mcp.Finance.AccountSource

  # Enable Banking balance types, most-to-least preferred for "the" account
  # balance (closing booked → expected → interim booked → available).
  @balance_priority ~w(CLBD XPCD ITBD CLAV)

  @impl true
  def source_id, do: "bank"

  @impl true
  def label, do: "Bank accounts (PSD2)"

  @impl true
  def available?, do: accounts() != []

  @impl true
  def net_worth(_opts) do
    case accounts() do
      [] ->
        {:unavailable, "no bank accounts synced yet"}

      accts ->
        by_currency =
          accts
          |> Enum.flat_map(&account_balance/1)
          |> Enum.reduce(%{}, fn {ccy, amount}, acc ->
            Map.update(acc, ccy, amount, &(&1 + amount))
          end)

        {:ok,
         %{
           currencies: by_currency,
           detail: %{account_count: length(accts)},
           note: "Sum of each account's latest booked balance, grouped by currency."
         }}
    end
  end

  @impl true
  def balances do
    case accounts() do
      [] ->
        {:unavailable, "no bank accounts synced yet"}

      accts ->
        rows =
          Enum.flat_map(accts, fn a ->
            case Mcp.Bank.latest_balances(a["uid"]) do
              {:ok, %{"balances" => bals}} ->
                Enum.map(bals, fn b ->
                  %{
                    "account" => a["label"] || a["name"] || a["uid"],
                    "balance_type" => b["balance_type"],
                    "amount" => cents_to_major(b["amount_cents"]),
                    "currency" => b["currency"],
                    "snapshot_at" => b["snapshot_at"]
                  }
                end)

              _ ->
                []
            end
          end)

        {:ok, rows}
    end
  end

  # The single representative balance per account, as {currency, amount} (major unit).
  defp account_balance(a) do
    case Mcp.Bank.latest_balances(a["uid"]) do
      {:ok, %{"balances" => [_ | _] = bals}} ->
        b = pick_balance(bals)
        [{b["currency"] || a["currency"], cents_to_major(b["amount_cents"])}]

      _ ->
        []
    end
  end

  defp pick_balance(bals) do
    Enum.find_value(@balance_priority, fn t ->
      Enum.find(bals, &(&1["balance_type"] == t))
    end) || hd(bals)
  end

  defp accounts do
    case Mcp.Bank.list_accounts() do
      %{"accounts" => accts} when is_list(accts) -> accts
      _ -> []
    end
  end

  defp cents_to_major(nil), do: 0.0
  defp cents_to_major(cents) when is_integer(cents), do: cents / 100
  defp cents_to_major(_), do: 0.0
end
