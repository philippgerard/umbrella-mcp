defmodule Mcp.BodyTest do
  @moduledoc """
  The canonical weight series merges the two adopted stores (health
  body_composition ⊕ foodlog weigh-ins) at READ time: deduped per local_date with
  health preferred, each point tagged with origin. No physical migration.
  """
  use ExUnit.Case, async: false

  alias Mcp.Body
  alias Mcp.Repos.Health, as: HealthRepo
  alias Mcp.Repos.Food, as: FoodRepo

  setup do
    h = Ecto.Adapters.SQL.Sandbox.start_owner!(HealthRepo, shared: true)
    f = Ecto.Adapters.SQL.Sandbox.start_owner!(FoodRepo, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(h)
      Ecto.Adapters.SQL.Sandbox.stop_owner(f)
    end)

    :ok
  end

  defp seed_health(local_date, weight_kg, source) do
    Mcp.Health.upsert_body_composition(
      %{
        "source" => source,
        "source_event_id" => "evt-#{local_date}",
        "measured_at" => Mcp.Food.now_ms(),
        "local_date" => local_date,
        "weight_kg" => weight_kg
      },
      provider_compatibility: true
    )
  end

  defp by_date(series), do: Map.new(series, &{&1["local_date"], &1})

  test "merges both stores, dedupes per day preferring health, tags origin" do
    today = Mcp.Food.now_ms()
    {:ok, %{"local_date" => d_today}} = Mcp.Food.log_weight(70.0, %{logged_at: today})

    {:ok, %{"local_date" => d_prev}} =
      Mcp.Food.log_weight(71.0, %{logged_at: today - 2 * 86_400_000})

    # health overlaps d_today (should win the dedup) and owns a distinct old date.
    seed_health(d_today, 99.0, "withings")
    seed_health("2000-01-01", 80.0, "withings")

    %{"series" => series, "count" => count, "note" => note} = Body.weight_series(%{})
    idx = by_date(series)

    assert count == 3
    assert Map.keys(idx) |> Enum.sort() == Enum.sort([d_today, d_prev, "2000-01-01"])

    # health preferred on the overlapping day (99.0, not the foodlog 70.0)
    assert idx[d_today]["origin"] == "health"
    assert idx[d_today]["weight_kg"] == 99.0

    assert idx[d_prev]["origin"] == "foodlog"
    assert idx[d_prev]["weight_kg"] == 71.0
    assert idx["2000-01-01"]["origin"] == "health"

    # newest-first
    assert hd(series)["local_date"] == Enum.max([d_today, d_prev, "2000-01-01"])
    assert note =~ "deduped"
  end

  test "respects from/to bounds and limit" do
    today = Mcp.Food.now_ms()
    {:ok, %{"local_date" => d_today}} = Mcp.Food.log_weight(70.0, %{logged_at: today})

    {:ok, %{"local_date" => _d_prev}} =
      Mcp.Food.log_weight(71.0, %{logged_at: today - 5 * 86_400_000})

    seed_health("2000-01-01", 80.0, "withings")

    # upper-bound excludes today; the 2000 point and the 5-day-ago point remain
    %{"series" => bounded} = Body.weight_series(%{"to" => "2000-06-01"})
    assert Enum.all?(bounded, &(&1["local_date"] <= "2000-06-01"))
    refute Enum.any?(bounded, &(&1["local_date"] == d_today))

    %{"count" => capped} = Body.weight_series(%{"limit" => 1})
    assert capped == 1
  end

  test "foodlog weigh-ins are range-filtered at the query, not truncated by the newest-N cap" do
    today = Mcp.Food.now_ms()
    {:ok, %{"local_date" => d_new}} = Mcp.Food.log_weight(70.0, %{logged_at: today})

    {:ok, %{"local_date" => d_old}} =
      Mcp.Food.log_weight(71.0, %{logged_at: today - 10 * 86_400_000})

    # limit:1 alone would keep only the newest row; an explicit window bounded to
    # the OLD date must still return the old row — proving SQL-level date filtering
    # happens BEFORE the limit (the bug was post-limit Elixir filtering).
    rows = Mcp.Food.weight_history(%{limit: 1, from: d_old, to: d_old})
    assert Enum.map(rows, & &1["local_date"]) == [d_old]
    refute Enum.any?(rows, &(&1["local_date"] == d_new))
  end
end
