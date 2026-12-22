defmodule Mcp.Health.Withings.Backfill do
  @moduledoc false

  alias Mcp.Health.{CanonicalHash, Ingest, Providers}
  alias Mcp.Health.Withings.{CompatibilityProjection, Normalizer}
  alias Mcp.Repos.Health, as: Repo

  @provider "withings"
  @version 1
  @account_mismatch_code "provider_account_mismatch"

  @doc false
  def run(opts \\ []) do
    timezone = Keyword.get(opts, :tz, Mcp.Health.tz())
    connection_id = Keyword.get(opts, :connection_id)

    if is_binary(connection_id) and connection_id != "" do
      Providers.with_sync_lock(
        :withings,
        fn -> ensure_locked(timezone, connection_id) end,
        opts
      )
    else
      {:error, %{code: "missing_source_identity", processed_count: 0, error_count: 1}}
    end
  end

  @doc false
  def ensure_locked(timezone, connection_id)
      when is_binary(timezone) and is_binary(connection_id) and connection_id != "" do
    with :ok <- ensure_bound_account(connection_id),
         :ok <- drain_pending(),
         nil <- completed_state() do
      start!(connection_id)

      with {:ok, measure_groups} <- legacy_measure_groups() do
        results =
          Enum.map(measure_groups, fn %{payload: payload, local_date: local_date} ->
            Normalizer.ingest_legacy_measure_group(payload, local_date, timezone,
              connection_id: connection_id
            )
          end) ++
            Enum.map(legacy_sleeps(), fn row ->
              Normalizer.ingest_legacy_sleep(row, timezone, connection_id: connection_id)
            end)

        finish(results, connection_id)
      else
        {:error, code} ->
          fail!(connection_id, 0, 1, code)
          {:error, %{code: code, processed_count: 0, error_count: 1}}
      end
    else
      %{"status" => "complete"} = state -> completed_result(state)
      {:error, _} = error -> error
    end
  rescue
    _ ->
      fail!(connection_id, 0, 1, "storage_error")
      {:error, %{code: "storage_error", processed_count: 0, error_count: 1}}
  end

  defp ensure_bound_account(connection_id) do
    state = backfill_state()

    cond do
      state && state["connection_id"] != connection_id -> account_mismatch(state)
      foreign_source_objects?(connection_id) -> account_mismatch(state)
      true -> :ok
    end
  end

  defp account_mismatch(state) do
    {:error,
     %{
       code: @account_mismatch_code,
       processed_count: (state && state["processed_count"]) || 0,
       error_count: 1
     }}
  end

  defp foreign_source_objects?(connection_id) do
    query_maps(
      """
      SELECT 1 AS present
      FROM health_source_instances source
      WHERE source.connector = ? AND source.connection_id != ?
        AND EXISTS (
          SELECT 1 FROM health_source_objects object
          WHERE object.source_instance_id = source.id
        )
      LIMIT 1
      """,
      [@provider, connection_id]
    ) != []
  end

  defp drain_pending do
    case Ingest.project_pending(@provider) do
      [] ->
        :ok

      results ->
        case Enum.find(results, &match?({:error, _}, &1)) do
          nil -> if(length(results) == 100, do: drain_pending(), else: :ok)
          {:error, error} -> {:error, %{code: result_code(error)}}
        end
    end
  end

  defp completed_state do
    case backfill_state() do
      %{"status" => "complete"} = complete ->
        if unowned_legacy_count() == 0 and CompatibilityProjection.audit_owned_targets() == :ok,
          do: complete,
          else: nil

      _ ->
        nil
    end
  end

  defp completed_result(state) do
    {:ok,
     %{
       status: :complete,
       operation: :noop,
       processed_count: state["processed_count"]
     }}
  end

  defp backfill_state do
    query_maps(
      """
      SELECT status, processed_count, connection_id
      FROM health_provider_backfills
      WHERE provider = ? AND version = ?
      """,
      [@provider, @version]
    )
    |> List.first()
  end

  defp start!(connection_id) do
    Repo.query!(
      """
      INSERT INTO health_provider_backfills (
        provider, version, connection_id, status, processed_count, error_count,
        last_error_code, completed_at
      ) VALUES (?, ?, ?, 'running', 0, 0, NULL, NULL)
      ON CONFLICT(provider, version) DO UPDATE SET
        status = 'running', processed_count = 0, error_count = 0,
        last_error_code = NULL, completed_at = NULL,
        updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
      WHERE health_provider_backfills.connection_id = excluded.connection_id
      """,
      [@provider, @version, connection_id]
    )
  end

  defp finish(results, connection_id) do
    {successes, errors} = Enum.split_with(results, &match?({:ok, _}, &1))
    processed_count = length(successes)
    error_count = length(errors)
    unowned_count = unowned_legacy_count()
    ownership_audit = CompatibilityProjection.audit_owned_targets()

    case {errors, unowned_count, ownership_audit} do
      {[], 0, :ok} ->
        now = Providers.now_ms()

        Repo.query!(
          """
          UPDATE health_provider_backfills
          SET status = 'complete', processed_count = ?, error_count = 0,
              last_error_code = NULL, completed_at = ?,
              updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
          WHERE provider = ? AND version = ? AND connection_id = ?
          """,
          [processed_count, now, @provider, @version, connection_id]
        )

        {:ok, %{status: :complete, operation: :backfilled, processed_count: processed_count}}

      {[], unowned_count, :ok} ->
        code = "legacy_projection_incomplete"
        fail!(connection_id, processed_count, unowned_count, code)
        {:error, %{code: code, processed_count: processed_count, error_count: unowned_count}}

      {[], _unowned_count, {:error, code}} ->
        fail!(connection_id, processed_count, 1, code)
        {:error, %{code: to_string(code), processed_count: processed_count, error_count: 1}}

      {[first | _], _unowned_count, _ownership_audit} ->
        code = result_code(first)
        fail!(connection_id, processed_count, error_count, code)
        {:error, %{code: code, processed_count: processed_count, error_count: error_count}}
    end
  end

  defp fail!(connection_id, processed_count, error_count, code) do
    Repo.query!(
      """
      INSERT INTO health_provider_backfills (
        provider, version, connection_id, status, processed_count, error_count, last_error_code
      ) VALUES (?, ?, ?, 'failed', ?, ?, ?)
      ON CONFLICT(provider, version) DO UPDATE SET
        status = 'failed', processed_count = excluded.processed_count,
        error_count = excluded.error_count, last_error_code = excluded.last_error_code,
        completed_at = NULL,
        updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
      WHERE health_provider_backfills.connection_id = excluded.connection_id
      """,
      [@provider, @version, connection_id, processed_count, error_count, safe_code(code)]
    )
  rescue
    _ -> :ok
  end

  defp legacy_measure_groups do
    rows =
      query_maps(
        """
        SELECT 'body_composition' AS target_kind, source_event_id, measured_at,
               local_date, raw_payload
        FROM body_composition
        WHERE source = 'withings'
        UNION ALL
        SELECT 'vital_measurement' AS target_kind, source_event_id, measured_at,
               local_date, raw_payload
        FROM vital_measurements
        WHERE source = 'withings'
        ORDER BY source_event_id, target_kind
        """,
        []
      )

    with {:ok, decoded} <- decode_legacy_measure_rows(rows) do
      decoded
      |> Enum.group_by(& &1.external_id)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce_while({:ok, []}, fn {_external_id, group_rows}, {:ok, acc} ->
        case consistent_legacy_group(group_rows) do
          {:ok, group} -> {:cont, {:ok, acc ++ [group]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp decode_legacy_measure_rows(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      with {:ok, payload} <- decode_raw(row["raw_payload"]),
           {:ok, external_id} <- external_id(payload["grpid"]),
           true <- legacy_event_id?(row["source_event_id"], external_id) do
        decoded = %{
          external_id: external_id,
          payload: canonical_measure_group(payload),
          measured_at: row["measured_at"],
          local_date: row["local_date"]
        }

        {:cont, {:ok, acc ++ [decoded]}}
      else
        _ -> {:halt, {:error, "invalid_legacy_measure_group"}}
      end
    end)
  end

  defp consistent_legacy_group(rows) do
    payload_hashes = rows |> Enum.map(&CanonicalHash.sha256(&1.payload)) |> Enum.uniq()
    measured_at = rows |> Enum.map(&canonical_datetime/1) |> Enum.uniq()
    local_dates = rows |> Enum.map(& &1.local_date) |> Enum.uniq()

    if length(payload_hashes) == 1 and length(measured_at) == 1 and length(local_dates) == 1 do
      [first | _] = rows
      {:ok, %{payload: first.payload, local_date: first.local_date}}
    else
      {:error, "legacy_group_revision_conflict"}
    end
  end

  defp canonical_datetime(%{measured_at: measured_at}) when is_binary(measured_at) do
    case DateTime.from_iso8601(measured_at) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime, :microsecond)
      _ -> measured_at
    end
  end

  defp canonical_datetime(%{measured_at: measured_at}), do: measured_at

  defp legacy_event_id?(source_event_id, external_id) when is_binary(source_event_id) do
    base = "withings-grp-#{external_id}"
    source_event_id == base or String.starts_with?(source_event_id, base <> "-")
  end

  defp legacy_event_id?(_source_event_id, _external_id), do: false

  defp legacy_sleeps do
    query_maps(
      """
      SELECT source_event_id, local_date, raw_payload
      FROM biometric_daily
      WHERE source = 'withings'
      ORDER BY id
      """,
      []
    )
  end

  defp unowned_legacy_count do
    [[count]] =
      Repo.query!(
        """
        SELECT COUNT(*) FROM (
          SELECT b.id
          FROM body_composition b
          LEFT JOIN health_legacy_projection_ownership o
            ON o.target_kind = 'body_composition'
           AND o.target_source = b.source
           AND o.target_event_id = b.source_event_id
          WHERE b.source = 'withings' AND o.id IS NULL
          UNION ALL
          SELECT v.id
          FROM vital_measurements v
          LEFT JOIN health_legacy_projection_ownership o
            ON o.target_kind = 'vital_measurement'
           AND o.target_source = v.source
           AND o.target_event_id = v.source_event_id
          WHERE v.source = 'withings' AND o.id IS NULL
          UNION ALL
          SELECT d.id
          FROM biometric_daily d
          LEFT JOIN health_legacy_projection_ownership o
            ON o.target_kind = 'biometric_daily'
           AND o.target_source = d.source
           AND o.target_event_id = d.source_event_id
          WHERE d.source = 'withings' AND o.id IS NULL
        )
        """,
        []
      ).rows

    count
  end

  defp canonical_measure_group(%{"measures" => measures} = payload) when is_list(measures),
    do: Map.put(payload, "measures", Enum.sort_by(measures, & &1["type"]))

  defp canonical_measure_group(payload), do: payload

  defp decode_raw(value) when is_map(value), do: {:ok, value}

  defp decode_raw(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, "invalid_raw_payload"}
    end
  end

  defp decode_raw(_), do: {:error, "invalid_raw_payload"}

  defp external_id(value) when is_binary(value) and value != "", do: {:ok, value}
  defp external_id(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp external_id(_), do: {:error, "missing_external_id"}

  defp result_code({:error, error}), do: result_code(error)
  defp result_code(%{"code" => code}), do: safe_code(code)
  defp result_code(%{code: code}), do: safe_code(code)
  defp result_code(code) when is_binary(code) or is_atom(code), do: safe_code(code)
  defp result_code(_), do: "backfill_error"

  defp safe_code(code) do
    code
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9._-]/, "_")
    |> String.slice(0, 120)
    |> case do
      "" -> "backfill_error"
      safe -> safe
    end
  end

  defp query_maps(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end
end
