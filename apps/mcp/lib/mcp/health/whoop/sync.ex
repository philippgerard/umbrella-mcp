defmodule Mcp.Health.Whoop.Sync do
  @moduledoc """
  WHOOP sliding-window sync: fetch workouts / cycles / recoveries / sleeps over
  a lookback window, retain each provider object as normalized Health evidence,
  and project the established SCORED compatibility rows atomically from that
  evidence. Records the outcome in `sync_state`. The window approach (not a
  watermark) matches WHOOP's occurrence-time collection endpoints.

  Biometric rows are wake-day dated (`Mcp.Health.Whoop.WakeDate`): the row on
  date D carries the recovery/sleep for the night ending on the morning of D.
  Because dating depends on the joined recovery and sleep, a failed
  recoveries/sleeps fetch skips the entire cycle normalization lane for the run.
  A partial join would both lose evidence and re-date the whole window through
  the fallback chain, flapping dates until the next good run.
  """
  alias Mcp.Health
  alias Mcp.Health.Providers
  alias Mcp.Health.Whoop.{Backfill, Client, Normalizer, SourceIdentity}

  @resource "cycles_workouts"
  @provider_resources [
    workouts: "/activity/workout",
    cycles: "/cycle",
    recoveries: "/recovery",
    sleeps: "/activity/sleep"
  ]

  @empty %{
    workouts_upserted: 0,
    workouts_skipped: 0,
    cycles_processed: 0,
    cycles_skipped: 0,
    biometric_upserted: 0,
    errors: 0,
    retryable?: false
  }

  @doc """
  Run one sync over `lookback_days`. Returns `{:ok, counts}` (counts always present;
  partial failures increment `:errors`). Records the result in sync_state.
  """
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
      Providers.with_sync_lock(:whoop, fn -> run_locked(opts, started) end, opts)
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
    current_version = Providers.authorization_version(:whoop)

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
    case Client.prepare_access_token() do
      {:ok, _access_token} -> sync_resources(opts, started, authorization_version)
      {:error, error} -> record_preflight_failure(error, started, authorization_version)
    end
  end

  defp sync_resources(opts, started, authorization_version) do
    tz = opts[:tz] || Health.tz()
    now_ms = opts[:now_ms] || Providers.now_ms()
    lookback = opts[:lookback_days] || Mcp.Health.OAuth.config(:whoop).lookback_days || 14
    suppress = opts[:suppress_events] || false
    projection_mode = if(suppress, do: "recovery_backfill", else: "live")

    case Client.get_basic_profile() do
      {:ok, profile} ->
        with {:ok, connection_id} <- SourceIdentity.from_profile(profile),
             {:ok, _backfill} <- Backfill.ensure_locked(tz, connection_id) do
          params = %{start: iso(now_ms - lookback * 86_400_000), end: iso(now_ms), limit: 25}

          do_sync_resources(
            params,
            tz,
            connection_id,
            projection_mode,
            started,
            authorization_version
          )
        else
          {:error, error} ->
            counts = bump(@empty, :errors)
            failure = projection_component_error("backfill", result_code(error))
            record(counts, [failure], started, authorization_version)
            {:ok, counts}
        end

      {:error, error} ->
        counts = @empty |> bump(:errors) |> mark_retryable(error)
        failure = client_component_error("user/profile/basic", error)
        record(counts, [failure], started, authorization_version)
        {:ok, counts}
    end
  end

  defp do_sync_resources(
         params,
         tz,
         connection_id,
         projection_mode,
         started,
         authorization_version
       ) do
    {resources, completed, counts, failures} = fetch_resources(params)
    workouts = Map.get(resources, :workouts, [])
    cycles = Map.get(resources, :cycles, [])
    recoveries = Map.get(resources, :recoveries, [])
    sleeps = Map.get(resources, :sleeps, [])
    recoveries_ok = MapSet.member?(completed, :recoveries)
    sleeps_ok = MapSet.member?(completed, :sleeps)
    recovery_by_cycle = Map.new(recoveries, &{&1["cycle_id"], &1})
    sleep_by_id = Map.new(sleeps, &{&1["id"], &1})

    {counts, failures} =
      Enum.reduce(workouts, {counts, failures}, fn workout, {counts, failures} ->
        ingest_workout(workout, tz, connection_id, projection_mode, counts, failures)
      end)

    {counts, failures, used_recoveries, used_sleeps} =
      if recoveries_ok and sleeps_ok do
        Enum.reduce(
          cycles,
          {counts, failures, MapSet.new(), MapSet.new()},
          fn cycle, accumulator ->
            ingest_cycle(
              cycle,
              recovery_by_cycle,
              sleep_by_id,
              tz,
              connection_id,
              projection_mode,
              accumulator
            )
          end
        )
      else
        {Map.update!(counts, :cycles_skipped, &(&1 + length(cycles))), failures, MapSet.new(),
         MapSet.new()}
      end

    {counts, failures} =
      if recoveries_ok and sleeps_ok do
        {counts, failures}
        |> ingest_orphan_recoveries(
          recoveries,
          used_recoveries,
          sleep_by_id,
          tz,
          connection_id,
          projection_mode
        )
        |> ingest_orphan_sleeps(sleeps, used_sleeps, tz, connection_id, projection_mode)
      else
        {counts, failures}
      end

    record(counts, failures, started, authorization_version)
    {:ok, counts}
  end

  # ── fetch ─────────────────────────────────────────────────────────────────────

  defp fetch_resources(params) do
    Enum.reduce_while(
      @provider_resources,
      {%{}, MapSet.new(), @empty, []},
      fn {key, resource}, {resources, completed, counts, failures} ->
        case Client.list_all(resource, params) do
          {:ok, records} ->
            {:cont,
             {Map.put(resources, key, records), MapSet.put(completed, key), counts, failures}}

          {:error, error} ->
            failure = client_component_error(resource, error)
            counts = counts |> bump(:errors) |> mark_retryable(error)
            result = {resources, completed, counts, [failure | failures]}

            if authentication_error?(error), do: {:halt, result}, else: {:cont, result}
        end
      end
    )
  end

  # ── normalized ingest + compatibility projection ───────────────────────────

  defp ingest_workout(workout, tz, connection_id, projection_mode, counts, failures) do
    case Normalizer.ingest_workout(workout, tz,
           connection_id: connection_id,
           projection_mode: projection_mode
         ) do
      {:ok, _receipt} ->
        key = if scored?(workout), do: :workouts_upserted, else: :workouts_skipped
        {bump(counts, key), failures}

      {:error, error} ->
        {bump(counts, :errors),
         [projection_component_error("activity/workout", result_code(error)) | failures]}
    end
  end

  defp ingest_cycle(
         cycle,
         recovery_by_cycle,
         sleep_by_id,
         tz,
         connection_id,
         projection_mode,
         {counts, failures, used_recoveries, used_sleeps}
       ) do
    recovery = Map.get(recovery_by_cycle, cycle["id"])
    sleep = recovery && Map.get(sleep_by_id, recovery["sleep_id"])
    used_recoveries = maybe_put_resource_id(used_recoveries, recovery)
    used_sleeps = maybe_put_resource_id(used_sleeps, sleep)

    case Normalizer.ingest_cycle_group(
           cycle,
           recovery,
           sleep,
           tz,
           connection_id: connection_id,
           projection_mode: projection_mode
         ) do
      {:ok, _receipt} ->
        counts =
          if scored?(cycle) do
            counts |> bump(:cycles_processed) |> bump(:biometric_upserted)
          else
            bump(counts, :cycles_skipped)
          end

        {counts, failures, used_recoveries, used_sleeps}

      {:error, error} ->
        counts = if(scored?(cycle), do: bump(counts, :cycles_processed), else: counts)

        {bump(counts, :errors),
         [projection_component_error("cycle", result_code(error)) | failures], used_recoveries,
         used_sleeps}
    end
  end

  defp ingest_orphan_recoveries(
         {counts, failures},
         recoveries,
         used_recoveries,
         sleep_by_id,
         tz,
         connection_id,
         projection_mode
       ) do
    Enum.reduce(recoveries, {counts, failures}, fn recovery, {counts, failures} = acc ->
      if MapSet.member?(used_recoveries, resource_id(recovery)) do
        acc
      else
        sleep = Map.get(sleep_by_id, recovery["sleep_id"])

        case Normalizer.ingest_recovery(
               recovery,
               nil,
               sleep,
               tz,
               connection_id: connection_id,
               projection_mode: projection_mode
             ) do
          {:ok, _receipt} ->
            {counts, failures}

          {:error, error} ->
            {bump(counts, :errors),
             [projection_component_error("recovery", result_code(error)) | failures]}
        end
      end
    end)
  end

  defp ingest_orphan_sleeps(
         {counts, failures},
         sleeps,
         used_sleeps,
         tz,
         connection_id,
         projection_mode
       ) do
    Enum.reduce(sleeps, {counts, failures}, fn sleep, {counts, failures} = acc ->
      if MapSet.member?(used_sleeps, resource_id(sleep)) do
        acc
      else
        case Normalizer.ingest_sleep(sleep, tz,
               connection_id: connection_id,
               projection_mode: projection_mode
             ) do
          {:ok, _receipt} ->
            {counts, failures}

          {:error, error} ->
            {bump(counts, :errors),
             [projection_component_error("activity/sleep", result_code(error)) | failures]}
        end
      end
    end)
  end

  defp maybe_put_resource_id(set, nil), do: set
  defp maybe_put_resource_id(set, resource), do: MapSet.put(set, resource_id(resource))

  defp resource_id(resource) do
    resource["id"] || resource["sleep_id"] || resource["cycle_id"]
  end

  defp scored?(%{"score_state" => "SCORED"}), do: true
  defp scored?(_), do: false

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp record(counts, failures, started, authorization_version) do
    rows = counts.workouts_upserted + counts.biometric_upserted

    error = if counts.errors > 0, do: failure_summary(counts.errors, rows)

    now = Providers.now_ms()

    attrs = %{
      last_run_at: now,
      last_error: error,
      last_row_count: rows,
      authorization_version: authorization_version
    }

    attrs = if error, do: attrs, else: Map.put(attrs, :last_success_at, now)
    Providers.record_sync("whoop", @resource, attrs)

    record_failures(counts, failures, rows, started, now)
    :ok
  end

  defp record_failures(%{errors: 0}, _failures, _rows, _started, _now), do: :ok

  defp record_failures(counts, failures, rows, started, now) do
    failures = Enum.reverse(failures)

    persist_failure(%{
      mcp: "health",
      source_id: "whoop",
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
    summary = "WHOOP sync crashed before completing"

    record_unexpected_sync_state(summary, now, authorization_version)

    persist_failure(%{
      mcp: "health",
      source_id: "whoop",
      resource: @resource,
      outcome: "failed",
      summary: summary,
      errors: [
        %{
          phase: "run",
          resource: @resource,
          kind: kind,
          code: code,
          message: "Unexpected WHOOP sync crash",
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
    Providers.record_sync("whoop", @resource, %{
      last_run_at: now,
      last_error: summary,
      last_row_count: nil,
      authorization_version: authorization_version
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp failure_summary(errors, 0), do: "WHOOP sync had #{errors} error(s), nothing synced"

  defp failure_summary(errors, rows),
    do: "WHOOP sync had #{errors} error(s) after syncing #{rows} row(s)"

  defp record_preflight_failure(error, started, authorization_version) do
    counts = @empty |> bump(:errors) |> mark_retryable(error)
    failure = client_component_error("token", error)
    record(counts, [failure], started, authorization_version)
    {:ok, counts}
  end

  defp record_lock_failure(started, authorization_version) do
    error = %{
      kind: :sync_lock,
      message: "Whoop sync lock could not be acquired",
      retryable: true,
      status: nil
    }

    record_preflight_failure(error, started, authorization_version)
  end

  defp client_component_error(resource, error) do
    kind = error_value(error, :kind, :provider_error)
    retryable = error_value(error, :retryable, true)
    status = error_value(error, :status, nil)
    code = error_value(error, :code, nil)
    phase = if oauth_error?(kind), do: "oauth_refresh", else: error_phase(kind)
    resource = if oauth_error?(kind) or kind == :storage, do: "token", else: resource

    component_error(
      phase,
      resource,
      to_string(kind),
      error_message(error),
      retryable: retryable,
      http_status: status,
      code: code
    )
  end

  defp projection_component_error(resource, code) do
    component_error(
      "projection",
      resource,
      "data_integrity",
      "WHOOP normalized projection failed",
      retryable: false,
      code: code
    )
  end

  defp component_error(phase, resource, kind, message, opts) do
    message = sanitize_message(message)

    %{
      phase: phase,
      resource: resource,
      kind: kind,
      message: message,
      http_status: Keyword.get(opts, :http_status) || http_status(message),
      code: Keyword.get(opts, :code),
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
    Regex.replace(~r/((?:-> HTTP |-> )\d{3})(?::.*)?$/s, message, "\\1")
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
    case Regex.run(~r/(?:HTTP |-> )(\d{3})/, message) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp oauth_error?(kind),
    do: kind in [:oauth_http, :oauth_transport, :oauth_response, :refresh_lock]

  defp authentication_error?(error) do
    kind = error_value(error, :kind, nil)
    kind in [:authentication, :configuration, :storage] or oauth_error?(kind)
  end

  defp error_phase(:authentication), do: "authentication"
  defp error_phase(:configuration), do: "configuration"
  defp error_phase(:storage), do: "persistence"
  defp error_phase(:refresh_lock), do: "oauth_refresh"
  defp error_phase(:sync_lock), do: "sync"
  defp error_phase(_kind), do: "fetch"

  defp mark_retryable(counts, error) do
    if error_value(error, :retryable, false), do: %{counts | retryable?: true}, else: counts
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(%{"message" => message}) when is_binary(message), do: message
  defp error_message(message) when is_binary(message), do: message
  defp error_message(_error), do: "WHOOP provider request failed"

  defp error_value(error, key, default) when is_map(error) do
    Map.get(error, key, Map.get(error, Atom.to_string(key), default))
  end

  defp error_value(_error, _key, default), do: default

  defp result_code({:error, error}), do: result_code(error)
  defp result_code(%{"code" => code}), do: safe_result_code(code)
  defp result_code(%{code: code}), do: safe_result_code(code)
  defp result_code(code) when is_binary(code) or is_atom(code), do: safe_result_code(code)
  defp result_code(_), do: "projection_error"

  defp safe_result_code(code) do
    code
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9._-]/, "_")
    |> String.slice(0, 120)
    |> case do
      "" -> "projection_error"
      safe -> safe
    end
  end

  defp exception_kind(exception), do: exception.__struct__ |> Module.split() |> Enum.join(".")

  defp iso(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  end

  defp bump(counts, key), do: Map.update!(counts, key, &(&1 + 1))
end
