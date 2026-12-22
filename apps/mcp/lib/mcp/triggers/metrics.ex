defmodule Mcp.Triggers.Metrics do
  @moduledoc """
  Code-owned catalog of pollable metrics for CONDITION triggers — the pull
  sibling of `Mcp.Triggers.Topics`, same deny-by-default philosophy: a rule
  can only reference a declared metric, and every resolver is a plain
  in-process context call (no eval, no user code). Each entry declares its
  args (validated at trigger create), the scalar it yields, its polling cost
  (`local` SQLite / `remote` HTTP / `expensive` fan-out HTTP — the engine
  enforces poll-interval floors of 15/60 minutes for remote/expensive), and
  the extra `{{fields}}` its evaluation contributes to templates.

  Besides `{:ok, value, fields}` and `{:error, msg}`, a resolver may return
  `{:no_value, reason}` — the metric legitimately has nothing to say (a flat
  position, no snapshot in that currency, a never-synced provider). No-value
  is recorded on the trigger but is NOT an error: no owner notification, and
  the armed state stays untouched.
  """

  @metrics [
    %{
      "metric" => "alpaca.stock_price",
      "context" => "alpaca",
      "args" => [
        %{"name" => "symbol", "required" => true, "description" => "Ticker, e.g. INTC"}
      ],
      "unit" => "USD",
      "cost" => "remote",
      "fields" => ~w(unit),
      "description" => "Latest trade price of a stock symbol (Alpaca market data)."
    },
    %{
      "metric" => "health.weight_latest",
      "context" => "health",
      "args" => [],
      "unit" => "kg",
      "cost" => "local",
      "fields" => ~w(unit date),
      "description" => "The most recent body-weight measurement across sources."
    },
    %{
      "metric" => "food.kcal_remaining",
      "context" => "food",
      "args" => [],
      "unit" => "kcal",
      "cost" => "local",
      "fields" => ~w(unit),
      "description" =>
        "Today's remaining calorie allowance vs goals (workout-adjusted when available)."
    },
    %{
      "metric" => "crm.overdue_count",
      "context" => "crm",
      "args" => [],
      "unit" => "contacts",
      "cost" => "local",
      "fields" => ~w(unit),
      "description" => "How many keep-in-touch cadences are currently overdue."
    },
    %{
      "metric" => "vault.failed_count",
      "context" => "vault",
      "args" => [],
      "unit" => "documents",
      "cost" => "local",
      "fields" => ~w(unit),
      "description" => "Vault documents whose OCR/classification pipeline failed."
    },
    %{
      "metric" => "alpaca.account_equity",
      "context" => "alpaca",
      "args" => [
        %{
          "name" => "field",
          "required" => false,
          "description" => "equity (default), cash, or buying_power"
        }
      ],
      "unit" => "USD",
      "cost" => "remote",
      "fields" => ~w(unit field),
      "description" => "The Alpaca account's equity / cash / buying power."
    },
    %{
      "metric" => "alpaca.position_pl",
      "context" => "alpaca",
      "args" => [
        %{"name" => "symbol", "required" => true, "description" => "Ticker, e.g. INTC"}
      ],
      "unit" => "USD",
      "cost" => "remote",
      "fields" => ~w(unit),
      "description" =>
        "Unrealized P/L of an open position. A flat position is a no-value poll, not an error."
    },
    %{
      "metric" => "food.caffeine_current_mg",
      "context" => "food",
      "args" => [],
      "unit" => "mg",
      "cost" => "local",
      "fields" => ~w(unit),
      "description" =>
        "Estimated caffeine currently in the body (half-life decay over logged intake)."
    },
    %{
      "metric" => "bank.total_balance",
      "context" => "bank",
      "args" => [
        %{"name" => "currency", "required" => true, "description" => "ISO code, e.g. EUR"}
      ],
      "unit" => "(currency arg)",
      "cost" => "local",
      "fields" => ~w(unit as_of),
      "description" =>
        "Latest total balance across all bank accounts in one currency (newest snapshot per account). No snapshot in that currency is a no-value poll."
    },
    %{
      "metric" => "parqet.net_worth",
      "context" => "parqet",
      "args" => [
        %{
          "name" => "currency",
          "required" => false,
          "description" => "Target currency (default EUR)"
        }
      ],
      "unit" => "(currency arg)",
      "cost" => "expensive",
      "fields" => ~w(unit),
      "description" =>
        "Parqet grand-total net worth from live performance data — one remote call PER portfolio, so the poll floor is an hour."
    },
    %{
      "metric" => "health.sync_stale_hours",
      "context" => "health",
      "args" => [
        %{"name" => "source", "required" => true, "description" => "whoop or withings"}
      ],
      "unit" => "hours",
      "cost" => "local",
      "fields" => ~w(unit),
      "description" =>
        "Hours since the source's last successful sync — an ops heartbeat (\"IF > 24 THEN tell me the pipeline is stuck\"). Never-synced is a no-value poll."
    },
    %{
      "metric" => "logbook.stale_hours",
      "context" => "logbook",
      "args" => [],
      "unit" => "hours",
      "cost" => "local",
      "fields" => ~w(unit agent),
      "description" =>
        "Hours since ANY agent last wrote a logbook entry — silence across the agent fleet."
    },
    %{
      "metric" => "logbook.upkeep_age_days",
      "context" => "logbook",
      "args" => [
        %{"name" => "agent", "required" => true, "description" => "Agent slug, e.g. health"}
      ],
      "unit" => "days",
      "cost" => "local",
      "fields" => ~w(unit never_ran),
      "description" =>
        "Whole days since the agent's last recorded memory upkeep run, a heartbeat for an " <>
          "upkeep task that silently stopped. Before the first run it counts from the " <>
          "agent's first logbook entry and never_ran is true. An agent without logbook " <>
          "entries is a no-value poll."
    },
    %{
      "metric" => "logbook.upkeep_pending",
      "context" => "logbook",
      "args" => [
        %{"name" => "agent", "required" => true, "description" => "Agent slug, e.g. health"}
      ],
      "unit" => "items",
      "cost" => "local",
      "fields" => ~w(unit corrections open_questions state_entries),
      "description" =>
        "Memory upkeep backlog of one agent: pending corrections plus pending open " <>
          "questions plus logbook entries not yet reflected in its current-state " <>
          "document. An agent without logbook entries is a no-value poll."
    }
  ]

  @spec all() :: [map()]
  def all, do: @metrics

  @spec get(String.t()) :: map() | nil
  def get(name), do: Enum.find(@metrics, &(&1["metric"] == name))

  @doc """
  Evaluate a metric. Returns `{:ok, scalar, extra_fields}` (extra_fields are
  string-keyed template additions, always including \"unit\"),
  `{:no_value, reason}` (nothing to measure — see the moduledoc), or
  `{:error, message}`. Never raises — a resolver exception becomes an error.
  """
  @spec fetch(String.t(), map()) ::
          {:ok, number(), map()} | {:no_value, String.t()} | {:error, String.t()}
  def fetch(name, args) do
    case get(name) do
      nil -> {:error, "unknown metric #{name}"}
      metric -> safe_resolve(metric, stringify(args))
    end
  end

  defp safe_resolve(metric, args) do
    resolve(metric["metric"], args, metric)
  rescue
    e -> {:error, "metric #{metric["metric"]} raised: #{Exception.message(e)}"}
  catch
    :exit, reason -> {:error, "metric #{metric["metric"]} exited: #{inspect(reason)}"}
  end

  # ── resolvers ───────────────────────────────────────────────────────────────

  defp resolve("alpaca.stock_price", %{"symbol" => symbol}, metric) do
    case Mcp.Alpaca.stock_latest_trade(%{"symbols" => symbol}) do
      {:ok, %{"trades" => trades}} ->
        case trades[symbol] || trades[String.upcase(symbol)] do
          %{"p" => price} when is_number(price) ->
            {:ok, price, %{"unit" => metric["unit"]}}

          _ ->
            {:error, "no latest trade for #{symbol}"}
        end

      {:ok, _other} ->
        {:error, "unexpected Alpaca response shape"}

      {:error, msg} ->
        {:error, to_string(msg)}
    end
  end

  defp resolve("health.weight_latest", _args, metric) do
    series =
      case Mcp.Body.weight_series(%{}) do
        %{"series" => s} when is_list(s) -> s
        _ -> []
      end

    series
    |> Enum.filter(&is_number(&1["weight_kg"]))
    |> Enum.max_by(& &1["local_date"], fn -> nil end)
    |> case do
      nil -> {:error, "no weight measurements recorded"}
      pt -> {:ok, pt["weight_kg"], %{"unit" => metric["unit"], "date" => pt["local_date"]}}
    end
  end

  defp resolve("food.kcal_remaining", _args, metric) do
    summary = Mcp.Food.day_summary(nil)

    kcal =
      get_in(summary, ["adjusted_remaining", "kcal"]) || get_in(summary, ["remaining", "kcal"])

    if is_number(kcal) do
      {:ok, kcal, %{"unit" => metric["unit"]}}
    else
      {:error, "no calorie goal configured (food_set_goals)"}
    end
  end

  @account_fields ~w(equity cash buying_power)

  defp resolve("alpaca.account_equity", args, metric) do
    field = args["field"] || "equity"

    if field in @account_fields do
      case Mcp.Alpaca.account() do
        {:ok, acct} ->
          # Alpaca serves money amounts as strings.
          case parse_number(acct[field]) do
            nil -> {:no_value, "account carries no #{field}"}
            n -> {:ok, n, %{"unit" => metric["unit"], "field" => field}}
          end

        {:error, msg} ->
          {:error, to_string(msg)}
      end
    else
      {:error, "field must be one of #{Enum.join(@account_fields, ", ")}"}
    end
  end

  defp resolve("alpaca.position_pl", %{"symbol" => symbol}, metric) do
    case Mcp.Alpaca.position(symbol) do
      {:ok, pos} ->
        case parse_number(pos["unrealized_pl"]) do
          nil -> {:no_value, "position in #{symbol} has no unrealized P/L yet"}
          n -> {:ok, n, %{"unit" => metric["unit"]}}
        end

      {:error, msg} ->
        # Alpaca answers a flat symbol with 404 — that is "no position", not
        # a broken poll.
        msg = to_string(msg)

        if msg =~ "404",
          do: {:no_value, "no open position in #{symbol}"},
          else: {:error, msg}
    end
  end

  defp resolve("food.caffeine_current_mg", _args, metric) do
    case Mcp.Food.Analytics.analyze_caffeine(%{}) do
      %{"current_mg" => mg} when is_number(mg) -> {:ok, mg, %{"unit" => metric["unit"]}}
      _ -> {:error, "caffeine analysis returned no current_mg"}
    end
  end

  defp resolve("bank.total_balance", %{"currency" => currency}, _metric) do
    currency = String.upcase(currency)
    %{"totals" => totals, "as_of" => as_of} = Mcp.Bank.latest_total_balance()

    case Enum.find(totals, &(&1["currency"] == currency)) do
      nil ->
        {:no_value, "no balance snapshots in #{currency}"}

      %{"amount_cents" => cents} ->
        {:ok, cents / 100, %{"unit" => currency, "as_of" => to_string(as_of)}}
    end
  end

  defp resolve("parqet.net_worth", args, _metric) do
    currency = String.upcase(args["currency"] || "EUR")

    # net_worth never errors — a failed remote listing degrades to a local
    # bookkeeping fallback, which is a different semantic than live prices.
    case Mcp.Parqet.Sync.net_worth(currency, false, false) do
      {:ok, %{grand_total: total}} when is_number(total) ->
        {:ok, total, %{"unit" => currency}}

      {:ok, _local_fallback} ->
        {:error, "Parqet performance unavailable (no live total)"}
    end
  end

  defp resolve("health.sync_stale_hours", %{"source" => source}, metric) do
    if source in ~w(whoop withings) do
      last =
        Mcp.Health.Providers.sync_states(source)
        |> Enum.map(& &1.last_success_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(fn -> nil end)

      case last do
        nil ->
          {:no_value, "#{source} has never synced"}

        ms ->
          hours = (System.system_time(:millisecond) - ms) / 3_600_000
          {:ok, Float.round(hours, 1), %{"unit" => metric["unit"]}}
      end
    else
      {:error, "source must be whoop or withings"}
    end
  end

  defp resolve("logbook.stale_hours", _args, metric) do
    case Mcp.Logbook.latest_entry() do
      nil ->
        {:no_value, "no logbook entries yet"}

      %{"agent" => agent, "created_at" => dt} ->
        case parse_sqlite_dt(dt) do
          nil ->
            {:error, "unparseable logbook timestamp #{inspect(dt)}"}

          parsed ->
            hours = DateTime.diff(DateTime.utc_now(), parsed, :second) / 3600
            {:ok, Float.round(hours, 1), %{"unit" => metric["unit"], "agent" => agent}}
        end
    end
  end

  defp resolve("logbook.upkeep_age_days", args, metric) do
    with {:ok, agent} <- upkeep_agent(args),
         {:ok, %{"days" => days, "never_ran" => never_ran}} <- Mcp.Logbook.Upkeep.age(agent) do
      {:ok, days, %{"unit" => metric["unit"], "never_ran" => never_ran}}
    else
      :no_entries -> {:no_value, "agent #{args["agent"]} has no logbook entries"}
      {:error, msg} -> {:error, msg}
    end
  end

  defp resolve("logbook.upkeep_pending", args, metric) do
    with {:ok, agent} <- upkeep_agent(args),
         %{} <- Mcp.Logbook.latest_entry(agent) do
      counts = Mcp.Logbook.Upkeep.counts(agent)
      {:ok, counts |> Map.values() |> Enum.sum(), Map.put(counts, "unit", metric["unit"])}
    else
      nil -> {:no_value, "agent #{args["agent"]} has no logbook entries"}
      {:error, msg} -> {:error, msg}
    end
  end

  defp resolve("crm.overdue_count", _args, metric) do
    {:ok, overdue} = Mcp.Crm.overdue(%{limit: 200})
    {:ok, length(overdue), %{"unit" => metric["unit"]}}
  end

  defp resolve("vault.failed_count", _args, metric) do
    stats = Mcp.Documents.stats()
    {:ok, stats["by_status"]["failed"] || 0, %{"unit" => metric["unit"]}}
  end

  # A stored trigger always carries the required arg; a direct fetch may not.
  defp upkeep_agent(args), do: Mcp.AgentId.validate(args["agent"])

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), to_string(v)} end)

  defp stringify(_), do: %{}

  defp parse_number(n) when is_number(n), do: n

  defp parse_number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp parse_number(_), do: nil

  defp parse_sqlite_dt(s) when is_binary(s) do
    case DateTime.from_iso8601(String.replace(s, " ", "T") <> "Z") do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_sqlite_dt(_), do: nil
end
