defmodule Mcp.Body do
  @moduledoc """
  Cross-context body metrics. Today: the canonical WEIGHT SERIES that unifies the
  umbrella's two weight stores —

    * health `body_composition` (device + manual body metrics; Withings scale etc.;
      richer — body fat / muscle / hydration), and
    * foodlog `weight_log` (quick manual weigh-ins from the food tracker).

  These live in SEPARATE adopted SQLite databases, so this unifies at READ time (the
  umbrella's principle: unify cross-source queries, keep source-specific writers) —
  no data is migrated or destructively deduped across the two files, and the merge
  is reversible. Points are deduped per `local_date` with the health store preferred
  (it is the canonical body-metrics store), and every point is tagged with its
  `origin` so the provenance is explicit. The per-source reads
  (`health.get_body_composition`, `foodlog.get_weight_history`) stay as-is.
  """

  @doc """
  The unified weight series, newest first. Opts (string keys): `from`/`to`
  (YYYY-MM-DD bounds), `limit` (default 90, max 366 — an inclusive leap-year
  window spans 366 days). Returns
  `%{"series" => [...], "count" => n, "note" => ...}`.
  """
  def weight_series(opts \\ %{}) do
    limit = clamp(opts["limit"], 90, 366)
    from = opts["from"]
    to = opts["to"]

    health_pts =
      Mcp.Health.get_body_composition(%{"from" => from, "to" => to, "limit" => 366})
      |> Enum.filter(&is_number(&1["weight_kg"]))
      |> Enum.map(
        &point(&1["local_date"], &1["weight_kg"], &1["body_fat_pct"], &1["source"], "health")
      )

    food_pts =
      Mcp.Food.weight_history(%{limit: 366, from: from, to: to})
      |> Enum.filter(&(is_number(&1["weight_kg"]) and in_range?(&1["local_date"], from, to)))
      |> Enum.map(
        &point(&1["local_date"], &1["weight_kg"], &1["body_fat_pct"], &1["source"], "foodlog")
      )

    series =
      (health_pts ++ food_pts)
      |> Enum.group_by(& &1["local_date"])
      |> Enum.map(fn {_date, pts} -> prefer_health(pts) end)
      |> Enum.sort_by(& &1["local_date"], :desc)
      |> Enum.take(limit)

    %{
      "series" => series,
      "count" => length(series),
      "note" =>
        "Unified weight series: health body_composition (device/manual, canonical) merged " <>
          "with foodlog manual weigh-ins, deduped per day with health preferred. `origin` " <>
          "shows which store each point came from. The two stores are not physically merged."
    }
  end

  defp point(local_date, weight_kg, body_fat_pct, source, origin) do
    %{
      "local_date" => local_date,
      "weight_kg" => weight_kg,
      "body_fat_pct" => body_fat_pct,
      "source" => source,
      "origin" => origin
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp prefer_health(pts), do: Enum.find(pts, &(&1["origin"] == "health")) || hd(pts)

  defp in_range?(_date, nil, nil), do: true
  defp in_range?(date, from, nil), do: date >= from
  defp in_range?(date, nil, to), do: date <= to
  defp in_range?(date, from, to), do: date >= from and date <= to

  defp clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_, default, _max), do: default
end
