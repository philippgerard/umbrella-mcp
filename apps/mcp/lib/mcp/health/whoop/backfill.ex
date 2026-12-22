defmodule Mcp.Health.Whoop.Backfill do
  @moduledoc false

  alias Mcp.Health.{Ingest, Providers}
  alias Mcp.Health.Whoop.{CompatibilityProjection, Normalizer}
  alias Mcp.Repos.Health, as: Repo

  @provider "whoop"
  @version 1
  @account_mismatch_code "provider_account_mismatch"

  @doc false
  def run(opts \\ []) do
    timezone = Keyword.get(opts, :tz, Mcp.Health.tz())
    connection_id = Keyword.get(opts, :connection_id)

    if is_binary(connection_id) and connection_id != "" do
      Providers.with_sync_lock(
        :whoop,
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

      results =
        legacy_activities()
        |> Enum.map(
          &Normalizer.ingest_legacy_activity(&1, timezone, connection_id: connection_id)
        )
        |> Kernel.++(
          legacy_biometrics()
          |> Enum.map(
            &Normalizer.ingest_legacy_biometric(&1, timezone, connection_id: connection_id)
          )
        )

      finish(results, connection_id)
    else
      %{"status" => "complete"} = state ->
        completed_result(state)

      {:error, _} = error ->
        error
    end
  rescue
    _ ->
      fail!(connection_id, 0, 1, "storage_error")
      {:error, %{code: "storage_error", processed_count: 0, error_count: 1}}
  end

  defp ensure_bound_account(connection_id) do
    state = backfill_state()

    cond do
      state && state["connection_id"] != connection_id ->
        account_mismatch(state)

      foreign_source_objects?(connection_id) ->
        account_mismatch(state)

      true ->
        :ok
    end
  end

  defp account_mismatch(state) do
    processed_count = if(state, do: state["processed_count"], else: 0)

    {:error,
     %{
       code: @account_mismatch_code,
       processed_count: processed_count || 0,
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

  defp unowned_legacy_count do
    [[count]] =
      Repo.query!(
        """
        SELECT COUNT(*) FROM (
          SELECT a.id
          FROM activity_events a
          LEFT JOIN health_legacy_projection_ownership o
            ON o.target_kind = 'activity_event'
           AND o.target_source = a.source
           AND o.target_event_id = a.source_event_id
          WHERE a.source = 'whoop'
            AND a.source_event_id LIKE 'whoop-workout-%'
            AND o.id IS NULL
          UNION ALL
          SELECT b.id
          FROM biometric_daily b
          LEFT JOIN health_legacy_projection_ownership o
            ON o.target_kind = 'biometric_daily'
           AND o.target_source = b.source
           AND o.target_event_id = b.source_event_id
          WHERE b.source = 'whoop'
            AND b.source_event_id LIKE 'whoop-cycle-%'
            AND o.id IS NULL
        )
        """,
        []
      ).rows

    count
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
      [
        @provider,
        @version,
        connection_id,
        processed_count,
        error_count,
        safe_code(code)
      ]
    )
  rescue
    _ -> :ok
  end

  defp legacy_activities do
    query_maps(
      """
      SELECT source, source_event_id, started_at, ended_at, local_date,
             activity_kind, active_kcal, intensity, raw_payload,
             created_at, updated_at
      FROM activity_events
      WHERE source = 'whoop' AND source_event_id LIKE 'whoop-workout-%'
      ORDER BY id
      """,
      []
    )
  end

  defp legacy_biometrics do
    query_maps(
      """
      SELECT source, source_event_id, local_date, recovery_score, hrv_rmssd_ms,
             rhr_bpm, sleep_minutes, sleep_efficiency, strain,
             total_kcal_24h, raw_payload, created_at, updated_at
      FROM biometric_daily
      WHERE source = 'whoop' AND source_event_id LIKE 'whoop-cycle-%'
      ORDER BY id
      """,
      []
    )
  end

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
