defmodule Mcp.AuthRegistrationContentionTest do
  @moduledoc """
  Dynamic Client Registration under SQLite write contention.

  SQLite allows one writer per database. RFC 7591 registration is
  unauthenticated and internet-facing, so a competing write to auth.db must not
  become an HTTP 500, and must not be reported as a client-metadata error
  either — it is transient, and the caller should be told to retry.

  These deliberately do NOT use the SQL sandbox. Inside the sandbox every nested
  `Repo.transaction` is rewritten to `SAVEPOINT`, so `mode: :immediate` is
  unreachable and the code under test takes a different shape than it does in
  production. Instead this starts a real `Mcp.Repos.Auth` instance over a
  throwaway WAL file with a real pool, the same way
  `Mcp.SqliteConcurrencyTest` does, so `insert_registered_client/1` issues the
  `BEGIN IMMEDIATE TRANSACTION` it actually issues in production and contends
  for the writer lock the way it actually would.
  """

  use ExUnit.Case, async: false

  alias Mcp.Auth
  alias Mcp.Auth.Client
  alias Mcp.Repos.Auth, as: Repo

  @https "https://claude.ai/api/mcp/auth_callback"

  # Short enough to keep the exhaustion test quick, long enough that the busy
  # handler is demonstrably being consulted rather than skipped.
  @busy_timeout_ms 200

  setup %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "auth-contention.db")
    initialize_wal_database(path)

    name = Module.concat(__MODULE__, Instance)

    start_supervised!(
      Supervisor.child_spec(
        {Repo,
         [
           name: name,
           database: path,
           pool_size: 2,
           telemetry_prefix: shared_repo_option!(:telemetry_prefix),
           # The file is already WAL; avoid two fresh connections racing on a
           # journal-mode PRAGMA before Exqlite installs its busy handler.
           journal_mode: nil,
           busy_timeout: @busy_timeout_ms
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

  # A second real connection holding the WAL writer lock, released on demand or
  # after `hold_ms`, whichever comes first.
  defp hold_writer_lock(path, hold_ms) do
    test = self()

    holder =
      spawn_link(fn ->
        {:ok, conn} = Exqlite.Sqlite3.open(path)

        # This connection has no Ecto pool behind it, so it gets no busy handler
        # unless one is asked for. Without it a competing writer — including a
        # previous test still rolling back — makes this BEGIN fail instantly and
        # crash the helper, which is the same lock flake this file exists to
        # pin down.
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
  test "registration succeeds uncontended", %{} do
    assert {:ok, %Client{}} = Auth.register_client(%{"redirect_uris" => [@https]})
  end

  @tag :tmp_dir
  test "a writer lock outlasting one busy timeout is ridden out by the retry", %{path: path} do
    # The hold has to sit in a specific window to prove anything. Shorter than
    # one busy timeout and SQLite's handler simply absorbs it on the first
    # attempt, so the test would pass with the retry deleted. Longer than the
    # whole budget and it can never succeed. With a 200ms timeout the attempts
    # begin at roughly 0ms, 225ms (200 + 25 backoff) and 475ms (+200 +50), so a
    # 300ms hold fails attempt one and is released during attempt two.
    hold_writer_lock(path, 300)

    assert {:ok, %Client{}} = Auth.register_client(%{"redirect_uris" => [@https]})

    assert_receive :lock_released, 2_000
  end

  @tag :tmp_dir
  test "a writer lock held past the retry budget reports busy, never raises", %{path: path} do
    holder = hold_writer_lock(path, 10_000)

    result = Auth.register_client(%{"redirect_uris" => [@https]})

    # The contract that matters. Raising renders as HTTP 500 on an
    # unauthenticated endpoint, and a bare {:error, _} renders as 400
    # invalid_client_metadata — blaming the caller for our lock.
    assert result == {:error, :storage_busy}

    send(holder, :release)
    assert_receive :lock_released, 2_000
  end

  @tag :tmp_dir
  test "the quota still holds when registrations genuinely contend", %{instance: instance} do
    prior = Application.get_env(:mcp, :oauth_dcr_max_pending_clients)
    Application.put_env(:mcp, :oauth_dcr_max_pending_clients, 1)
    on_exit(fn -> restore(:oauth_dcr_max_pending_clients, prior) end)

    # Real concurrency this time: separate processes on separate pool
    # connections, each issuing its own BEGIN IMMEDIATE. Exactly one may win.
    # `put_dynamic_repo` is per-process, so each task selects the instance.
    results =
      1..2
      |> Task.async_stream(
        fn _ ->
          Repo.put_dynamic_repo(instance)
          Auth.register_client(%{"redirect_uris" => [@https]})
        end,
        max_concurrency: 2,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, %Client{}}, &1)) == 1

    # The loser may be rejected for capacity or, if it lost the lock race and
    # never got to look, reported busy. Either is honest; admitting a second
    # client is not.
    assert Enum.count(
             results,
             &(&1 in [{:error, :registration_capacity}, {:error, :storage_busy}])
           ) ==
             1

    assert Repo.aggregate(Client, :count) == 1
  end

  # Migrating the real schema rather than hand-rolling the two tables keeps the
  # constraints honest. Each test gets its own tmp database, so the migration
  # modules are loaded once per test; `ignore_module_conflict` keeps that from
  # filling the run with redefinition warnings.
  defp migrate!(name) do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)

    try do
      path = Application.app_dir(:mcp, "priv/repos/auth/migrations")
      Ecto.Migrator.run(Repo, path, :up, all: true, dynamic_repo: name, log: false)
    after
      Code.compiler_options(ignore_module_conflict: previous || false)
    end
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
    after
      Exqlite.Sqlite3.close(database)
    end
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, value), do: Application.put_env(:mcp, key, value)
end
