defmodule Mcp.Llm.Stats do
  @moduledoc """
  Read-only cost/usage aggregates over the §11 ledger for the Console (D3).
  Metadata only. Months are computed in UTC from the epoch `at` column.
  """
  import Ecto.Query
  alias Mcp.Repos.Llm, as: Repo
  alias Mcp.Llm.Call

  @doc """
  Cost per month per context (per-MCP): a list of
  `%{month: "YYYY-MM", context: ctx, calls, total_tokens, cost_usd}`, newest first.
  """
  def monthly_by_context do
    from(c in Call,
      group_by: [fragment("strftime('%Y-%m', ?, 'unixepoch')", c.at), c.context],
      order_by: [
        desc: fragment("strftime('%Y-%m', ?, 'unixepoch')", c.at),
        asc: c.context
      ],
      select: %{
        month: fragment("strftime('%Y-%m', ?, 'unixepoch')", c.at),
        context: c.context,
        calls: count(c.id),
        total_tokens: coalesce(sum(c.total_tokens), 0),
        cost_usd: coalesce(sum(c.cost_usd), 0.0)
      }
    )
    |> Repo.all()
    |> Enum.map(&Map.update!(&1, :context, fn ctx -> ctx || "(none)" end))
  end

  @doc """
  Cost per month per context per model: a list of
  `%{month, context, model, calls, total_tokens, cost_usd}`, newest month first,
  then context, then biggest-spend model first within each context.
  """
  def monthly_by_context_and_model do
    from(c in Call,
      group_by: [fragment("strftime('%Y-%m', ?, 'unixepoch')", c.at), c.context, c.model],
      order_by: [
        desc: fragment("strftime('%Y-%m', ?, 'unixepoch')", c.at),
        asc: c.context,
        desc: coalesce(sum(c.cost_usd), 0.0),
        asc: c.model
      ],
      select: %{
        month: fragment("strftime('%Y-%m', ?, 'unixepoch')", c.at),
        context: c.context,
        model: c.model,
        calls: count(c.id),
        total_tokens: coalesce(sum(c.total_tokens), 0),
        cost_usd: coalesce(sum(c.cost_usd), 0.0)
      }
    )
    |> Repo.all()
    |> Enum.map(fn row ->
      row
      |> Map.update!(:context, fn ctx -> ctx || "(none)" end)
      |> Map.update!(:model, fn m -> m || "(unknown)" end)
    end)
  end

  @doc "Totals for the current UTC month: %{cost_usd, total_tokens, calls}."
  def current_month_totals do
    this = current_month()

    rows = Enum.filter(monthly_by_context(), &(&1.month == this))

    %{
      month: this,
      cost_usd: rows |> Enum.map(& &1.cost_usd) |> Enum.sum(),
      total_tokens: rows |> Enum.map(& &1.total_tokens) |> Enum.sum(),
      calls: rows |> Enum.map(& &1.calls) |> Enum.sum(),
      contexts: rows |> Enum.sort_by(&{-&1.total_tokens, &1.context}) |> Enum.take(5)
    }
  end

  defp current_month do
    case DateTime.now("Etc/UTC") do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m")
      _ -> ""
    end
  end
end
