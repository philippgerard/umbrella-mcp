defmodule Mcp.Health.Resolver do
  @moduledoc """
  Provenance-bearing reads over projected Health evidence.

  The resolver never applies a global provider ranking and never fuzzy-merges
  records. A result is selected only when the requested policy leaves exactly
  one candidate; otherwise the conflict and all candidates remain visible.
  """

  alias Mcp.Health.{CanonicalHash, MetricCatalog, Projection, ReadFilters}
  alias Mcp.Health.AppleHealth.OriginMap

  @query_limits %{
    projection_candidates: 1_000,
    projection_inputs: 50_000,
    assessment_candidates: 200,
    sessions: 500,
    session_segments: 5_000,
    projection_provenance_groups: 2_000
  }
  @series_filters ~w(connector source_ref producer device_ref method time_semantics)
  @day_filters ~w(connector source_ref producer device_ref time_semantics)
  @session_filters ~w(connector source_ref producer device_ref time_semantics)

  def list_metrics do
    MetricCatalog.metrics()
    |> Enum.map(fn {id, spec} ->
      %{
        "id" => id,
        "unit" => spec.unit,
        "value_kind" => spec.value_kind,
        "methods" => spec.methods,
        "time_semantics" => spec.time_semantics
      }
    end)
    |> Enum.sort_by(& &1["id"])
  end

  def list_assessments do
    MetricCatalog.assessments()
    |> Enum.map(fn {id, spec} ->
      %{
        "id" => id,
        "producer" => spec.producer,
        "unit" => spec.unit,
        "value_kind" => spec.value_kind,
        "states" => spec.states,
        "time_semantics" => spec.time_semantics
      }
    end)
    |> Enum.sort_by(& &1["id"])
  end

  def series(metric_id, from, to, opts \\ %{}) do
    with {:ok, prefer_direct, opts} <- extract_origin_policy(opts),
         {:ok, spec} <- MetricCatalog.fetch_metric(metric_id),
         {:ok, opts} <- validate_filters(opts, @series_filters, spec),
         {:ok, dates} <- date_range(from, to) do
      in_read_snapshot(fn ->
        with {:ok, rows} <- projection_rows(metric_id, from, to, opts) do
          by_date = Enum.group_by(rows, & &1["local_date"])

          {:ok,
           %{
             "metric_id" => metric_id,
             "from" => from,
             "to" => to,
             "projector_version" => Projection.projector_version(),
             "days" => Enum.map(dates, &resolve_day(&1, Map.get(by_date, &1, []), prefer_direct))
           }}
        end
      end)
    else
      :error -> {:error, "unknown_metric"}
      {:error, reason} -> {:error, reason}
    end
  end

  def day(local_date, opts \\ %{})

  def day(local_date, opts) when is_binary(local_date) do
    with {:ok, prefer_direct, opts} <- extract_origin_policy(opts),
         :ok <- validate_local_date(local_date),
         {:ok, opts} <- validate_filters(opts, @day_filters) do
      in_read_snapshot(fn -> resolved_day_in_snapshot(local_date, opts, prefer_direct) end)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def day(_, _), do: {:error, "invalid_local_date"}

  def sessions(from, to, opts \\ %{}) do
    with {:ok, opts} <- validate_filters(opts, @session_filters, :sessions),
         {:ok, _dates} <- date_range(from, to) do
      in_read_snapshot(fn ->
        with {:ok, sessions} <- sessions_for_range(from, to, opts) do
          {:ok, %{"from" => from, "to" => to, "sessions" => sessions}}
        end
      end)
    end
  end

  defp resolved_day_in_snapshot(local_date, opts, prefer_direct) do
    with {:ok, projection_rows} <- projection_rows(nil, local_date, local_date, opts),
         {:ok, assessment_rows} <- assessment_rows(local_date, opts),
         {:ok, sessions} <- sessions_for_range(local_date, local_date, opts) do
      metrics =
        MetricCatalog.metrics()
        |> Map.keys()
        |> Enum.sort()
        |> Map.new(fn metric_id ->
          candidates = Enum.filter(projection_rows, &(&1["metric_id"] == metric_id))
          {metric_id, resolve_candidates(candidates, prefer_direct)}
        end)

      assessments =
        MetricCatalog.assessments()
        |> Map.keys()
        |> Enum.sort()
        |> Map.new(fn assessment_id ->
          candidates = Enum.filter(assessment_rows, &(&1["assessment_id"] == assessment_id))
          {assessment_id, resolve_candidates(candidates, prefer_direct)}
        end)

      {:ok,
       %{
         "date" => local_date,
         "metrics" => metrics,
         "assessments" => assessments,
         "sessions" => sessions
       }}
    end
  end

  defp projection_rows(metric_id, from, to, opts) do
    {policy_sql, policy_params} = policy_filter(opts, "s", "p", "p", true)
    metric_sql = if metric_id, do: " AND p.metric_id = ?", else: ""
    metric_params = if metric_id, do: [metric_id], else: []

    limit = query_limit(:projection_candidates)

    rows =
      query_maps(
        """
        SELECT p.id, p.metric_id, p.local_date, p.value, p.unit, p.method, p.time_semantics,
               p.completeness, p.projector_version, p.input_hash, p.computed_at,
               p.resolution_state, p.lineage_conflict_group_count,
               s.source_ref, s.connector, p.producer, p.device_id,
               (SELECT COUNT(*) FROM health_daily_projection_inputs i WHERE i.projection_id = p.id)
                 AS input_count
        FROM health_daily_projections p
        JOIN health_source_instances s ON s.id = p.source_instance_id
        WHERE p.local_date BETWEEN ? AND ?
          AND p.projector_version = ?#{metric_sql}#{policy_sql}
        ORDER BY p.local_date, p.metric_id, s.connector, p.producer, p.device_id, p.method
        LIMIT ?
        """,
        [from, to, Projection.projector_version()] ++
          metric_params ++ policy_params ++ [limit + 1]
      )

    with :ok <- within_limit(rows, limit, :projection_candidates),
         :ok <- projection_inputs_within_limit(rows),
         {:ok, provenance} <- projection_provenance(rows) do
      {:ok,
       rows
       |> Enum.map(&shape_projection(&1, Map.get(provenance, &1["id"], empty_provenance())))
       |> filter_device_ref(opts)}
    end
  end

  defp assessment_rows(local_date, opts) do
    {policy_sql, policy_params} = policy_filter(opts, "si", "so", "a", false)

    limit = query_limit(:assessment_candidates)

    rows =
      query_maps(
        """
        SELECT a.assessment_id, a.state, a.value, a.unit, a.local_date, a.time_semantics,
               a.completeness, si.connector, so.producer, so.device_id,
               si.source_ref, so.mapping_version, so.revision,
               (SELECT group_concat(DISTINCT b.transport_kind)
                  FROM health_ingest_batch_objects AS bo
                       INDEXED BY idx_health_ingest_batch_objects_source_batch
                  JOIN health_ingest_batches b ON b.id = bo.batch_id
                 WHERE bo.source_object_id = so.id AND b.status = 'projected') AS transport_kinds
        FROM health_provider_assessments a
        JOIN health_source_objects so ON so.id = a.source_object_id
        JOIN health_source_instances si ON si.id = so.source_instance_id
        WHERE so.is_current = 1 AND so.projection_state = 'projected'
          AND a.local_date = ?#{policy_sql}
        ORDER BY a.assessment_id, si.connector, so.producer, so.device_id
        LIMIT ?
        """,
        [local_date] ++ policy_params ++ [limit + 1]
      )

    with :ok <- within_limit(rows, limit, :assessment_candidates) do
      {:ok,
       rows
       |> Enum.map(fn row ->
         %{
           "assessment_id" => row["assessment_id"],
           "state" => row["state"],
           "value" => row["value"],
           "unit" => row["unit"],
           "local_date" => row["local_date"],
           "time_semantics" => row["time_semantics"],
           "completeness" => row["completeness"],
           "source" => source(row),
           "mapping_version" => row["mapping_version"],
           "revision" => row["revision"]
         }
       end)
       |> filter_device_ref(opts)}
    end
  end

  defp sessions_for_range(from, to, opts) do
    {policy_sql, policy_params} = policy_filter(opts, "si", "so", "hs", false)
    session_limit = query_limit(:sessions)

    rows =
      query_maps(
        """
        SELECT hs.id, hs.session_key, hs.session_kind, hs.canonical_type, hs.provider_type,
               hs.started_at, hs.ended_at, hs.local_date, hs.time_semantics, hs.completeness,
               so.id AS source_object_id, so.resource_kind, so.revision, so.mapping_version,
               so.external_id, so.producer, so.device_id, so.lineage_key,
               si.source_ref, si.connector,
               (SELECT group_concat(DISTINCT b.transport_kind)
                  FROM health_ingest_batch_objects AS bo
                       INDEXED BY idx_health_ingest_batch_objects_source_batch
                  JOIN health_ingest_batches b ON b.id = bo.batch_id
                 WHERE bo.source_object_id = so.id AND b.status = 'projected') AS transport_kinds
        FROM health_sessions hs
        JOIN health_source_objects so ON so.id = hs.source_object_id
        JOIN health_source_instances si ON si.id = so.source_instance_id
        WHERE so.is_current = 1 AND so.projection_state = 'projected'
          AND hs.local_date BETWEEN ? AND ?#{policy_sql}
        ORDER BY hs.started_at, si.connector, so.producer
        LIMIT ?
        """,
        [from, to] ++ policy_params ++ [session_limit + 1]
      )

    with :ok <- within_limit(rows, session_limit, :sessions),
         {:ok, segments_by_session} <- session_segments(from, to, opts, policy_sql, policy_params) do
      lineage_counts =
        rows
        |> Enum.reject(&is_nil(&1["lineage_key"]))
        |> Enum.group_by(&lineage_identity/1, & &1["source_object_id"])
        |> Map.new(fn {identity, source_object_ids} ->
          {identity, source_object_ids |> MapSet.new() |> MapSet.size()}
        end)

      {:ok,
       rows
       |> Enum.map(fn row ->
         lineage_group =
           if row["lineage_key"] do
             CanonicalHash.sha256(lineage_identity(row))
           end

         %{
           "session_key" => row["session_key"],
           "session_kind" => row["session_kind"],
           "canonical_type" => row["canonical_type"],
           "provider_type" => row["provider_type"],
           "started_at" => row["started_at"],
           "ended_at" => row["ended_at"],
           "local_date" => row["local_date"],
           "time_semantics" => row["time_semantics"],
           "completeness" => row["completeness"],
           "source" => source(row),
           "evidence_ref" =>
             CanonicalHash.sha256([
               "health_evidence",
               row["source_ref"],
               row["resource_kind"],
               row["external_id"]
             ]),
           "resource_kind" => row["resource_kind"],
           "revision" => row["revision"],
           "mapping_version" => row["mapping_version"],
           "lineage_group" => lineage_group,
           "lineage_status" =>
             if(lineage_group && Map.get(lineage_counts, lineage_identity(row), 0) > 1,
               do: "same_origin_claim",
               else: "independent"
             ),
           "segments" => Map.get(segments_by_session, row["id"], [])
         }
       end)
       |> filter_device_ref(opts)}
    end
  end

  defp session_segments(from, to, _opts, policy_sql, policy_params) do
    limit = query_limit(:session_segments)

    rows =
      query_maps(
        """
        SELECT ss.session_id, ss.segment_key, ss.segment_kind, ss.canonical_label,
               ss.provider_label, ss.started_at, ss.ended_at
        FROM health_session_segments ss
        JOIN health_sessions hs ON hs.id = ss.session_id
        JOIN health_source_objects so ON so.id = hs.source_object_id
        JOIN health_source_instances si ON si.id = so.source_instance_id
        WHERE so.is_current = 1 AND so.projection_state = 'projected'
          AND hs.local_date BETWEEN ? AND ?#{policy_sql}
        ORDER BY hs.started_at, hs.id, ss.started_at, ss.id
        LIMIT ?
        """,
        [from, to] ++ policy_params ++ [limit + 1]
      )

    with :ok <- within_limit(rows, limit, :session_segments) do
      {:ok, Enum.group_by(rows, & &1["session_id"], &Map.delete(&1, "session_id"))}
    end
  end

  defp resolve_day(date, candidates, prefer_direct) do
    Map.put(resolve_candidates(candidates, prefer_direct), "date", date)
  end

  defp resolve_candidates([], _prefer_direct),
    do: %{"status" => "missing", "candidates" => []}

  defp resolve_candidates(
         [%{"resolution_state" => "lineage_conflict"} = candidate],
         _prefer_direct
       ) do
    %{
      "status" => "conflict",
      "conflict_reason" => "same_origin_claim",
      "candidates" => [candidate]
    }
  end

  defp resolve_candidates([candidate], _prefer_direct) do
    %{"status" => "selected", "selected" => candidate, "candidates" => [candidate]}
  end

  defp resolve_candidates(candidates, prefer_direct) do
    case split_mirrors(candidates) do
      {[], _direct} ->
        conflict(candidates)

      {mirrors, [only_direct]} when prefer_direct ->
        %{
          "status" => "selected",
          "selected" => only_direct,
          "candidates" => [only_direct],
          "suppressed_candidates" => Enum.map(mirrors, &suppressed/1)
        }

      {mirrors, direct} when prefer_direct and direct != [] ->
        conflict(direct)
        |> Map.put("suppressed_candidates", Enum.map(mirrors, &suppressed/1))

      {_mirrors, _direct} ->
        Map.put(conflict(candidates), "conflict_reason", "mirrored_origin")
    end
  end

  defp conflict(candidates) do
    reason =
      if Enum.any?(candidates, &(&1["resolution_state"] == "lineage_conflict")) or
           repeated_lineage_group?(candidates),
         do: "same_origin_claim",
         else: "multiple_candidates"

    %{"status" => "conflict", "conflict_reason" => reason, "candidates" => candidates}
  end

  # A candidate is a mirror only when its HealthKit producer was explicitly
  # declared to belong to a connector that is also present in this very cohort.
  # An undeclared producer, and Apple's own producer, are never mirrors: an Apple
  # Watch measurement has no direct counterpart to defer to.
  defp split_mirrors(candidates) do
    connectors = candidates |> Enum.map(&get_in(&1, ["source", "connector"])) |> MapSet.new()

    Enum.split_with(candidates, fn candidate ->
      case OriginMap.attributed_connector(get_in(candidate, ["source", "producer"])) do
        {:ok, connector} -> MapSet.member?(connectors, connector)
        :error -> false
      end
    end)
  end

  defp suppressed(candidate) do
    {:ok, connector} = OriginMap.attributed_connector(get_in(candidate, ["source", "producer"]))

    candidate
    |> Map.put("suppressed_reason", "mirrored_origin")
    |> Map.put("mirrors_connector", connector)
  end

  # The precedence rule is an explicit owner declaration, never an inference, and
  # it defaults to off so enabling it is a visible decision rather than a silent
  # change to answers that already exist.
  defp extract_origin_policy(opts) when is_map(opts) do
    {value, rest} =
      Map.pop_lazy(opts, "prefer_direct_origin", fn -> Map.get(opts, :prefer_direct_origin) end)

    rest = Map.delete(rest, :prefer_direct_origin)

    case value do
      nil -> {:ok, configured_origin_policy(), rest}
      flag when is_boolean(flag) -> {:ok, flag, rest}
      _ -> {:error, "invalid_prefer_direct_origin"}
    end
  end

  defp extract_origin_policy(opts), do: {:ok, configured_origin_policy(), opts}

  defp configured_origin_policy do
    Application.get_env(:mcp, :health_prefer_direct_origin, false) == true
  end

  defp shape_projection(row, provenance) do
    %{
      "metric_id" => row["metric_id"],
      "local_date" => row["local_date"],
      "value" => row["value"],
      "unit" => row["unit"],
      "method" => row["method"],
      "time_semantics" => row["time_semantics"],
      "completeness" => row["completeness"],
      "resolution_state" => row["resolution_state"],
      "lineage_conflict_group_count" => row["lineage_conflict_group_count"],
      "lineage_groups" => provenance.lineage_groups,
      "unclaimed_input_count" => provenance.unclaimed_input_count,
      "projector_version" => row["projector_version"],
      "input_hash" => row["input_hash"],
      "input_count" => row["input_count"],
      "computed_at" => row["computed_at"],
      "source" => source(row, provenance.transport_kinds)
    }
  end

  defp source(row, transport_kinds \\ nil), do: ReadFilters.source(row, transport_kinds)

  defp policy_filter(opts, source_alias, lineage_alias, semantic_alias, include_method?) do
    connector = opt(opts, "connector")
    source_ref = opt(opts, "source_ref")
    producer = opt(opts, "producer")
    method = opt(opts, "method")
    time_semantics = opt(opts, "time_semantics")

    clauses = [
      optional_clause(connector, "#{source_alias}.connector = ?"),
      optional_clause(source_ref, "#{source_alias}.source_ref = ?"),
      optional_clause(producer, "#{lineage_alias}.producer = ?"),
      optional_clause(method, "#{semantic_alias}.method = ?", include_method?),
      optional_clause(time_semantics, "#{semantic_alias}.time_semantics = ?")
    ]

    present = Enum.reject(clauses, &is_nil/1)
    sql = Enum.map_join(present, "", fn {fragment, _value} -> " AND " <> fragment end)
    params = Enum.map(present, &elem(&1, 1))
    {sql, params}
  end

  defp optional_clause(nil, _fragment), do: nil
  defp optional_clause(value, fragment), do: {fragment, value}
  defp optional_clause(_value, _fragment, false), do: nil
  defp optional_clause(nil, _fragment, true), do: nil
  defp optional_clause(value, fragment, true), do: {fragment, value}

  defp opt(opts, "connector"), do: Map.get(opts, "connector") || Map.get(opts, :connector)
  defp opt(opts, "source_ref"), do: Map.get(opts, "source_ref") || Map.get(opts, :source_ref)
  defp opt(opts, "producer"), do: Map.get(opts, "producer") || Map.get(opts, :producer)
  defp opt(opts, "device_ref"), do: Map.get(opts, "device_ref") || Map.get(opts, :device_ref)
  defp opt(opts, "method"), do: Map.get(opts, "method") || Map.get(opts, :method)

  defp opt(opts, "time_semantics"),
    do: Map.get(opts, "time_semantics") || Map.get(opts, :time_semantics)

  defp validate_filters(opts, allowed, metric_spec \\ nil),
    do: ReadFilters.validate_filters(opts, allowed, metric_spec)

  defp lineage_identity(row),
    do: [row["producer"], row["resource_kind"], row["lineage_key"]]

  defp projection_provenance([]), do: {:ok, %{}}

  defp projection_provenance(projections) do
    projection_ids = Enum.map(projections, & &1["id"])
    limit = query_limit(:projection_provenance_groups)

    with {:ok, rows} <- bounded_provenance_rows(projection_ids, limit) do
      {:ok,
       rows
       |> Enum.group_by(& &1["projection_id"])
       |> Map.new(fn {projection_id, grouped_rows} ->
         lineage_groups =
           grouped_rows
           |> Enum.reject(&is_nil(&1["lineage_key"]))
           |> Enum.map(fn row ->
             %{
               "id" => CanonicalHash.sha256(lineage_identity(row)),
               "claim_count" => row["claim_count"]
             }
           end)
           |> Enum.sort_by(& &1["id"])

         unclaimed_input_count =
           grouped_rows
           |> Enum.filter(&is_nil(&1["lineage_key"]))
           |> Enum.reduce(0, &(&1["claim_count"] + &2))

         transport_kinds =
           grouped_rows
           |> Enum.flat_map(&split_transport_kinds(&1["transport_kinds"]))
           |> Enum.uniq()
           |> Enum.sort()

         {projection_id,
          %{
            lineage_groups: lineage_groups,
            unclaimed_input_count: unclaimed_input_count,
            transport_kinds: transport_kinds
          }}
       end)}
    end
  end

  defp bounded_provenance_rows(projection_ids, limit) do
    projection_ids
    |> Enum.chunk_every(400)
    |> Enum.reduce_while({:ok, [], limit}, fn ids, {:ok, rows, remaining} ->
      placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

      chunk =
        query_maps(
          """
          SELECT i.projection_id, so.producer, so.resource_kind, so.lineage_key,
                 COUNT(DISTINCT so.id) AS claim_count,
                 group_concat(DISTINCT b.transport_kind) AS transport_kinds
          FROM health_daily_projection_inputs i
          JOIN health_source_objects so ON so.id = i.source_object_id
          JOIN health_ingest_batch_objects AS bo
               INDEXED BY idx_health_ingest_batch_objects_source_batch
            ON bo.source_object_id = so.id
          JOIN health_ingest_batches b ON b.id = bo.batch_id
          WHERE i.projection_id IN (#{placeholders}) AND b.status = 'projected'
          GROUP BY i.projection_id, so.producer, so.resource_kind, so.lineage_key
          ORDER BY i.projection_id, so.producer, so.resource_kind, so.lineage_key
          LIMIT ?
          """,
          ids ++ [remaining + 1]
        )

      case within_limit(chunk, remaining, :projection_provenance_groups) do
        :ok -> {:cont, {:ok, rows ++ chunk, remaining - length(chunk)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rows, _remaining} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  defp empty_provenance do
    %{lineage_groups: [], unclaimed_input_count: 0, transport_kinds: []}
  end

  defp repeated_lineage_group?(candidates) do
    ids =
      candidates
      |> Enum.flat_map(&Map.get(&1, "lineage_groups", []))
      |> Enum.map(& &1["id"])

    length(ids) != MapSet.size(MapSet.new(ids))
  end

  defp split_transport_kinds(value), do: ReadFilters.split_transport_kinds(value)

  defp filter_device_ref(rows, opts) do
    case opt(opts, "device_ref") do
      nil -> rows
      device_ref -> Enum.filter(rows, &(get_in(&1, ["source", "device_ref"]) == device_ref))
    end
  end

  defp within_limit(rows, limit, kind), do: ReadFilters.within_limit(rows, limit, kind)

  defp projection_inputs_within_limit(rows) do
    input_count = Enum.reduce(rows, 0, &((&1["input_count"] || 0) + &2))
    limit = query_limit(:projection_inputs)

    if input_count <= limit do
      :ok
    else
      {:error,
       "result_too_large: projection_inputs (max #{limit}); narrow the date range or add exact source filters"}
    end
  end

  defp query_limit(kind),
    do: ReadFilters.query_limit(@query_limits, kind, :health_resolver_query_limits)

  defp date_range(from, to), do: ReadFilters.date_range(from, to)

  defp validate_local_date(value), do: ReadFilters.validate_local_date(value)

  defp in_read_snapshot(fun), do: ReadFilters.in_read_snapshot(fun)

  defp query_maps(sql, params), do: ReadFilters.query_maps(sql, params)
end
