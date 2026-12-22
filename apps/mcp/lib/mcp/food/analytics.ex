defmodule Mcp.Food.Analytics do
  @moduledoc """
  Food analytics + goal-proposal tools (ported from the QUERY / GOALS /
  CAFFEINE / EXPORT sections of `mcp-server.ts`): time-series `query_history`,
  `get_adherence_summary`, formula `compute_target_goals` and observed-TDEE
  `recalibrate_goals_from_history`, caffeine pharmacokinetics (`analyze_caffeine`),
  and CSV `export_csv`. All read-only against the adopted foodlog.db; the goal
  tools return a PROPOSAL only (the agent reviews, then calls `set_goals`).
  """
  alias Mcp.Food
  alias Mcp.Food.{Dates, Goals, Profile}
  alias Mcp.Repos.Food, as: Repo

  @metric_cols %{
    "kcal" => "total_kcal",
    "protein_g" => "total_protein_g",
    "carbs_g" => "total_carbs_g",
    "fat_g" => "total_fat_g",
    "fiber_g" => "total_fiber_g",
    "water_ml" => "total_water_ml",
    "caffeine_mg" => "total_caffeine_mg",
    "alcohol_g" => "total_alcohol_g",
    "kcal_vs_goal" => "total_kcal"
  }

  @goal_field %{
    "kcal" => :daily_kcal,
    "protein_g" => :daily_protein_g,
    "carbs_g" => :daily_carbs_g,
    "fat_g" => :daily_fat_g,
    "fiber_g" => :daily_fiber_g,
    "water_ml" => :daily_water_ml,
    "caffeine_mg" => :daily_caffeine_mg
  }

  # ── query_history ─────────────────────────────────────────────────────────────

  @doc "Time-series aggregate of a metric over a window, optionally grouped by day/week/month."
  def query_history(metric, agg, window, group_by \\ "day") do
    range = Dates.parse_window(window)
    col = Map.fetch!(@metric_cols, metric)

    %{rows: rows} =
      Repo.query!(
        "SELECT local_date, COALESCE(SUM(#{col}), 0) FROM food_entries WHERE local_date BETWEEN ? AND ? GROUP BY local_date",
        [range.start, range.end]
      )

    by_date = Map.new(rows, fn [d, v] -> {d, v} end)

    filled =
      for d <- Dates.date_range(range.start, range.end) do
        v = Map.get(by_date, d, 0)
        v = if metric == "kcal_vs_goal", do: vs_goal(v, d), else: v
        %{date: d, value: r1(v)}
      end

    all = Enum.map(filled, & &1.value)

    %{
      "window" => %{"start" => range.start, "end" => range.end},
      "metric" => metric,
      "agg" => agg,
      "group_by" => group_by || "day",
      "series" => group_series(filled, group_by, agg),
      "summary" => %{
        "sum" => r1(Enum.sum(all)),
        "avg" => r1(avg(all)),
        "min" => r1(min_of(all)),
        "max" => r1(max_of(all)),
        "n" => length(all)
      }
    }
  end

  defp vs_goal(v, date) do
    case Food.active_goal(date) do
      %{daily_kcal: dk} when is_number(dk) -> v - dk
      _ -> 0
    end
  end

  defp group_series(filled, group_by, _agg) when group_by in [nil, "day"] do
    Enum.map(filled, fn %{date: d, value: v} -> %{"date" => d, "value" => v} end)
  end

  defp group_series(filled, group_by, agg) do
    filled
    |> Enum.group_by(fn %{date: d} -> bucket_key(d, group_by) end)
    |> Enum.map(fn {key, rows} -> {key, apply_agg(Enum.map(rows, & &1.value), agg)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, v} -> %{"bucket" => key, "value" => r1(v)} end)
  end

  defp bucket_key(date, "week"), do: Dates.week_key(date)
  defp bucket_key(date, "month"), do: String.slice(date, 0, 7)

  # ── get_adherence_summary ─────────────────────────────────────────────────────

  @doc "Goal adherence + logging consistency over a window. Goal read per-day (correct across goal changes)."
  def get_adherence_summary(window, metrics \\ nil) do
    range = Dates.parse_window(window)

    wanted =
      if is_list(metrics) and metrics != [], do: metrics, else: ~w(kcal protein_g carbs_g fat_g)

    %{rows: rows, columns: cols} =
      Repo.query!(
        """
        SELECT local_date AS date, COUNT(*) AS entry_count,
          COALESCE(SUM(total_kcal), 0)        AS kcal,
          COALESCE(SUM(total_protein_g), 0)   AS protein_g,
          COALESCE(SUM(total_carbs_g), 0)     AS carbs_g,
          COALESCE(SUM(total_fat_g), 0)       AS fat_g,
          COALESCE(SUM(total_fiber_g), 0)     AS fiber_g,
          COALESCE(SUM(total_water_ml), 0)    AS water_ml,
          COALESCE(SUM(total_caffeine_mg), 0) AS caffeine_mg
        FROM food_entries WHERE local_date BETWEEN ? AND ?
        GROUP BY local_date
        """,
        [range.start, range.end]
      )

    by_date = Map.new(rows, fn row -> {Enum.at(row, 0), cols |> Enum.zip(row) |> Map.new()} end)
    days = Dates.date_range(range.start, range.end)
    goals_by_day = Map.new(days, fn d -> {d, Food.active_goal(d)} end)
    logged? = fn d -> (by_date[d] && by_date[d]["entry_count"]) not in [nil, 0] end

    days_in_window = length(days)
    days_logged = Enum.count(days, logged?)

    metrics_out =
      Map.new(wanted, fn m -> {m, metric_adherence(m, days, by_date, goals_by_day, logged?)} end)

    %{
      "window" => %{"start" => range.start, "end" => range.end},
      "days_in_window" => days_in_window,
      "days_logged" => days_logged,
      "coverage_pct" =>
        if(days_in_window > 0, do: r1(days_logged / days_in_window * 100), else: 0),
      "logging_streak" => logging_streak(days, logged?),
      "metrics" => metrics_out
    }
  end

  defp logging_streak(days, logged?) do
    days
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn d, acc ->
      if logged?.(d), do: {:cont, acc + 1}, else: {:halt, acc}
    end)
  end

  defp metric_adherence(metric, days, by_date, goals_by_day, logged?) do
    field = Map.get(@goal_field, metric)

    acc =
      Enum.reduce(
        days,
        %{sc: 0, nl: 0, sg: 0, ng: 0, under: 0, over: 0, within: 0, evald: 0},
        fn d, a ->
          row = by_date[d]
          logged = logged?.(d)
          goal = goals_by_day[d]
          goal_val = goal && field && Map.get(goal, field)
          actual = (row && row[metric]) || 0

          a = if logged, do: %{a | sc: a.sc + actual, nl: a.nl + 1}, else: a
          a = if is_number(goal_val), do: %{a | sg: a.sg + goal_val, ng: a.ng + 1}, else: a

          if logged and is_number(goal_val) do
            %{
              a
              | evald: a.evald + 1,
                under: a.under + if(actual <= goal_val, do: 1, else: 0),
                over: a.over + if(actual > goal_val, do: 1, else: 0),
                within: a.within + if(abs(actual - goal_val) <= 0.1 * goal_val, do: 1, else: 0)
            }
          else
            a
          end
        end
      )

    avg_consumed = if acc.nl > 0, do: r1(acc.sc / acc.nl), else: 0
    daily_goal = if acc.ng > 0, do: r1(acc.sg / acc.ng), else: nil

    %{
      "daily_goal" => daily_goal,
      "avg_consumed" => avg_consumed,
      "pct_of_goal" =>
        if(daily_goal && daily_goal != 0, do: r1(avg_consumed / daily_goal * 100), else: nil),
      "days_under_goal" => acc.under,
      "days_over_goal" => acc.over,
      "days_within_10pct" => acc.within,
      "days_evaluated" => acc.evald
    }
  end

  # ── compute_target_goals (formula) ────────────────────────────────────────────

  @doc "Propose daily kcal + macro targets via Mifflin-St Jeor x activity - deficit. Returns {:ok, %{proposal}} | {:error, msg}."
  def compute_target_goals(args) do
    p = Repo.get(Profile, 1)
    height_cm = args["height_cm"] || (p && p.height_cm)
    sex = args["sex"] || (p && p.sex)
    activity_level = args["activity_level"] || (p && p.activity_level)
    age_years = args["age_years"] || age_from_profile(p)
    weight_kg = args["weight_kg"] || latest_weight_kg()

    cond do
      is_nil(height_cm) or is_nil(age_years) or is_nil(sex) or is_nil(activity_level) ->
        {:error,
         "user_profile incomplete; call set_user_profile first with height_cm, date_of_birth, sex, activity_level"}

      is_nil(weight_kg) ->
        {:error, "weight_kg required and no row in weight_log"}

      true ->
        proposal =
          Goals.compute_target_goals(%{
            weight_kg: weight_kg,
            height_cm: height_cm,
            age_years: age_years,
            sex: sex,
            activity_level: activity_level,
            weekly_loss_kg: args["weekly_loss_kg"],
            target_weight_kg: args["target_weight_kg"],
            target_date: args["target_date"],
            protein_g_per_kg: args["protein_g_per_kg"],
            fat_pct_of_kcal: args["fat_pct_of_kcal"]
          })

        {:ok, %{"proposal" => proposal}}
    end
  end

  defp age_from_profile(%Profile{date_of_birth: dob}) when is_binary(dob),
    do: Dates.age_from_dob(dob)

  defp age_from_profile(_), do: nil

  # ── recalibrate_goals_from_history (observed TDEE) ────────────────────────────

  @doc "Estimate actual TDEE from logged intake + observed weight change, then propose targets. Returns {:ok, map}."
  def recalibrate_goals_from_history(args) do
    window_days = args["window_days"] || 28
    sex = args["sex"] || profile_sex()

    if is_nil(sex) do
      {:error, "sex required (or set_user_profile)"}
    else
      end_date = Dates.today()
      start_date = Dates.minus_days(end_date, window_days - 1)

      %{rows: intake} =
        Repo.query!(
          "SELECT local_date, COALESCE(SUM(total_kcal), 0) FROM food_entries WHERE local_date BETWEEN ? AND ? GROUP BY local_date",
          [start_date, end_date]
        )

      days_with_entries = Enum.count(intake, fn [_d, k] -> is_number(k) and k > 0 end)
      total_intake = Enum.reduce(intake, 0, fn [_d, k], a -> a + (k || 0) end)
      avg_daily_intake = total_intake / window_days

      %{rows: weights} =
        Repo.query!(
          "SELECT local_date, weight_kg FROM weight_log WHERE local_date BETWEEN ? AND ? ORDER BY local_date ASC",
          [start_date, end_date]
        )

      coverage_pct = round(days_with_entries / window_days * 100)

      if length(weights) < 2 do
        {:ok,
         %{
           "observed" => %{
             "window_days" => window_days,
             "days_with_entries" => days_with_entries,
             "coverage_pct" => coverage_pct,
             "avg_daily_intake_kcal" => round(avg_daily_intake),
             "start_weight_kg" => nil,
             "end_weight_kg" => nil,
             "weight_delta_kg" => nil,
             "estimated_tdee" => nil
           },
           "proposal" => nil,
           "warnings" => [
             "Need at least 2 weight datapoints in the last #{window_days} days (found #{length(weights)}). Log weight more frequently or use compute_target_goals."
           ]
         }}
      else
        [start_d, start_w] = List.first(weights)
        [end_d, end_w] = List.last(weights)
        span_days = max(1, Dates.days_between(start_d, end_d))
        weight_delta = end_w - start_w
        estimated_tdee = avg_daily_intake - weight_delta * Goals.kcal_per_kg_fat() / span_days

        warnings =
          recalibrate_warnings(
            days_with_entries,
            window_days,
            coverage_pct,
            weight_delta,
            span_days
          )

        proposal =
          Goals.build_recalibrated_proposal(%{
            estimated_tdee: estimated_tdee,
            current_weight_kg: end_w,
            weekly_loss_kg: args["weekly_loss_kg"],
            sex: sex,
            protein_g_per_kg: args["protein_g_per_kg"],
            fat_pct_of_kcal: args["fat_pct_of_kcal"],
            target_weight_kg: args["target_weight_kg"]
          })

        {:ok,
         %{
           "observed" => %{
             "window" => %{
               "start_date" => start_date,
               "end_date" => end_date,
               "window_days" => window_days
             },
             "intake" => %{
               "days_with_entries" => days_with_entries,
               "coverage_pct" => coverage_pct,
               "avg_daily_intake_kcal" => round(avg_daily_intake),
               "total_intake_kcal" => round(total_intake)
             },
             "weight" => %{
               "start" => %{"date" => start_d, "weight_kg" => start_w},
               "end" => %{"date" => end_d, "weight_kg" => end_w},
               "delta_kg" => r1(weight_delta),
               "span_days" => span_days
             },
             "estimated_tdee" => round(estimated_tdee)
           },
           "proposal" => proposal,
           "warnings" => warnings
         }}
      end
    end
  end

  defp recalibrate_warnings(days_with_entries, window_days, coverage_pct, weight_delta, span_days) do
    []
    |> add_if(
      days_with_entries / window_days < 0.7,
      "Only #{days_with_entries}/#{window_days} days have logged intake (#{coverage_pct}%). TDEE estimate may be unreliable."
    )
    |> add_if(
      abs(weight_delta) < 0.3 and span_days >= 14,
      "Weight changed only #{:erlang.float_to_binary(weight_delta * 1.0, decimals: 2)} kg over #{span_days} days; signal is small relative to daily water-weight fluctuation (~+/-1 kg). Estimate has high noise."
    )
    |> add_if(
      span_days < 14,
      "Weight observation span is only #{span_days} days; recommend >=14 days for a stable TDEE estimate."
    )
    |> Enum.reverse()
  end

  defp add_if(list, true, msg), do: [msg | list]
  defp add_if(list, _false, _msg), do: list

  # ── analyze_caffeine (pharmacokinetics) ───────────────────────────────────────

  @doc "Estimate caffeine still in the system + decay curve (one-compartment monoexponential decay)."
  def analyze_caffeine(args) do
    half_life = args["half_life_hours"] || 5.0
    threshold = args["threshold_mg"] || 100
    lookback = args["lookback_hours"] || 24
    ref = args["at"] || Food.now_ms()
    earliest = ref - lookback * 3_600_000

    %{rows: rows} =
      Repo.query!(
        """
        SELECT fi.id, fi.entry_id, fi.food_label, fi.caffeine_mg, fe.eaten_at
        FROM food_items fi JOIN food_entries fe ON fe.id = fi.entry_id
        WHERE fi.caffeine_mg IS NOT NULL AND fi.caffeine_mg > 0 AND fe.eaten_at >= ?
        ORDER BY fe.eaten_at ASC
        """,
        [earliest]
      )

    doses =
      Enum.map(rows, fn [id, eid, label, mg, eaten] ->
        %{item_id: id, entry_id: eid, food_label: label, caffeine_mg: mg, eaten_at: eaten}
      end)

    conc = fn t ->
      Enum.reduce(doses, 0.0, fn d, acc ->
        if d.eaten_at > t,
          do: acc,
          else: acc + d.caffeine_mg * :math.pow(0.5, (t - d.eaten_at) / 3_600_000 / half_life)
      end)
    end

    current_mg = r1(conc.(ref))
    bedtime_ms = parse_bedtime(args["bedtime"], ref)
    {clears_at, hours_until} = clears_threshold(conc, ref, current_mg, threshold)
    {peak_mg, peak_at} = peak(doses, conc)
    series = caffeine_series(args["through"], ref, conc)

    %{
      "reference_time" => iso(ref),
      "half_life_hours" => half_life,
      "threshold_mg" => threshold,
      "lookback_hours" => lookback,
      "current_mg" => current_mg,
      "peak_mg" => if(peak_mg > 0, do: r1(peak_mg), else: nil),
      "peak_at" => if(peak_at > 0, do: iso(peak_at), else: nil),
      "bedtime_mg" => bedtime_ms && r1(conc.(bedtime_ms)),
      "bedtime_at" => bedtime_ms && iso(bedtime_ms),
      "clears_threshold_at" => clears_at && iso(clears_at),
      "hours_until_threshold" => hours_until,
      "doses" =>
        Enum.map(doses, fn d ->
          %{
            "item_id" => d.item_id,
            "entry_id" => d.entry_id,
            "food_label" => d.food_label,
            "eaten_at" => iso(d.eaten_at),
            "dose_mg" => d.caffeine_mg,
            "contribution_now_mg" =>
              if(d.eaten_at > ref,
                do: 0,
                else:
                  r1(d.caffeine_mg * :math.pow(0.5, (ref - d.eaten_at) / 3_600_000 / half_life))
              )
          }
        end),
      "series" => series
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp clears_threshold(_conc, ref, current_mg, threshold) when current_mg < threshold,
    do: {ref, 0}

  defp clears_threshold(conc, ref, _current_mg, threshold) do
    Enum.reduce_while(1..(48 * 4), {nil, nil}, fn step, acc ->
      t = ref + step * 15 * 60_000
      if conc.(t) < threshold, do: {:halt, {t, r1((t - ref) / 3_600_000)}}, else: {:cont, acc}
    end)
  end

  defp peak(doses, conc) do
    Enum.reduce(doses, {0, 0}, fn d, {pm, pa} ->
      c = conc.(d.eaten_at)
      if c > pm, do: {c, d.eaten_at}, else: {pm, pa}
    end)
  end

  defp caffeine_series(through, ref, conc) when is_integer(through) and through > ref do
    step = 30 * 60_000

    Stream.iterate(ref, &(&1 + step))
    |> Stream.take_while(&(&1 <= through))
    |> Enum.map(fn t -> %{"time" => iso(t), "mg" => r1(conc.(t))} end)
  end

  defp caffeine_series(_through, _ref, _conc), do: nil

  defp parse_bedtime(nil, _ref), do: nil

  defp parse_bedtime(s, ref) when is_binary(s) do
    case Regex.run(~r/^(\d{1,2}):(\d{2})$/, s) do
      [_, hh, mm] -> bedtime_from_hhmm(String.to_integer(hh), String.to_integer(mm), ref)
      _ -> bedtime_from_iso(s)
    end
  end

  defp bedtime_from_hhmm(hh, mm, ref) do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    with {:ok, date} <- Date.from_iso8601(Food.local_date_of(ref)),
         {:ok, time} <- Time.new(hh, mm, 0),
         dt when not is_nil(dt) <- new_zoned(date, time, tz) do
      ms = DateTime.to_unix(dt, :millisecond)
      if ms <= ref, do: ms + 86_400_000, else: ms
    else
      _ -> nil
    end
  end

  defp new_zoned(date, time, tz) do
    case DateTime.new(date, time, tz) do
      {:ok, dt} -> dt
      {:ambiguous, dt, _} -> dt
      {:gap, dt, _} -> dt
      _ -> nil
    end
  end

  defp bedtime_from_iso(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  # ── export_csv ────────────────────────────────────────────────────────────────

  @doc "Export entries, items, or daily totals as CSV for a date range. Returns {:ok, %{csv, row_count}}."
  def export_csv(start_date, end_date, "entries") do
    csv_of(
      """
      SELECT id, eaten_at, local_date, input_modality, meal_type, status,
             total_kcal, total_protein_g, total_carbs_g, total_fat_g,
             total_sugar_g, total_fiber_g, total_sodium_mg, total_water_ml,
             total_caffeine_mg, notes
      FROM food_entries WHERE local_date BETWEEN ? AND ? ORDER BY eaten_at ASC
      """,
      [start_date, end_date]
    )
  end

  def export_csv(start_date, end_date, "items") do
    csv_of(
      """
      SELECT i.id, i.entry_id, e.local_date, e.meal_type, i.position, i.food_label,
             i.identity_source, i.identity_kind, i.portion_source, i.portion_g, i.portion_desc,
             i.nutrition_source, i.nutrition_source_ref, i.nutrition_confidence,
             i.kcal, i.protein_g, i.carbs_g, i.fat_g,
             i.sugar_g, i.fiber_g, i.sodium_mg, i.water_ml, i.caffeine_mg, i.notes
      FROM food_items i JOIN food_entries e ON e.id = i.entry_id
      WHERE e.local_date BETWEEN ? AND ? ORDER BY e.eaten_at ASC, i.position ASC
      """,
      [start_date, end_date]
    )
  end

  def export_csv(start_date, end_date, "daily_totals") do
    csv_of(
      """
      SELECT local_date,
             COALESCE(SUM(total_kcal), 0) AS kcal,
             COALESCE(SUM(total_protein_g), 0) AS protein_g,
             COALESCE(SUM(total_carbs_g), 0) AS carbs_g,
             COALESCE(SUM(total_fat_g), 0) AS fat_g,
             COALESCE(SUM(total_sugar_g), 0) AS sugar_g,
             COALESCE(SUM(total_fiber_g), 0) AS fiber_g,
             COALESCE(SUM(total_sodium_mg), 0) AS sodium_mg,
             COALESCE(SUM(total_water_ml), 0) AS water_ml,
             COALESCE(SUM(total_caffeine_mg), 0) AS caffeine_mg,
             COUNT(*) AS entries
      FROM food_entries WHERE local_date BETWEEN ? AND ? GROUP BY local_date ORDER BY local_date ASC
      """,
      [start_date, end_date]
    )
  end

  def export_csv(_s, _e, granularity), do: {:error, "unknown granularity: #{granularity}"}

  defp csv_of(sql, params) do
    %{rows: rows, columns: cols} = Repo.query!(sql, params)
    {:ok, %{"csv" => to_csv(cols, rows), "row_count" => length(rows)}}
  end

  defp to_csv(_cols, []), do: ""

  defp to_csv(cols, rows) do
    header = Enum.map_join(cols, ",", &csv_escape/1)
    lines = Enum.map(rows, fn row -> Enum.map_join(row, ",", &csv_escape/1) end)
    Enum.join([header | lines], "\n")
  end

  defp csv_escape(nil), do: ""
  defp csv_escape(v) when is_binary(v), do: v |> spreadsheet_safe_text() |> quote_csv_cell()
  defp csv_escape(v), do: v |> to_string() |> quote_csv_cell()

  defp spreadsheet_safe_text(<<prefix, _::binary>> = text)
       when prefix in [?=, ?+, ?-, ?@, ?\t, ?\r],
       do: "'" <> text

  defp spreadsheet_safe_text(text), do: text

  defp quote_csv_cell(text) do
    if String.match?(text, ~r/[",\r\n]/),
      do: "\"#{String.replace(text, "\"", "\"\"")}\"",
      else: text
  end

  # ── shared helpers ────────────────────────────────────────────────────────────

  defp profile_sex do
    case Repo.get(Profile, 1) do
      %Profile{sex: sex} -> sex
      _ -> nil
    end
  end

  defp latest_weight_kg do
    case Repo.query!("SELECT weight_kg FROM weight_log ORDER BY logged_at DESC LIMIT 1") do
      %{rows: [[w | _] | _]} -> w
      _ -> nil
    end
  end

  defp apply_agg([], _agg), do: 0
  defp apply_agg(vals, "sum"), do: Enum.sum(vals)
  defp apply_agg(vals, "avg"), do: avg(vals)
  defp apply_agg(vals, "min"), do: Enum.min(vals)
  defp apply_agg(vals, "max"), do: Enum.max(vals)

  defp avg([]), do: 0
  defp avg(vals), do: Enum.sum(vals) / length(vals)
  defp min_of([]), do: 0
  defp min_of(vals), do: Enum.min(vals)
  defp max_of([]), do: 0
  defp max_of(vals), do: Enum.max(vals)

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp r1(n) when is_number(n), do: Float.round(n * 1.0, 1)
  defp r1(_), do: 0
end
