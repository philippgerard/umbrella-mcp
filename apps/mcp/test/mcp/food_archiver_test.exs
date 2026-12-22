defmodule Mcp.Food.ArchiverTest.OkStorage do
  @moduledoc false
  def configured?, do: true
  def key_for(rel), do: "images/" <> rel
  def put_object(_key, _body, _ct), do: :ok
  # matches the 5000-byte file the test writes (so verify_size passes)
  def head_object(_key), do: {:ok, 5000}
end

defmodule Mcp.Food.ArchiverTest.MixedStorage do
  @moduledoc false
  def configured?, do: true
  def key_for(rel), do: "images/" <> rel

  def put_object(key, _body, _ct) do
    if String.contains?(key, "/" <> String.duplicate("b", 64)),
      do: {:error, :storage_unavailable},
      else: :ok
  end

  def head_object(_key), do: {:ok, 5000}
end

defmodule Mcp.Food.ArchiverTest.CrashStorage do
  @moduledoc false
  def configured?, do: raise("private archive crash owner@example.com token=SECRET")
end

defmodule Mcp.Food.ArchiverTest do
  @moduledoc "Archiver: an eligible local photo is PUT to S3, the row flips to archived, the local file is removed; no-op when storage is unconfigured."
  use ExUnit.Case, async: false

  alias Mcp.Repos.Food, as: Repo
  alias Mcp.Repos.SyncDiagnostics
  alias Mcp.Food.ArchiverTest.{CrashStorage, MixedStorage, OkStorage}

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    store = Path.join(System.tmp_dir!(), "food_arch_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(store, "2026-06"))
    prev_store = Application.get_env(:mcp, :image_store_path)
    prev_storage = Application.get_env(:mcp, :food_storage)
    prev_recorder = Application.get_env(:mcp, :sync_failures_record)
    Application.put_env(:mcp, :image_store_path, store)

    on_exit(fn ->
      restore(:image_store_path, prev_store)
      restore(:food_storage, prev_storage)
      restore(:sync_failures_record, prev_recorder)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      File.rm_rf(store)
    end)

    {:ok, store: store}
  end

  defp restore(k, nil), do: Application.delete_env(:mcp, k)
  defp restore(k, v), do: Application.put_env(:mcp, k, v)

  test "archives an eligible local photo, flips the row, removes the local file", %{store: store} do
    Application.put_env(:mcp, :food_storage, OkStorage)
    rel = "2026-06/" <> String.duplicate("a", 64) <> ".jpg"
    full = Path.join(store, rel)
    File.write!(full, String.duplicate("x", 5000))
    eaten = System.system_time(:millisecond) - 8 * 86_400 * 1000

    [[id]] =
      Repo.query!(
        "INSERT INTO food_entries (logged_at, eaten_at, local_date, input_modality, status, image_storage, image_local_path, image_mime, image_bytes, image_sha256) VALUES (?, ?, '2026-06-01', 'image', 'analyzed', 'local', ?, 'image/jpeg', 5000, ?) RETURNING id",
        [eaten, eaten, rel, String.duplicate("a", 64)]
      ).rows

    assert {:ok, %{processed: 1, archived: 1, failed: 0}} = Mcp.Food.Archiver.run()

    [[storage, key, local]] =
      Repo.query!(
        "SELECT image_storage, image_key, image_local_path FROM food_entries WHERE id = ?",
        [id]
      ).rows

    assert storage == "archived"
    assert key == "images/" <> rel
    assert local == nil
    refute File.exists?(full)
  end

  test "self-disables when storage is not configured" do
    # default (real) Mcp.Food.Storage, no S3 env in test -> not configured
    assert {:ok, %{status: :not_configured}} = Mcp.Food.Archiver.run()
  end

  test "quarantines a missing photo once, records its entry ID, and archives healthy photos", %{
    store: store
  } do
    Application.put_env(:mcp, :food_storage, OkStorage)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(SyncDiagnostics, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    {missing_id, missing_rel} = insert_photo("a", 9)
    {healthy_id, healthy_rel} = insert_photo("b", 8)
    File.write!(Path.join(store, healthy_rel), String.duplicate("x", 5000))

    assert {:ok, %{processed: 2, archived: 1, failed: 1}} = Mcp.Food.Archiver.run()
    assert [["local", ^missing_rel, quarantined_at]] = archive_state(missing_id)
    assert is_integer(quarantined_at)
    assert [["archived", nil, nil]] = archive_state(healthy_id)

    assert {:ok, %{"failures" => [%{"id" => failure_id, "outcome" => "partial"}]}} =
             Mcp.Diagnostics.list_sync_failures("food", "photo-archive")

    assert {:ok,
            %{
              "errors" => [
                %{
                  "phase" => "local_read",
                  "kind" => "local_io",
                  "entry_id" => ^missing_id,
                  "code" => "enoent",
                  "retryable" => false
                }
              ]
            } = failure} = Mcp.Diagnostics.get_sync_failure(failure_id)

    refute inspect(failure) =~ missing_rel
    refute inspect(failure) =~ store
    assert {:ok, %{processed: 0, archived: 0, failed: 0}} = Mcp.Food.Archiver.run()

    File.write!(Path.join(store, missing_rel), String.duplicate("x", 5000))

    Repo.query!(
      "UPDATE food_entries SET image_archive_quarantined_at=NULL WHERE id=?",
      [missing_id]
    )

    assert {:ok, %{processed: 1, archived: 1, failed: 0}} = Mcp.Food.Archiver.run()
  end

  test "keeps a missing image store retryable", %{store: store} do
    Application.put_env(:mcp, :food_storage, OkStorage)
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    {id, rel} = insert_photo("a", 8)
    File.rm_rf!(store)

    assert {:ok, %{processed: 1, archived: 0, failed: 1}} = Mcp.Food.Archiver.run()
    assert_receive {:sync_failure, %{errors: [%{entry_id: ^id, code: :enoent, retryable: true}]}}
    assert [["local", ^rel, nil]] = archive_state(id)

    File.mkdir_p!(Path.dirname(Path.join(store, rel)))
    File.write!(Path.join(store, rel), String.duplicate("x", 5000))
    assert {:ok, %{processed: 1, archived: 1, failed: 0}} = Mcp.Food.Archiver.run()
  end

  test "keeps a shared file until the last local entry archives", %{store: store} do
    Application.put_env(:mcp, :food_storage, OkStorage)
    {old_id, rel} = insert_photo("a", 8)
    {recent_id, ^rel} = insert_photo("a", 1)
    full = Path.join(store, rel)
    File.write!(full, String.duplicate("x", 5000))

    assert {:ok, %{processed: 1, archived: 1, failed: 0}} = Mcp.Food.Archiver.run()
    assert [["archived", nil, nil]] = archive_state(old_id)
    assert [["local", ^rel, nil]] = archive_state(recent_id)
    assert File.exists?(full)

    Repo.query!("UPDATE food_entries SET eaten_at=? WHERE id=?", [days_ago(8), recent_id])
    assert {:ok, %{processed: 1, archived: 1, failed: 0}} = Mcp.Food.Archiver.run()
    assert [["archived", nil, nil]] = archive_state(recent_id)
    refute File.exists?(full)
  end

  test "records one redacted partial failure for a mixed archive batch", %{store: store} do
    Application.put_env(:mcp, :food_storage, MixedStorage)
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    eaten = System.system_time(:millisecond) - 8 * 86_400 * 1000

    for prefix <- ["a", "b"] do
      hash = String.duplicate(prefix, 64)
      rel = "2026-06/#{hash}.jpg"
      File.write!(Path.join(store, rel), String.duplicate("x", 5000))

      Repo.query!(
        "INSERT INTO food_entries (logged_at, eaten_at, local_date, input_modality, status, image_storage, image_local_path, image_mime, image_bytes, image_sha256) VALUES (?, ?, '2026-06-01', 'image', 'analyzed', 'local', ?, 'image/jpeg', 5000, ?)",
        [eaten, eaten, rel, hash]
      )
    end

    assert {:ok, %{processed: 2, archived: 1, failed: 1}} = Mcp.Food.Archiver.run()

    assert_receive {:sync_failure, failure}
    assert failure.mcp == "food"
    assert failure.source_id == "photo-archive"
    assert failure.resource == "photo_batch"
    assert failure.outcome == "partial"
    assert failure.row_count == 1
    assert [%{kind: "storage_upload", phase: "object_upload"}] = failure.errors
    refute inspect(failure) =~ String.duplicate("b", 64)
    refute inspect(failure) =~ store
  end

  test "records an unknown row count when the archive run crashes" do
    Application.put_env(:mcp, :food_storage, CrashStorage)
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    assert_raise RuntimeError, fn -> Mcp.Food.Archiver.run() end

    assert_receive {:sync_failure, failure}
    assert failure.outcome == "failed"
    assert failure.row_count == nil
    assert [%{kind: "exception", message: message}] = failure.errors
    assert message == "Food photo archive terminated unexpectedly (RuntimeError)"
    refute inspect(failure) =~ "owner@example.com"
    refute inspect(failure) =~ "SECRET"
  end

  defp insert_photo(prefix, days) do
    hash = String.duplicate(prefix, 64)
    rel = "2026-06/#{hash}.jpg"
    eaten = days_ago(days)

    [[id]] =
      Repo.query!(
        """
        INSERT INTO food_entries
          (logged_at, eaten_at, local_date, input_modality, status,
           image_storage, image_local_path, image_mime, image_bytes, image_sha256)
        VALUES (?, ?, '2026-06-01', 'image', 'analyzed', 'local', ?, 'image/jpeg', 5000, ?)
        RETURNING id
        """,
        [eaten, eaten, rel, hash]
      ).rows

    {id, rel}
  end

  defp archive_state(id) do
    Repo.query!(
      """
      SELECT image_storage, image_local_path, image_archive_quarantined_at
      FROM food_entries WHERE id=?
      """,
      [id]
    ).rows
  end

  defp days_ago(days), do: System.system_time(:millisecond) - days * 86_400_000
end
