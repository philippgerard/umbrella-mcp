defmodule Mcp.Health.Observations do
  @moduledoc """
  Bounded, cursor-paginated reads over normalized single measurements.

  This is the provider-neutral path to individual `health_observations` rows,
  as opposed to the resolver's verdict over aggregated daily projections. It
  returns candidates with their provenance and never selects between them, never
  ranks providers, and never fuzzy-merges records.

  Ordering and the keyset both use `unixepoch(started_at, 'subsec')` rather than
  the stored ISO-8601 text. Fractional-second precision varies by producer, so
  text collation is not chronological and a text range filter would silently
  drop rows. The expression is indexed, so ordering and filtering agree with the
  index and a traversal is gapless.
  """

  alias Mcp.Health.{MetricCatalog, ReadCursor, ReadFilters}

  @tool "health.get_observations"
  @filters ~w(connector source_ref producer device_ref method time_semantics)
  @reserved ~w(metric_id from to from_time to_time revision_scope limit cursor)
  @revision_scopes ~w(current superseded)
  @default_limit 100
  @max_limit 200

  @doc """
  One page of normalized observations for exactly one catalog metric.

  Options carry the source-policy filters, `revision_scope`, `limit`, the
  optional half-open instant bounds `from_time`/`to_time`, and the opaque
  `cursor` from the previous page.
  """
  def page(metric_id, from, to, opts \\ %{}) do
    opts = stringify(opts)

    with {:ok, spec} <- fetch_metric(metric_id),
         {:ok, revision_scope} <- revision_scope(opts),
         {:ok, limit} <- limit(opts),
         {:ok, filters} <- ReadFilters.validate_filters(Map.drop(opts, @reserved), @filters, spec),
         :ok <- ReadFilters.validate_date_range(from, to),
         {:ok, from_epoch} <- optional_instant(opts, "from_time"),
         {:ok, to_epoch} <- optional_instant(opts, "to_time"),
         :ok <- validate_instant_window(from_epoch, to_epoch) do
      fingerprint =
        ReadCursor.fingerprint(@tool, %{
          "metric_id" => metric_id,
          "from" => from,
          "to" => to,
          "from_time" => Map.get(opts, "from_time"),
          "to_time" => Map.get(opts, "to_time"),
          "revision_scope" => revision_scope,
          "filters" => filters
        })

      with {:ok, cursor} <-
             ReadCursor.decode(Map.get(opts, "cursor"), @tool, fingerprint, [
               :string,
               :instant,
               :offset
             ]) do
        ReadFilters.in_read_snapshot(fn ->
          run(%{
            metric_id: metric_id,
            from: from,
            to: to,
            from_epoch: from_epoch,
            to_epoch: to_epoch,
            filters: filters,
            revision_scope: revision_scope,
            limit: limit,
            cursor: cursor,
            fingerprint: fingerprint
          })
        end)
      end
    end
  end

  defp run(query) do
    with {:ok, device} <- resolve_device(query.filters) do
      case device do
        :no_match ->
          {:ok, empty_response(query)}

        device ->
          watermark = watermark(query.cursor)
          rows = select_rows(query, device, watermark)
          {page, overflow} = Enum.split(rows, query.limit)
          transports = transport_kinds(page)

          next_cursor =
            case overflow do
              [] -> nil
              _ -> ReadCursor.encode(@tool, query.fingerprint, watermark, keyset(List.last(page)))
            end

          {:ok,
           query
           |> base_response()
           |> Map.merge(%{
             "count" => length(page),
             "observations" => Enum.map(page, &shape(&1, transports)),
             "next_cursor" => next_cursor
           })}
      end
    end
  end

  # ── candidate selection ─────────────────────────────────────────────────────

  defp select_rows(query, device, watermark) do
    {policy_sql, policy_params} = policy_filter(query.filters, device)
    {keyset_sql, keyset_params} = keyset_filter(query.cursor)
    {instant_sql, instant_params} = instant_filter(query)

    ReadFilters.query_maps(
      """
      SELECT o.id, o.observation_key, o.metric_id, o.value, o.unit, o.method,
             o.started_at, o.ended_at, o.local_date, o.time_semantics, o.completeness,
             unixepoch(o.started_at, 'subsec') AS started_epoch,
             so.id AS source_object_id, so.resource_kind, so.external_id,
             so.revision, so.mapping_version, so.projection_state, so.is_current,
             so.producer, so.device_id,
             si.source_ref, si.connector
      FROM health_observations o
      JOIN health_source_objects so ON so.id = o.source_object_id
      JOIN health_source_instances si ON si.id = so.source_instance_id
      WHERE o.metric_id = ?
        AND o.local_date BETWEEN ? AND ?
        AND o.id <= ?
        AND #{revision_predicate(query.revision_scope)}#{instant_sql}#{policy_sql}#{keyset_sql}
      ORDER BY o.local_date, unixepoch(o.started_at, 'subsec'), o.id
      LIMIT ?
      """,
      [query.metric_id, query.from, query.to, watermark] ++
        instant_params ++ policy_params ++ keyset_params ++ [query.limit + 1]
    )
  end

  # Current heads only by default. The history scope exposes superseded
  # revisions but never accepted-and-unvalidated evidence, and never a revision
  # whose logical object has since been tombstoned - otherwise a deletion would
  # stay resurrectable through the history view.
  defp revision_predicate("current"),
    do: "so.is_current = 1 AND so.projection_state = 'projected'"

  defp revision_predicate("superseded") do
    """
    so.is_current = 0 AND so.projection_state = 'superseded'
          AND NOT EXISTS (
            SELECT 1 FROM health_source_objects head
            WHERE head.source_instance_id = so.source_instance_id
              AND head.resource_kind = so.resource_kind
              AND head.external_id = so.external_id
              AND head.is_current = 1
              AND head.projection_state = 'tombstoned')
    """
  end

  # ── keyset ──────────────────────────────────────────────────────────────────

  defp keyset_filter(nil), do: {"", []}

  defp keyset_filter(%{keyset: [local_date, nil, id]}) do
    {"""
      AND (o.local_date > ?
             OR (o.local_date = ? AND unixepoch(o.started_at, 'subsec') IS NOT NULL)
             OR (o.local_date = ? AND unixepoch(o.started_at, 'subsec') IS NULL AND o.id > ?))
     """, [local_date, local_date, local_date, id]}
  end

  defp keyset_filter(%{keyset: [local_date, epoch, id]}) do
    {"""
      AND (o.local_date > ?
             OR (o.local_date = ? AND unixepoch(o.started_at, 'subsec') > ?)
             OR (o.local_date = ? AND unixepoch(o.started_at, 'subsec') = ? AND o.id > ?))
     """, [local_date, local_date, epoch, local_date, epoch, id]}
  end

  defp keyset(row), do: [row["local_date"], row["started_epoch"], row["id"]]

  # The watermark freezes the candidate set for the whole traversal. Because
  # health_observations.id is AUTOINCREMENT, rows projected while a client pages
  # get higher ids and stay out of every page, so a concurrent write can neither
  # duplicate a row nor push one past an unread page boundary.
  defp watermark(%{watermark: watermark}) when is_integer(watermark), do: watermark

  defp watermark(_cursor) do
    case ReadFilters.query_maps(
           "SELECT COALESCE(MAX(id), 0) AS watermark FROM health_observations",
           []
         ) do
      [%{"watermark" => watermark}] -> watermark
      _ -> 0
    end
  end

  # ── filters ─────────────────────────────────────────────────────────────────

  defp policy_filter(filters, device) do
    clauses =
      [
        clause(Map.get(filters, "connector"), "si.connector = ?"),
        clause(Map.get(filters, "source_ref"), "si.source_ref = ?"),
        clause(Map.get(filters, "producer"), "so.producer = ?"),
        clause(Map.get(filters, "method"), "o.method = ?"),
        clause(Map.get(filters, "time_semantics"), "o.time_semantics = ?")
      ]
      |> Enum.reject(&is_nil/1)

    {device_sql, device_params} = device_clause(device)

    sql = Enum.map_join(clauses, "", fn {fragment, _value} -> " AND " <> fragment end)
    {sql <> device_sql, Enum.map(clauses, &elem(&1, 1)) ++ device_params}
  end

  defp clause(nil, _fragment), do: nil
  defp clause(value, fragment), do: {fragment, value}

  defp device_clause(nil), do: {"", []}

  defp device_clause(%{
         "source_instance_id" => instance_id,
         "producer" => producer,
         "device_id" => device_id
       }) do
    {" AND so.source_instance_id = ? AND so.producer = ? AND so.device_id = ?",
     [instance_id, producer, device_id]}
  end

  # A device_ref is a hash of (source_ref, producer, device_id) and cannot be
  # computed in SQL. Filtering the fetched page after the fact would produce
  # short pages that still carry a next_cursor - a gap. The hash is therefore
  # resolved to its concrete tuple first and pushed into the query as a real
  # predicate.
  defp resolve_device(filters) do
    case Map.get(filters, "device_ref") do
      nil ->
        {:ok, nil}

      device_ref ->
        limit = ReadFilters.query_limit(limits(), :device_tuples, :health_read_limits)

        narrowing =
          [
            clause(Map.get(filters, "connector"), "si.connector = ?"),
            clause(Map.get(filters, "source_ref"), "si.source_ref = ?"),
            clause(Map.get(filters, "producer"), "so.producer = ?")
          ]
          |> Enum.reject(&is_nil/1)

        narrow_sql =
          Enum.map_join(narrowing, "", fn {fragment, _value} -> " AND " <> fragment end)

        rows =
          ReadFilters.query_maps(
            """
            SELECT DISTINCT so.source_instance_id, so.producer, so.device_id, si.source_ref
            FROM health_source_objects so
            JOIN health_source_instances si ON si.id = so.source_instance_id
            WHERE so.device_id != ''#{narrow_sql}
            LIMIT ?
            """,
            Enum.map(narrowing, &elem(&1, 1)) ++ [limit + 1]
          )

        with :ok <- ReadFilters.within_limit(rows, limit, :device_tuples) do
          case Enum.find(rows, &(ReadFilters.device_ref(&1) == device_ref)) do
            nil -> {:ok, :no_match}
            row -> {:ok, row}
          end
        end
    end
  end

  defp instant_filter(%{from_epoch: nil, to_epoch: nil}), do: {"", []}

  defp instant_filter(%{from_epoch: from_epoch, to_epoch: to_epoch}) do
    clauses =
      [
        if(from_epoch, do: {"unixepoch(o.started_at, 'subsec') >= ?", from_epoch}),
        if(to_epoch, do: {"unixepoch(o.started_at, 'subsec') < ?", to_epoch})
      ]
      |> Enum.reject(&is_nil/1)

    {Enum.map_join(clauses, "", fn {fragment, _value} -> " AND " <> fragment end),
     Enum.map(clauses, &elem(&1, 1))}
  end

  # ── shaping ─────────────────────────────────────────────────────────────────

  defp transport_kinds([]), do: %{}

  defp transport_kinds(rows) do
    ids = rows |> Enum.map(& &1["source_object_id"]) |> Enum.uniq()
    placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

    """
    SELECT bo.source_object_id,
           group_concat(DISTINCT b.transport_kind) AS transport_kinds
    FROM health_ingest_batch_objects AS bo
         INDEXED BY idx_health_ingest_batch_objects_source_batch
    JOIN health_ingest_batches b ON b.id = bo.batch_id
    WHERE bo.source_object_id IN (#{placeholders}) AND b.status = 'projected'
    GROUP BY bo.source_object_id
    """
    |> ReadFilters.query_maps(ids)
    |> Map.new(fn row ->
      {row["source_object_id"], ReadFilters.split_transport_kinds(row["transport_kinds"])}
    end)
  end

  defp shape(row, transports) do
    %{
      "observation_key" => row["observation_key"],
      "metric_id" => row["metric_id"],
      "value" => row["value"],
      "unit" => row["unit"],
      "method" => row["method"],
      "started_at" => row["started_at"],
      "ended_at" => row["ended_at"],
      "local_date" => row["local_date"],
      "time_semantics" => row["time_semantics"],
      "completeness" => row["completeness"],
      "revision" => row["revision"],
      "mapping_version" => row["mapping_version"],
      "revision_status" => revision_status(row),
      "resource_kind" => row["resource_kind"],
      "evidence_ref" => ReadFilters.evidence_ref(row),
      "source" => ReadFilters.source(row, Map.get(transports, row["source_object_id"], []))
    }
  end

  defp revision_status(%{"is_current" => 1}), do: "current"
  defp revision_status(_row), do: "superseded"

  defp base_response(query) do
    %{
      "metric_id" => query.metric_id,
      "from" => query.from,
      "to" => query.to,
      "revision_scope" => query.revision_scope,
      "limit" => query.limit
    }
  end

  defp empty_response(query) do
    query
    |> base_response()
    |> Map.merge(%{"count" => 0, "observations" => [], "next_cursor" => nil})
  end

  # ── parameter validation ────────────────────────────────────────────────────

  defp fetch_metric(metric_id) do
    case MetricCatalog.fetch_metric(metric_id) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, "unknown_metric"}
    end
  end

  defp revision_scope(opts) do
    case Map.get(opts, "revision_scope") do
      nil -> {:ok, "current"}
      value when value in @revision_scopes -> {:ok, value}
      _ -> {:error, "invalid_revision_scope"}
    end
  end

  defp limit(opts) do
    case Map.get(opts, "limit") do
      nil -> {:ok, @default_limit}
      value when is_integer(value) and value >= 1 and value <= @max_limit -> {:ok, value}
      _ -> {:error, "invalid_limit: 1..#{@max_limit}"}
    end
  end

  defp optional_instant(opts, key) do
    case Map.get(opts, key) do
      nil ->
        {:ok, nil}

      value ->
        case ReadFilters.instant_epoch(value) do
          {:ok, epoch} -> {:ok, epoch}
          {:error, _reason} -> {:error, "invalid_#{key}"}
        end
    end
  end

  defp validate_instant_window(from_epoch, to_epoch)
       when is_number(from_epoch) and is_number(to_epoch) and from_epoch >= to_epoch,
       do: {:error, "invalid_instant_window"}

  defp validate_instant_window(_from_epoch, _to_epoch), do: :ok

  defp limits, do: %{device_tuples: 500}

  defp stringify(opts) when is_map(opts) do
    Map.new(opts, fn {key, value} -> {to_string(key), value} end)
  end

  defp stringify(_opts), do: %{}
end
