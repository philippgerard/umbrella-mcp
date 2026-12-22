defmodule Mcp.Health.AppleHealth.SleepRead do
  @moduledoc """
  Bounded, cursor-paginated reads over derived Apple sleep sessions.

  Derived sessions live beside, not inside, the provider-composed sessions that
  `health.get_sessions` returns, so this read cannot change any existing WHOOP or
  Withings answer.
  """

  alias Mcp.Health.AppleHealth.SleepProjector
  alias Mcp.Health.{ReadCursor, ReadFilters}

  @tool "health.get_sleep_sessions"
  @filters ~w(source_ref producer device_ref)
  @reserved ~w(from to limit cursor coverage_state dating_state)
  @coverage_states ~w(anchored_full anchored_partial stages_only unknown)
  @dating_states ~w(wake_day inferred_from_location assumed_home_zone timezone_unknown)
  @default_limit 50
  @max_limit 200
  # A hard total per page, not a per-session budget multiplied by the page size:
  # the latter would let one page carry 100,000 segments and dwarf every other
  # bounded read in this domain.
  @max_page_segments 2_000

  def page(from, to, opts \\ %{}) do
    opts = stringify(opts)

    with {:ok, limit} <- bounded_limit(opts),
         {:ok, filters} <- ReadFilters.validate_filters(Map.drop(opts, @reserved), @filters, nil),
         {:ok, coverage} <- validate_coverage(opts),
         {:ok, dating} <- validate_dating(opts),
         :ok <- ReadFilters.validate_date_range(from, to) do
      fingerprint =
        ReadCursor.fingerprint(@tool, %{
          "from" => from,
          "to" => to,
          "filters" => filters,
          "coverage_state" => coverage,
          "dating_state" => dating
        })

      with {:ok, cursor} <-
             ReadCursor.decode(Map.get(opts, "cursor"), @tool, fingerprint, [
               :string,
               :offset,
               :offset
             ]) do
        ReadFilters.in_read_snapshot(fn ->
          run(from, to, filters, coverage, dating, limit, cursor, fingerprint)
        end)
      end
    end
  end

  defp run(from, to, filters, coverage, dating, limit, cursor, fingerprint) do
    with {:ok, device} <- resolve_device(filters) do
      case device do
        :no_match ->
          {:ok, empty(from, to, limit)}

        device ->
          rows = select_rows(from, to, filters, coverage, dating, device, limit, cursor)
          {page, overflow} = Enum.split(rows, limit)

          with {:ok, segments} <- segments(page) do
            next_cursor =
              case overflow do
                [] -> nil
                _ -> ReadCursor.encode(@tool, fingerprint, nil, keyset(List.last(page)))
              end

            {:ok,
             %{
               "from" => from,
               "to" => to,
               "limit" => limit,
               "count" => length(page),
               "origin" => "derived_apple_sleep_samples",
               "projector_version" => SleepProjector.projector_version(),
               "merge_gap_seconds" => SleepProjector.merge_gap_seconds(),
               "sessions" => Enum.map(page, &shape(&1, segments)),
               "next_cursor" => next_cursor
             }}
          end
      end
    end
  end

  defp select_rows(from, to, filters, coverage, dating, device, limit, cursor) do
    {policy_sql, policy_params} = policy_filter(filters, coverage, dating, device)
    {keyset_sql, keyset_params} = keyset_filter(cursor)

    ReadFilters.query_maps(
      """
      SELECT s.id, s.session_key, s.window_date, s.sleep_day, s.dating_state, s.timezone,
             s.started_at, s.ended_at, s.started_at_us, s.container_state, s.stage_state,
             s.coverage_state, s.completeness, s.resolution_state,
             s.in_bed_duration_s, s.asleep_duration_s, s.awake_duration_s,
             s.segment_count, s.unmapped_segment_count, s.overlap_conflict_count, s.gap_count,
             s.lineage_group, s.lineage_conflict_group_count, s.input_count,
             s.projector_version, s.input_hash, s.producer, s.device_id,
             si.source_ref, si.connector
      FROM health_apple_sleep_sessions s
      JOIN health_source_instances si ON si.id = s.source_instance_id
      WHERE s.projector_version = ?
        AND s.window_date BETWEEN ? AND ?#{policy_sql}#{keyset_sql}
      ORDER BY s.window_date, s.started_at_us, s.id
      LIMIT ?
      """,
      [SleepProjector.projector_version(), from, to] ++
        policy_params ++ keyset_params ++ [limit + 1]
    )
  end

  defp segments([]), do: {:ok, %{}}

  defp segments(rows) do
    ids = Enum.map(rows, & &1["id"])
    placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

    segments =
      ReadFilters.query_maps(
        """
        SELECT session_id, ordinal, canonical_label, started_at, ended_at, contained
        FROM health_apple_sleep_session_segments
        WHERE session_id IN (#{placeholders})
        ORDER BY session_id, ordinal
        LIMIT ?
        """,
        ids ++ [@max_page_segments + 1]
      )

    with :ok <- ReadFilters.within_limit(segments, @max_page_segments, :sleep_segments) do
      {:ok,
       segments
       |> Enum.group_by(& &1["session_id"])
       |> Map.new(fn {session_id, rows} ->
         {session_id,
          Enum.map(rows, fn row ->
            %{
              "canonical_label" => row["canonical_label"],
              "started_at" => row["started_at"],
              "ended_at" => row["ended_at"],
              "contained_in_anchor" => row["contained"] == 1
            }
          end)}
       end)}
    end
  end

  defp shape(row, segments) do
    %{
      "session_key" => row["session_key"],
      "origin" => "derived_apple_sleep_samples",
      "sleep_day" => row["sleep_day"],
      "dating_state" => row["dating_state"],
      "timezone" => row["timezone"],
      "started_at" => row["started_at"],
      "ended_at" => row["ended_at"],
      "time_semantics" => "sleep_day",
      "container_state" => row["container_state"],
      "stage_state" => row["stage_state"],
      "coverage_state" => row["coverage_state"],
      "completeness" => row["completeness"],
      "resolution_state" => row["resolution_state"],
      "in_bed_duration_s" => row["in_bed_duration_s"],
      "asleep_duration_s" => row["asleep_duration_s"],
      "awake_duration_s" => row["awake_duration_s"],
      "segment_count" => row["segment_count"],
      "unmapped_segment_count" => row["unmapped_segment_count"],
      "overlap_conflict_count" => row["overlap_conflict_count"],
      "gap_count" => row["gap_count"],
      "lineage_group" => row["lineage_group"],
      "lineage_conflict_group_count" => row["lineage_conflict_group_count"],
      "input_count" => row["input_count"],
      "projector_version" => row["projector_version"],
      "input_hash" => row["input_hash"],
      "segments" => Map.get(segments, row["id"], []),
      "source" => ReadFilters.source(row, [])
    }
  end

  # ── filters ─────────────────────────────────────────────────────────────────

  defp policy_filter(filters, coverage, dating, device) do
    clauses =
      [
        clause(Map.get(filters, "source_ref"), "si.source_ref = ?"),
        clause(Map.get(filters, "producer"), "s.producer = ?"),
        clause(coverage, "s.coverage_state = ?"),
        clause(dating, "s.dating_state = ?")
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
    {" AND s.source_instance_id = ? AND s.producer = ? AND s.device_id = ?",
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
            SELECT DISTINCT s.source_instance_id, s.producer, s.device_id, si.source_ref
            FROM health_apple_sleep_sessions s
            JOIN health_source_instances si ON si.id = s.source_instance_id
            WHERE s.device_id != ''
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

  defp keyset_filter(nil), do: {"", []}

  defp keyset_filter(%{keyset: [window_date, started_at_us, id]}) do
    {"""
      AND (s.window_date > ?
             OR (s.window_date = ? AND s.started_at_us > ?)
             OR (s.window_date = ? AND s.started_at_us = ? AND s.id > ?))
     """, [window_date, window_date, started_at_us, window_date, started_at_us, id]}
  end

  defp keyset(row), do: [row["window_date"], row["started_at_us"], row["id"]]

  defp empty(from, to, limit) do
    %{
      "from" => from,
      "to" => to,
      "limit" => limit,
      "count" => 0,
      "origin" => "derived_apple_sleep_samples",
      "projector_version" => SleepProjector.projector_version(),
      "merge_gap_seconds" => SleepProjector.merge_gap_seconds(),
      "sessions" => [],
      "next_cursor" => nil
    }
  end

  # Excluding a dating basis at read time is what makes an assumed date
  # reversible without a projector rebuild: a caller that does not want guessed
  # dates asks for the basis it trusts.
  defp validate_dating(opts) do
    case Map.get(opts, "dating_state") do
      nil -> {:ok, nil}
      value when value in @dating_states -> {:ok, value}
      _ -> {:error, "invalid_dating_state"}
    end
  end

  defp validate_coverage(opts) do
    case Map.get(opts, "coverage_state") do
      nil -> {:ok, nil}
      value when value in @coverage_states -> {:ok, value}
      _ -> {:error, "invalid_coverage_state"}
    end
  end

  defp bounded_limit(opts) do
    case Map.get(opts, "limit") do
      nil -> {:ok, @default_limit}
      value when is_integer(value) and value >= 1 and value <= @max_limit -> {:ok, value}
      _ -> {:error, "invalid_limit: 1..#{@max_limit}"}
    end
  end

  defp stringify(opts) when is_map(opts),
    do: Map.new(opts, fn {key, value} -> {to_string(key), value} end)

  defp stringify(_opts), do: %{}
end
