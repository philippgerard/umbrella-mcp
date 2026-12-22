defmodule Mcp.Health.Replay.Production do
  @moduledoc false

  alias Mcp.Health.Replay.{ProductionGuard, Runtime, Snapshot}

  @source_dir "/source"
  @work_dir "/work"

  @doc "Run the isolated production-data Health replay job."
  @spec run(DateTime.t(), String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def run(as_of, timezone, opts \\ [])

  def run(%DateTime{} = as_of, timezone, opts) when is_binary(timezone) and is_list(opts) do
    environment = Keyword.get_lazy(opts, :environment, &Mix.env/0)
    marker = Keyword.get_lazy(opts, :marker, &job_marker/0)
    guard = Keyword.get(opts, :guard, &ProductionGuard.verify/2)
    snapshot = Keyword.get(opts, :snapshot, &Snapshot.with_snapshot/3)
    runtime = Keyword.get(opts, :runtime, &Runtime.run/3)
    dependency_starter = Keyword.get(opts, :dependency_starter, &start_dependencies/0)

    result =
      with :ok <- validate_job(environment, marker),
           :ok <- invoke_guard(guard),
           :ok <- invoke_dependency_starter(dependency_starter) do
        invoke_snapshot(snapshot, runtime, as_of, timezone)
      end

    normalize_result(result)
  rescue
    _ -> error("production_replay_failed")
  catch
    :exit, _ -> error("production_replay_exit")
    _, _ -> error("production_replay_failed")
  end

  def run(_as_of, _timezone, _opts), do: error("invalid_production_replay_arguments")

  defp validate_job(:prod, "1"), do: :ok
  defp validate_job(_environment, _marker), do: error("production_replay_job_required")

  defp invoke_guard(guard) when is_function(guard, 2) do
    case guard.(@source_dir, @work_dir) do
      :ok -> :ok
      {:error, %{"code" => code}} when is_binary(code) -> error(code)
      _ -> error("production_guard_failed")
    end
  end

  defp invoke_guard(_guard), do: error("invalid_production_guard")

  defp invoke_dependency_starter(starter) when is_function(starter, 0) do
    case starter.() do
      :ok -> :ok
      _ -> error("dependency_start_failed")
    end
  end

  defp invoke_dependency_starter(_starter), do: error("dependency_start_failed")

  defp invoke_snapshot(snapshot, runtime, as_of, timezone)
       when is_function(snapshot, 3) and is_function(runtime, 3) do
    snapshot.(@source_dir, @work_dir, fn snapshot_dir ->
      runtime.(snapshot_dir, as_of, tz: timezone, mode: :production_job)
    end)
  end

  defp invoke_snapshot(_snapshot, _runtime, _as_of, _timezone),
    do: error("invalid_production_replay_job")

  defp start_dependencies do
    with {:ok, _started} <- Application.ensure_all_started(:ecto_sqlite3),
         {:ok, _started} <- Application.ensure_all_started(:tz),
         :ok <- load_mcp_application() do
      Application.put_env(:elixir, :time_zone_database, Tz.TimeZoneDatabase)
      :ok
    else
      _ -> error("dependency_start_failed")
    end
  end

  defp load_mcp_application do
    case Application.load(:mcp) do
      :ok -> :ok
      {:error, {:already_loaded, :mcp}} -> :ok
      _ -> error("dependency_start_failed")
    end
  end

  defp normalize_result({:ok, report}) when is_map(report), do: {:ok, report}

  defp normalize_result({:error, %{"code" => code} = detail}) when is_binary(code),
    do: {:error, detail}

  defp normalize_result(_result), do: error("production_replay_failed")

  defp job_marker, do: System.get_env("MCP_HEALTH_REPLAY_JOB")

  defp error(code), do: {:error, %{"code" => code}}
end
