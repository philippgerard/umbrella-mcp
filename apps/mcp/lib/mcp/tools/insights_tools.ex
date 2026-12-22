# Insights tools — DERIVED cross-context correlation reads (insights:read).
# Joins per-day factors (food/health/body) with biometric outcomes through the
# contexts' PUBLIC reads; owns no data. Built for "did X help my sleep?"
# questions: daily_factors shows the joined table, correlate quantifies one
# factor->outcome pairing (with day-lag, and regimen on/off group means).

defmodule Mcp.Tools.InsightsDailyFactors do
  @moduledoc "One row per local day in [from, to] (YYYY-MM-DD, inclusive, max 366 days) joining the umbrella's daily factors and outcomes: caffeine_mg + kcal (food day totals — absent on days with no logged entries: not logged is NOT zero), active_kcal (health activities), weight_kg (unified weight series), and the biometric_daily outcomes sleep_minutes, sleep_efficiency, hrv_rmssd_ms, rhr_bpm, recovery_score, strain. Null-tolerant: a day missing a factor keeps the others; nil fields are dropped, so an empty day is just {date}. Outcome series are NEVER mixed across measurement sources (whoop/withings/manual): each day's flat outcome value comes from a single source chosen per metric — by default the dominant source for that metric over the window (most days with data, ties alphabetical), each metric independently. Pass source to pin every outcome metric to one source. The response carries outcome_sources (metric => {<source> => day count, used: <chosen source>}); a day carries conflicts (metric => {<source> => value}) ONLY when more than one source reported that metric that day. Factors (caffeine_mg/kcal/active_kcal/weight_kg) are single-source already and unaffected. The response carries truncated (a sorted list of source names, e.g. [\"activity\", \"biometrics\"]) when a capped health read returned exactly its row cap: the window was too dense for the read cap and results may under-count — narrow the window and retry; the key is absent when nothing hit a cap. Use this to eyeball the joined table; use insights_correlate to quantify one factor-outcome pairing. This is a DERIVED cross-context read: granting insights:read exposes summaries of food, health, and body data even without those contexts' own scopes."
  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "insights.daily_factors"
  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :from, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."
    field :to, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."

    field :source, :string,
      required: false,
      description:
        "Optional. Pin ALL biometric outcome metrics to this one measurement source (e.g. \"whoop\", \"withings\", \"manual\"). Default: each outcome metric uses its dominant source over the window. A metric this source never reports is simply absent."
  end

  @impl true
  def execute(p, frame) do
    with {:ok, from} <- Mcp.Tools.InsightsUtil.date(p.from),
         {:ok, to} <- Mcp.Tools.InsightsUtil.date(p.to),
         {:ok, result} <-
           Mcp.Insights.daily_factors(
             from,
             to,
             Mcp.Tools.InsightsUtil.source(Map.get(p, :source))
           ) do
      {:reply, Response.json(Response.tool(), result), frame}
    else
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end
end

