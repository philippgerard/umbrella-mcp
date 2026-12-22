defmodule Mcp.Health.AppleHealth.QuantitySeriesRead do
  @moduledoc """
  Bounded reads over retained Apple quantity-series evidence.

  Series stay evidence: their points are never expanded into typed observations.
  Expanding a 5,000-point series would create 5,000 unweighted observations for
  one physiological interval, and the catalog aggregates `heart_rate.sample` by
  average, so a single dense workout would dominate the day. The projection
  input query is also unbounded, so expansion is a memory hazard rather than a
  matter of taste. Apple likewise recommends statistical queries over point
  enumeration for these samples.

  This module is deliberately separate from the write path in
  `Mcp.Health.AppleHealth.QuantitySeries` so the intake invariants cannot be
  disturbed by a read. It never joins the chunk transport table and never
  returns a raw envelope, a HealthKit UUID, or a staging identifier.
  """

  alias Mcp.Health.AppleHealth.Normalizer
  alias Mcp.Health.{ReadCursor, ReadFilters}

  @list_tool "health.list_quantity_series"
  @points_tool "health.get_quantity_series_points"
  @filters ~w(connector source_ref producer device_ref)
  @list_reserved ~w(from to limit cursor status)
  @statuses ~w(complete tombstoned)
  @default_list_limit 50
  @max_list_limit 200
  @default_point_limit 500
  @max_point_limit 2_000
  @max_chunks_per_page 2

  # ── series headers ──────────────────────────────────────────────────────────

  @doc "One page of series headers bound to a current source object."
  def list(from, to, opts \\ %{}) do
    opts = stringify(opts)

    with {:ok, limit} <- bounded_limit(opts, @default_list_limit, @max_list_limit),
         {:ok, filters} <-
           ReadFilters.validate_filters(Map.drop(opts, @list_reserved), @filters, nil),
         {:ok, filters} <- put_status(filters, Map.get(opts, "status")),
         :ok <- ReadFilters.validate_date_range(from, to) do
      fingerprint =
        ReadCursor.fingerprint(@list_tool, %{"from" => from, "to" => to, "filters" => filters})

      with {:ok, cursor} <-
             ReadCursor.decode(Map.get(opts, "cursor"), @list_tool, fingerprint, [
               :string,
               :offset
             ]) do
        ReadFilters.in_read_snapshot(fn ->
          list_page(from, to, filters, limit, cursor, fingerprint)
        end)
      end
    end
  end

  defp list_page(from, to, filters, limit, cursor, fingerprint) do
    with {:ok, device} <- resolve_device(filters) do
      case device do
        :no_match ->
          {:ok, empty_list(from, to, limit)}

        device ->
          rows = series_rows(from, to, filters, device, limit, cursor)
          {page, overflow} = Enum.split(rows, limit)

          next_cursor =
            case overflow do
              [] -> nil
              _ -> ReadCursor.encode(@list_tool, fingerprint, nil, list_keyset(List.last(page)))
            end

          with {:ok, unbound} <- unbound_summary() do
            {:ok,
             %{
               "from" => from,
               "to" => to,
               "limit" => limit,
               "count" => length(page),
               "series" => Enum.map(page, &shape_header/1),
               "unbound_summary" => unbound,
               "next_cursor" => next_cursor
             }}
          end
      end
    end
  end

  defp series_rows(from, to, filters, device, limit, cursor) do
    {policy_sql, policy_params} = policy_filter(filters, device)
    {keyset_sql, keyset_params} = list_keyset_filter(cursor)

    ReadFilters.query_maps(
      """
      SELECT qs.id, qs.status, qs.expected_point_count, qs.chunk_count, qs.series_hash,
             so.id AS source_object_id, so.resource_kind, so.external_id, so.revision,
             so.mapping_version, so.producer, so.device_id, so.local_date,
             so.started_at, so.ended_at, so.projection_state, so.envelope_json,
             si.source_ref, si.connector,
             EXISTS (
               SELECT 1 FROM health_source_objects head
               WHERE head.source_instance_id = so.source_instance_id
                 AND head.resource_kind = so.resource_kind
                 AND head.external_id = so.external_id
                 AND head.is_current = 1
                 AND head.projection_state = 'tombstoned'
             ) AS head_tombstoned
      FROM health_apple_quantity_series qs
      JOIN health_source_objects so ON so.id = qs.source_object_id
      JOIN health_source_instances si ON si.id = so.source_instance_id
      WHERE so.projection_state IN ('projected', 'superseded', 'tombstoned')
        AND so.local_date BETWEEN ? AND ?#{policy_sql}#{keyset_sql}
      ORDER BY so.local_date, qs.id
      LIMIT ?
      """,
      [from, to] ++ policy_params ++ keyset_params ++ [limit + 1]
    )
  end

  # Unbound series are in-flight transport state with no source object, so they
  # carry no producer, device, or interval and must not be individually
  # addressable. They stay visible as counts so they are never silently absent.
  defp unbound_summary do
    rows =
      ReadFilters.query_maps(
        """
        SELECT status, COUNT(*) AS count
        FROM health_apple_quantity_series
        WHERE source_object_id IS NULL
        GROUP BY status
        """,
        []
      )

    {:ok,
     Map.new(~w(staging validated complete tombstoned), fn status ->
       {status,
        rows |> Enum.filter(&(&1["status"] == status)) |> Enum.reduce(0, &(&1["count"] + &2))}
     end)}
  end

  defp shape_header(row) do
    labels = catalog_labels(row)

    %{
      "series_ref" => series_ref(row["id"]),
      "evidence_ref" => ReadFilters.evidence_ref(row),
      "series_status" => series_status(row),
      "provider_type" => labels.provider_type,
      "metric_id" => labels.metric_id,
      "unit" => labels.unit,
      "mapped" => labels.mapped,
      "started_at" => row["started_at"],
      "ended_at" => row["ended_at"],
      "local_date" => row["local_date"],
      "expected_point_count" => row["expected_point_count"],
      "chunk_count" => row["chunk_count"],
      "series_hash" => row["series_hash"],
      "revision" => row["revision"],
      "mapping_version" => row["mapping_version"],
      "resource_kind" => row["resource_kind"],
      "points_available" => points_available?(row),
      "source" => ReadFilters.source(row, transport_kinds(row["source_object_id"]))
    }
  end

  # ── series points ───────────────────────────────────────────────────────────

  @doc "One bounded page of points for exactly one retained series."
  def points(series_ref, opts \\ %{}) do
    opts = stringify(opts)

    with {:ok, series_id} <- decode_series_ref(series_ref),
         {:ok, limit} <- bounded_limit(opts, @default_point_limit, @max_point_limit) do
      ReadFilters.in_read_snapshot(fn ->
        with {:ok, series} <- fetch_series(series_id) do
          fingerprint =
            ReadCursor.fingerprint(@points_tool, %{
              "series_ref" => series_ref,
              "series_hash" => series["series_hash"]
            })

          with {:ok, cursor} <-
                 ReadCursor.decode(Map.get(opts, "cursor"), @points_tool, fingerprint, [:offset]) do
            points_page(series, series_ref, limit, cursor, fingerprint)
          end
        end
      end)
    end
  end

  defp points_page(series, series_ref, limit, cursor, fingerprint) do
    header = points_header(series, series_ref, limit)

    cond do
      not points_available?(series) ->
        # A deletion is idempotent: the header stays readable, the points do not.
        {:ok, Map.merge(header, %{"count" => 0, "points" => [], "next_cursor" => nil})}

      true ->
        with :ok <- verify_series_invariants(series) do
          offset =
            case cursor do
              nil -> 0
              %{keyset: [offset]} -> offset
            end

          with :ok <- within_series(offset, series),
               {:ok, points} <- read_points(series["id"], offset, limit) do
            taken = length(points)
            next_offset = offset + taken

            next_cursor =
              if next_offset < series["expected_point_count"] and taken > 0,
                do: ReadCursor.encode(@points_tool, fingerprint, nil, [next_offset]),
                else: nil

            {:ok,
             Map.merge(header, %{
               "point_offset" => offset,
               "count" => taken,
               "points" => points,
               "next_cursor" => next_cursor
             })}
          end
        end
    end
  end

  # The cursor is unsigned, so its offset is re-bounded against the series it
  # claims to belong to rather than trusted into slicing arithmetic.
  defp within_series(offset, series) do
    if offset <= series["expected_point_count"], do: :ok, else: {:error, "invalid_cursor"}
  end

  defp points_header(series, series_ref, limit) do
    labels = catalog_labels(series)

    %{
      "series_ref" => series_ref,
      "evidence_ref" => ReadFilters.evidence_ref(series),
      "series_status" => series_status(series),
      "provider_type" => labels.provider_type,
      "metric_id" => labels.metric_id,
      "unit" => labels.unit,
      "mapped" => labels.mapped,
      "started_at" => series["started_at"],
      "ended_at" => series["ended_at"],
      "local_date" => series["local_date"],
      "expected_point_count" => series["expected_point_count"],
      "chunk_count" => series["chunk_count"],
      "series_hash" => series["series_hash"],
      "revision" => series["revision"],
      "mapping_version" => series["mapping_version"],
      "points_available" => points_available?(series),
      "limit" => limit,
      "source" => ReadFilters.source(series, transport_kinds(series["source_object_id"]))
    }
  end

  # Count and contiguity invariants are re-checked at read time, so a partially
  # stored series can never be served as if it were whole.
  defp verify_series_invariants(series) do
    [totals] =
      ReadFilters.query_maps(
        """
        SELECT COUNT(*) AS chunks, COALESCE(SUM(point_count), 0) AS points,
               COALESCE(MIN(chunk_index), -1) AS min_index,
               COALESCE(MAX(chunk_index), -1) AS max_index
        FROM health_apple_quantity_series_chunks
        WHERE series_id = ?
        """,
        [series["id"]]
      )

    contiguous =
      ReadFilters.query_maps(
        """
        SELECT COUNT(*) AS gaps FROM (
          SELECT point_offset,
                 LAG(point_offset + point_count) OVER (ORDER BY chunk_index) AS expected
          FROM health_apple_quantity_series_chunks
          WHERE series_id = ?
        ) WHERE expected IS NOT NULL AND expected != point_offset
        """,
        [series["id"]]
      )
      |> List.first()

    cond do
      totals["chunks"] == 0 -> {:error, "series_incomplete"}
      totals["points"] != series["expected_point_count"] -> {:error, "series_incomplete"}
      totals["min_index"] != 0 -> {:error, "series_incomplete"}
      totals["max_index"] != totals["chunks"] - 1 -> {:error, "series_incomplete"}
      series["chunk_count"] != totals["chunks"] -> {:error, "series_incomplete"}
      contiguous["gaps"] != 0 -> {:error, "series_incomplete"}
      true -> :ok
    end
  end

  defp read_points(series_id, offset, limit) do
    chunks =
      ReadFilters.query_maps(
        """
        SELECT chunk_index, point_offset, point_count, points_hash, points_json
        FROM health_apple_quantity_series_chunks
        WHERE series_id = ? AND point_offset + point_count > ?
        ORDER BY chunk_index
        LIMIT ?
        """,
        [series_id, offset, @max_chunks_per_page]
      )

    Enum.reduce_while(chunks, {:ok, []}, fn chunk, {:ok, acc} ->
      case decode_chunk(chunk) do
        {:ok, points} ->
          drop = max(offset - chunk["point_offset"], 0)
          taken = acc ++ Enum.drop(points, drop)

          if length(taken) >= limit,
            do: {:halt, {:ok, Enum.take(taken, limit)}},
            else: {:cont, {:ok, taken}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, points} -> {:ok, Enum.take(points, limit)}
      error -> error
    end
  end

  # `points_hash` is the digest of the canonical JSON that `points_json` holds
  # verbatim, so hashing the stored bytes is an exact integrity check with no
  # decode round-trip in between.
  defp decode_chunk(chunk) do
    actual = :crypto.hash(:sha256, chunk["points_json"]) |> Base.encode16(case: :lower)

    if actual == chunk["points_hash"] do
      case Jason.decode(chunk["points_json"]) do
        {:ok, points} when is_list(points) -> {:ok, points}
        _ -> {:error, "series_integrity_failed"}
      end
    else
      {:error, "series_integrity_failed"}
    end
  end

  defp fetch_series(series_id) do
    ReadFilters.query_maps(
      """
      SELECT qs.id, qs.status, qs.expected_point_count, qs.chunk_count, qs.series_hash,
             so.id AS source_object_id, so.resource_kind, so.external_id, so.revision,
             so.mapping_version, so.producer, so.device_id, so.local_date,
             so.started_at, so.ended_at, so.projection_state, so.envelope_json,
             si.source_ref, si.connector,
             EXISTS (
               SELECT 1 FROM health_source_objects head
               WHERE head.source_instance_id = so.source_instance_id
                 AND head.resource_kind = so.resource_kind
                 AND head.external_id = so.external_id
                 AND head.is_current = 1
                 AND head.projection_state = 'tombstoned'
             ) AS head_tombstoned
      FROM health_apple_quantity_series qs
      JOIN health_source_objects so ON so.id = qs.source_object_id
      JOIN health_source_instances si ON si.id = so.source_instance_id
      WHERE qs.id = ?
        AND so.projection_state IN ('projected', 'superseded', 'tombstoned')
      """,
      [series_id]
    )
    |> case do
      [row] -> {:ok, row}
      _ -> {:error, "unknown_series"}
    end
  end

  # ── shared helpers ──────────────────────────────────────────────────────────

  # A deletion supersedes the object that bound the series, so tombstone state
  # is read from the series row and from the logical object's current head -
  # never from the bound revision's own state, which would make a deleted series
  # disappear silently instead of being marked deleted.
  defp series_status(row) do
    if row["status"] == "tombstoned" or row["projection_state"] == "tombstoned" or
         row["head_tombstoned"] == 1,
       do: "tombstoned",
       else: row["status"]
  end

  defp points_available?(row), do: series_status(row) == "complete"

  defp transport_kinds(source_object_id) do
    ReadFilters.query_maps(
      """
      SELECT group_concat(DISTINCT b.transport_kind) AS transport_kinds
      FROM health_ingest_batch_objects AS bo
           INDEXED BY idx_health_ingest_batch_objects_source_batch
      JOIN health_ingest_batches b ON b.id = bo.batch_id
      WHERE bo.source_object_id = ? AND b.status = 'projected'
      """,
      [source_object_id]
    )
    |> case do
      [%{"transport_kinds" => kinds}] -> ReadFilters.split_transport_kinds(kinds)
      _ -> []
    end
  end

  # The envelope is read only to derive controlled labels. The HealthKit type
  # identifier and the unit are bounded public constants; nothing else from the
  # envelope is returned, and an unmapped type never becomes a metric.
  defp catalog_labels(row) do
    payload = payload(row)
    provider_type = bounded_string(payload["type"], 160)

    case Normalizer.quantity_mapping(provider_type) do
      {:ok, %{metric_id: metric_id, unit: unit}} ->
        %{provider_type: provider_type, metric_id: metric_id, unit: unit, mapped: true}

      :error ->
        %{
          provider_type: provider_type,
          metric_id: nil,
          unit: bounded_string(payload["unit"], 40),
          mapped: false
        }
    end
  end

  defp payload(row) do
    case Jason.decode(row["envelope_json"] || "{}") do
      {:ok, %{"payload" => payload}} when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp bounded_string(value, max) when is_binary(value) do
    if byte_size(value) <= max, do: value, else: nil
  end

  defp bounded_string(_value, _max), do: nil

  defp policy_filter(filters, device) do
    clauses =
      [
        clause(Map.get(filters, "connector"), "si.connector = ?"),
        clause(Map.get(filters, "source_ref"), "si.source_ref = ?"),
        clause(Map.get(filters, "producer"), "so.producer = ?"),
        clause(Map.get(filters, "status"), "qs.status = ?")
      ]
      |> Enum.reject(&is_nil/1)

    {device_sql, device_params} = device_clause(device)

    {Enum.map_join(clauses, "", fn {fragment, _value} -> " AND " <> fragment end) <> device_sql,
     Enum.map(clauses, &elem(&1, 1)) ++ device_params}
  end

  defp clause(nil, _fragment), do: nil
  defp clause(value, fragment), do: {fragment, value}

  defp device_clause(nil), do: {"", []}

  defp device_clause(%{
         "source_instance_id" => id,
         "producer" => producer,
         "device_id" => device_id
       }) do
    {" AND so.source_instance_id = ? AND so.producer = ? AND so.device_id = ?",
     [id, producer, device_id]}
  end

  defp resolve_device(filters) do
    case Map.get(filters, "device_ref") do
      nil ->
        {:ok, nil}

      device_ref ->
        rows =
          ReadFilters.query_maps(
            """
            SELECT DISTINCT so.source_instance_id, so.producer, so.device_id, si.source_ref
            FROM health_source_objects so
            JOIN health_source_instances si ON si.id = so.source_instance_id
            WHERE so.device_id != ''
            LIMIT 501
            """,
            []
          )

        with :ok <- ReadFilters.within_limit(rows, 500, :device_tuples) do
          case Enum.find(rows, &(ReadFilters.device_ref(&1) == device_ref)) do
            nil -> {:ok, :no_match}
            row -> {:ok, row}
          end
        end
    end
  end

  defp list_keyset_filter(nil), do: {"", []}

  defp list_keyset_filter(%{keyset: [local_date, id]}) do
    {" AND (so.local_date > ? OR (so.local_date = ? AND qs.id > ?))",
     [local_date, local_date, id]}
  end

  defp list_keyset(row), do: [row["local_date"], row["id"]]

  defp empty_list(from, to, limit) do
    %{
      "from" => from,
      "to" => to,
      "limit" => limit,
      "count" => 0,
      "series" => [],
      "unbound_summary" => %{"staging" => 0, "validated" => 0, "complete" => 0, "tombstoned" => 0},
      "next_cursor" => nil
    }
  end

  # An opaque but reversible handle. It carries no HealthKit UUID and no
  # transport identifier, and every read re-checks that the row is still a
  # current head.
  defp series_ref(id) do
    %{"v" => 1, "t" => "health.quantity_series", "id" => id}
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp decode_series_ref(value) when is_binary(value) and byte_size(value) <= 256 do
    with {:ok, raw} <- Base.url_decode64(value, padding: false),
         {:ok, %{"v" => 1, "t" => "health.quantity_series", "id" => id}} <- Jason.decode(raw),
         true <- is_integer(id) and id > 0 do
      {:ok, id}
    else
      _ -> {:error, "invalid_series_ref"}
    end
  end

  defp decode_series_ref(_value), do: {:error, "invalid_series_ref"}

  defp put_status(filters, nil), do: {:ok, filters}

  defp put_status(filters, value) when value in @statuses,
    do: {:ok, Map.put(filters, "status", value)}

  defp put_status(_filters, _value), do: {:error, "invalid_series_status"}

  defp bounded_limit(opts, default, max) do
    case Map.get(opts, "limit") do
      nil -> {:ok, default}
      value when is_integer(value) and value >= 1 and value <= max -> {:ok, value}
      _ -> {:error, "invalid_limit: 1..#{max}"}
    end
  end

  defp stringify(opts) when is_map(opts),
    do: Map.new(opts, fn {key, value} -> {to_string(key), value} end)

  defp stringify(_opts), do: %{}
end
