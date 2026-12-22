defmodule Mcp.Health.AppleHealth.ScanReport do
  @moduledoc """
  Durable store for the companion's self-reported scan progress.

  A scan report is a **claim**, not evidence. HealthKit deliberately makes a
  denied read indistinguishable from an absence of data, and its deletion
  records are temporary, so no client can prove it observed a complete history.
  The report therefore never contributes to a server-authoritative count and can
  never raise a completeness claim; it only lets the operator see what the device
  believes about its own query lanes.

  The current intake bearer is shared across installations and has no per-device
  pairing or revocation, so a report is attributable to an installation
  pseudonym rather than authenticated to one. That is exactly why it is kept in
  its own labelled block.
  """

  alias Mcp.Health.AppleHealth.SourceIdentity
  alias Mcp.Health.ReadFilters
  alias Mcp.Repos.Health, as: Repo

  @schema_version 1
  @connector "apple_health"
  @report_fields ~w(schema_version reported_at lanes)
  @lane_fields ~w(lane scan_state baseline_available discovered_record_count
                  confirmed_record_count open_record_count
                  resolved_without_confirmation_count catch_up_complete)
  @scan_states ~w(scanning paused caught_up)
  @max_lanes 16
  @max_installations 8
  @max_count 1_000_000_000

  @doc """
  Record one bounded scan report for an installation.

  Returns per-lane dispositions so an exact replay is idempotent and an
  out-of-order delivery is visibly discarded instead of silently rewriting
  newer state.
  """
  def put_report(report, installation_id) do
    with {:ok, transport_ref} <- SourceIdentity.installation_ref(installation_id),
         {:ok, reported_at} <- validate_report(report),
         {:ok, lanes} <- validate_lanes(report["lanes"]) do
      persist(lanes, transport_ref, reported_at)
    end
  rescue
    _error -> {:error, %{"code" => "scan_report_failed"}}
  end

  defp persist(lanes, transport_ref, reported_at) do
    now = System.system_time(:millisecond)

    Repo.transaction(
      fn ->
        source_instance_id = ensure_source_instance!(now)

        dispositions =
          Enum.map(lanes, fn lane ->
            record_lane!(source_instance_id, transport_ref, lane, reported_at, now)
          end)

        prune_installations!(source_instance_id)
        dispositions
      end,
      mode: :immediate
    )
    |> case do
      {:ok, dispositions} -> {:ok, %{"accepted" => true, "lanes" => dispositions}}
      {:error, reason} when is_atom(reason) -> {:error, %{"code" => Atom.to_string(reason)}}
      {:error, _reason} -> {:error, %{"code" => "scan_report_failed"}}
    end
  end

  defp record_lane!(source_instance_id, transport_ref, lane, reported_at, now) do
    existing =
      ReadFilters.query_maps(
        """
        SELECT id, report_seq, reported_at, scan_state, baseline_available,
               discovered_record_count, confirmed_record_count, open_record_count,
               resolved_without_confirmation_count, catch_up_complete
        FROM health_intake_scan_reports
        WHERE source_instance_id = ? AND transport_ref = ? AND lane = ?
        """,
        [source_instance_id, transport_ref, lane["lane"]]
      )
      |> List.first()

    cond do
      is_nil(existing) ->
        insert_lane!(source_instance_id, transport_ref, lane, reported_at, now, 1)
        disposition(lane, "recorded", 1)

      existing["reported_at"] > reported_at ->
        # A delivery that lost a race must never rewrite newer device state.
        disposition(lane, "stale", existing["report_seq"])

      unchanged?(existing, lane, reported_at) ->
        disposition(lane, "duplicate", existing["report_seq"])

      true ->
        seq = existing["report_seq"] + 1
        update_lane!(existing["id"], lane, reported_at, now, seq)
        disposition(lane, "recorded", seq)
    end
  end

  defp unchanged?(existing, lane, reported_at) do
    existing["reported_at"] == reported_at and
      existing["scan_state"] == lane["scan_state"] and
      existing["baseline_available"] == flag(lane["baseline_available"]) and
      existing["discovered_record_count"] == lane["discovered_record_count"] and
      existing["confirmed_record_count"] == lane["confirmed_record_count"] and
      existing["open_record_count"] == lane["open_record_count"] and
      existing["resolved_without_confirmation_count"] ==
        lane["resolved_without_confirmation_count"] and
      existing["catch_up_complete"] == flag(lane["catch_up_complete"])
  end

  defp insert_lane!(source_instance_id, transport_ref, lane, reported_at, now, seq) do
    Repo.query!(
      """
      INSERT INTO health_intake_scan_reports (
        source_instance_id, transport_ref, lane, scan_state, baseline_available,
        discovered_record_count, confirmed_record_count, open_record_count,
        resolved_without_confirmation_count, catch_up_complete,
        report_seq, reported_at, received_at, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        source_instance_id,
        transport_ref,
        lane["lane"],
        lane["scan_state"],
        flag(lane["baseline_available"]),
        lane["discovered_record_count"],
        lane["confirmed_record_count"],
        lane["open_record_count"],
        lane["resolved_without_confirmation_count"],
        flag(lane["catch_up_complete"]),
        seq,
        reported_at,
        now,
        now,
        now
      ]
    )
  end

  defp update_lane!(id, lane, reported_at, now, seq) do
    Repo.query!(
      """
      UPDATE health_intake_scan_reports
      SET scan_state = ?, baseline_available = ?, discovered_record_count = ?,
          confirmed_record_count = ?, open_record_count = ?,
          resolved_without_confirmation_count = ?, catch_up_complete = ?,
          report_seq = ?, reported_at = ?, received_at = ?, updated_at = ?
      WHERE id = ?
      """,
      [
        lane["scan_state"],
        flag(lane["baseline_available"]),
        lane["discovered_record_count"],
        lane["confirmed_record_count"],
        lane["open_record_count"],
        lane["resolved_without_confirmation_count"],
        flag(lane["catch_up_complete"]),
        seq,
        reported_at,
        now,
        now,
        id
      ]
    )
  end

  # Rows here are keyed by a client-supplied installation id under a shared
  # bearer, so without a ceiling the table would grow without bound and could
  # crowd out the operator's view. Only the most recently reporting
  # installations are retained.
  defp prune_installations!(source_instance_id) do
    Repo.query!(
      """
      DELETE FROM health_intake_scan_reports
      WHERE source_instance_id = ?
        AND transport_ref NOT IN (
          SELECT transport_ref FROM health_intake_scan_reports
          WHERE source_instance_id = ?
          GROUP BY transport_ref
          ORDER BY MAX(received_at) DESC
          LIMIT ?
        )
      """,
      [source_instance_id, source_instance_id, @max_installations]
    )
  end

  defp disposition(lane, disposition, seq) do
    %{"lane" => lane["lane"], "disposition" => disposition, "report_seq" => seq}
  end

  defp ensure_source_instance!(now) do
    connection_id = SourceIdentity.connection_id()
    source_ref = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    Repo.query!(
      """
      INSERT INTO health_source_instances (
        source_ref, connector, connection_id, status, created_at, updated_at
      ) VALUES (?, ?, ?, 'active', ?, ?)
      ON CONFLICT (connector, connection_id) DO NOTHING
      """,
      [source_ref, @connector, connection_id, now, now]
    )

    [row] =
      ReadFilters.query_maps(
        "SELECT id FROM health_source_instances WHERE connector = ? AND connection_id = ?",
        [@connector, connection_id]
      )

    row["id"]
  end

  # ── validation ──────────────────────────────────────────────────────────────

  defp validate_report(report) when is_map(report) do
    with :ok <- exact_fields(report, @report_fields, "unknown_scan_report_field"),
         true <- report["schema_version"] == @schema_version,
         {:ok, reported_at} <- instant_ms(report["reported_at"]) do
      {:ok, reported_at}
    else
      {:error, reason} -> {:error, %{"code" => reason}}
      _ -> {:error, %{"code" => "invalid_scan_report"}}
    end
  end

  defp validate_report(_report), do: {:error, %{"code" => "invalid_scan_report"}}

  defp validate_lanes(lanes) when is_list(lanes) and lanes != [] do
    cond do
      length(lanes) > @max_lanes ->
        {:error, %{"code" => "too_many_scan_lanes"}}

      true ->
        Enum.reduce_while(lanes, {:ok, []}, fn lane, {:ok, acc} ->
          case validate_lane(lane) do
            {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
            {:error, reason} -> {:halt, {:error, %{"code" => reason}}}
          end
        end)
        |> case do
          {:ok, validated} -> unique_lanes(Enum.reverse(validated))
          error -> error
        end
    end
  end

  defp validate_lanes(_lanes), do: {:error, %{"code" => "invalid_scan_lanes"}}

  defp unique_lanes(lanes) do
    names = Enum.map(lanes, & &1["lane"])

    if length(names) == MapSet.size(MapSet.new(names)),
      do: {:ok, lanes},
      else: {:error, %{"code" => "duplicate_scan_lane"}}
  end

  defp validate_lane(lane) when is_map(lane) do
    with :ok <- exact_fields(lane, @lane_fields, "unknown_scan_lane_field"),
         :ok <- lane_slug(lane["lane"]),
         :ok <- member(lane["scan_state"], @scan_states),
         :ok <- boolean(lane["baseline_available"]),
         :ok <- boolean(lane["catch_up_complete"]),
         :ok <- counts(lane) do
      {:ok, lane}
    end
  end

  defp validate_lane(_lane), do: {:error, "invalid_scan_lane"}

  defp lane_slug(value) do
    case ReadFilters.validate_slug_filter(value, 80, "lane") do
      :ok -> :ok
      {:error, _reason} -> {:error, "invalid_scan_lane"}
    end
  end

  defp member(value, allowed) do
    if value in allowed, do: :ok, else: {:error, "invalid_scan_lane"}
  end

  defp boolean(value) do
    if is_boolean(value), do: :ok, else: {:error, "invalid_scan_lane"}
  end

  defp counts(lane) do
    values =
      Enum.map(
        ~w(discovered_record_count confirmed_record_count open_record_count
           resolved_without_confirmation_count),
        &Map.get(lane, &1)
      )

    if Enum.all?(values, &(is_integer(&1) and &1 >= 0 and &1 <= @max_count)),
      do: :ok,
      else: {:error, "invalid_scan_lane"}
  end

  defp exact_fields(map, fields, code) do
    keys = map |> Map.keys() |> MapSet.new()
    expected = MapSet.new(fields)

    if MapSet.equal?(keys, expected), do: :ok, else: {:error, code}
  end

  defp instant_ms(value) when is_binary(value) and byte_size(value) <= 80 do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, DateTime.to_unix(datetime, :millisecond)}
      _ -> {:error, "invalid_reported_at"}
    end
  end

  defp instant_ms(_value), do: {:error, "invalid_reported_at"}

  defp flag(true), do: 1
  defp flag(_), do: 0
end
