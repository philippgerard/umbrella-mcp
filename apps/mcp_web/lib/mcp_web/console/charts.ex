defmodule McpWeb.Console.Charts do
  @moduledoc """
  Pure geometry helpers for the Console's inline-SVG cost charts (§13.7).

  No DB and no JS: these take already-loaded `Mcp.Llm.Stats.monthly_by_context/0`
  rows and return numbers the LlmLive template maps straight onto SVG
  `<rect>` / `<circle>` elements. Kept pure so the fiddly bits (month-window
  rollover, bar scaling, donut arc offsets) are unit-tested without a database.
  """

  # Slice / bar colours — theme vars first, then muted literals for overflow.
  @palette [
    "var(--green)",
    "var(--blue)",
    "var(--amber-accent)",
    "var(--red)",
    "#6b8f3a",
    "#7a5ea8",
    "#2f8f8a",
    "#b07a2e"
  ]

  @month_abbr {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

  # Bar-chart SVG geometry (a fixed viewBox; the element scales to 100% width).
  @bar_w 720
  @bar_h 170
  @bar_top 18
  @bar_bottom 26

  @doc "The palette used for bars and donut slices (first colour is the primary accent)."
  def palette, do: @palette

  @doc """
  The `n` trailing `"YYYY-MM"` month labels ending at `ref` (a `Date`), oldest
  first. Uses integer month arithmetic, so year rollover is handled.
  """
  def month_window(%Date{year: y, month: m}, n) when is_integer(n) and n > 0 do
    last = y * 12 + (m - 1)

    for i <- (last - n + 1)..last do
      "#{div(i, 12)}-#{pad2(rem(i, 12) + 1)}"
    end
  end

  @doc "The 12 `\"YYYY-MM\"` labels of calendar `year` (integer or string), Jan→Dec."
  def year_months(year) do
    y = year |> to_string() |> String.slice(0, 4)
    for m <- 1..12, do: "#{y}-#{pad2(m)}"
  end

  @doc """
  Bars for the `n` months ending at `ref` (a `Date`), oldest→newest and
  zero-filled — the rolling-window form.
  """
  def monthly_bars(rows, %Date{} = ref, n), do: monthly_bars(rows, month_window(ref, n))

  @doc """
  Bars for an explicit, ordered list of `"YYYY-MM"` `labels` (e.g. a calendar
  year, or a rolling window), oldest→newest and zero-filled. `rows` are
  `monthly_by_context/0` maps; cost is summed across contexts per month. Each bar
  carries SVG-ready `x/y/w/h` (heights normalised to the busiest month in the
  window) plus its label and cost. `empty?` is true when nothing was spent.
  """
  def monthly_bars(rows, labels) when is_list(labels) and labels != [] do
    by_month = sum_by(rows, & &1.month)
    costs = Enum.map(labels, &Map.get(by_month, &1, 0.0))
    max = Enum.max([0.0 | costs])

    n = length(labels)
    plot = @bar_h - @bar_top - @bar_bottom
    slot = @bar_w / n
    bw = slot * 0.6

    bars =
      labels
      |> Enum.zip(costs)
      |> Enum.with_index()
      |> Enum.map(fn {{label, cost}, i} ->
        h = if max > 0.0, do: cost / max * plot, else: 0.0

        %{
          month: label,
          short: abbr(label),
          cost_usd: cost,
          x: r6(slot * i + (slot - bw) / 2),
          y: r6(@bar_top + (plot - h)),
          w: r6(bw),
          h: r6(h),
          cx: r6(slot * i + slot / 2)
        }
      end)

    %{
      bars: bars,
      max: max,
      total: Enum.sum(costs),
      w: @bar_w,
      h: @bar_h,
      baseline: @bar_top + plot,
      range: range(labels),
      empty?: max <= 0.0
    }
  end

  @doc """
  A donut of cost share per context. `rows` are `monthly_by_context/0` maps;
  cost is summed per context, zero/negative contexts dropped, biggest slice
  first (ties broken by context name for a stable colour). Pass `months` (a list
  of `"YYYY-MM"`) to restrict the donut to a time window — e.g. the same 12
  months as the bar chart, so their totals agree; omit it for all-time. The
  radius is chosen so the circumference is 100, which makes each
  `stroke-dasharray` a straight percentage; `offset` places slices head-to-tail
  starting at 12 o'clock. `empty?` is true when nothing was spent.
  """
  def context_donut(rows, months \\ nil) do
    by_ctx =
      rows
      |> in_window(months)
      |> sum_by(& &1.context)
      |> Enum.reject(fn {_ctx, cost} -> cost <= 0.0 end)
      |> Enum.sort_by(fn {ctx, cost} -> {-cost, ctx} end)

    total = by_ctx |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    {slices, _acc} =
      by_ctx
      |> Enum.with_index()
      |> Enum.map_reduce(0.0, fn {{ctx, cost}, i}, acc ->
        pct = if total > 0.0, do: cost / total * 100.0, else: 0.0

        slice = %{
          context: ctx,
          cost_usd: cost,
          pct: pct,
          dash: "#{r6(pct)} #{r6(100.0 - pct)}",
          offset: r6(25.0 - acc),
          colour: Enum.at(@palette, rem(i, length(@palette)))
        }

        {slice, acc + pct}
      end)

    %{slices: slices, total: total, empty?: total <= 0.0}
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp in_window(rows, nil), do: rows

  defp in_window(rows, months) do
    set = MapSet.new(months)
    Enum.filter(rows, &MapSet.member?(set, &1.month))
  end

  defp sum_by(rows, key_fun) do
    rows
    |> Enum.group_by(key_fun)
    |> Map.new(fn {k, rs} -> {k, Enum.reduce(rs, 0.0, &(num(&1.cost_usd) + &2))} end)
  end

  defp abbr(<<_y::binary-size(4), "-", mm::binary-size(2)>>) do
    case Integer.parse(mm) do
      {n, ""} when n in 1..12 -> elem(@month_abbr, n - 1)
      _ -> mm
    end
  end

  defp abbr(other), do: to_string(other)

  # `monthly_bars/2` only ever passes a non-empty window here.
  defp range([one]), do: one
  defp range(labels), do: "#{List.first(labels)} → #{List.last(labels)}"

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp num(n) when is_number(n), do: n * 1.0
  defp num(_), do: 0.0

  defp r6(f), do: Float.round(f * 1.0, 6)
end
