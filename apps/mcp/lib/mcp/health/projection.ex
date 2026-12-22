defmodule Mcp.Health.Projection do
  @moduledoc false

  alias Mcp.Health.{CanonicalHash, MetricCatalog}
  alias Mcp.Repos.Health, as: Repo

  @projector_version 1

  def projector_version, do: @projector_version

  def insert_children!(source_object_id, envelope) do
    observation_count = insert_observations!(source_object_id, envelope["observations"] || [])

    {session_count, segment_count} =
      insert_sessions!(source_object_id, envelope["sessions"] || [])

    assessment_count = insert_assessments!(source_object_id, envelope["assessments"] || [])

    observation_count + session_count + segment_count + assessment_count
  end

  def affected_keys_for_object(source_object_id) do
    query_maps(
      """
      SELECT so.source_instance_id, so.producer, so.device_id, o.metric_id, o.method,
             o.local_date, o.time_semantics
      FROM health_observations o
      JOIN health_source_objects so ON so.id = o.source_object_id
      WHERE so.id = ?
      """,
      [source_object_id]
    )
    |> Enum.map(&key_from_row/1)
  end

  def rebuild!(keys) do
    keys
    |> Enum.uniq()
    |> Enum.each(&rebuild_one!/1)
  end

  defp insert_observations!(source_object_id, observations) do
    Enum.each(observations, fn observation ->
      Repo.query!(
        """
        INSERT INTO health_observations (
          source_object_id, observation_key, metric_id, value, unit, method,
          started_at, ended_at, local_date, time_semantics, completeness
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
          source_object_id,
          observation["key"],
          observation["metric_id"],
          observation["value"],
          observation["unit"],
          observation["method"],
          observation["started_at"],
          observation["ended_at"],
          observation["local_date"],
          observation["time_semantics"],
          observation["completeness"]
        ]
      )
    end)

    length(observations)
  end

  defp insert_sessions!(source_object_id, sessions) do
    Enum.reduce(sessions, {0, 0}, fn session, {session_count, segment_count} ->
      %{rows: [[session_id]]} =
        Repo.query!(
          """
          INSERT INTO health_sessions (
            source_object_id, session_key, session_kind, canonical_type, provider_type,
            started_at, ended_at, local_date, time_semantics, completeness
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          RETURNING id
          """,
          [
            source_object_id,
            session["key"],
            session["session_kind"],
            session["canonical_type"],
            session["provider_type"],
            session["started_at"],
            session["ended_at"],
            session["local_date"],
            session["time_semantics"],
            session["completeness"]
          ]
        )

      segments = session["segments"] || []

      Enum.each(segments, fn segment ->
        Repo.query!(
          """
          INSERT INTO health_session_segments (
            session_id, segment_key, segment_kind, canonical_label, provider_label,
            started_at, ended_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?)
          """,
          [
            session_id,
            segment["key"],
            segment["segment_kind"],
            segment["canonical_label"],
            segment["provider_label"],
            segment["started_at"],
            segment["ended_at"]
          ]
        )
      end)

      {session_count + 1, segment_count + length(segments)}
    end)
  end

  defp insert_assessments!(source_object_id, assessments) do
    Enum.each(assessments, fn assessment ->
      Repo.query!(
        """
        INSERT INTO health_provider_assessments (
          source_object_id, assessment_key, assessment_id, state, value, unit,
          period_start, period_end, local_date, time_semantics, completeness
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
          source_object_id,
          assessment["key"],
          assessment["assessment_id"],
          assessment["state"],
          assessment["value"],
          assessment["unit"],
          assessment["period_start"],
          assessment["period_end"],
          assessment["local_date"],
          assessment["time_semantics"],
          assessment["completeness"]
        ]
      )
    end)

    length(assessments)
  end

  defp rebuild_one!(key) do
    rows = projection_inputs(key)

    if rows == [] do
      delete_projection!(key)
    else
      {:ok, aggregation} = MetricCatalog.aggregation(key.metric_id, key.method)
      conflict_groups = lineage_conflict_groups(rows)

      {resolution_state, value, completeness, effective_rows} =
        if conflict_groups == [] do
          selected_rows = effective_rows(rows, aggregation)

          {
            "resolved",
            aggregate(selected_rows, aggregation),
            conservative_completeness(selected_rows),
            selected_rows
          }
        else
          {"lineage_conflict", nil, "unknown", rows}
        end

      input_hash =
        effective_rows
        |> Enum.map(fn row ->
          [
            row["source_hash"],
            row["payload_hash"],
            row["observation_key"]
          ]
        end)
        |> CanonicalHash.sha256()

      now = System.system_time(:millisecond)

      %{rows: [[projection_id]]} =
        Repo.query!(
          """
          INSERT INTO health_daily_projections (
            source_instance_id, producer, device_id, metric_id, method, local_date,
            time_semantics, value, unit, completeness, projector_version, input_hash,
            resolution_state, lineage_conflict_group_count, computed_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT (
            source_instance_id, producer, device_id, metric_id, method,
            local_date, time_semantics, projector_version
          ) DO UPDATE SET
            value=excluded.value, unit=excluded.unit, completeness=excluded.completeness,
            resolution_state=excluded.resolution_state,
            lineage_conflict_group_count=excluded.lineage_conflict_group_count,
            input_hash=excluded.input_hash, computed_at=excluded.computed_at,
            updated_at=CAST(unixepoch('subsec') * 1000 AS INTEGER)
          RETURNING id
          """,
          [
            key.source_instance_id,
            key.producer,
            key.device_id,
            key.metric_id,
            key.method,
            key.local_date,
            key.time_semantics,
            value,
            hd(rows)["unit"],
            completeness,
            @projector_version,
            input_hash,
            resolution_state,
            length(conflict_groups),
            now
          ]
        )

      Repo.query!("DELETE FROM health_daily_projection_inputs WHERE projection_id = ?", [
        projection_id
      ])

      effective_rows
      |> Enum.map(& &1["source_object_id"])
      |> Enum.uniq()
      |> Enum.each(fn source_object_id ->
        Repo.query!(
          "INSERT INTO health_daily_projection_inputs (projection_id, source_object_id) VALUES (?, ?)",
          [projection_id, source_object_id]
        )
      end)
    end
  end

  defp projection_inputs(key) do
    query_maps(
      """
      SELECT o.value, o.unit, o.completeness, o.observation_key, o.started_at, o.ended_at,
             o.id AS observation_id, so.id AS source_object_id, so.revision,
             so.source_hash, so.payload_hash, so.resource_kind, so.lineage_key
      FROM health_observations o
      JOIN health_source_objects so ON so.id = o.source_object_id
      WHERE so.is_current = 1
        AND so.projection_state = 'projected'
        AND so.source_instance_id = ?
        AND so.producer = ?
        AND so.device_id = ?
        AND o.metric_id = ?
        AND o.method = ?
        AND o.local_date = ?
        AND o.time_semantics = ?
      ORDER BY unixepoch(COALESCE(o.ended_at, o.started_at), 'subsec'), so.revision, o.id
      """,
      [
        key.source_instance_id,
        key.producer,
        key.device_id,
        key.metric_id,
        key.method,
        key.local_date,
        key.time_semantics
      ]
    )
  end

  defp delete_projection!(key) do
    Repo.query!(
      """
      DELETE FROM health_daily_projections
      WHERE source_instance_id = ? AND producer = ? AND device_id = ?
        AND metric_id = ? AND method = ? AND local_date = ? AND time_semantics = ?
        AND projector_version = ?
      """,
      [
        key.source_instance_id,
        key.producer,
        key.device_id,
        key.metric_id,
        key.method,
        key.local_date,
        key.time_semantics,
        @projector_version
      ]
    )
  end

  defp aggregate(rows, "sum"), do: Enum.reduce(rows, 0.0, &(&1["value"] + &2))

  defp aggregate(rows, "average") do
    Enum.reduce(rows, 0.0, &(&1["value"] + &2)) / length(rows)
  end

  defp aggregate(rows, "latest"), do: List.last(rows)["value"]

  defp effective_rows(rows, "latest"), do: [List.last(rows)]
  defp effective_rows(rows, _aggregation), do: rows

  defp conservative_completeness(rows) do
    states = rows |> Enum.map(& &1["completeness"]) |> Enum.uniq()

    cond do
      length(states) == 1 -> hd(states)
      "unknown" in states -> "unknown"
      "stale" in states and "partial" in states -> "unknown"
      "partial" in states -> "partial"
      "stale" in states -> "stale"
      true -> "complete"
    end
  end

  defp lineage_conflict_groups(rows) do
    rows
    |> Enum.reject(&is_nil(&1["lineage_key"]))
    |> Enum.group_by(&[&1["resource_kind"], &1["lineage_key"]])
    |> Enum.filter(fn {_identity, claimed_rows} ->
      claimed_rows
      |> Enum.map(& &1["source_object_id"])
      |> Enum.uniq()
      |> length() > 1
    end)
  end

  defp key_from_row(row) do
    %{
      source_instance_id: row["source_instance_id"],
      producer: row["producer"],
      device_id: row["device_id"],
      metric_id: row["metric_id"],
      method: row["method"],
      local_date: row["local_date"],
      time_semantics: row["time_semantics"]
    }
  end

  defp query_maps(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end
end
