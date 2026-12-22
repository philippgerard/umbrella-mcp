defmodule Mcp.Health.Withings.Sync do
  @moduledoc """
  Withings sync through the provider-neutral Health evidence pipeline. Measure
  groups and sleep summaries are accepted and projected before their established
  `body_composition`, `vital_measurements`, and `biometric_daily` compatibility
  rows become visible. Sleep failures remain isolated from measure ingestion.
  """
  alias Mcp.Health
  alias Mcp.Health.Providers
  alias Mcp.Health.SyncCursor
  alias Mcp.Health.Withings.{Backfill, Client, Normalizer}
  alias Mcp.Repos.Health, as: Repo

  @resource "measures_and_sleep"
  @measure_cursor "withings.measure_group"
  @sleep_cursor "withings.sleep_summary"

  @empty %{
    body_composition_upserted: 0,
    vitals_upserted: 0,
    sleep_upserted: 0,
    unknown_meastypes_bucketed: 0,
    errors: 0,
    retryable?: false
  }

  def run(opts \\ []) do
    started = Providers.now_ms()

    case acquire_sync_lock(opts, started) do
      :aborted -> record_lock_failure(started, nil)
      {:sync_crash, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      result -> result
    end
  end

  defp acquire_sync_lock(opts, started) do
    try do
      Providers.with_sync_lock(:withings, fn -> run_locked(opts, started) end, opts)
    rescue
      exception ->
        record_unexpected_crash(
          "unexpected_exception",
          exception_kind(exception),
          started,
          nil
        )

        reraise exception, __STACKTRACE__
    catch
      kind, reason ->
        record_unexpected_crash(
          "unexpected_#{kind}",
          to_string(kind),
          started,
          nil
        )

        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp run_locked(opts, started) do
    expected_version = Keyword.get(opts, :authorization_version)
    current_version = Providers.authorization_version(:withings)

    if is_integer(expected_version) and expected_version != current_version do
      {:ok, @empty}
    else
      authorization_version = expected_version || current_version

      try do
        run_started(opts, started, authorization_version)
      rescue
        exception ->
          record_unexpected_crash(
            "unexpected_exception",
            exception_kind(exception),
            started,
            authorization_version
          )

          {:sync_crash, :error, exception, __STACKTRACE__}
      catch
        kind, reason ->
          record_unexpected_crash(
            "unexpected_#{kind}",
            to_string(kind),
            started,
            authorization_version
          )

          {:sync_crash, kind, reason, __STACKTRACE__}
      end
    end
  end

  defp run_started(opts, started, authorization_version) do
    tz = opts[:tz] || Health.tz()
    projection_mode = if(opts[:suppress_events], do: "recovery_backfill", else: "live")

    with {:ok, connection_id} <- Client.prepare_source_identity(),
         {:ok, _backfill} <- Backfill.ensure_locked(tz, connection_id) do
      sync_resources(opts, tz, connection_id, projection_mode, started, authorization_version)
    else
      {:error, error} ->
        code = result_code(error)
        counts = bump(@empty, :errors)

        failure =
          component_error("preflight", "source_identity_and_backfill", code, code,
            retryable: false
          )

        record(counts, [failure], started, authorization_version)
        {:ok, counts}
    end
  end

  defp sync_resources(
         opts,
         tz,
         connection_id,
         projection_mode,
         started,
         authorization_version
       ) do
    now_ms = opts[:now_ms] || Providers.now_ms()
    lookback = opts[:lookback_days] || Mcp.Health.OAuth.config(:withings).lookback_days || 30
    end_s = div(now_ms, 1000)
    start_s = div(now_ms - lookback * 86_400_000, 1000)

    seed_cursors_from_stored_evidence(connection_id)
    measure_cursor = SyncCursor.get("withings", connection_id, @measure_cursor)
    measure_projection_mode = cursor_projection_mode(projection_mode, measure_cursor)

    {counts, failures} =
      case fetch_measures(measure_cursor, start_s, end_s) do
        {:ok, groups} ->
          result =
            Enum.reduce(groups, {@empty, []}, fn group, accumulator ->
              ingest_measure_group(
                group,
                tz,
                connection_id,
                measure_projection_mode,
                accumulator
              )
            end)

          maybe_advance_cursor(
            connection_id,
            @measure_cursor,
            measure_cursor,
            groups,
            result,
            0,
            end_s
          )

          result

        {:error, message} ->
          retryable = retryable_provider_error?(message)

          failure =
            component_error("fetch", "measures", "provider_error", message, retryable: retryable)

          {@empty |> bump(:errors) |> mark_retryable(retryable), [failure]}
      end

    sleep_cursor = SyncCursor.get("withings", connection_id, @sleep_cursor)
    sleep_projection_mode = cursor_projection_mode(projection_mode, sleep_cursor)
    errors_before_sleep = counts.errors

    {counts, failures} =
      case fetch_sleep(sleep_cursor, start_s, end_s) do
        {:ok, summaries} ->
          result =
            Enum.reduce(summaries, {counts, failures}, fn summary, accumulator ->
              ingest_sleep_summary(
                summary,
                tz,
                connection_id,
                sleep_projection_mode,
                accumulator
              )
            end)

          maybe_advance_cursor(
            connection_id,
            @sleep_cursor,
            sleep_cursor,
            summaries,
            result,
            errors_before_sleep,
            end_s
          )

          result

        {:error, message} ->
          retryable = retryable_provider_error?(message)

          failure =
            component_error("fetch", "sleep", "provider_error", message, retryable: retryable)

          {counts |> bump(:errors) |> mark_retryable(retryable), [failure | failures]}
      end

    record(counts, failures, started, authorization_version)
    {:ok, counts}
  end

  defp fetch_measures(nil, start_s, end_s), do: Client.get_measures(start_s, end_s)
  defp fetch_measures(cursor, _start_s, _end_s), do: Client.get_measures_since(cursor)

  defp fetch_sleep(nil, start_s, end_s),
    do: Client.get_sleep_summaries(ymd(start_s), ymd(end_s))

  defp fetch_sleep(cursor, _start_s, _end_s),
    do: Client.get_sleep_summaries_since(cursor)

  defp maybe_advance_cursor(
         connection_id,
         resource,
         previous_cursor,
         items,
         {counts, _failures},
         errors_before,
         bootstrap_checkpoint
       ) do
    if counts.errors == errors_before do
      case complete_modified_cursor(items, previous_cursor, bootstrap_checkpoint) do
        nil ->
          :ok

        cursor when is_nil(previous_cursor) or cursor > previous_cursor ->
          SyncCursor.advance("withings", connection_id, resource, cursor)

        _cursor ->
          :ok
      end
    end
  end

  defp complete_modified_cursor([], nil, bootstrap_checkpoint), do: bootstrap_checkpoint
  defp complete_modified_cursor([], _previous_cursor, _bootstrap_checkpoint), do: nil

  defp complete_modified_cursor(items, _previous_cursor, _bootstrap_checkpoint) do
    modified = Enum.map(items, &modified_timestamp/1)

    if Enum.all?(modified, &is_integer/1), do: Enum.max(modified), else: nil
  end

  defp modified_timestamp(%{"modified" => value}) when is_integer(value) and value >= 0,
    do: value

  defp modified_timestamp(%{"modified" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> parsed
      _ -> nil
    end
  end

  defp modified_timestamp(_item), do: nil

  defp cursor_projection_mode("live", 0), do: "recovery_backfill"
  defp cursor_projection_mode(mode, _cursor), do: mode

  defp seed_cursors_from_stored_evidence(connection_id) do
    Enum.each([@measure_cursor, @sleep_cursor], fn resource ->
      if is_nil(SyncCursor.get("withings", connection_id, resource)) do
        case safe_bootstrap_cursor(connection_id, resource) do
          nil -> :ok
          cursor -> SyncCursor.advance("withings", connection_id, resource, cursor)
        end
      end
    end)
  end

  defp safe_bootstrap_cursor(connection_id, resource) do
    case Repo.query!(
           """
           SELECT 1
           FROM health_source_objects object
           JOIN health_source_instances source ON source.id = object.source_instance_id
           WHERE source.connector = 'withings' AND source.connection_id = ?
             AND object.resource_kind = ? AND object.is_current = 1
             AND object.projection_state IN ('projected', 'tombstoned')
           LIMIT 1
           """,
           [connection_id, resource]
         ).rows do
      [] -> nil
      _stored_evidence -> 0
    end
  end

  defp ingest_measure_group(
         group,
         tz,
         connection_id,
         projection_mode,
         {counts, failures}
       ) do
    case Normalizer.ingest_measure_group(group, tz,
           connection_id: connection_id,
           projection_mode: projection_mode
         ) do
      {:ok, _receipt} ->
        increments = Normalizer.legacy_counts(group)

        counts =
          counts
          |> add(:body_composition_upserted, increments.body_composition_upserted)
          |> add(:vitals_upserted, increments.vitals_upserted)
          |> add(:unknown_meastypes_bucketed, increments.unknown_meastypes_bucketed)

        {counts, failures}

      {:error, error} ->
        failure =
          component_error("project", "measures", result_code(error), result_code(error),
            retryable: false
          )

        {bump(counts, :errors), [failure | failures]}
    end
  end

  defp ingest_sleep_summary(
         summary,
         tz,
         connection_id,
         projection_mode,
         {counts, failures}
       ) do
    case Normalizer.ingest_sleep_summary(summary, tz,
           connection_id: connection_id,
           projection_mode: projection_mode
         ) do
      {:ok, _receipt} ->
        {bump(counts, :sleep_upserted), failures}

      {:error, error} ->
        failure =
          component_error("project", "sleep", result_code(error), result_code(error),
            retryable: false
          )

        {bump(counts, :errors), [failure | failures]}
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp record(counts, failures, started, authorization_version) do
    rows = counts.body_composition_upserted + counts.vitals_upserted + counts.sleep_upserted

    error = if counts.errors > 0, do: failure_summary(counts.errors, rows)

    now = Providers.now_ms()

    Providers.record_sync("withings", @resource, %{
      last_run_at: now,
      last_success_at: if(error, do: nil, else: now),
      last_error: error,
      last_row_count: rows,
      authorization_version: authorization_version
    })

    record_failures(counts, failures, rows, started, now)
    :ok
  end

  defp record_failures(%{errors: 0}, _failures, _rows, _started, _now), do: :ok

  defp record_failures(counts, failures, rows, started, now) do
    failures = Enum.reverse(failures)

    persist_failure(%{
      mcp: "health",
      source_id: "withings",
      resource: @resource,
      outcome: if(rows > 0, do: "partial", else: "failed"),
      summary: failure_summary(counts.errors, rows),
      errors: failures,
      row_count: rows,
      duration_ms: max(now - started, 0),
      occurred_at: now
    })
  rescue
    _ -> :ok
  end

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp record_unexpected_crash(kind, code, started, authorization_version) do
    now = Providers.now_ms()
    summary = "Withings sync crashed before completing"

    record_unexpected_sync_state(summary, now, authorization_version)

    persist_failure(%{
      mcp: "health",
      source_id: "withings",
      resource: @resource,
      outcome: "failed",
      summary: summary,
      errors: [
        %{
          phase: "run",
          resource: @resource,
          kind: kind,
          code: code,
          message: "Unexpected Withings sync crash",
          retryable: true
        }
      ],
      row_count: nil,
      duration_ms: max(now - started, 0),
      occurred_at: now
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp record_unexpected_sync_state(summary, now, authorization_version) do
    Providers.record_sync("withings", @resource, %{
      last_run_at: now,
      last_success_at: nil,
      last_error: summary,
      last_row_count: nil,
      authorization_version: authorization_version
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp failure_summary(errors, 0), do: "Withings sync had #{errors} error(s), nothing synced"

  defp failure_summary(errors, rows),
    do: "Withings sync had #{errors} error(s) after syncing #{rows} row(s)"

  defp record_lock_failure(started, authorization_version) do
    counts = @empty |> bump(:errors) |> mark_retryable(true)

    failure =
      component_error(
        "sync",
        @resource,
        "sync_lock",
        "Withings sync lock could not be acquired",
        retryable: true
      )

    record(counts, [failure], started, authorization_version)
    {:ok, counts}
  end

  defp retryable_provider_error?(message) do
    message = to_string(message)
    status = http_status(message) || provider_code(message)

    cond do
      retryable_status?(status) ->
        true

      String.contains?(message, " failed:") ->
        true

      String.contains?(message, "token endpoint failed") ->
        true

      String.contains?(message, "refresh lock could not be acquired") ->
        true

      String.contains?(message, "token state changed while refreshing") ->
        true

      true ->
        false
    end
  end

  defp retryable_status?(status),
    do: status in [408, 429] or status in 500..599

  defp mark_retryable(counts, true), do: %{counts | retryable?: true}
  defp mark_retryable(counts, false), do: counts

  defp component_error(phase, resource, kind, message, opts) do
    message = sanitize_message(message)

    %{
      phase: phase,
      resource: resource,
      kind: kind,
      message: message,
      http_status: http_status(message),
      provider_code: provider_code(message),
      retryable: Keyword.get(opts, :retryable)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp sanitize_message(message) do
    message
    |> to_string()
    |> strip_provider_response_detail()
    |> String.replace(~r{https?://[^\s\)]+}, &strip_url_query/1)
    |> String.slice(0, 500)
  end

  defp strip_provider_response_detail(message) do
    message
    |> then(&Regex.replace(~r/((?:-> HTTP |-> )\d{3})(?::.*)?$/s, &1, "\\1"))
    |> then(&Regex.replace(~r/(status=\d+)(?:\s+.*)?$/s, &1, "\\1"))
  end

  defp strip_url_query(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, path: path} when is_binary(scheme) and is_binary(host) ->
        URI.to_string(%URI{scheme: scheme, host: host, path: path})

      _ ->
        url
    end
  end

  defp http_status(message) do
    case Regex.run(~r/(?:-> HTTP |-> )(\d{3})/, message) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp provider_code(message) do
    case Regex.run(~r/status=(\d+)/, message) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp exception_kind(exception), do: exception.__struct__ |> Module.split() |> Enum.join(".")

  defp ymd(epoch_s),
    do: epoch_s |> DateTime.from_unix!(:second) |> DateTime.to_date() |> Date.to_iso8601()

  defp bump(counts, key), do: Map.update!(counts, key, &(&1 + 1))
  defp add(counts, _key, 0), do: counts
  defp add(counts, key, value), do: Map.update!(counts, key, &(&1 + value))

  defp result_code({:error, error}), do: result_code(error)
  defp result_code(%{"code" => code}), do: result_code(code)
  defp result_code(%{code: code}), do: result_code(code)
  defp result_code(code) when is_atom(code), do: Atom.to_string(code)
  defp result_code(code) when is_binary(code), do: code
  defp result_code(_), do: "projection_error"
end