defmodule Mcp.Tools.InsightsCorrelate do
  @moduledoc "Correlate one daily factor with one outcome: pairs factor(day d) with outcome(day d + lag_days) over [from, to] and returns n, pearson_r (pure in-process; requires n >= 3 paired days, else {error: insufficient_data}; nil when a series has zero variance), r_ci95 (the Fisher-z 95% confidence interval for pearson_r, present only when n >= 4 and |r| < 1), signal, and the paired series. signal is derived from the CI + r: \"none\" when the CI is unavailable or includes 0 (the association is not distinguishable from zero), else \"weak\" (|r| < 0.3), \"moderate\" (|r| < 0.6), \"strong\" (|r| >= 0.6). lag_days matters because factors act across the midnight boundary: caffeine drunk on day d affects the night Whoop logs under day d+1, so lag_days:1 is usually right for sleep outcomes (default 0; also try 1 for kcal/active_kcal vs recovery). factor is one of caffeine_mg, kcal, active_kcal, weight_kg — or \"regimen\" with regimen_item:\"<name>\" (case-insensitive match on the health regimen item), which derives a 0/1 per-day presence series from that item's episode intervals (started_on..ended_on, open-ended while active) and adds per-group outcome stats: groups.on/groups.off ({n, mean, stddev} — sample stddev, n-1 denominator, nil when the group has fewer than 2 days), the mean delta, and cohens_d (mean difference over the pooled stddev; nil when either group has n < 2 or the pooled stddev is 0). A regimen_item that matches no tracked item returns {error: unknown_regimen_item, given, tracked: [...]} listing every tracked item name (both kinds, sorted) — retry with an exact name from that list. outcome is one of sleep_minutes, sleep_efficiency, hrv_rmssd_ms, rhr_bpm, recovery_score, strain. The outcome series is NEVER mixed across measurement sources (whoop/withings/manual): it is drawn from a single source — by default the dominant one for that metric over the window (most days with data, ties alphabetical), or the source you pin via the source param. The result reports outcome_source (the source used) and outcome_sources (<source> => day count with data). Pinning a source that reports no outcome data in the window is an error listing the sources that do. The result carries truncated (a sorted list of source names among \"activity\", \"biometrics\", \"regimen\") when a capped health read returned exactly its row cap: the window was too dense for the read cap and results may under-count — narrow the window and retry; the key is absent when nothing hit a cap. CAVEAT: these numbers are ASSOCIATION in observational personal data, NOT causation — confounders (illness, travel, season) are not controlled, so never phrase a result causally (\"X improved sleep\"); say \"X was associated with ...\" and treat it as a pointer to investigate, preferring windows with data on both sides (e.g. spanning an episode start). This is a DERIVED cross-context read: granting insights:read exposes summaries of food, health, and body data even without those contexts' own scopes."
  use Anubis.Server.Component, type: :tool, scopes: ["insights:read"]
  use Mcp.Tool
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "insights.correlate"
  @impl Mcp.Tool
  def scopes, do: ["insights:read"]

  schema do
    field :factor, :string,
      required: true,
      description: "caffeine_mg | kcal | active_kcal | weight_kg | regimen (with regimen_item)."

    field :outcome, :string,
      required: true,
      description:
        "sleep_minutes | sleep_efficiency | hrv_rmssd_ms | rhr_bpm | recovery_score | strain."

    field :from, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."
    field :to, :string, required: true, description: "YYYY-MM-DD in LOCAL_TZ (inclusive)."

    field :lag_days, :integer,
      required: false,
      description:
        "Pair factor(d) with outcome(d + lag_days). Default 0; 1 is usually right for sleep outcomes (the night after day d is logged under d+1)."

    field :regimen_item, :string,
      required: false,
      description:
        "Required when factor is \"regimen\": the medication/supplement name (case-insensitive)."

    field :source, :string,
      required: false,
      description:
        "Optional. Pin the outcome series to this one measurement source (e.g. \"whoop\", \"withings\", \"manual\"). Default: the dominant source for the outcome over the window. Errors if this source reports no outcome data in the window."
  end

  @impl true
  def execute(p, frame) do
    with {:ok, from} <- Mcp.Tools.InsightsUtil.date(p.from),
         {:ok, to} <- Mcp.Tools.InsightsUtil.date(p.to),
         {:ok, result} <-
           Mcp.Insights.correlate(%{
             "factor" => p.factor,
             "outcome" => p.outcome,
             "from" => from,
             "to" => to,
             "lag_days" => Map.get(p, :lag_days),
             "regimen_item" => Map.get(p, :regimen_item),
             "source" => Mcp.Tools.InsightsUtil.source(Map.get(p, :source))
           }) do
      {:reply, Response.json(Response.tool(), result), frame}
    else
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end
end

defmodule Mcp.Tools.InsightsUtil do
  @moduledoc false

  def date(s) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "Invalid date (expected YYYY-MM-DD): #{s}"}
    end
  end

  def date(_), do: {:error, "Invalid date (expected YYYY-MM-DD)."}

  # Normalize an optional source pin: trim, and treat blank/absent as "no pin".
  def source(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def source(_), do: nil
end
