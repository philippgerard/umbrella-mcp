defmodule Mcp.Food.ActivityAdjustment do
  @moduledoc """
  Workout "eat-back" — the dynamic per-day allowance bonus layered on top of
  the static goal (ported from the earlier TypeScript server's `activity-adjustment.ts`,
  fed in-process by `Mcp.Health.daily_summary/1` instead of an HTTP call to
  a sibling service).

  The base goal is treated as already covering a lightly-active day, so only
  genuine TRAINING earns kcal back: strength / cardio_steady /
  cardio_intense / hiit. NEAT-ish kinds (walking, mobility, other) are
  deliberately excluded — the goal's activity multiplier already prices them
  in, and crediting them again would double-count.

      net_kcal  = max(0, training_kcal - 1.3 * training_minutes)
      eat_back  = round(net_kcal * 0.6)     # wearables skew high; keep 60%
      protein_g = 20/h strength + 15/h hiit + 10/h cardio_intense
      carbs_g   = (eat_back * 0.5) / 4      # glycogen replenishment
      fat_g     = 0                         # fat stays a daily floor

  A day with zero training kcal adjusts nothing (`source: "none"`) — kinds
  logged without an energy figure are treated as data absence, exactly like
  the TS version. Additions over the TS port: `eat_back` is capped
  (`FOOD_EATBACK_CAP_KCAL`, default 1200) so a duplicated import or a
  wearable spike cannot inflate the allowance — a capped day says
  `"capped" => true` instead of hiding it — and the response echoes its
  inputs (`training_kcal`, `training_minutes`, per-kind breakdown) so an
  agent can explain WHY the allowance moved. Excluded activity is echoed
  too (`non_training_kcal`, `non_training_kinds`) so a zero adjustment on
  an active day reads as the rule working, not a broken health link.
  """

  @training_kinds ~w(strength cardio_steady cardio_intense hiit)
  @resting_kcal_per_min 1.3
  @eat_back_fraction 0.6
  @protein_g_per_hour %{"strength" => 20, "hiit" => 15, "cardio_intense" => 10}
  @carb_kcal_ratio 0.5
  @kcal_per_gram_carb 4
  @default_cap_kcal 1200

  @zero %{"kcal" => 0, "protein_g" => 0, "carbs_g" => 0, "fat_g" => 0, "source" => "none"}

  @doc """
  Compute the adjustment from a health `by_kind` map
  (`%{kind => %{"minutes" => m, "active_kcal" => kcal}}`, the shape
  `Mcp.Health.daily_summary/1` returns under `["activity"]["by_kind"]`).
  """
  def compute(by_kind) when is_map(by_kind) do
    training = Map.take(by_kind, @training_kinds)
    non_training = Map.drop(by_kind, @training_kinds)

    kcal = training |> Map.values() |> Enum.map(&num(&1["active_kcal"])) |> Enum.sum()
    minutes = training |> Map.values() |> Enum.map(&num(&1["minutes"])) |> Enum.sum()

    if kcal <= 0 do
      with_non_training(@zero, non_training)
    else
      net = max(0.0, kcal - @resting_kcal_per_min * minutes)
      raw_eat_back = round(net * @eat_back_fraction)
      eat_back = min(raw_eat_back, cap_kcal())

      protein =
        @protein_g_per_hour
        |> Enum.map(fn {kind, g_per_hour} ->
          num(get_in(training, [kind, "minutes"])) / 60 * g_per_hour
        end)
        |> Enum.sum()
        |> round()

      %{
        "kcal" => eat_back,
        "protein_g" => protein,
        "carbs_g" => round(eat_back * @carb_kcal_ratio / @kcal_per_gram_carb),
        "fat_g" => 0,
        "source" => if(eat_back > 0 or protein > 0, do: "workouts", else: "none"),
        "training_kcal" => round(kcal),
        "training_minutes" => round(minutes),
        "by_kind" => training
      }
      |> then(fn adj ->
        if raw_eat_back > eat_back, do: Map.put(adj, "capped", true), else: adj
      end)
      |> with_non_training(non_training)
    end
  end

  # The why-nothing / why-not-more context: activity that happened but never
  # earns (mobility/walking/other). Without it a zero adjustment on an active
  # day reads as a broken health link and agents mis-explain it; absent when
  # no such activity exists.
  defp with_non_training(adj, non_training) do
    kcal =
      non_training |> Map.values() |> Enum.map(&num(&1["active_kcal"])) |> Enum.sum() |> round()

    if kcal > 0 do
      adj
      |> Map.put("non_training_kcal", kcal)
      |> Map.put("non_training_kinds", non_training |> Map.keys() |> Enum.sort())
    else
      adj
    end
  end

  defp num(n) when is_number(n), do: n
  defp num(_), do: 0

  defp cap_kcal do
    case Application.get_env(:mcp, :food_eatback_cap_kcal) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_cap_kcal
    end
  end
end
