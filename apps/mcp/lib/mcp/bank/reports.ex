defmodule Mcp.Bank.Reports do
  @moduledoc """
  Server-side aggregation over the cached transactions (§10.2). The hard invariant
  is **multi-currency safety**: every aggregation groups by `currency` and NEVER
  sums across currencies — a EUR and a CHF total are separate buckets. All reports
  accept optional scope: `account_uid`, `from`/`to` (YYYY-MM-DD booking-date
  bounds), `currency`. Amounts are signed minor units (positive = inflow).
  """
  import Ecto.Query
  alias Mcp.Repos.Bank, as: Repo
  alias Mcp.Bank.{Category, Transaction, TransactionCategory}

  # ── summary: in/out/net/count per currency ───────────────────────────────────

  def summary(opts) do
    rows =
      base(opts)
      |> group_by([t], t.currency)
      |> select([t], %{
        currency: t.currency,
        count: count(t.entry_reference),
        inflow:
          sum(fragment("CASE WHEN ? > 0 THEN ? ELSE 0 END", t.amount_cents, t.amount_cents)),
        outflow:
          sum(fragment("CASE WHEN ? < 0 THEN ? ELSE 0 END", t.amount_cents, t.amount_cents)),
        net: sum(t.amount_cents)
      })
      |> Repo.all()

    %{"by_currency" => Enum.map(rows, &stringify/1)}
  end

  # ── cashflow by (month, currency) ────────────────────────────────────────────

  def by_month(opts) do
    rows =
      base(opts)
      |> where([t], not is_nil(t.booking_date))
      |> group_by([t], [fragment("substr(?, 1, 7)", t.booking_date), t.currency])
      |> select([t], %{
        month: fragment("substr(?, 1, 7)", t.booking_date),
        currency: t.currency,
        inflow:
          sum(fragment("CASE WHEN ? > 0 THEN ? ELSE 0 END", t.amount_cents, t.amount_cents)),
        outflow:
          sum(fragment("CASE WHEN ? < 0 THEN ? ELSE 0 END", t.amount_cents, t.amount_cents)),
        net: sum(t.amount_cents)
      })
      |> order_by([t], desc: fragment("substr(?, 1, 7)", t.booking_date))
      |> Repo.all()

    %{"by_month" => Enum.map(rows, &stringify/1)}
  end

  # ── top counterparties by flow (direction in|out) ────────────────────────────

  def by_counterparty(opts) do
    direction = opts["direction"] || "out"
    limit = clamp(opts["limit"], 20, 100)

    rows =
      base(opts)
      |> direction_filter(direction)
      |> where(
        [t],
        not is_nil(t.creditor_name) or not is_nil(t.debtor_name) or
          not is_nil(t.merchant_canonical)
      )
      |> group_by([t], [
        coalesce(t.merchant_canonical, coalesce(t.creditor_name, t.debtor_name)),
        t.currency
      ])
      |> select([t], %{
        counterparty: coalesce(t.merchant_canonical, coalesce(t.creditor_name, t.debtor_name)),
        currency: t.currency,
        total: sum(t.amount_cents),
        count: count(t.entry_reference)
      })
      |> order_by([t], desc: fragment("ABS(?)", sum(t.amount_cents)))
      |> limit(^limit)
      |> Repo.all()

    %{"direction" => direction, "counterparties" => Enum.map(rows, &stringify/1)}
  end

  # ── net/in/out by category per currency (uncategorized included) ─────────────

  def by_category(opts) do
    rows =
      base(opts)
      |> join(:left, [t], tc in TransactionCategory,
        on: tc.account_uid == t.account_uid and tc.entry_reference == t.entry_reference
      )
      |> join(:left, [t, tc], c in Category, on: c.id == tc.category_id)
      |> group_by([t, tc, c], [c.name, t.currency])
      |> select([t, tc, c], %{
        category: coalesce(c.name, "(uncategorized)"),
        currency: t.currency,
        inflow:
          sum(fragment("CASE WHEN ? > 0 THEN ? ELSE 0 END", t.amount_cents, t.amount_cents)),
        outflow:
          sum(fragment("CASE WHEN ? < 0 THEN ? ELSE 0 END", t.amount_cents, t.amount_cents)),
        net: sum(t.amount_cents)
      })
      |> Repo.all()

    %{"by_category" => Enum.map(rows, &stringify/1)}
  end

  # ── rule suggestions: top counterparties among UNCATEGORIZED txns ─────────────

  def suggest_rules(opts) do
    direction = opts["direction"] || "out"
    limit = clamp(opts["limit"], 20, 100)

    rows =
      base(opts)
      |> direction_filter(direction)
      |> join(:left, [t], tc in TransactionCategory,
        on: tc.account_uid == t.account_uid and tc.entry_reference == t.entry_reference
      )
      |> where([t, tc], is_nil(tc.category_id))
      |> where(
        [t],
        not is_nil(t.creditor_name) or not is_nil(t.debtor_name) or
          not is_nil(t.merchant_canonical)
      )
      |> group_by([t, tc], [
        coalesce(t.merchant_canonical, coalesce(t.creditor_name, t.debtor_name)),
        t.currency
      ])
      |> select([t, tc], %{
        counterparty: coalesce(t.merchant_canonical, coalesce(t.creditor_name, t.debtor_name)),
        currency: t.currency,
        count: count(t.entry_reference),
        total: sum(t.amount_cents)
      })
      |> order_by([t, tc], desc: count(t.entry_reference))
      |> limit(^limit)
      |> Repo.all()

    %{"direction" => direction, "suggestions" => Enum.map(rows, &stringify/1)}
  end

  # ── recurring streams (Elixir-side cadence detection) ────────────────────────

  @doc """
  Detect recurring outflow (default) streams: group by counterparty+currency, keep
  groups with ≥3 dated occurrences whose median inter-arrival is roughly weekly /
  monthly / quarterly, and report cadence + average amount + estimated monthly burn
  + the next expected date. Heuristic and best-effort.
  """
  def recurring(opts) do
    direction = opts["direction"] || "out"

    rows =
      base(opts)
      |> direction_filter(direction)
      |> where([t], not is_nil(t.booking_date))
      |> select([t], %{
        cp: coalesce(t.merchant_canonical, coalesce(t.creditor_name, t.debtor_name)),
        currency: t.currency,
        date: t.booking_date,
        amount: t.amount_cents
      })
      |> Repo.all()

    streams =
      rows
      |> Enum.reject(&is_nil(&1.cp))
      |> Enum.group_by(&{&1.cp, &1.currency})
      |> Enum.flat_map(fn {{cp, currency}, txns} -> analyze_stream(cp, currency, txns) end)
      |> Enum.sort_by(& &1["monthly_burn_cents"])

    %{"direction" => direction, "recurring" => streams}
  end

  defp analyze_stream(cp, currency, txns) when length(txns) >= 3 do
    dates = txns |> Enum.map(& &1.date) |> Enum.sort()
    days = adjacent_gaps(dates)
    median = median(days)

    cadence = cadence_of(median)

    if cadence do
      avg = round(Enum.sum(Enum.map(txns, & &1.amount)) / length(txns))
      monthly = round(avg * 30.0 / max(median, 1))

      [
        %{
          "counterparty" => cp,
          "currency" => currency,
          "cadence" => cadence,
          "occurrences" => length(txns),
          "avg_amount_cents" => avg,
          "monthly_burn_cents" => monthly,
          "last_date" => List.last(dates),
          "next_expected" => add_days(List.last(dates), median)
        }
      ]
    else
      []
    end
  end

  defp analyze_stream(_cp, _currency, _txns), do: []

  # ── scope + helpers ──────────────────────────────────────────────────────────

  defp base(opts) do
    Transaction
    |> scope_account(opts["account_uid"])
    |> scope_currency(opts["currency"])
    |> scope_from(opts["from"])
    |> scope_to(opts["to"])
  end

  defp scope_account(q, uid) when is_binary(uid) and uid != "",
    do: where(q, [t], t.account_uid == ^uid)

  defp scope_account(q, _), do: q
  defp scope_currency(q, c) when is_binary(c) and c != "", do: where(q, [t], t.currency == ^c)
  defp scope_currency(q, _), do: q
  defp scope_from(q, v) when is_binary(v) and v != "", do: where(q, [t], t.booking_date >= ^v)
  defp scope_from(q, _), do: q
  defp scope_to(q, v) when is_binary(v) and v != "", do: where(q, [t], t.booking_date <= ^v)
  defp scope_to(q, _), do: q

  defp direction_filter(q, "in"), do: where(q, [t], t.amount_cents > 0)
  defp direction_filter(q, _out), do: where(q, [t], t.amount_cents < 0)

  defp clamp(n, default, max) do
    case n do
      i when is_integer(i) and i > 0 -> min(i, max)
      _ -> default
    end
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp adjacent_gaps(dates) do
    dates
    |> Enum.map(&date_or_nil/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [a, b] -> Date.diff(b, a) end)
    |> Enum.reject(&(&1 <= 0))
  end

  defp median([]), do: 0

  defp median(list) do
    sorted = Enum.sort(list)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: div(Enum.at(sorted, mid - 1) + Enum.at(sorted, mid), 2)
  end

  # weekly ~7, monthly ~30, quarterly ~91 (with tolerance)
  defp cadence_of(d) when d in 5..9, do: "weekly"
  defp cadence_of(d) when d in 13..16, do: "biweekly"
  defp cadence_of(d) when d in 26..35, do: "monthly"
  defp cadence_of(d) when d in 85..95, do: "quarterly"
  defp cadence_of(_), do: nil

  defp date_or_nil(s) do
    case Date.from_iso8601(to_string(s)) do
      {:ok, d} -> d
      _ -> nil
    end
  end

  defp add_days(s, days) do
    case date_or_nil(s) do
      nil -> nil
      d -> d |> Date.add(days) |> Date.to_iso8601()
    end
  end
end
