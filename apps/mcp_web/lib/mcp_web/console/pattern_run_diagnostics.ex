defmodule McpWeb.Console.PatternRunDiagnostics do
  @moduledoc "Aggregate-only explanations of persisted pattern scan eligibility."
  use Phoenix.Component

  alias Mcp.Insights.Features

  @reasons %{
    "insufficient_full_pairs" =>
      {"Too few overlapping days",
       "Check source history for gaps and import older records where supported. For manually logged data, keep recording both measurements."},
    "insufficient_coverage" =>
      {"Too little overlapping coverage",
       "Check which days have both measurements; data in only one source cannot form a comparison."},
    "insufficient_training_pairs" =>
      {"Too little older history",
       "Check whether older source history can be imported. New observations alone may not fill the older discovery window."},
    "insufficient_holdout_pairs" =>
      {"Too little recent history",
       "Check recent source updates or continue recording both measurements for the confirmation window."},
    "insufficient_month_spread" =>
      {"History covers too few months",
       "Check for missing historical imports. Otherwise, observations must accumulate across more months."},
    "insufficient_half_balance" =>
      {"History is concentrated in one half of the window",
       "Review gaps in the older and newer halves; a dense recent history cannot replace missing older observations."},
    "factor_source_missing" =>
      {"Factor source identity is missing",
       "Review the source's imported history and provenance. Refresh after the source data is corrected."},
    "outcome_source_missing" =>
      {"Outcome source identity is missing",
       "Review the source's imported history and provenance. Refresh after the source data is corrected."},
    "factor_source_changed" =>
      {"Factor source changed",
       "The comparison needs consistent measurement provenance. Review provider continuity across the window."},
    "outcome_source_changed" =>
      {"Outcome source changed",
       "The comparison needs consistent measurement provenance. Review provider continuity across the window."},
    "binary_group_imbalance" =>
      {"Too few observations in one exposure group",
       "This analysis needs enough observations in both groups; additional records in only one group will not resolve it."},
    "factor_low_cardinality" =>
      {"Too little variation in the factor",
       "This measurement does not vary enough for this analysis; more identical records will not resolve it."},
    "outcome_low_cardinality" =>
      {"Too little variation in the outcome",
       "This measurement does not vary enough for this analysis; more identical records will not resolve it."},
    "invalid_pairs" =>
      {"Comparison data could not be evaluated",
       "Inspect the source data before running discovery again."}
  }
  @checks [
    {"n", "min_pairs", "Overlapping days"},
    {"coverage", "min_coverage", "Overlapping coverage"},
    {"training_n", "min_training_pairs", "Older discovery days"},
    {"holdout_n", "min_holdout_pairs", "Recent confirmation days"},
    {"covered_months", "min_covered_months", "Months with enough observations"},
    {"first_half_n", "min_half_pairs", "Days in the first half"},
    {"second_half_n", "min_half_pairs", "Days in the second half"}
  ]

  def eligibility_label(run) do
    readiness = map(run["readiness"])

    case {readiness["eligible_hypotheses"], readiness["declared_hypotheses"]} do
      {eligible, total} when is_integer(eligible) and is_integer(total) ->
        "#{eligible} of #{total} comparisons eligible"

      {eligible, _} when is_integer(eligible) ->
        "#{eligible} comparisons eligible · total not recorded"

      _ ->
        "Eligibility counts not recorded"
    end
  end

  def no_eligible?(run) when is_map(run),
    do: run["status"] == "completed" and map(run["readiness"])["status"] == "not_ready"

  def no_eligible?(_run), do: false

  attr :run, :map, required: true

  def summary(assigns) do
    blockers = funnel(assigns.run, "eligibility") |> Enum.reject(&(&1.reason == "eligible"))

    assigns =
      assigns
      |> assign(:blockers, Enum.take(blockers, 3))
      |> assign(:has_blockers, blockers != [])
      |> assign(:incomplete, assigns.run["status"] != "completed")
      |> assign(:skipped, skipped_sources(assigns.run))

    ~H"""
    <section
      :if={@has_blockers}
      id="patterns-readiness-summary"
      class="tc-pattern-diagnostics"
      aria-labelledby="patterns-readiness-title"
    >
      <h3 id="patterns-readiness-title">What blocked comparisons</h3>
      <p :if={@incomplete} id="patterns-readiness-incomplete" role="note">
        This scan was incomplete<span :if={@skipped != []}>: unavailable sources (<bdi>{Enum.join(@skipped, ", ")}</bdi>) were skipped</span>.
        These counts describe only the data that was available and do not establish missing history.
        Restore unavailable sources and refresh evidence before drawing conclusions or importing more history.
      </p>
      <ul id="patterns-readiness-blockers" class="tc-pattern-blockers">
        <li :for={blocker <- @blockers} data-reason={blocker.reason} data-count={blocker.count}>
          <strong>{blocker.count} · {reason_label(blocker.reason)}</strong>
          <span>{reason_guidance(blocker.reason)}</span>
        </li>
      </ul>
      <p class="tc-pattern-diagnostic-note">
        Most frequent first failed checks. Each comparison is counted once; further checks may also fail.
        Inspect the run for all recorded reasons.
      </p>
      <p id="patterns-readiness-next-step">
        <.link navigate="/data-sources" class="tc-btn-link">review source history »</.link>
        Refresh evidence after source history changes. Repeating the same scan does not fill gaps.
      </p>
    </section>
    """
  end

  attr :run, :map, required: true
  attr :page, :map, default: nil
  attr :error, :boolean, default: false
  attr :comparisons, :any, required: true

  def details(assigns) do
    assigns =
      assigns
      |> assign(:sources, List.wrap(assigns.run["source_aggregates"]))
      |> assign(:thresholds, map(map(assigns.run["readiness"])["thresholds"]))
      |> assign(:labels, Map.new(Features.definitions(), &{&1["id"], &1["label"]}))
      |> assign(:stages, [
        {"eligibility", "Eligibility"},
        {"training", "Discovery"},
        {"holdout", "Confirmation"}
      ])

    ~H"""
    <div class="tc-pattern-diagnostics">
      <h3>Measurement history by source</h3>
      <p class="tc-pattern-diagnostic-note">
        These are measurement-level aggregates associated with each source. Coverage uses the best-covered measurement;
        measurements that changed provider can contribute combined history. These counts do not measure overlapping days between two measurements.
      </p>
      <div
        class="tc-pattern-diagnostic-scroll"
        tabindex="0"
        role="region"
        aria-label="Source history table"
      >
        <table id="patterns-source-history" class="tc-pattern-diagnostic-table">
          <thead>
            <tr>
              <th scope="col">Source</th><th scope="col">Data availability</th><th scope="col">
                Days with data
              </th><th scope="col">Coverage</th><th scope="col">Latest measurement</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={source <- @sources}>
              <th scope="row"><bdi>{source["source_name"]}</bdi></th>
              <td>{source_state(source["state"])}</td>
              <td>{value(source["observed_days"])} / {value(source["expected_days"])}</td>
              <td>{percent(source["coverage"])}</td>
              <td>{source["last_observed_on"] || "Not recorded"}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@sources == []}>Source history was not recorded for this run.</p>

      <h3>Recorded check results</h3>
      <p class="tc-pattern-diagnostic-note">
        Eligibility counts show the first failed check, not every blocker. Discovery and confirmation include only comparisons that reached that stage.
      </p>
      <div id="patterns-run-funnel" class="tc-pattern-funnel">
        <section :for={{stage, label} <- @stages} aria-label={label}>
          <h4>{label}</h4>
          <p :if={funnel(@run, stage) == []}>{empty_stage_label(@run, stage)}</p>
          <ul>
            <li
              :for={item <- funnel(@run, stage)}
              data-stage={stage}
              data-reason={item.reason}
              data-count={item.count}
            >
              {item.count} · {reason_label(item.reason)}
            </li>
          </ul>
        </section>
      </div>

      <h3>Comparisons</h3>
      <p class="tc-pattern-diagnostic-note">
        Open a comparison to see its recorded counts and the minimums used for this run.
        Source consistency and variation are additional checks; counts alone do not establish eligibility.
      </p>
      <p :if={@thresholds == %{}} id="patterns-run-thresholds-missing">
        This run did not record its requirements. Current thresholds are not applied to historical results.
      </p>
      <p :if={@thresholds["min_pairs_per_month"]}>
        A covered month needs at least {@thresholds["min_pairs_per_month"]} overlapping observations.
      </p>
      <div :if={@error} id="patterns-run-diagnostics-error" role="alert">
        Comparison details could not be loaded. The saved run summary and patterns are unchanged.
        <button
          id="patterns-run-diagnostics-retry"
          type="button"
          class="tc-btn-link"
          phx-click="retry_run_diagnostics"
        >retry details</button>
      </div>
      <div id="patterns-run-comparisons" phx-update="stream">
        <details :for={{dom_id, row} <- @comparisons} id={dom_id} class="tc-pattern-comparison">
          <summary>
            <span><bdi>{feature_label(row["factor_key"], @labels)}</bdi>
            → <bdi>{feature_label(row["outcome_key"], @labels)}</bdi>
            <small> · {lag_label(row["lag_days"])}</small></span>
            <span>{reason_label(evaluation(row)["reason"] || row["decision"])}</span>
          </summary>
          <p :if={reason_guidance(evaluation(row)["reason"])}>
            {reason_guidance(evaluation(row)["reason"])}
          </p>
          <table class="tc-pattern-diagnostic-table">
            <thead>
              <tr>
                <th scope="col">Check</th><th scope="col">Observed</th><th scope="col">
                  Required minimum
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{metric, threshold, label} <- checks()} data-check={metric}>
                <th scope="row">{label}</th>
                <td>{metric_value(metrics(row)[metric], metric)}</td>
                <td>{metric_value(@thresholds[threshold], metric)}</td>
              </tr>
            </tbody>
          </table>
          <p class="tc-pattern-diagnostic-note">
            Factor sources: {sources_label(metrics(row)["factor_sources"])} · Outcome sources: {sources_label(
              metrics(row)["outcome_sources"]
            )}
          </p>
        </details>
      </div>
      <p :if={@page && @page["total"] == 0 && !@error} id="patterns-run-comparisons-empty">
        No comparison details were recorded for this run.
      </p>
      <nav :if={@page && !@error} class="tc-pattern-diagnostic-pages" aria-label="Comparison pages">
        <button
          id="patterns-run-previous"
          type="button"
          class="tc-btn"
          phx-click="previous_run_page"
          disabled={@page["offset"] == 0}
        >previous</button>
        <span id="patterns-run-page-count" role="status">{page_label(@page)}</span>
        <button
          id="patterns-run-next"
          type="button"
          class="tc-btn"
          phx-click="next_run_page"
          disabled={@page["offset"] + @page["limit"] >= @page["total"]}
        >next</button>
      </nav>
    </div>
    """
  end

  defp checks, do: @checks

  defp skipped_sources(run) do
    for %{"state" => "skipped", "source_name" => name} <- List.wrap(run["source_aggregates"]),
        do: name
  end

  defp empty_stage_label(run, stage) do
    if map_size(map(map(run["rejection_funnel"])[stage])) == 0,
      do: "No counts recorded.",
      else: "No comparisons reached this stage."
  end

  defp funnel(run, stage) do
    run["rejection_funnel"]
    |> map()
    |> Map.get(stage)
    |> map()
    |> Enum.filter(fn {_reason, count} -> is_integer(count) and count > 0 end)
    |> Enum.sort_by(fn {reason, count} -> {-count, reason} end)
    |> Enum.map(fn {reason, count} -> %{reason: reason, count: count} end)
  end

  defp reason_label(reason) when is_map_key(@reasons, reason), do: elem(@reasons[reason], 0)
  defp reason_label("eligible"), do: "Eligible for discovery"
  defp reason_label("training_passed"), do: "Discovery checks passed"
  defp reason_label("holdout_passed"), do: "Confirmation checks passed"
  defp reason_label("hit"), do: "Pattern observed"
  defp reason_label(reason), do: humanize(reason)

  defp reason_guidance(reason) do
    case @reasons[reason] do
      {_label, guidance} -> guidance
      nil -> nil
    end
  end

  defp evaluation(row) do
    evidence = map(row["evidence"])
    if is_map(evidence["evaluation"]), do: evidence["evaluation"], else: evidence
  end

  defp metrics(row) do
    evidence = map(row["evidence"])
    evaluation = evaluation(row)

    evidence
    |> Map.merge(evaluation)
    |> Map.merge(map(evidence["readiness"]))
    |> Map.merge(map(evaluation["readiness"]))
  end

  defp source_state("ready"), do: "Supplied data"
  defp source_state("no_history"), do: "No history"
  defp source_state(state), do: humanize(state)

  defp feature_label(key, labels), do: labels[key] || humanize(key)
  defp lag_label(0), do: "same day"
  defp lag_label(1), do: "next day"
  defp lag_label(days), do: "#{days} day lag"
  defp humanize(nil), do: "Not recorded"
  defp humanize(text), do: text |> to_string() |> String.replace("_", " ")
  defp value(number) when is_number(number), do: to_string(number)
  defp value(_), do: "Not recorded"
  defp percent(number) when is_number(number), do: "#{round(number * 100)}%"
  defp percent(_), do: "Not recorded"
  defp metric_value(number, "coverage"), do: percent(number)
  defp metric_value(number, _metric), do: value(number)
  defp map(value) when is_map(value), do: value
  defp map(_), do: %{}

  defp sources_label(sources) when is_list(sources) and sources != [],
    do: Enum.join(sources, ", ")

  defp sources_label(_), do: "Not recorded"

  defp page_label(%{"total" => 0}), do: "0 comparisons"

  defp page_label(page),
    do:
      "#{page["offset"] + 1}–#{min(page["offset"] + page["limit"], page["total"])} of #{page["total"]} comparisons"
end
