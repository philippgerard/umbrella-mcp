defmodule Mcp.Health.Replay.SnapshotTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias Mcp.Health.Replay.Snapshot

  @databases ~w(health.db foodlog.db mood.db music.db environment.db triggers.db)
  @credentials ~w(
    whoop_tokens
    withings_tokens
    whoop_oauth_state
    withings_oauth_state
    provider_refresh_state
  )

  @tag :tmp_dir
  test "materializes committed WAL rows, excludes an open transaction, and physically scrubs credentials",
       %{tmp_dir: tmp_dir} do
    source = Path.join(tmp_dir, "source")
    work = Path.join(tmp_dir, "work")
    File.mkdir!(source)
    File.mkdir!(work)

    database = create_wal_source!(source)
    health = Path.join(source, "health.db")
    wal = health <> "-wal"
    credential_canaries = credential_canaries()

    File.write!(Path.join(source, "secrets.db"), "must-not-be-copied")
    before_hashes = %{health: file_hash(health), wal: file_hash(wal)}
    File.chmod!(source, 0o555)

    try do
      assert {:error, _reason} = File.write(Path.join(source, "write-probe"), "denied")

      assert {:ok, captured} =
               Snapshot.with_snapshot(source, work, fn snapshot ->
                 final_health = Path.join(snapshot, "health.db")

                 {:ok,
                  %{
                    files: File.ls!(snapshot) |> Enum.sort(),
                    fixture_values: query_column(final_health, "SELECT marker FROM fixture"),
                    credential_counts:
                      Map.new(@credentials, fn table ->
                        {table, scalar(final_health, "SELECT COUNT(*) FROM \"#{table}\"")}
                      end),
                    health_bytes: File.read!(final_health),
                    file_modes:
                      Map.new(@databases, fn name ->
                        {:ok, stat} = File.stat(Path.join(snapshot, name))
                        {name, Bitwise.band(stat.mode, 0o777)}
                      end),
                    snapshot_mode:
                      snapshot
                      |> File.stat!()
                      |> Map.fetch!(:mode)
                      |> Bitwise.band(0o777),
                    sidecars?: sidecars?(snapshot)
                  }}
               end)

      assert captured.files == Enum.sort(@databases)
      assert "committed-in-wal" in captured.fixture_values
      refute "uncommitted" in captured.fixture_values
      assert Enum.all?(captured.credential_counts, fn {_table, count} -> count == 0 end)

      refute Enum.any?(
               Map.values(credential_canaries),
               &String.contains?(captured.health_bytes, &1)
             )

      assert Enum.all?(captured.file_modes, fn {_name, mode} -> mode == 0o400 end)
      assert captured.snapshot_mode == 0o500
      refute captured.sidecars?
      assert File.ls!(work) == []
      assert before_hashes == %{health: file_hash(health), wal: file_hash(wal)}
    after
      :ok = Sqlite3.execute(database, "ROLLBACK")
      :ok = Sqlite3.close(database)
      File.chmod!(source, 0o755)
    end
  end

  @tag :tmp_dir
  test "cleans every temporary artifact when the replay callback fails", %{tmp_dir: tmp_dir} do
    {source, work} = create_closed_source!(tmp_dir)
    canary = "callback-private-canary"

    assert {:error, %{"code" => "callback_failed"}} =
             Snapshot.with_snapshot(source, work, fn _snapshot ->
               {:error, %{"code" => "callback_failed"}}
             end)

    assert File.ls!(work) == []
    refute inspect({:error, %{"code" => "callback_failed"}}) =~ canary
  end

  @tag :tmp_dir
  test "collapses callback exceptions and exits to static errors and always cleans", %{
    tmp_dir: tmp_dir
  } do
    {source, work} = create_closed_source!(tmp_dir)

    assert {:error, %{"code" => "production_replay_failed"}} =
             Snapshot.with_snapshot(source, work, fn _snapshot -> raise "private-canary" end)

    assert File.ls!(work) == []

    assert {:error, %{"code" => "production_replay_exit"}} =
             Snapshot.with_snapshot(source, work, fn _snapshot -> exit(:private_canary) end)

    assert File.ls!(work) == []

    assert {:error, %{"code" => "production_replay_failed"}} =
             Snapshot.with_snapshot(source, work, fn _snapshot -> throw(:private_canary) end)

    assert File.ls!(work) == []
  end

  test "snapshot metadata and argument contracts stay code-owned" do
    assert Snapshot.database_names() == @databases
    assert Snapshot.credential_tables() == @credentials
    assert Snapshot.maximum_snapshot_bytes() == 3 * 1024 * 1024 * 1024
    assert Snapshot.source_footprint_within_capacity?(Snapshot.maximum_snapshot_bytes())
    refute Snapshot.source_footprint_within_capacity?(Snapshot.maximum_snapshot_bytes() + 1)
    refute Snapshot.source_footprint_within_capacity?(0)
    refute Snapshot.source_footprint_within_capacity?(:unknown)

    assert {:error, %{"code" => "invalid_snapshot_arguments"}} =
             Snapshot.with_snapshot(:invalid, :invalid, :invalid)
  end

  @tag :tmp_dir
  test "fails closed and cleans up when a credential table is missing", %{tmp_dir: tmp_dir} do
    {source, work} = create_closed_source!(tmp_dir, missing_credential: "withings_tokens")

    assert {:error, %{"code" => "credential_scrub_failed"}} =
             Snapshot.with_snapshot(source, work, fn _snapshot -> flunk("must not run") end)

    assert File.ls!(work) == []
  end

  @tag :tmp_dir
  test "refuses symlinked inputs and overlapping source/work trees", %{tmp_dir: tmp_dir} do
    {source, work} = create_closed_source!(tmp_dir)
    linked_source = Path.join(tmp_dir, "linked-source")
    File.ln_s!(source, linked_source)

    assert {:error, %{"code" => "symlink_refused"}} =
             Snapshot.with_snapshot(linked_source, work, fn _snapshot -> :ok end)

    assert {:error, %{"code" => "overlapping_snapshot_directories"}} =
             Snapshot.with_snapshot(source, Path.join(source, "nested"), fn _snapshot -> :ok end)
  end

  @tag :tmp_dir
  test "database failures expose neither source content nor paths through output or logs", %{
    tmp_dir: tmp_dir
  } do
    {source, work} = create_closed_source!(tmp_dir)
    canary = "private-database-error-canary-4c9182"
    broken = Path.join(source, "music.db")
    File.write!(broken, canary)
    parent = self()

    logs =
      capture_log(fn ->
        output =
          capture_io(fn ->
            result = Snapshot.with_snapshot(source, work, fn _snapshot -> :ok end)
            send(parent, {:snapshot_result, result})
          end)

        send(parent, {:captured_output, output})
      end)

    assert_receive {:snapshot_result, result}
    assert_receive {:captured_output, output}
    assert {:error, %{"code" => "snapshot_copy_failed"}} = result
    refute output =~ canary
    refute logs =~ canary
    refute inspect(result) =~ source
    assert File.ls!(work) == []
  end

  defp create_wal_source!(source) do
    Enum.each(@databases -- ["health.db"], fn name ->
      create_database!(Path.join(source, name), false)
    end)

    path = Path.join(source, "health.db")
    {:ok, database} = Sqlite3.open(path)
    :ok = Sqlite3.execute(database, "PRAGMA journal_mode = WAL")
    :ok = Sqlite3.execute(database, "PRAGMA wal_autocheckpoint = 0")
    create_schema!(database, nil)
    :ok = Sqlite3.execute(database, "PRAGMA wal_checkpoint(TRUNCATE)")
    :ok = execute(database, "INSERT INTO fixture(marker) VALUES (?)", ["committed-in-wal"])

    Enum.each(credential_canaries(), fn {table, canary} ->
      :ok = execute(database, "INSERT INTO \"#{table}\"(secret) VALUES (?)", [canary])
    end)

    :ok = Sqlite3.execute(database, "BEGIN IMMEDIATE")
    :ok = execute(database, "INSERT INTO fixture(marker) VALUES (?)", ["uncommitted"])
    database
  end

  defp create_closed_source!(tmp_dir, opts \\ []) do
    source = Path.join(tmp_dir, "source")
    work = Path.join(tmp_dir, "work")
    File.mkdir!(source)
    File.mkdir!(work)

    Enum.each(@databases, fn name ->
      create_database!(
        Path.join(source, name),
        name == "health.db",
        Keyword.get(opts, :missing_credential)
      )
    end)

    {source, work}
  end

  defp create_database!(path, health?, missing_credential \\ nil) do
    {:ok, database} = Sqlite3.open(path)

    try do
      :ok =
        Sqlite3.execute(database, "CREATE TABLE fixture (id INTEGER PRIMARY KEY, marker TEXT)")

      if health?, do: create_credential_schema!(database, missing_credential)
    after
      :ok = Sqlite3.close(database)
    end
  end

  defp create_schema!(database, missing_credential) do
    :ok = Sqlite3.execute(database, "CREATE TABLE fixture (id INTEGER PRIMARY KEY, marker TEXT)")
    create_credential_schema!(database, missing_credential)
  end

  defp create_credential_schema!(database, missing_credential) do
    Enum.each(@credentials -- List.wrap(missing_credential), fn table ->
      :ok =
        Sqlite3.execute(
          database,
          "CREATE TABLE \"#{table}\" (id INTEGER PRIMARY KEY, secret TEXT)"
        )
    end)
  end

  defp execute(database, sql, parameters) do
    {:ok, statement} = Sqlite3.prepare(database, sql)

    try do
      with :ok <- Sqlite3.bind(statement, parameters),
           :done <- Sqlite3.step(database, statement) do
        :ok
      end
    after
      :ok = Sqlite3.release(database, statement)
    end
  end

  defp query_column(path, sql) do
    with_database(path, fn database ->
      {:ok, statement} = Sqlite3.prepare(database, sql)

      try do
        {:ok, rows} = Sqlite3.fetch_all(database, statement)
        Enum.map(rows, &hd/1)
      after
        :ok = Sqlite3.release(database, statement)
      end
    end)
  end

  defp scalar(path, sql) do
    with_database(path, fn database ->
      {:ok, statement} = Sqlite3.prepare(database, sql)

      try do
        {:ok, [[value]]} = Sqlite3.fetch_all(database, statement)
        value
      after
        :ok = Sqlite3.release(database, statement)
      end
    end)
  end

  defp with_database(path, fun) do
    {:ok, database} = Sqlite3.open(path, mode: :readonly)

    try do
      fun.(database)
    after
      :ok = Sqlite3.close(database)
    end
  end

  defp credential_canaries do
    Map.new(@credentials, &{&1, "fixture-canary-#{&1}-9f47e2"})
  end

  defp file_hash(path), do: :crypto.hash(:sha256, File.read!(path))

  defp sidecars?(directory) do
    Enum.any?(@databases, fn name ->
      Enum.any?(~w(-wal -shm -journal), &File.exists?(Path.join(directory, name <> &1)))
    end)
  end
end
