defmodule Mcp.ZettelDocContentionTest do
  @moduledoc """
  Versioned document writes under real SQLite write contention.

  A document write reads the latest version, checks it and inserts the next one.
  Two writers must never both pass the check on the same version, and a writer
  that cannot get the lock must be told so instead of raising into the tool call.

  These deliberately do NOT use the SQL sandbox. Inside the sandbox every nested
  `Repo.transaction` is rewritten to `SAVEPOINT` on one shared connection, so
  `mode: :immediate` is unreachable and writers cannot contend. Instead this
  starts a real `Mcp.Repos.Zettel` instance over a throwaway WAL file with a real
  pool, the same way `Mcp.AuthRegistrationContentionTest` does.
  """

  use ExUnit.Case, async: false

  alias Mcp.Repos.Zettel, as: Repo

  @state_key "memory/health/current"

  setup %{tmp_dir: tmp_dir} = context do
    path = Path.join(tmp_dir, "zettel-contention.db")
    initialize_wal_database(path)

    name = Module.concat(__MODULE__, Instance)

    start_supervised!(
      Supervisor.child_spec(
        {Repo,
         [
           name: name,
           database: path,
           pool_size: 4,
           telemetry_prefix: shared_repo_option!(:telemetry_prefix),
           # The file is already WAL; avoid fresh connections racing on a
           # journal-mode PRAGMA before Exqlite installs its busy handler.
           journal_mode: nil,
           busy_timeout: Map.get(context, :busy_timeout_ms, 5_000)
         ]},
        id: name
      )
    )

    previous = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(name)
    migrate!(name)
    on_exit(fn -> Repo.put_dynamic_repo(previous) end)

    %{path: path, instance: name}
  end

  defp set(key, content, opts \\ []),
    do: Mcp.Zettel.doc_set(key, content, "health", "contention", opts)

  # `put_dynamic_repo` is per-process, so each task selects the instance.
  defp concurrently(instance, count, fun) do
    1..count
    |> Task.async_stream(
      fn n ->
        Repo.put_dynamic_repo(instance)
        fun.(n)
      end,
      max_concurrency: count,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  # A second real connection holding the WAL writer lock, released on demand or
  # after `hold_ms`, whichever comes first.
  defp hold_writer_lock(path, hold_ms) do
    test = self()

    holder =
      spawn_link(fn ->
        {:ok, conn} = Exqlite.Sqlite3.open(path)
        :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout = 5000")
        :ok = Exqlite.Sqlite3.execute(conn, "BEGIN IMMEDIATE")
        send(test, :lock_held)

        receive do
          :release -> :ok
        after
          hold_ms -> :ok
        end

        :ok = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
        :ok = Exqlite.Sqlite3.close(conn)
        send(test, :lock_released)
      end)

    assert_receive :lock_held, 2_000
    holder
  end

  @tag :tmp_dir
  test "exactly one of several contending creates wins; the others see a conflict", %{
    instance: instance
  } do
    results =
      concurrently(instance, 6, fn n ->
        set(@state_key, "writer #{n}", expected_version: 0)
      end)

    assert [{:ok, %{"version" => 1}}] = Enum.filter(results, &match?({:ok, _}, &1))

    assert Enum.count(
             results,
             &match?({:error, %{"reason" => "version_conflict", "current_version" => 1}}, &1)
           ) == 5

    assert [%{"version" => 1}] = Mcp.Zettel.doc_history(@state_key)
  end

  @tag :tmp_dir
  test "contending updates of one version let a single writer through", %{instance: instance} do
    assert {:ok, %{"version" => 1}} = set(@state_key, "first")

    results =
      concurrently(instance, 6, fn n ->
        set(@state_key, "update #{n}", expected_version: 1)
      end)

    assert [{:ok, %{"version" => 2, "key" => @state_key}}] =
             Enum.filter(results, &match?({:ok, _}, &1))

    assert Enum.count(
             results,
             &match?({:error, %{"reason" => "version_conflict", "current_version" => 2}}, &1)
           ) == 5

    assert Enum.map(Mcp.Zettel.doc_history(@state_key), & &1["version"]) == [2, 1]
  end

  @tag :tmp_dir
  test "contending writers without a version check each get their own version", %{
    instance: instance
  } do
    versions =
      concurrently(instance, 6, fn n ->
        assert {:ok, %{"version" => version}} = set("plan", "writer #{n}")
        version
      end)

    assert Enum.sort(versions) == Enum.to_list(1..6)
  end

  # With a 100ms busy timeout the attempts begin at roughly 0ms, 125ms
  # (100 + 25 backoff) and 275ms (+100 +50). A 150ms hold fails attempt one and
  # is released during attempt two, so only the retry can succeed.
  @tag :tmp_dir
  @tag :capture_log
  @tag busy_timeout_ms: 100
  test "a writer lock outlasting one busy timeout is ridden out by the retry", %{path: path} do
    hold_writer_lock(path, 150)

    assert {:ok, %{"version" => 1}} = set(@state_key, "first", expected_version: 0)
    assert_receive :lock_released, 2_000
  end

  @tag :tmp_dir
  @tag :capture_log
  @tag busy_timeout_ms: 100
  test "a writer lock held past the retry budget reports busy, never raises", %{path: path} do
    holder = hold_writer_lock(path, 10_000)

    assert {:error, rejection} = set(@state_key, "first", expected_version: 0)
    assert rejection == %{"reason" => "storage_busy"}
    assert Mcp.Zettel.doc_rejection_hint(rejection) =~ "call again"

    send(holder, :release)
    assert_receive :lock_released, 2_000

    assert Mcp.Zettel.doc_get(@state_key) == nil
    assert {:ok, %{"version" => 1}} = set(@state_key, "first", expected_version: 0)
  end

  # Migrating the real schema keeps the unique index on (key, version) honest.
  # Each test gets its own tmp database, so the migration module is loaded once
  # per test; `ignore_module_conflict` keeps that from filling the run with
  # redefinition warnings.
  defp migrate!(name) do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)

    try do
      path = Application.app_dir(:mcp, "priv/repos/zettel/migrations")
      Ecto.Migrator.run(Repo, path, :up, all: true, dynamic_repo: name, log: false)
    after
      Code.compiler_options(ignore_module_conflict: previous || false)
    end
  end

  defp shared_repo_option!(option) do
    :mcp
    |> Application.fetch_env!(Repo)
    |> Keyword.fetch!(option)
  end

  defp initialize_wal_database(path) do
    {:ok, database} = Exqlite.Sqlite3.open(path)

    try do
      assert :ok = Exqlite.Sqlite3.execute(database, "PRAGMA journal_mode=WAL")
    after
      Exqlite.Sqlite3.close(database)
    end
  end
end
