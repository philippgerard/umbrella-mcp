defmodule Mcp.Insights.PatternDiscovery do
  @moduledoc """
  Orchestrates one persisted cross-domain pattern scan.

  Discovery is deterministic and local. Every completed attempt records its
  readiness, rejection funnel, feature coverage, and immutable evidence. Only
  an unfiltered, ready, source-complete canonical scan may update the projected
  candidate list; diagnostic, partial, failed, and non-ready runs are isolated.
  """

  alias Mcp.Insights.{DiscoveryV2, Features, PatternLedger, Patterns, Readiness}

  @default_window_days 365

  @doc "Run and persist one v2 discovery scan."
  def run(params \\ %{}, opts \\ [])

  def run(params, opts) when is_map(params) and is_list(opts) do
    started_at = System.system_time(:millisecond)
    started_mono = System.monotonic_time(:millisecond)

    with :ok <- validate_source_pin(params),
         {:ok, from, to} <- window(params),
         {:ok, matrix} <- build_features(from, to, params, opts) do
      persist_matrix(matrix, from, to, params, opts, started_at, started_mono)
    end
  end

  def run(_params, _opts), do: {:error, "params must be a map and opts must be a keyword list"}

  @doc "Validate and resolve the inclusive local-date scan window without reading sources."
  def validate_params(params) when is_map(params) do
    with :ok <- validate_source_pin(params),
         {:ok, from, to} <- window(params) do
      {:ok, %{"from" => Date.to_iso8601(from), "to" => Date.to_iso8601(to)}}
    end
  end

  def validate_params(_params), do: {:error, "params must be a map"}

  defp persist_matrix(matrix, from, to, params, opts, started_at, started_mono) do
    truncated = matrix |> value("truncated", []) |> List.wrap() |> Enum.map(&safe_source_name/1)
    skipped = matrix |> value("sources_skipped", []) |> List.wrap() |> sanitize_skipped()
    scan_kind = Keyword.get(opts, :scan_kind, inferred_scan_kind(params)) |> to_string()

    if truncated == [] do
      scan = scan(matrix, scan_kind, opts)
      readiness = scan["readiness"] || %{}
      source_complete? = skipped == []
      status = if source_complete?, do: "completed", else: "partial"

      authoritative? =
        scan_kind == "canonical" and default_scan?(params) and source_complete? and
          readiness["status"] == "ready"

      run_attrs =
        run_attrs(
          matrix,
          scan,
          from,
          to,
          opts,
          started_at,
          started_mono,
          status,
          scan_kind,
          authoritative?,
          skipped,
          truncated
        )

      candidates = Enum.map(scan["candidates"] || [], &persistable/1)
      evaluations = scan["evaluations"] || []

      with {:ok, persisted} <- Patterns.record_scan_results(run_attrs, candidates, evaluations) do
        transitioned = emit_lifecycle_events(persisted["candidates"])
        broadcast(persisted["run"]["id"])

        {:ok,
         %{
           "run" => persisted["run"],
           "patterns" => persisted["candidates"],
           "pattern_count" => length(candidates),
           "evidence_count" => length(persisted["evidence"]),
           "transition_count" => transitioned,
           "sources_skipped" => skipped,
           "authoritative" => authoritative?
         }}
      end
    else
      persist_truncated(
        matrix,
        from,
        to,
        opts,
        started_at,
        started_mono,
        scan_kind,
        skipped,
        truncated
      )
    end
  end

  defp persist_truncated(
         matrix,
         from,
         to,
         opts,
         started_at,
         started_mono,
         scan_kind,
         skipped,
         truncated
       ) do
    failed_scan = %{
      "algorithm_version" => "patterns-v2",
      "evidence_model_version" => 2,
      "readiness" => %{
        "status" => "not_ready",
        "day_count" => matrix |> value("days", []) |> List.wrap() |> length(),
        "window_from" => Date.to_iso8601(from),
        "window_to" => Date.to_iso8601(to)
      },
      "rejection_funnel" => %{},
      "feature_coverage" => %{},
      "warnings" => ["truncated_sources"],
      "candidates" => [],
      "evaluations" => []
    }

    attrs =
      run_attrs(
        matrix,
        failed_scan,
        from,
        to,
        opts,
        started_at,
        started_mono,
        "failed",
        scan_kind,
        false,
        skipped,
        truncated
      )

    case Patterns.record_scan_results(attrs, [], []) do
      {:ok, _recorded} -> {:error, "feature matrix was truncated; no evidence was projected"}
      {:error, message} -> {:error, message}
    end
  end

  defp scan(matrix, scan_kind, opts) do
    prior = if scan_kind == "canonical", do: PatternLedger.prior_evidence(), else: %{}
    scan_opts = if map_size(prior) > 0, do: [prior_evidence: prior], else: []

    scanner =
      Keyword.get(opts, :scanner) ||
        Application.get_env(:mcp, :insights_pattern_scanner) ||
        (&DiscoveryV2.scan/2)

    result =
      cond do
        is_function(scanner, 2) -> scanner.(matrix, scan_opts)
        is_function(scanner, 1) -> scanner.(matrix)
        true -> raise ArgumentError, "scanner must be an arity-1 or arity-2 function"
      end

    normalize_scan_result(result)
  end

  defp normalize_scan_result(%{} = result) do
    %{
      "algorithm_version" => value(result, "algorithm_version", "patterns-v2"),
      "evidence_model_version" => value(result, "evidence_model_version", 2),
      "candidates" => value(result, "candidates", []) |> List.wrap(),
      "evaluations" => value(result, "evaluations", []) |> List.wrap(),
      "readiness" => value(result, "readiness", %{}),
      "feature_coverage" => value(result, "feature_coverage", %{}),
      "rejection_funnel" => value(result, "rejection_funnel", %{}),
      "warnings" => value(result, "warnings", []) |> List.wrap()
    }
  end

  defp normalize_scan_result(result) when is_list(result) do
    %{
      "algorithm_version" => "patterns-v1",
      "evidence_model_version" => 1,
      "candidates" => result,
      "evaluations" => [],
      "readiness" => %{"status" => "legacy"},
      "feature_coverage" => %{},
      "rejection_funnel" => %{},
      "warnings" => ["legacy_scanner"]
    }
  end

  defp run_attrs(
         matrix,
         scan,
         from,
         to,
         opts,
         started_at,
         started_mono,
         status,
         scan_kind,
         authoritative?,
         skipped,
         truncated
       ) do
    %{
      "scan_started_at" => started_at,
      "scan_completed_at" => System.system_time(:millisecond),
      "window_from" => Date.to_iso8601(from),
      "window_to" => Date.to_iso8601(to),
      "status" => status,
      "scan_request_id" => Keyword.get(opts, :scan_request_id),
      "scan_kind" => scan_kind,
      "authoritative" => authoritative?,
      "algorithm_version" => scan["algorithm_version"],
      "evidence_model_version" => scan["evidence_model_version"],
      "feature_version" => value(matrix, "version", nil),
      "readiness" => scan["readiness"],
      "rejection_funnel" => scan["rejection_funnel"],
      "feature_coverage" => scan["feature_coverage"],
      "warnings" => scan["warnings"],
      "duration_ms" => max(System.monotonic_time(:millisecond) - started_mono, 0),
      "source_aggregates" => source_aggregates(matrix, scan["feature_coverage"]),
      "metadata" => %{
        "authoritative_scan" => authoritative?,
        "sources_skipped" => skipped,
        "truncated" => truncated
      }
    }
  end

  defp persistable(candidate) do
    source_key =
      candidate
      |> value("outcome_sources", [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.sort()
      |> Enum.join(",")
      |> blank_to_nil()

    %{
      "fingerprint" => value(candidate, "fingerprint", nil),
      "semantic_fingerprint" => value(candidate, "semantic_fingerprint", nil),
      "pattern_type" => pattern_type(candidate),
      "factor_key" => value(candidate, "factor", nil),
      "outcome_key" => value(candidate, "outcome", nil),
      "lag_days" => value(candidate, "lag_days", 0),
      "source_key" => source_key,
      "window_from" => value(candidate, "from", nil),
      "window_to" => value(candidate, "to", nil),
      "evidence_state" => value(candidate, "evidence_state", "tentative"),
      "evidence" => Map.drop(candidate, ["summary"]),
      "summary" =>
        %{
          "text" => value(candidate, "summary", nil),
          "direction" => value(candidate, "direction", nil),
          "n" => value(candidate, "n", nil),
          "coverage" => value(candidate, "coverage", nil),
          "lag_days" => value(candidate, "lag_days", 0),
          "spearman_r" => value(candidate, "spearman_r", nil),
          "adjusted_spearman_r" => value(candidate, "adjusted_spearman_r", nil),
          "familywise_p" => value(candidate, "familywise_p", nil)
        }
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()
    }
  end

  defp pattern_type(candidate) do
    if is_map(value(candidate, "groups", nil)),
      do: "binary_exposure",
      else: "lagged_association"
  end

  defp source_aggregates(matrix, feature_coverage) do
    expected_days = matrix |> value("days", []) |> List.wrap() |> length()

    ready_rows =
      feature_coverage
      |> Enum.flat_map(fn {feature, coverage} ->
        Enum.map(List.wrap(value(coverage, "sources", [])), fn source ->
          {safe_source_name(source), to_string(feature), coverage}
        end)
      end)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {source, entries} ->
        features =
          Map.new(entries, fn {_source, feature, coverage} ->
            {feature,
             %{
               "observed_days" => value(coverage, "observed_days", 0),
               "coverage" => value(coverage, "coverage_ratio", 0.0),
               "last_observed_on" => value(coverage, "latest_observed_date", nil)
             }}
          end)

        %{
          "source_name" => source,
          "state" => "ready",
          "observed_days" =>
            features |> Map.values() |> Enum.map(& &1["observed_days"]) |> Enum.max(fn -> 0 end),
          "expected_days" => expected_days,
          "coverage" =>
            features |> Map.values() |> Enum.map(& &1["coverage"]) |> Enum.max(fn -> 0.0 end),
          "last_observed_on" =>
            features
            |> Map.values()
            |> Enum.map(& &1["last_observed_on"])
            |> Enum.reject(&is_nil/1)
            |> Enum.max(fn -> nil end),
          "details" => %{
            "aggregation" => "max_feature_coverage",
            "features" => features
          }
        }
      end)

    no_history_rows = no_history_rows(matrix, feature_coverage, expected_days)

    skipped_rows =
      matrix
      |> value("sources_skipped", [])
      |> List.wrap()
      |> Enum.map(fn skipped ->
        %{
          "source_name" => safe_source_name(value(skipped, "source", "unknown")),
          "state" => "skipped",
          "reason_code" => safe_reason_code(value(skipped, "reason", "unavailable"))
        }
      end)

    truncated_rows =
      matrix
      |> value("truncated", [])
      |> List.wrap()
      |> Enum.map(fn source ->
        %{"source_name" => safe_source_name(source), "state" => "truncated"}
      end)

    (ready_rows ++ no_history_rows ++ skipped_rows ++ truncated_rows)
    |> Enum.reduce(%{}, fn row, acc ->
      Map.update(acc, row["source_name"], row, fn existing ->
        if source_state_rank(row["state"]) > source_state_rank(existing["state"]),
          do: row,
          else: existing
      end)
    end)
    |> Map.values()
    |> Enum.sort_by(& &1["source_name"])
    |> Enum.take(100)
  end

  defp no_history_rows(matrix, feature_coverage, expected_days) do
    unavailable = unavailable_source_reads(matrix)

    matrix
    |> value("definitions", [])
    |> definition_ids()
    |> Enum.reduce(%{}, fn feature, acc ->
      case expected_source(feature) do
        nil -> acc
        source -> Map.update(acc, source, [feature], &[feature | &1])
      end
    end)
    |> Enum.flat_map(fn {{read_name, source_name}, features} ->
      features = Enum.sort(features)

      details =
        Map.new(features, fn feature ->
          coverage = value(feature_coverage, feature, %{})

          {feature,
           %{
             "observed_days" => value(coverage, "observed_days", 0),
             "coverage" => value(coverage, "coverage_ratio", 0.0) || 0.0,
             "last_observed_on" => value(coverage, "latest_observed_date", nil)
           }}
        end)

      observed_days =
        details
        |> Map.values()
        |> Enum.map(& &1["observed_days"])
        |> Enum.max(fn -> 0 end)

      if observed_days == 0 and not MapSet.member?(unavailable, read_name) do
        [
          %{
            "source_name" => source_name,
            "state" => "no_history",
            "observed_days" => 0,
            "expected_days" => expected_days,
            "coverage" => 0.0,
            "last_observed_on" => nil,
            "details" => %{
              "aggregation" => "no_observations",
              "features" => details
            }
          }
        ]
      else
        []
      end
    end)
  end

  defp definition_ids(definitions) when is_map(definitions) do
    definitions
    |> Enum.map(fn {fallback, definition} ->
      definition |> value("id", fallback) |> to_string()
    end)
  end

  defp definition_ids(definitions) when is_list(definitions) do
    definitions
    |> Enum.map(&value(&1, "id", nil))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
  end

  defp definition_ids(_definitions), do: []

  defp expected_source("health.active_kcal"),
    do: {"activity", "health.activity_events"}

  defp expected_source("body.weight_kg"), do: {"body", "body.weight_series"}
  defp expected_source("food." <> _rest), do: {"food", "food.daily_totals"}

  defp expected_source("biometric." <> _rest),
    do: {"biometrics", "health.biometric_daily"}

  defp expected_source("mood." <> _rest), do: {"mood", "mood.daily_features"}

  defp expected_source("symptom." <> _rest),
    do: {"symptoms", "health.symptom_observations"}

  defp expected_source("music." <> _rest), do: {"music", "music.daily_summaries"}

  defp expected_source("weather." <> _rest),
    do: {"environment", "environment.environment_days"}

  defp expected_source("location." <> _rest),
    do: {"environment", "environment.environment_days"}

  defp expected_source(_feature), do: nil

  defp unavailable_source_reads(matrix) do
    skipped =
      matrix
      |> value("sources_skipped", [])
      |> List.wrap()
      |> Enum.map(&value(&1, "source", "unknown"))

    truncated = matrix |> value("truncated", []) |> List.wrap()

    (skipped ++ truncated)
    |> Enum.map(&(to_string(&1) |> String.downcase()))
    |> MapSet.new()
  end

  defp source_state_rank("truncated"), do: 3
  defp source_state_rank("skipped"), do: 2
  defp source_state_rank("failed"), do: 2
  defp source_state_rank(_state), do: 1

  defp sanitize_skipped(rows) do
    Enum.map(rows, fn row ->
      %{
        "source" => safe_source_name(value(row, "source", "unknown")),
        "reason" => safe_reason_code(value(row, "reason", "error"))
      }
    end)
  end

  defp safe_reason_code(reason) do
    normalized = reason |> to_string() |> String.downcase()

    cond do
      String.contains?(normalized, "timeout") -> "timeout"
      String.contains?(normalized, "disabled") -> "unavailable"
      String.contains?(normalized, "offline") -> "unavailable"
      String.contains?(normalized, "unavailable") -> "unavailable"
      String.contains?(normalized, "not configured") -> "unavailable"
      true -> "error"
    end
  end

  defp safe_source_name(source) do
    source = to_string(source)

    if Readiness.valid_source?(source), do: source, else: "unknown"
  end

  defp emit_lifecycle_events(candidates) do
    Enum.count(candidates, fn candidate ->
      case lifecycle_event(candidate) do
        nil ->
          false

        {event, from, to} ->
          evidence = candidate["current_evidence"] || %{}

          Mcp.Triggers.emit("insights.pattern.changed", %{
            "id" => candidate["id"],
            "fingerprint" => candidate["fingerprint"],
            "factor" => candidate["factor_key"],
            "outcome" => candidate["outcome_key"],
            "lag_days" => candidate["lag_days"],
            "lifecycle_event" => event,
            "previous_state" => from || "none",
            "evidence_state" => to,
            "direction" => evidence["direction"],
            "n" => evidence["n"],
            "effect" => evidence["adjusted_spearman_r"] || evidence["spearman_r"]
          })

          true
      end
    end)
  end

  defp lifecycle_event(%{"owner_preference" => "dismissed"}), do: nil

  defp lifecycle_event(candidate) do
    preference = candidate["owner_preference"]

    case List.last(candidate["history"] || []) do
      %{"event" => "first_seen", "evidence_state" => state}
      when preference == "new" and state in ["recurring", "robust"] ->
        {"first_confirmed", nil, state}

      %{
        "event" => "changed",
        "from_evidence_state" => from,
        "to_evidence_state" => to
      }
      when preference == "new" and from == "tentative" and to in ["recurring", "robust"] ->
        {"first_confirmed", from, to}

      %{
        "event" => "changed",
        "from_evidence_state" => from,
        "to_evidence_state" => to
      }
      when preference == "following" and from != to ->
        event =
          cond do
            from == "weakened" -> "recovered"
            evidence_rank(to) > evidence_rank(from) -> "strengthened"
            true -> "requalified"
          end

        {event, from, to}

      %{
        "event" => "legacy_requalified",
        "from_evidence_state" => from,
        "to_evidence_state" => to
      }
      when preference == "following" ->
        {"legacy_requalified", from, to}

      %{"event" => "weakened_comparable_misses", "from_evidence_state" => from}
      when preference == "following" ->
        {"weakened", from, "weakened"}

      %{"event" => "pending_contradiction"}
      when preference == "following" ->
        {"contradiction_pending", candidate["evidence_state"], candidate["evidence_state"]}

      %{
        "event" => "direction_flipped",
        "from_evidence_state" => from,
        "to_evidence_state" => to
      }
      when preference == "following" ->
        {"direction_flipped", from, to}

      %{"event" => "source_changed"}
      when preference == "following" ->
        {"source_changed", candidate["evidence_state"], candidate["evidence_state"]}

      _other ->
        nil
    end
  end

  defp evidence_rank("robust"), do: 4
  defp evidence_rank("recurring"), do: 3
  defp evidence_rank("tentative"), do: 2
  defp evidence_rank("weakened"), do: 1
  defp evidence_rank(_state), do: 0

  defp build_features(from, to, params, opts) do
    source = value(params, "source", nil) |> blank_to_nil()
    feature_opts = if source, do: [source: source], else: []

    feature_source =
      Keyword.get(opts, :feature_source) ||
        Application.get_env(:mcp, :insights_feature_source) ||
        (&Features.daily_matrix/3)

    feature_source.(from, to, feature_opts)
  rescue
    _error -> {:error, "feature discovery failed"}
  catch
    :exit, _reason -> {:error, "feature discovery exited"}
  end

  defp window(params) do
    default_to = Date.add(Mcp.Timeline.today_local(), -1)

    with {:ok, to} <- parse_date(value(params, "to", nil), default_to, "to"),
         default_from = Date.add(to, -(@default_window_days - 1)),
         {:ok, from} <- parse_date(value(params, "from", nil), default_from, "from"),
         :ok <- validate_window(from, to) do
      {:ok, from, to}
    end
  end

  defp default_scan?(params) do
    Enum.all?(~w(from to source), fn key ->
      params |> value(key, nil) |> blank_to_nil() |> is_nil()
    end)
  end

  defp inferred_scan_kind(params),
    do: if(default_scan?(params), do: "canonical", else: "diagnostic")

  defp parse_date(nil, default, _field), do: {:ok, default}
  defp parse_date(%Date{} = date, _default, _field), do: {:ok, date}

  defp parse_date(value, _default, field) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, "#{field} must be YYYY-MM-DD"}
    end
  end

  defp parse_date(_value, _default, field), do: {:error, "#{field} must be YYYY-MM-DD"}

  defp validate_window(from, to) do
    cond do
      Date.compare(from, to) == :gt -> {:error, "from must be <= to"}
      Date.diff(to, from) + 1 > 366 -> {:error, "window too large: max 366 days"}
      true -> :ok
    end
  end

  defp validate_source_pin(params) do
    case value(params, "source", nil) |> blank_to_nil() do
      nil ->
        :ok

      source when is_binary(source) ->
        if Mcp.Health.valid_biometric_source?(source),
          do: :ok,
          else:
            {:error,
             "source must be a 1..80-byte lower-case slug starting with a letter or digit"}

      _other ->
        {:error, "source must be a 1..80-byte lower-case slug starting with a letter or digit"}
    end
  end

  defp broadcast(run_id) do
    Phoenix.PubSub.broadcast(Mcp.PubSub, "insights:patterns", {:patterns_updated, run_id})
  rescue
    _error -> :ok
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp value(map, key, default) when is_map(map) do
    Map.get(map, key, Map.get(map, existing_atom(key), default))
  end

  defp value(_map, _key, default), do: default

  defp existing_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :__missing_key__
  end
end
