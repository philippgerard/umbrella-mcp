defmodule Mcp.SQLiteConcurrencyTest do
  use ExUnit.Case, async: false

  alias Mcp.SQLiteContentionRepo, as: Repo

  @busy_timeout_ms 5_000
  @terminal_busy_timeout_ms 100
  @repo_query_event [:mcp, :repo, :query]

  test "all context repos share the production busy timeout and telemetry event" do
    repos = Application.fetch_env!(:mcp, :ecto_repos)

    assert repos != []

    for repo <- repos do
      config = Application.fetch_env!(:mcp, repo)

      assert config[:busy_timeout] == 5_000,
             "#{inspect(repo)} must keep the shared five-second busy timeout"

      assert config[:telemetry_prefix] == [:mcp, :repo],
             "#{inspect(repo)} must emit the shared per-repo query event"
    end
  end

  @tag :tmp_dir
  test "the production timeout reaches a WAL connection without waiting for it to expire", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "configured-timeout.db")
    repo_name = Module.concat(__MODULE__, ConfiguredRepo)

    initialize_wal_database(path)

    start_repo(repo_name, path,
      journal_mode: :wal,
      configure: {__MODULE__, :capture_connection_options, [self()]}
    )

    assert_receive {:sqlite_connection_options,
                    busy_timeout: @busy_timeout_ms, journal_mode: :wal, pool_index: 1},
                   500

    assert {:ok, %{rows: [["wal"]]}} =
             Ecto.Adapters.SQL.query(repo_name, "PRAGMA journal_mode")
  end

  @tag timeout: 3_000
  @tag :tmp_dir
  test "a blocked write reaches a bounded SQLITE_BUSY and emits real query telemetry", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "terminal-contention.db")

    writer_name = Module.concat(__MODULE__, WriterRepo)
    contender_name = Module.concat(__MODULE__, ContenderRepo)

    initialize_wal_database(path)

    writer_repo = start_repo(writer_name, path)

    contender_repo =
      start_repo(contender_name, path, busy_timeout: @terminal_busy_timeout_ms)

    task_supervisor = start_supervised!(Task.Supervisor)

    assert writer_repo != contender_repo

    assert {:ok, _} = Ecto.Adapters.SQL.query(writer_name, "SELECT 1")
    assert {:ok, _} = Ecto.Adapters.SQL.query(contender_name, "SELECT 1")

    parent = self()

    writer =
      Task.Supervisor.async_nolink(task_supervisor, fn ->
        with_dynamic_repo(writer_name, fn ->
          Repo.transaction(
            fn ->
              Repo.query!("INSERT INTO locks DEFAULT VALUES")
              send(parent, {:writer_locked, self()})

              receive do
                :release_writer -> :ok
              after
                2_500 -> raise "timed out waiting to release SQLite writer"
              end
            end,
            mode: :immediate
          )
        end)
      end)

    assert_receive {:writer_locked, writer_pid}, 500

    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler_id,
               @repo_query_event,
               &__MODULE__.forward_repo_query/4,
               self()
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    contender =
      Task.Supervisor.async_nolink(task_supervisor, fn ->
        started_at = System.monotonic_time(:millisecond)
        result = Ecto.Adapters.SQL.query(contender_name, "INSERT INTO locks DEFAULT VALUES")
        elapsed_ms = System.monotonic_time(:millisecond) - started_at

        {elapsed_ms, result}
      end)

    try do
      assert {elapsed_ms, {:error, %Exqlite.Error{message: message} = error}} =
               Task.await(contender, 1_000)

      assert sqlite_busy_message?(message)
      assert elapsed_ms >= div(@terminal_busy_timeout_ms, 2)
      assert elapsed_ms < 1_000

      assert_receive {:repo_query, measurements,
                      %{
                        repo: Repo,
                        query: "INSERT INTO locks DEFAULT VALUES",
                        result: {:error, ^error}
                      }},
                     500

      assert is_integer(measurements.query_time)
      assert measurements.query_time > 0
      assert is_integer(measurements.total_time)
      assert measurements.total_time >= measurements.query_time
    after
      send(writer_pid, :release_writer)
    end

    assert {:ok, :ok} = Task.await(writer, 500)

    assert {:ok, %{rows: [["wal"]]}} =
             Ecto.Adapters.SQL.query(contender_name, "PRAGMA journal_mode")

    assert {:ok, %{rows: [[1]]}} =
             Ecto.Adapters.SQL.query(contender_name, "SELECT COUNT(*) FROM locks")
  end

  @doc false
  def capture_connection_options(options, pid) do
    send(
      pid,
      {:sqlite_connection_options,
       busy_timeout: Keyword.fetch!(options, :busy_timeout),
       journal_mode: Keyword.fetch!(options, :journal_mode),
       pool_index: Keyword.fetch!(options, :pool_index)}
    )

    options
  end

  @doc false
  def forward_repo_query(_event, measurements, metadata, pid) do
    send(pid, {:repo_query, measurements, metadata})
  end

  defp start_repo(name, path, overrides \\ []) do
    options =
      [
        name: name,
        database: path,
        pool_size: 1,
        telemetry_prefix: shared_repo_option!(:telemetry_prefix),
        # The file is already WAL. Avoid having two freshly spawned connections
        # race on a journal-mode PRAGMA before Exqlite installs its busy handler.
        journal_mode: nil,
        busy_timeout: shared_repo_option!(:busy_timeout)
      ]
      |> Keyword.merge(overrides)

    start_supervised!(Supervisor.child_spec({Repo, options}, id: name))
  end

  defp shared_repo_option!(option) do
    :mcp
    |> Application.fetch_env!(Mcp.Repos.Auth)
    |> Keyword.fetch!(option)
  end

  defp initialize_wal_database(path) do
    {:ok, database} = Exqlite.Sqlite3.open(path)

    try do
      assert :ok = Exqlite.Sqlite3.execute(database, "PRAGMA journal_mode=WAL")

      assert :ok =
               Exqlite.Sqlite3.execute(database, "CREATE TABLE locks (id INTEGER PRIMARY KEY)")
    after
      Exqlite.Sqlite3.close(database)
    end
  end

  defp with_dynamic_repo(name, fun) do
    previous_repo = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(name)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous_repo)
    end
  end

  defp sqlite_busy_message?(message) do
    message
    |> String.trim()
    |> String.downcase()
    |> then(&(&1 in ["busy", "database busy", "database is busy", "database is locked"]))
  end
end
