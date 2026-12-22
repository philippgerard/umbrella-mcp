defmodule Mcp.Health.Replay.Snapshot do
  @moduledoc false

  alias Exqlite.Sqlite3

  @database_names ~w(health.db foodlog.db mood.db music.db environment.db triggers.db)
  @credential_tables ~w(
    whoop_tokens
    withings_tokens
    whoop_oauth_state
    withings_oauth_state
    provider_refresh_state
  )
  @workspace_prefix "mcp-health-production-replay-"
  @sidecar_suffixes ~w(-wal -shm -journal)
  @busy_timeout_ms 30_000
  @work_limit_bytes 8 * 1024 * 1024 * 1024
  # Runtime retains the frozen snapshot plus one disposable replay copy.
  # Keep two GiB free for SQLite WAL, indexes, migration temporaries, and VM overhead.
  @reserved_headroom_bytes 2 * 1024 * 1024 * 1024
  @resident_dataset_count 2

  @doc false
  @spec with_snapshot(String.t(), String.t(), (String.t() -> term())) :: term()
  def with_snapshot(source_dir, work_dir, fun)
      when is_binary(source_dir) and is_binary(work_dir) and is_function(fun, 1) do
    with :ok <- validate_directories(source_dir, work_dir),
         {:ok, sources} <- source_databases(source_dir),
         :ok <- source_capacity_check(sources),
         {:ok, workspace} <- create_workspace(work_dir) do
      result =
        try do
          with {:ok, snapshot_dir} <- prepare_snapshot(sources, workspace),
               :ok <- capacity_check(snapshot_dir) do
            fun.(snapshot_dir)
          end
        rescue
          _ -> error("production_replay_failed")
        catch
          :exit, _ -> error("production_replay_exit")
          _, _ -> error("production_replay_failed")
        end

      finalize(result, cleanup_workspace(workspace, work_dir))
    end
  rescue
    _ -> error("snapshot_runtime_error")
  end

  def with_snapshot(_source_dir, _work_dir, _fun), do: error("invalid_snapshot_arguments")

  @doc false
  def database_names, do: @database_names

  @doc false
  def credential_tables, do: @credential_tables

  @doc false
  def maximum_snapshot_bytes,
    do: div(@work_limit_bytes - @reserved_headroom_bytes, @resident_dataset_count)

  @doc false
  def source_footprint_within_capacity?(bytes)
      when is_integer(bytes) and bytes > 0,
      do: bytes <= maximum_snapshot_bytes()

  def source_footprint_within_capacity?(_bytes), do: false

  defp validate_directories(source_dir, work_dir) do
    source = Path.expand(source_dir)
    work = Path.expand(work_dir)

    cond do
      source == "/" or work == "/" -> error("unsafe_snapshot_directory")
      source == work -> error("overlapping_snapshot_directories")
      nested?(source, work) or nested?(work, source) -> error("overlapping_snapshot_directories")
      symlink?(source) or symlink?(work) -> error("symlink_refused")
      not regular_directory?(source) -> error("invalid_source_directory")
      not regular_directory?(work) -> error("invalid_work_directory")
      true -> :ok
    end
  end

  defp source_databases(source_dir) do
    paths = Map.new(@database_names, &{&1, Path.join(source_dir, &1)})

    case Enum.find(paths, fn {_name, path} -> not regular_file?(path) end) do
      nil ->
        {:ok, paths}

      {_name, path} ->
        if symlink?(path), do: error("symlink_refused"), else: error("missing_database")
    end
  end

  defp source_capacity_check(sources) do
    entries =
      Enum.flat_map(sources, fn {_name, path} ->
        [{path, :required} | Enum.map(@sidecar_suffixes, &{path <> &1, :optional})]
      end)

    bytes =
      Enum.reduce_while(entries, {:ok, 0}, fn {path, requirement}, {:ok, total} ->
        case File.lstat(path) do
          {:ok, %File.Stat{type: :regular, size: size}} ->
            {:cont, {:ok, total + size}}

          {:error, :enoent} when requirement == :optional ->
            {:cont, {:ok, total}}

          _ ->
            {:halt, error("snapshot_source_footprint_unavailable")}
        end
      end)

    case bytes do
      {:ok, total} ->
        if source_footprint_within_capacity?(total),
          do: :ok,
          else: error("snapshot_exceeds_work_capacity")

      {:error, _} = error ->
        error
    end
  end

  defp create_workspace(work_dir) do
    random = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(Path.expand(work_dir), @workspace_prefix <> random)

    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok ->
            {:ok, path}

          {:error, _reason} ->
            File.rmdir(path)
            error("workspace_create_failed")
        end

      {:error, :eexist} ->
        create_workspace(work_dir)

      {:error, _reason} ->
        error("workspace_create_failed")
    end
  end

  defp prepare_snapshot(sources, workspace) do
    snapshot_dir = Path.join(workspace, "snapshot")
    scratch_dir = Path.join(workspace, "scratch")

    with :ok <- private_directory(snapshot_dir),
         :ok <- private_directory(scratch_dir),
         :ok <- snapshot_non_health(sources, snapshot_dir),
         :ok <- snapshot_and_scrub_health(sources["health.db"], scratch_dir, snapshot_dir),
         :ok <- verify_snapshot(snapshot_dir),
         :ok <- freeze_snapshot(snapshot_dir) do
      {:ok, snapshot_dir}
    end
  end

  defp snapshot_non_health(sources, snapshot_dir) do
    @database_names
    |> Enum.reject(&(&1 == "health.db"))
    |> Enum.reduce_while(:ok, fn name, :ok ->
      case vacuum_into(sources[name], Path.join(snapshot_dir, name)) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp snapshot_and_scrub_health(source, scratch_dir, snapshot_dir) do
    scratch = Path.join(scratch_dir, "health.db")
    final = Path.join(snapshot_dir, "health.db")

    result =
      with :ok <- vacuum_into(source, scratch),
           :ok <- scrub_credentials(scratch),
           :ok <- vacuum_into(scratch, final),
           :ok <- credentials_absent(final) do
        :ok
      end

    case remove_sensitive_scratch(scratch_dir) do
      :ok -> result
      {:error, _} -> error("scratch_cleanup_failed")
    end
  end

  defp vacuum_into(source, destination) do
    with false <- File.exists?(destination),
         {:ok, database} <- Sqlite3.open(source, mode: :readonly) do
      try do
        with :ok <- Sqlite3.set_busy_timeout(database, @busy_timeout_ms),
             {:ok, statement} <- Sqlite3.prepare(database, "VACUUM INTO ?") do
          try do
            with :ok <- Sqlite3.bind(statement, [destination]),
                 :done <- Sqlite3.step(database, statement),
                 :ok <- File.chmod(destination, 0o600) do
              :ok
            else
              _ -> error("snapshot_copy_failed")
            end
          after
            Sqlite3.release(database, statement)
          end
        else
          _ -> error("snapshot_copy_failed")
        end
      after
        Sqlite3.close(database)
      end
    else
      _ -> error("snapshot_copy_failed")
    end
  rescue
    _ -> error("snapshot_copy_failed")
  end

  defp scrub_credentials(path) do
    with {:ok, database} <- Sqlite3.open(path, mode: :readwrite) do
      try do
        with :ok <- Sqlite3.set_busy_timeout(database, @busy_timeout_ms),
             :ok <- Sqlite3.execute(database, "PRAGMA secure_delete = ON"),
             :ok <- Sqlite3.execute(database, "BEGIN IMMEDIATE"),
             :ok <- delete_credentials(database),
             :ok <- Sqlite3.execute(database, "COMMIT"),
             :ok <- credentials_absent(database) do
          :ok
        else
          _ ->
            Sqlite3.execute(database, "ROLLBACK")
            error("credential_scrub_failed")
        end
      after
        Sqlite3.close(database)
      end
    else
      _ -> error("credential_scrub_failed")
    end
  rescue
    _ -> error("credential_scrub_failed")
  end

  defp delete_credentials(database) do
    Enum.reduce_while(@credential_tables, :ok, fn table, :ok ->
      if table_exists?(database, table) do
        case Sqlite3.execute(database, "DELETE FROM \"#{table}\"") do
          :ok -> {:cont, :ok}
          _ -> {:halt, error("credential_scrub_failed")}
        end
      else
        {:halt, error("credential_table_missing")}
      end
    end)
  end

  defp credentials_absent(path) when is_binary(path) do
    with {:ok, database} <- Sqlite3.open(path, mode: :readonly) do
      try do
        credentials_absent(database)
      after
        Sqlite3.close(database)
      end
    else
      _ -> error("credential_verification_failed")
    end
  end

  defp credentials_absent(database) do
    Enum.reduce_while(@credential_tables, :ok, fn table, :ok ->
      case scalar(database, "SELECT COUNT(*) FROM \"#{table}\"") do
        0 -> {:cont, :ok}
        _ -> {:halt, error("credential_verification_failed")}
      end
    end)
  end

  defp verify_snapshot(snapshot_dir) do
    Enum.reduce_while(@database_names, :ok, fn name, :ok ->
      path = Path.join(snapshot_dir, name)

      cond do
        not regular_file?(path) ->
          {:halt, error("snapshot_verification_failed")}

        Enum.any?(@sidecar_suffixes, &File.exists?(path <> &1)) ->
          {:halt, error("snapshot_sidecar_present")}

        quick_check(path) != "ok" ->
          {:halt, error("snapshot_verification_failed")}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp quick_check(path) do
    with {:ok, database} <- Sqlite3.open(path, mode: :readonly) do
      try do
        scalar(database, "PRAGMA quick_check")
      after
        Sqlite3.close(database)
      end
    else
      _ -> nil
    end
  end

  defp table_exists?(database, table) do
    scalar(
      database,
      "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table]
    ) == 1
  end

  defp scalar(database, sql, params \\ []) do
    with {:ok, statement} <- Sqlite3.prepare(database, sql) do
      try do
        with :ok <- Sqlite3.bind(statement, params),
             {:ok, [[value] | _]} <- Sqlite3.fetch_all(database, statement) do
          value
        else
          _ -> nil
        end
      after
        Sqlite3.release(database, statement)
      end
    else
      _ -> nil
    end
  end

  defp capacity_check(snapshot_dir) do
    bytes =
      Enum.reduce(@database_names, 0, fn name, total ->
        case File.stat(Path.join(snapshot_dir, name)) do
          {:ok, %File.Stat{size: size}} -> total + size
          _ -> @work_limit_bytes
        end
      end)

    if bytes > 0 and bytes <= maximum_snapshot_bytes(),
      do: :ok,
      else: error("snapshot_exceeds_work_capacity")
  end

  defp freeze_snapshot(snapshot_dir) do
    with :ok <- chmod_files(snapshot_dir, 0o400),
         :ok <- File.chmod(snapshot_dir, 0o500) do
      :ok
    else
      _ -> error("snapshot_freeze_failed")
    end
  end

  defp cleanup_workspace(workspace, work_dir) do
    expanded_workspace = Path.expand(workspace)
    expanded_work = Path.expand(work_dir)

    if Path.dirname(expanded_workspace) == expanded_work and
         String.starts_with?(Path.basename(expanded_workspace), @workspace_prefix) and
         not symlink?(expanded_workspace) do
      thaw_workspace(expanded_workspace)

      case File.rm_rf(expanded_workspace) do
        {:ok, _removed} -> :ok
        {:error, _reason, _path} -> error("workspace_cleanup_failed")
      end
    else
      error("unsafe_workspace_cleanup")
    end
  end

  defp thaw_workspace(workspace) do
    File.chmod(workspace, 0o700)

    case File.ls(workspace) do
      {:ok, entries} ->
        Enum.each(entries, fn entry ->
          path = Path.join(workspace, entry)

          if regular_directory?(path) do
            File.chmod(path, 0o700)
            chmod_files(path, 0o600)
          end
        end)

      _ ->
        :ok
    end
  end

  defp remove_sensitive_scratch(scratch_dir) do
    case File.rm_rf(scratch_dir) do
      {:ok, _removed} -> :ok
      {:error, _reason, _path} -> error("scratch_cleanup_failed")
    end
  end

  defp chmod_files(directory, mode) do
    case File.ls(directory) do
      {:ok, entries} ->
        Enum.reduce_while(entries, :ok, fn entry, :ok ->
          path = Path.join(directory, entry)

          case File.chmod(path, mode) do
            :ok -> {:cont, :ok}
            {:error, _reason} -> {:halt, error("file_mode_failed")}
          end
        end)

      _ ->
        error("file_mode_failed")
    end
  end

  defp private_directory(path) do
    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok ->
            :ok

          {:error, _reason} ->
            File.rmdir(path)
            error("workspace_create_failed")
        end

      {:error, _reason} ->
        error("workspace_create_failed")
    end
  end

  defp finalize(_result, {:error, _} = cleanup_error), do: cleanup_error
  defp finalize(result, :ok), do: result

  defp nested?(parent, child) do
    case Path.relative_to(child, parent) do
      "." -> false
      ^child -> false
      _relative -> true
    end
  end

  defp regular_directory?(path),
    do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  defp regular_file?(path),
    do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp error(code), do: {:error, %{"code" => code}}
end
