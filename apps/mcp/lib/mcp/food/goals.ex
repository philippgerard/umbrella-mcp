defmodule Mcp.Food.Goals do
  @moduledoc """
  Pure goal math (ported from `goals.ts`). Mifflin-St Jeor BMR x activity
  multiplier - deficit, producing a daily kcal + macro proposal. No DB, no I/O —
  the `compute_target_goals` / `recalibrate_goals_from_history` tools load the
  profile/weight/intake and call into here.
  """

  alias Mcp.Food.Dates

  # Mifflin-St Jeor activity multipliers (the conventional set). Conservative on
  # purpose — most users overestimate by one bracket.
  @activity_factors %{
    "sedentary" => 1.2,
    "light" => 1.375,
    "moderate" => 1.55,
    "active" => 1.725,
    "very_active" => 1.9
  }

  # 1 kg body fat ~= 7700 kcal (the classic, oversimplified conversion).
  @kcal_per_kg_fat 7700

  def kcal_per_kg_fat, do: @kcal_per_kg_fat
  def activity_factor(level), do: Map.get(@activity_factors, level)

  @doc "Mifflin-St Jeor resting metabolic rate (kcal/day)."
  def mifflin_st_jeor(weight_kg, height_cm, age_years, sex) do
    base = 10 * weight_kg + 6.25 * height_cm - 5 * age_years
    if sex == "male", do: base + 5, else: base - 161
  end

  @doc """
  Formula-derived proposal. `inputs` is a map (atom keys) with `:weight_kg`,
  `:height_cm`, `:age_years`, `:sex`, `:activity_level` and optional
  `:weekly_loss_kg` | (`:target_weight_kg` + `:target_date`),
  `:protein_g_per_kg`, `:fat_pct_of_kcal`.
  """
  def compute_target_goals(inputs) do
    bmr = mifflin_st_jeor(inputs.weight_kg, inputs.height_cm, inputs.age_years, inputs.sex)

    factor =
      activity_factor(inputs.activity_level) ||
        raise(ArgumentError, "unknown activity_level: #{inputs.activity_level}")

    tdee = bmr * factor

    {weekly_loss_kg, est_weeks} = derive_weekly_loss(inputs)

    build_proposal(%{
      bmr: bmr,
      tdee: tdee,
      weight_kg: inputs.weight_kg,
      weekly_loss_kg: weekly_loss_kg,
      protein_g_per_kg: inputs[:protein_g_per_kg],
      fat_pct_of_kcal: inputs[:fat_pct_of_kcal],
      sex: inputs.sex,
      est_weeks_to_target: est_weeks,
      inputs_used: inputs
    })
  end

  @doc """
  Recalibrated proposal — TDEE is observed (intake + weight delta), not formula-
  derived, so `bmr` is reported as 0.
  """
  def build_recalibrated_proposal(args) do
    est_weeks =
      if args[:target_weight_kg] do
        abs(args.target_weight_kg - args.current_weight_kg) / max(0.01, abs(args.weekly_loss_kg))
      end

    build_proposal(%{
      bmr: 0,
      tdee: args.estimated_tdee,
      weight_kg: args.current_weight_kg,
      weekly_loss_kg: args.weekly_loss_kg,
      protein_g_per_kg: args[:protein_g_per_kg],
      fat_pct_of_kcal: args[:fat_pct_of_kcal],
      sex: args.sex,
      est_weeks_to_target: est_weeks,
      inputs_used: %{}
    })
  end

  # weekly_loss either passed directly, or derived from target weight/date.
  defp derive_weekly_loss(%{weekly_loss_kg: w} = i) when is_number(w) do
    est =
      if i[:target_weight_kg], do: abs(i.target_weight_kg - i.weight_kg) / max(0.01, abs(w))

    {w, est}
  end

  defp derive_weekly_loss(%{target_weight_kg: tw, target_date: td} = i)
       when is_number(tw) and is_binary(td) do
    weeks = max(1, Dates.days_between(Dates.today(), td) / 7)
    {(i.weight_kg - tw) / weeks, weeks}
  end

  defp derive_weekly_loss(_i), do: {0, nil}

  defp build_proposal(ctx) do
    daily_deficit_kcal = ctx.weekly_loss_kg * @kcal_per_kg_fat / 7
    daily_kcal = ctx.tdee - daily_deficit_kcal

    losing? = ctx.weekly_loss_kg > 0
    protein_g_per_kg = ctx.protein_g_per_kg || if(losing?, do: 2.0, else: 1.8)
    daily_protein_g = round(ctx.weight_kg * protein_g_per_kg)
    fat_pct_of_kcal = ctx.fat_pct_of_kcal || 0.25
    daily_fat_g = round(daily_kcal * fat_pct_of_kcal / 9)
    daily_carbs_g = round((daily_kcal - daily_protein_g * 4 - daily_fat_g * 9) / 4)

    warnings = proposal_warnings(ctx, daily_kcal, daily_carbs_g)

    %{
      "bmr" => round(ctx.bmr),
      "tdee" => round(ctx.tdee),
      "weekly_loss_kg" => r(ctx.weekly_loss_kg, 2),
      "daily_deficit_kcal" => round(daily_deficit_kcal),
      "daily_kcal" => round(daily_kcal),
      "daily_protein_g" => daily_protein_g,
      "daily_carbs_g" => max(0, daily_carbs_g),
      "daily_fat_g" => daily_fat_g,
      "protein_g_per_kg" => protein_g_per_kg,
      "fat_pct_of_kcal" => fat_pct_of_kcal,
      "est_weeks_to_target" => ctx.est_weeks_to_target && r(ctx.est_weeks_to_target, 1),
      "warnings" => warnings
    }
  end

  defp proposal_warnings(ctx, daily_kcal, daily_carbs_g) do
    min_floor = if ctx.sex == "male", do: 1500, else: 1200

    []
    |> warn(
      daily_kcal < min_floor,
      "Proposed daily_kcal (#{round(daily_kcal)}) is below the typical safety floor of #{min_floor} for #{ctx.sex}. Consider a smaller deficit or higher activity level."
    )
    |> warn(
      abs(ctx.weekly_loss_kg) > ctx.weight_kg * 0.01,
      "Weekly target of #{r(ctx.weekly_loss_kg, 2)} kg exceeds 1% of bodyweight (~#{r(ctx.weight_kg * 0.01, 2)} kg). Aggressive deficits are hard to sustain and increase lean-mass loss."
    )
    |> warn(
      ctx[:inputs_used][:activity_level] in ["active", "very_active"],
      "activity_level '#{ctx[:inputs_used][:activity_level]}' already prices frequent training into the TDEE, and the day summary's workout eat-back credits each logged session AGAIN. If you rely on eat-back, compute the base goal from 'light' or 'moderate' to avoid double-counting."
    )
    |> warn(
      daily_carbs_g < 50,
      "Proposed daily_carbs_g (#{daily_carbs_g}) is very low; consider raising fat_pct_of_kcal, lowering protein_g_per_kg, or accepting a smaller deficit."
    )
    |> warn(
      daily_carbs_g < 0,
      "Macro split is mathematically inconsistent — protein + fat already exceed total kcal. Reduce protein_g_per_kg or fat_pct_of_kcal."
    )
    |> Enum.reverse()
  end

  defp warn(list, true, msg), do: [msg | list]
  defp warn(list, _false, _msg), do: list

  defp r(n, d) do
    f = :math.pow(10, d)
    round(n * f) / f
  end
end
