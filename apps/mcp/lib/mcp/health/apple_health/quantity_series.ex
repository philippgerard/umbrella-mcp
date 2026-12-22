defmodule Mcp.Health.AppleHealth.QuantitySeries do
  @moduledoc """
  Durable, chunked evidence intake for HealthKit quantity series without an
  arbitrary point-count cutoff.

  A wire-v3 client repeats the complete quantity parent on every chunk. The
  server binds all chunks to a canonical evidence-only header hash, stores the
  raw normalized points outside generic Health source envelopes, and exposes a
  small manifest only after append-only indices, offsets, count, ordering, and
  intervals are complete. A new installation must first prove the complete
  stored prefix through identical retries. Divergent retries and any write
  after a HealthKit tombstone fail closed.

  Chunks are transport-bounded to 2,000 points and 512,000 encoded bytes.
  Incomplete staging also has hard per-series and per-source byte/chunk bounds
  with whole-series admission reservations. A completed upload is validated
  before its final PUT returns, so concurrent parent batches cannot deadlock on
  staging slots. A daily bounded sweep removes unbound staging or validated
  evidence with no progress for seven days. Final stream hashing is paginated
  outside the short compare-and-finalize write transaction.
  """

  alias Mcp.Health.AppleHealth.{Normalizer, SourceIdentity}
  alias Mcp.Health.CanonicalHash
  alias Mcp.Repos.Health, as: Repo

  @schema_version 3
  @protocol "chunked-v1"
  @max_chunk_points 2_000
  @max_chunk_bytes 512_000
  @max_integer 9_223_372_036_854_775_807
  @hard_max_staging_bytes_per_series 256_000_000
  @hard_max_staging_chunks_per_series 20_000
  @hard_max_staging_bytes_per_source 512_000_000
  @hard_max_staging_series_per_source 100
  @staging_ttl_ms :timer.hours(24) * 7
  @hash_page_chunks 8
  @chunk_fields ~w(schema_version chunk_index point_offset parent points)

  def max_chunk_points, do: @max_chunk_points
  def max_chunk_bytes, do: @max_chunk_bytes

  def put_chunk(installation_id, params) do
    with {:ok, installation_ref} <- SourceIdentity.installation_ref(installation_id),
         :ok <- exact_fields(params, @chunk_fields),
         true <- params["schema_version"] == @schema_version,
         {:ok, chunk_index} <- nonnegative_integer(params["chunk_index"]),
         {:ok, header} <- Normalizer.quantity_series_header(params["parent"]),
         {:ok, point_offset} <- nonnegative_integer(params["point_offset"]),
         points when is_list(points) and points != [] <- params["points"],
         true <- length(points) <= @max_chunk_points,
         true <- chunk_index < header.expected_point_count,
         true <- point_offset <= @max_integer - length(points),
         true <- point_offset <= header.expected_point_count - length(points),
         {:ok, normalized_points} <-
           Normalizer.normalize_quantity_series_chunk(header, points),
         points_json = CanonicalHash.canonical_json(normalized_points),
         true <- byte_size(points_json) <= @max_chunk_bytes do
      case persist_chunk(
             installation_ref,
             header,
             chunk_index,
             point_offset,
             normalized_points,
             points_json
           ) do
        {:ok, receipt} ->
          maybe_validate_complete(header, point_offset, length(normalized_points))
          {:ok, receipt}

        {:error, _reason} = error ->
          error
      end
    else
      {:error, _reason} = error -> error
      _ -> {:error, "invalid_quantity_series_chunk"}
    end
  rescue
    _exception -> {:error, "storage_error"}
  catch
    _kind, _reason -> {:error, "storage_error"}
  end

  def prepare_records(records, 3) when is_list(records) do
    records
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], []}, fn {record, ordinal}, {:ok, prepared, bindings} ->
      case prepare_record(record, ordinal) do
        {:ok, next_record, nil} ->
          {:cont, {:ok, [next_record | prepared], bindings}}

        {:ok, next_record, binding} ->
          {:cont, {:ok, [next_record | prepared], [binding | bindings]}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, prepared, bindings} -> {:ok, Enum.reverse(prepared), Enum.reverse(bindings)}
      error -> error
    end
  end

  def prepare_records(records, schema_version)
      when is_list(records) and schema_version in [1, 2],
      do: {:ok, records, []}

  def prepare_records(_records, _schema_version), do: {:error, "invalid_record_count"}

  def complete_bindings([], _receipt), do: :ok

  def complete_bindings(bindings, %{"id" => batch_id, "operation" => operation})
      when is_list(bindings) and is_integer(batch_id) and operation in ["accepted", "duplicate"] do
    case Repo.transaction(
           fn -> Enum.each(bindings, &complete_binding!(&1, batch_id, operation)) end,
           mode: :immediate
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, normalize_error(reason)}
    end
  rescue
    _exception -> {:error, "storage_error"}
  end

  def complete_bindings(_bindings, _receipt), do: {:error, "storage_error"}

  def tombstone_records(records) when is_list(records) do
    external_ids =
      records
      |> Enum.filter(&quantity_tombstone?/1)
      |> Enum.map(&String.downcase(&1["uuid"]))
      |> Enum.uniq()

    case external_ids do
      [] ->
        :ok

      _ids ->
        case Repo.transaction(
               fn ->
                 case source_instance_id() do
                   nil ->
                     :ok

                   source_instance_id ->
                     Enum.each(external_ids, &tombstone!(&1, source_instance_id))
                 end
               end,
               mode: :immediate
             ) do
          {:ok, _result} -> :ok
          {:error, reason} -> {:error, normalize_error(reason)}
        end
    end
  rescue
    _exception -> {:error, "storage_error"}
  end

  def tombstone_records(_records), do: {:error, "storage_error"}

  @doc false
  def prune_stale_staging(opts \\ [])

  def prune_stale_staging(opts) when is_list(opts) do
    now = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    limit = Keyword.get(opts, :limit, 50)

    if is_integer(now) and now >= 0 and is_integer(limit) and limit > 0 and limit <= 500 do
      case Repo.transaction(
             fn ->
               stale_ids =
                 query_maps(
                   """
                   SELECT id
                   FROM health_apple_quantity_series
                   WHERE status IN ('staging', 'validated')
                     AND source_object_id IS NULL AND updated_at < ?
                   ORDER BY updated_at, id
                   LIMIT ?
                   """,
                   [now - @staging_ttl_ms, limit]
                 )

               Enum.each(stale_ids, &delete_staging!(&1["id"]))
               length(stale_ids)
             end,
             mode: :immediate
           ) do
        {:ok, count} -> {:ok, count}
        {:error, _reason} -> {:error, "storage_error"}
      end
    else
      {:error, "invalid_cleanup_options"}
    end
  rescue
    _exception -> {:error, "storage_error"}
  catch
    _kind, _reason -> {:error, "storage_error"}
  end

  def prune_stale_staging(_opts), do: {:error, "invalid_cleanup_options"}

  defp prepare_record(%{"kind" => "quantity", "count" => count} = record, ordinal)
       when is_integer(count) and count > 1 do
    with {:ok, header} <- Normalizer.quantity_series_header(record),
         {:ok, finalized} <- finalized_manifest(header) do
      binding = %{
        series_id: finalized.series_id,
        ordinal: ordinal,
        external_id: header.external_id,
        header_hash: header.header_hash,
        series_hash: finalized.manifest["series_hash"]
      }

      {:ok, Map.put(record, "series_ref", finalized.manifest), binding}
    end
  end

  defp prepare_record(record, _ordinal), do: {:ok, record, nil}

  defp persist_chunk(
         installation_ref,
         header,
         chunk_index,
         point_offset,
         normalized_points,
         points_json
       ) do
    point_count = length(normalized_points)
    points_hash = CanonicalHash.sha256(normalized_points)
    first = hd(normalized_points)
    last = List.last(normalized_points)

    {:ok, first_started_at, _offset} = DateTime.from_iso8601(first["start_at"])
    {:ok, last_started_at, _offset} = DateTime.from_iso8601(last["start_at"])

    result =
      case prune_stale_staging(limit: 500) do
        {:ok, _count} ->
          persist_chunk_once(
            installation_ref,
            header,
            chunk_index,
            point_offset,
            point_count,
            points_hash,
            points_json,
            first_started_at,
            last_started_at
          )

        {:error, _reason} ->
          {:error, :storage_error}
      end

    result =
      case result do
        {:error, :quantity_series_source_capacity} ->
          # Capacity cleanup must commit independently of the retried intake.
          # Otherwise a second capacity failure rolls the deletion back and a
          # set of old staging rows can hold the source quota forever.
          case prune_stale_staging(limit: 500) do
            {:ok, count} when count > 0 ->
              persist_chunk_once(
                installation_ref,
                header,
                chunk_index,
                point_offset,
                point_count,
                points_hash,
                points_json,
                first_started_at,
                last_started_at
              )

            _other ->
              result
          end

        _other ->
          result
      end

    case result do
      {:ok, receipt} -> {:ok, receipt}
      {:error, reason} -> {:error, normalize_error(reason)}
    end
  end

  defp persist_chunk_once(
         installation_ref,
         header,
         chunk_index,
         point_offset,
         point_count,
         points_hash,
         points_json,
         first_started_at,
         last_started_at
       ) do
    Repo.transaction(
      fn ->
        now = System.system_time(:millisecond)
        source_instance_id = ensure_source_instance!(now)
        reject_tombstoned!(source_instance_id, header.external_id)

        ensure_manifest!(source_instance_id, installation_ref, header)
        manifest = manifest!(source_instance_id, header.external_id)
        validate_staging_manifest!(manifest, header)

        existing =
          query_maps(
            """
            SELECT chunk_index, point_offset, point_count, points_hash
            FROM health_apple_quantity_series_chunks
            WHERE series_id = ? AND chunk_index = ?
            """,
            [manifest["id"], chunk_index]
          )

        case existing do
          [] ->
            if manifest["status"] != "staging" do
              Repo.rollback(:quantity_series_finalized)
            end

            [progress] = staging_progress(manifest["id"])

            if chunk_index > progress["chunk_count"] or
                 point_offset > progress["point_count"] do
              Repo.rollback(:quantity_series_prefix_missing)
            end

            if chunk_index != progress["chunk_count"] or
                 point_offset != progress["point_count"] do
              Repo.rollback(:quantity_series_chunk_conflict)
            end

            ensure_transport_prefix!(
              manifest["id"],
              installation_ref,
              progress["chunk_count"]
            )

            enforce_staging_quota!(
              source_instance_id,
              progress,
              byte_size(points_json)
            )

            Repo.query!(
              """
              INSERT INTO health_apple_quantity_series_chunks (
                series_id, chunk_index, point_offset, point_count, points_hash, points_json,
                first_started_at_us, last_started_at_us, received_at
              ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
              """,
              [
                manifest["id"],
                chunk_index,
                point_offset,
                point_count,
                points_hash,
                points_json,
                DateTime.to_unix(first_started_at, :microsecond),
                DateTime.to_unix(last_started_at, :microsecond),
                now
              ]
            )

            record_transport!(manifest["id"], chunk_index, installation_ref, now)

            Repo.query!(
              """
              UPDATE health_apple_quantity_series
              SET updated_at = ?
              WHERE id = ? AND status = 'staging'
              """,
              [now, manifest["id"]]
            )

            chunk_receipt("accepted", chunk_index, point_offset, point_count)

          [stored] ->
            if stored["chunk_index"] == chunk_index and
                 stored["point_offset"] == point_offset and
                 stored["point_count"] == point_count and
                 stored["points_hash"] == points_hash do
              if manifest["status"] == "staging" do
                record_transport!(manifest["id"], chunk_index, installation_ref, now)
              end

              chunk_receipt("duplicate", chunk_index, point_offset, point_count)
            else
              Repo.rollback(:quantity_series_chunk_conflict)
            end

          _conflict ->
            Repo.rollback(:quantity_series_chunk_conflict)
        end
      end,
      mode: :immediate
    )
  end

  # A complete upload no longer consumes incomplete-staging capacity while it
  # waits for the containing parent batch. This is deliberately synchronous:
  # the next client lane cannot observe the successful final-chunk receipt
  # before the reservation has been released. The parent POST still owns the
  # source-object binding and accepted/projected receipt semantics.
  defp maybe_validate_complete(header, point_offset, point_count) do
    if point_offset + point_count == header.expected_point_count do
      # The chunk is already durable. A validation failure remains observable
      # on the parent POST and must not turn an accepted PUT into an ambiguous
      # transport retry.
      _result = finalized_manifest(header)
      :ok
    else
      :ok
    end
  end

  defp finalized_manifest(header) do
    with {:ok, snapshot} <- manifest_snapshot(header),
         {:ok, series_hash} <- snapshot_series_hash(snapshot),
         {:ok, manifest} <- compare_and_finalize(header, snapshot, series_hash) do
      {:ok, manifest}
    else
      {:error, reason} when is_atom(reason) -> {:error, normalize_error(reason)}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _error -> {:error, "storage_error"}
    end
  rescue
    _exception -> {:error, "storage_error"}
  catch
    _kind, _reason -> {:error, "storage_error"}
  end

  defp manifest_snapshot(header) do
    case Repo.transaction(fn -> manifest_snapshot!(header) end) do
      {:ok, snapshot} -> {:ok, snapshot}
      {:error, reason} -> {:error, reason}
    end
  end

  defp manifest_snapshot!(header) do
    source_instance_id = source_instance_id() || Repo.rollback(:quantity_series_incomplete)
    manifest = manifest!(source_instance_id, header.external_id)
    validate_manifest_header!(manifest, header)

    unless replayable_tombstoned_manifest?(manifest) do
      reject_tombstoned!(source_instance_id, header.external_id)

      if manifest["status"] == "tombstoned" do
        Repo.rollback(:source_object_tombstoned)
      end
    end

    [summary] =
      query_maps(
        """
        SELECT COUNT(*) AS chunk_count, MIN(chunk_index) AS min_index,
               MAX(chunk_index) AS max_index,
               COALESCE(SUM(point_count), 0) AS point_count
        FROM health_apple_quantity_series_chunks
        WHERE series_id = ?
        """,
        [manifest["id"]]
      )

    if summary["chunk_count"] == 0 or summary["min_index"] != 0 or
         summary["max_index"] != summary["chunk_count"] - 1 or
         summary["point_count"] != header.expected_point_count do
      Repo.rollback(:quantity_series_incomplete)
    end

    [offset_errors] =
      query_maps(
        """
        SELECT COUNT(*) AS error_count
        FROM (
          SELECT chunk_index, point_offset,
                 LAG(point_offset + point_count) OVER (ORDER BY chunk_index) AS previous_end
          FROM health_apple_quantity_series_chunks
          WHERE series_id = ?
        ) ordered
        WHERE (chunk_index = 0 AND point_offset != 0)
           OR (chunk_index > 0 AND point_offset != previous_end)
        """,
        [manifest["id"]]
      )

    if offset_errors["error_count"] != 0 do
      Repo.rollback(:quantity_series_incomplete)
    end

    [order_errors] =
      query_maps(
        """
        SELECT COUNT(*) AS error_count
        FROM (
          SELECT chunk_index, first_started_at_us,
                 LAG(last_started_at_us) OVER (ORDER BY chunk_index) AS previous_last_started_at_us
          FROM health_apple_quantity_series_chunks
          WHERE series_id = ?
        ) ordered
        WHERE chunk_index > 0 AND previous_last_started_at_us > first_started_at_us
        """,
        [manifest["id"]]
      )

    if order_errors["error_count"] != 0 do
      Repo.rollback(:invalid_quantity_series_order)
    end

    %{
      series_id: manifest["id"],
      source_instance_id: source_instance_id,
      chunk_count: summary["chunk_count"],
      max_index: summary["max_index"],
      point_count: summary["point_count"],
      stored_hash: manifest["series_hash"]
    }
  end

  defp snapshot_series_hash(%{stored_hash: stored_hash}) when is_binary(stored_hash),
    do: {:ok, stored_hash}

  defp snapshot_series_hash(snapshot) do
    notify_hash_observer(snapshot)
    context = :crypto.hash_init(:sha256)
    context = :crypto.hash_update(context, "[")

    {context, chunk_count, point_count} =
      hash_chunk_page(snapshot.series_id, snapshot.max_index, -1, context, true, 0, 0)

    if chunk_count != snapshot.chunk_count or point_count != snapshot.point_count do
      {:error, :quantity_series_changed}
    else
      context = :crypto.hash_update(context, "]")
      {:ok, context |> :crypto.hash_final() |> Base.encode16(case: :lower)}
    end
  end

  defp hash_chunk_page(
         series_id,
         max_index,
         after_index,
         context,
         first_chunk?,
         chunk_count,
         point_count
       ) do
    rows =
      query_maps(
        """
        SELECT chunk_index, point_count, points_hash, points_json
        FROM health_apple_quantity_series_chunks
        WHERE series_id = ? AND chunk_index > ? AND chunk_index <= ?
        ORDER BY chunk_index
        LIMIT ?
        """,
        [series_id, after_index, max_index, @hash_page_chunks]
      )

    case rows do
      [] ->
        {context, chunk_count, point_count}

      rows ->
        {context, first_chunk?, chunk_count, point_count} =
          Enum.reduce(
            rows,
            {context, first_chunk?, chunk_count, point_count},
            fn row, {hash_context, first?, chunks, points} ->
              points_json = row["points_json"]

              if sha256_binary(points_json) != row["points_hash"] do
                raise "quantity series chunk hash mismatch"
              end

              separator = if first?, do: "", else: ","

              {
                :crypto.hash_update(hash_context, [
                  separator,
                  canonical_list_inner!(points_json)
                ]),
                false,
                chunks + 1,
                points + row["point_count"]
              }
            end
          )

        hash_chunk_page(
          series_id,
          max_index,
          List.last(rows)["chunk_index"],
          context,
          first_chunk?,
          chunk_count,
          point_count
        )
    end
  end

  defp compare_and_finalize(header, snapshot, series_hash) do
    case Repo.transaction(
           fn -> compare_and_finalize!(header, snapshot, series_hash) end,
           mode: :immediate
         ) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, reason} -> {:error, reason}
    end
  end

  defp compare_and_finalize!(header, snapshot, series_hash) do
    manifest = manifest!(snapshot.source_instance_id, header.external_id)
    validate_manifest_header!(manifest, header)
    replaying_tombstone? = replayable_tombstoned_manifest?(manifest)

    unless replaying_tombstone? do
      reject_tombstoned!(snapshot.source_instance_id, header.external_id)

      if manifest["status"] == "tombstoned" do
        Repo.rollback(:source_object_tombstoned)
      end
    end

    [progress] = staging_progress(manifest["id"])

    if manifest["id"] != snapshot.series_id or
         progress["chunk_count"] != snapshot.chunk_count or
         progress["point_count"] != snapshot.point_count or
         progress["max_index"] != snapshot.max_index do
      Repo.rollback(:quantity_series_changed)
    end

    if manifest["series_hash"] && manifest["series_hash"] != series_hash do
      Repo.rollback(:quantity_series_hash_conflict)
    end

    if replaying_tombstone? do
      if manifest["chunk_count"] != snapshot.chunk_count do
        Repo.rollback(:quantity_series_changed)
      end
    else
      now = System.system_time(:millisecond)

      result =
        Repo.query!(
          """
          UPDATE health_apple_quantity_series
          SET status = CASE WHEN status = 'complete' THEN status ELSE 'validated' END,
              chunk_count = ?, series_hash = ?, validated_at = COALESCE(validated_at, ?),
              updated_at = ?
          WHERE id = ? AND status IN ('staging', 'validated', 'complete')
          """,
          [snapshot.chunk_count, series_hash, now, now, manifest["id"]]
        )

      if result.num_rows != 1, do: Repo.rollback(:quantity_series_changed)
    end

    [transport_summary] =
      query_maps(
        """
        SELECT COUNT(DISTINCT transport_ref) AS transport_count
        FROM health_apple_quantity_series_chunk_transports
        WHERE series_id = ?
        """,
        [manifest["id"]]
      )

    %{
      series_id: manifest["id"],
      manifest: %{
        "protocol" => @protocol,
        "point_count" => header.expected_point_count,
        "chunk_count" => snapshot.chunk_count,
        "transport_count" => transport_summary["transport_count"],
        "series_hash" => series_hash
      }
    }
  end

  defp sha256_binary(binary) do
    binary
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical_list_inner!(points_json) when is_binary(points_json) do
    size = byte_size(points_json)

    if size >= 2 and binary_part(points_json, 0, 1) == "[" and
         binary_part(points_json, size - 1, 1) == "]" do
      binary_part(points_json, 1, size - 2)
    else
      raise "invalid canonical quantity series chunk"
    end
  end

  defp notify_hash_observer(snapshot) do
    case Application.get_env(:mcp, :apple_health_series_hash_observer) do
      observer when is_function(observer, 1) -> observer.(snapshot)
      _other -> :ok
    end
  end

  defp ensure_source_instance!(now) do
    source_ref = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    Repo.query!(
      """
      INSERT INTO health_source_instances (
        source_ref, connector, connection_id, status, created_at, updated_at
      ) VALUES (?, 'apple_health', ?, 'active', ?, ?)
      ON CONFLICT (connector, connection_id) DO NOTHING
      """,
      [source_ref, SourceIdentity.connection_id(), now, now]
    )

    source_instance_id() || Repo.rollback(:storage_error)
  end

  defp source_instance_id do
    query_maps(
      """
      SELECT id
      FROM health_source_instances
      WHERE connector = 'apple_health' AND connection_id = ?
      """,
      [SourceIdentity.connection_id()]
    )
    |> List.first()
    |> case do
      %{"id" => id} -> id
      nil -> nil
    end
  end

  defp ensure_manifest!(source_instance_id, installation_ref, header) do
    existing =
      query_maps(
        """
        SELECT id
        FROM health_apple_quantity_series
        WHERE source_instance_id = ? AND external_id = ?
        """,
        [source_instance_id, header.external_id]
      )

    if existing == [] do
      enforce_staging_admission!(source_instance_id)
      now = System.system_time(:millisecond)

      Repo.query!(
        """
        INSERT INTO health_apple_quantity_series (
          source_instance_id, external_id, header_hash, expected_point_count,
          status, first_transport_ref, received_at, updated_at
        ) VALUES (?, ?, ?, ?, 'staging', ?, ?, ?)
        ON CONFLICT (source_instance_id, external_id) DO NOTHING
        """,
        [
          source_instance_id,
          header.external_id,
          header.header_hash,
          header.expected_point_count,
          installation_ref,
          now,
          now
        ]
      )
    end
  end

  defp manifest!(source_instance_id, external_id) do
    query_maps(
      """
      SELECT id, source_instance_id, external_id, header_hash, expected_point_count,
             status, chunk_count, series_hash, source_object_id, validated_at,
             completed_at, tombstoned_at
      FROM health_apple_quantity_series
      WHERE source_instance_id = ? AND external_id = ?
      """,
      [source_instance_id, external_id]
    )
    |> List.first()
    |> case do
      nil -> Repo.rollback(:quantity_series_incomplete)
      manifest -> manifest
    end
  end

  defp staging_progress(series_id) do
    query_maps(
      """
      SELECT COUNT(*) AS chunk_count,
             COALESCE(SUM(point_count), 0) AS point_count,
             COALESCE(SUM(length(points_json)), 0) AS byte_count,
             MAX(chunk_index) AS max_index
      FROM health_apple_quantity_series_chunks
      WHERE series_id = ?
      """,
      [series_id]
    )
  end

  defp ensure_transport_prefix!(_series_id, _transport_ref, 0), do: :ok

  defp ensure_transport_prefix!(series_id, transport_ref, chunk_count) do
    [proof] =
      query_maps(
        """
        SELECT COUNT(*) AS proof_count
        FROM health_apple_quantity_series_chunk_transports
        WHERE series_id = ? AND transport_ref = ? AND chunk_index < ?
        """,
        [series_id, transport_ref, chunk_count]
      )

    if proof["proof_count"] != chunk_count do
      Repo.rollback(:quantity_series_prefix_missing)
    end
  end

  defp record_transport!(series_id, chunk_index, transport_ref, now) do
    Repo.query!(
      """
      INSERT INTO health_apple_quantity_series_chunk_transports (
        series_id, chunk_index, transport_ref, first_seen_at, last_seen_at
      ) VALUES (?, ?, ?, ?, ?)
      ON CONFLICT (series_id, chunk_index, transport_ref)
      DO UPDATE SET last_seen_at = excluded.last_seen_at
      """,
      [series_id, chunk_index, transport_ref, now, now]
    )
  end

  defp enforce_staging_quota!(source_instance_id, progress, next_chunk_bytes) do
    limits = staging_limits()
    series_byte_ceiling = series_byte_ceiling(limits)

    if progress["chunk_count"] + 1 > limits.series_chunks or
         progress["byte_count"] + next_chunk_bytes > series_byte_ceiling do
      Repo.rollback(:quantity_series_too_large)
    end

    [source_usage] =
      query_maps(
        """
        SELECT COUNT(DISTINCT series.id) AS series_count,
               COALESCE(SUM(length(chunk.points_json)), 0) AS byte_count
        FROM health_apple_quantity_series series
        LEFT JOIN health_apple_quantity_series_chunks chunk ON chunk.series_id = series.id
        WHERE series.source_instance_id = ? AND series.status = 'staging'
        """,
        [source_instance_id]
      )

    if source_usage["series_count"] > limits.source_series or
         source_usage["byte_count"] + next_chunk_bytes > limits.source_bytes do
      Repo.rollback(:quantity_series_source_capacity)
    end
  end

  # Admission reserves the complete effective per-series byte ceiling before a
  # first chunk is accepted. Therefore every admitted partial series can reach
  # its final chunk without competing for the last bytes with another lane.
  # Fully uploaded and hash-validated series release this reservation before
  # their final PUT returns; source-object binding still happens in the parent
  # batch transaction.
  defp enforce_staging_admission!(source_instance_id) do
    limits = staging_limits()
    reservation = series_byte_ceiling(limits)

    [source_usage] =
      query_maps(
        """
        SELECT COUNT(DISTINCT series.id) AS series_count,
               COALESCE(SUM(length(chunk.points_json)), 0) AS byte_count
        FROM health_apple_quantity_series series
        LEFT JOIN health_apple_quantity_series_chunks chunk ON chunk.series_id = series.id
        WHERE series.source_instance_id = ? AND series.status = 'staging'
        """,
        [source_instance_id]
      )

    reserved_bytes = max(source_usage["byte_count"], source_usage["series_count"] * reservation)

    if source_usage["series_count"] + 1 > limits.source_series or
         reserved_bytes + reservation > limits.source_bytes do
      Repo.rollback(:quantity_series_source_capacity)
    end
  end

  # If the source ceiling is tighter than the nominal per-series ceiling, a
  # single series can never exceed it. Report that permanent condition as 413,
  # not as a retryable source-capacity 429 that can never make progress.
  defp series_byte_ceiling(limits), do: min(limits.series_bytes, limits.source_bytes)

  defp staging_limits do
    hard = %{
      series_bytes: @hard_max_staging_bytes_per_series,
      series_chunks: @hard_max_staging_chunks_per_series,
      source_bytes: @hard_max_staging_bytes_per_source,
      source_series: @hard_max_staging_series_per_source
    }

    configured = Application.get_env(:mcp, :apple_health_series_staging_limits, %{})

    Map.new(hard, fn {key, hard_limit} ->
      configured_limit = if is_map(configured), do: configured[key], else: nil

      limit =
        if is_integer(configured_limit) and configured_limit > 0,
          do: min(configured_limit, hard_limit),
          else: hard_limit

      {key, limit}
    end)
  end

  defp delete_staging!(series_id) do
    Repo.query!(
      "DELETE FROM health_apple_quantity_series_chunk_transports WHERE series_id = ?",
      [series_id]
    )

    Repo.query!("DELETE FROM health_apple_quantity_series_chunks WHERE series_id = ?", [series_id])

    Repo.query!(
      "DELETE FROM health_apple_quantity_series WHERE id = ? AND status IN ('staging', 'validated') AND source_object_id IS NULL",
      [series_id]
    )
  end

  defp validate_staging_manifest!(manifest, header) do
    validate_manifest_header!(manifest, header)

    if manifest["status"] == "tombstoned" do
      Repo.rollback(:source_object_tombstoned)
    end
  end

  defp validate_manifest_header!(manifest, header) do
    if manifest["header_hash"] != header.header_hash or
         manifest["expected_point_count"] != header.expected_point_count do
      Repo.rollback(:quantity_series_header_conflict)
    end
  end

  defp reject_tombstoned!(source_instance_id, external_id) do
    latest =
      query_maps(
        """
        SELECT operation
        FROM health_source_objects
        WHERE source_instance_id = ? AND resource_kind = 'apple_health.quantity_sample'
          AND external_id = ?
        ORDER BY revision DESC, mapping_version DESC, id DESC
        LIMIT 1
        """,
        [source_instance_id, external_id]
      )
      |> List.first()

    if latest && latest["operation"] == "delete" do
      Repo.rollback(:source_object_tombstoned)
    end
  end

  defp complete_binding!(binding, batch_id, receipt_operation) do
    [source_object] =
      query_maps(
        """
        SELECT object.id, object.external_id
        FROM health_ingest_batch_objects batch_object
        JOIN health_source_objects object ON object.id = batch_object.source_object_id
        WHERE batch_object.batch_id = ? AND batch_object.ordinal = ?
        """,
        [batch_id, binding.ordinal]
      )

    if source_object["external_id"] != binding.external_id do
      Repo.rollback(:quantity_series_binding_conflict)
    end

    manifest =
      query_maps(
        """
        SELECT id, external_id, header_hash, series_hash, status, chunk_count,
               source_object_id, validated_at, completed_at, tombstoned_at
        FROM health_apple_quantity_series
        WHERE id = ?
        """,
        [binding.series_id]
      )
      |> List.first()

    if is_nil(manifest) or not binding_matches?(manifest, binding) do
      Repo.rollback(:quantity_series_binding_conflict)
    end

    if manifest["status"] == "tombstoned" do
      unless receipt_operation == "duplicate" and replayable_tombstoned_manifest?(manifest) and
               manifest["source_object_id"] == source_object["id"] do
        Repo.rollback(:quantity_series_binding_conflict)
      end
    else
      result =
        Repo.query!(
          """
          UPDATE health_apple_quantity_series
          SET status = 'complete', source_object_id = ?, completed_at = COALESCE(completed_at, ?),
              updated_at = ?
          WHERE id = ? AND external_id = ? AND header_hash = ? AND series_hash = ?
            AND status IN ('validated', 'complete')
          """,
          [
            source_object["id"],
            System.system_time(:millisecond),
            System.system_time(:millisecond),
            binding.series_id,
            binding.external_id,
            binding.header_hash,
            binding.series_hash
          ]
        )

      if result.num_rows != 1 do
        Repo.rollback(:quantity_series_binding_conflict)
      end
    end
  end

  defp binding_matches?(manifest, binding) do
    manifest["id"] == binding.series_id and
      manifest["external_id"] == binding.external_id and
      manifest["header_hash"] == binding.header_hash and
      manifest["series_hash"] == binding.series_hash
  end

  # A formerly complete series must remain readable long enough to reconstruct
  # the canonical parent envelope for Ingest's exact batch-hash check. This is
  # not write authority: new or changed batches still fail against the source
  # tombstone, and complete_binding!/3 permits only a duplicate receipt whose
  # original source-object binding is unchanged.
  defp replayable_tombstoned_manifest?(manifest) do
    manifest["status"] == "tombstoned" and is_integer(manifest["chunk_count"]) and
      manifest["chunk_count"] > 0 and is_binary(manifest["series_hash"]) and
      is_integer(manifest["source_object_id"]) and is_integer(manifest["validated_at"]) and
      is_integer(manifest["completed_at"]) and is_integer(manifest["tombstoned_at"])
  end

  defp tombstone!(external_id, source_instance_id) do
    now = System.system_time(:millisecond)

    Repo.query!(
      """
      UPDATE health_apple_quantity_series
      SET status = 'tombstoned', tombstoned_at = ?, updated_at = ?
      WHERE source_instance_id = ? AND external_id = ?
      """,
      [now, now, source_instance_id, external_id]
    )
  end

  defp quantity_tombstone?(%{
         "kind" => "deleted",
         "object_kind" => "quantity",
         "uuid" => uuid
       })
       when is_binary(uuid),
       do: true

  defp quantity_tombstone?(_record), do: false

  defp chunk_receipt(operation, chunk_index, point_offset, point_count) do
    %{
      "accepted" => true,
      "operation" => operation,
      "chunk_index" => chunk_index,
      "point_offset" => point_offset,
      "point_count" => point_count
    }
  end

  defp nonnegative_integer(value) when is_integer(value) and value >= 0 and value <= @max_integer,
    do: {:ok, value}

  defp nonnegative_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> nonnegative_integer(parsed)
      _ -> {:error, "invalid_chunk_index"}
    end
  end

  defp nonnegative_integer(_value), do: {:error, "invalid_chunk_index"}

  defp exact_fields(map, allowed) when is_map(map) do
    if Enum.sort(Map.keys(map)) == Enum.sort(allowed),
      do: :ok,
      else: {:error, "invalid_quantity_series_chunk"}
  end

  defp exact_fields(_map, _allowed), do: {:error, "invalid_quantity_series_chunk"}

  defp query_maps(sql, params) do
    result = Repo.query!(sql, params)
    Enum.map(result.rows, &Map.new(Enum.zip(result.columns, &1)))
  end

  defp normalize_error(:quantity_series_chunk_conflict), do: "series_chunk_conflict"
  defp normalize_error(:quantity_series_header_conflict), do: "series_header_conflict"
  defp normalize_error(:quantity_series_incomplete), do: "series_incomplete"
  defp normalize_error(:quantity_series_hash_conflict), do: "series_hash_conflict"
  defp normalize_error(:quantity_series_binding_conflict), do: "series_binding_conflict"
  defp normalize_error(:quantity_series_finalized), do: "series_finalized"
  defp normalize_error(:quantity_series_prefix_missing), do: "series_prefix_missing"
  defp normalize_error(:quantity_series_transport_conflict), do: "series_transport_conflict"

  defp normalize_error(:quantity_series_too_large), do: "series_too_large"
  defp normalize_error(:quantity_series_source_capacity), do: "series_source_capacity"

  defp normalize_error(:quantity_series_changed), do: "series_incomplete"
  defp normalize_error(:invalid_quantity_series_order), do: "invalid_quantity_series_order"
  defp normalize_error(:source_object_tombstoned), do: "source_object_tombstoned"
  defp normalize_error(:storage_error), do: "storage_error"

  defp normalize_error(_reason), do: "storage_error"
end
