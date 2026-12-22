defmodule Mcp.Inspector.AssetsTest.StorageStub do
  @moduledoc false

  def configured?, do: true

  def get_object(key, max_bytes) do
    send(Application.fetch_env!(:mcp, :inspector_asset_test_pid), {:s3_get, key, max_bytes})
    {:ok, Application.fetch_env!(:mcp, :inspector_asset_test_body)}
  end

  def get_object(key, max_bytes, opts) do
    send(
      Application.fetch_env!(:mcp, :inspector_asset_test_pid),
      {:s3_get, key, max_bytes, opts}
    )

    Application.get_env(
      :mcp,
      :inspector_asset_test_result,
      {:ok, Application.fetch_env!(:mcp, :inspector_asset_test_body)}
    )
  end
end

defmodule Mcp.Inspector.AssetsTest do
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Mcp.Inspector.Assets
  alias Mcp.Repos.{Documents, Food}

  setup do
    suffix = System.unique_integer([:positive])
    document_store = Path.join(System.tmp_dir!(), "inspector_documents_#{suffix}")
    image_store = Path.join(System.tmp_dir!(), "inspector_images_#{suffix}")
    document_db = Path.join(System.tmp_dir!(), "inspector_documents_#{suffix}.db")
    food_db = Path.join(System.tmp_dir!(), "inspector_food_#{suffix}.db")
    File.mkdir_p!(document_store)
    File.mkdir_p!(image_store)
    create_asset_databases(document_db, food_db)

    previous = %{
      Documents => Application.get_env(:mcp, Documents),
      Food => Application.get_env(:mcp, Food),
      document_store_path: Application.get_env(:mcp, :document_store_path),
      image_store_path: Application.get_env(:mcp, :image_store_path),
      food_storage: Application.get_env(:mcp, :food_storage),
      inspector_asset_test_pid: Application.get_env(:mcp, :inspector_asset_test_pid),
      inspector_asset_test_body: Application.get_env(:mcp, :inspector_asset_test_body),
      inspector_asset_test_result: Application.get_env(:mcp, :inspector_asset_test_result),
      inspector_asset_timeout_ms: Application.get_env(:mcp, :inspector_asset_timeout_ms)
    }

    Application.put_env(:mcp, :document_store_path, document_store)
    Application.put_env(:mcp, :image_store_path, image_store)
    Application.put_env(:mcp, Documents, Keyword.put(previous[Documents], :database, document_db))
    Application.put_env(:mcp, Food, Keyword.put(previous[Food], :database, food_db))

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:mcp, key)
        {key, value} -> Application.put_env(:mcp, key, value)
      end)

      File.rm_rf(document_store)
      File.rm_rf(image_store)
      File.rm(document_db)
      File.rm(food_db)
    end)

    {:ok,
     document_store: document_store,
     image_store: image_store,
     document_db: document_db,
     food_db: food_db}
  end

  test "document assets decrypt and verify without exposing their locator" do
    bytes = "%PDF-1.7\nowner-only inspector\n"
    saved = Mcp.Documents.Store.put(bytes)
    id = insert_document(saved, "sample.pdf", "application/pdf")

    assert {:ok, %{assets: [asset], next_cursor: nil}} = Assets.list(:documents)
    assert asset.record_id == id
    assert asset.state == :present
    refute Map.has_key?(Map.from_struct(asset), :rel_path)

    assert {:ok, verified, ^bytes} = Assets.content(:document, id)
    assert verified.state == :verified
    assert verified.disposition == :inline
    assert {:ok, %{state: :verified}} = Assets.verify(:document, id)
  end

  test "document verification fails closed on metadata mismatch and authenticated-decrypt failure",
       %{
         document_store: document_store,
         document_db: document_db
       } do
    bytes = "%PDF-1.7\nuntampered\n"
    saved = Mcp.Documents.Store.put(bytes)
    id = insert_document(saved, "mismatch.pdf", "application/pdf")

    write!(document_db, "UPDATE documents SET byte_size = byte_size + 1 WHERE id = ?", [id])
    assert {:error, :size_mismatch} = Assets.content(:document, id)

    write!(document_db, "UPDATE documents SET byte_size = byte_size - 1 WHERE id = ?", [id])
    path = Path.join(document_store, saved.rel_path)
    <<head::binary-size(33), byte, rest::binary>> = File.read!(path)
    File.write!(path, head <> <<Bitwise.bxor(byte, 1)>> <> rest)

    assert {:error, :unavailable} = Assets.verify(:document, id)
  end

  test "local food assets are record-resolved, bounded, and traversal-safe", %{
    image_store: image_store
  } do
    bytes = <<0xFF, 0xD8, 0xFF>> <> String.duplicate("p", 256)
    sha = sha256(bytes)
    rel = "2026-07/#{sha}.jpg"
    File.mkdir_p!(Path.join(image_store, "2026-07"))
    File.write!(Path.join(image_store, rel), bytes)
    id = insert_food_photo("local", rel, nil, bytes, sha)

    assert {:ok, %{assets: [asset]}} = Assets.list(:food)
    assert asset.record_id == id
    assert asset.storage == :local
    assert asset.state == :present
    assert {:ok, %{state: :verified}, ^bytes} = Assets.content(:food_photo, id)

    bad_id = insert_food_photo("local", "../outside.jpg", nil, bytes, sha)
    assert {:ok, %{state: :unavailable}} = Assets.get(:food_photo, bad_id)
    assert {:error, :invalid_locator} = Assets.content(:food_photo, bad_id)
  end

  test "local food assets reject symlinks that escape the image store", %{
    image_store: image_store
  } do
    bytes = <<0xFF, 0xD8, 0xFF>> <> "outside-image"

    outside =
      Path.join(System.tmp_dir!(), "inspector_outside_#{System.unique_integer([:positive])}.jpg")

    rel = "2026-07/linked.jpg"
    link = Path.join(image_store, rel)

    File.write!(outside, bytes)
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(outside, link)
    on_exit(fn -> File.rm(outside) end)

    id = insert_food_photo("local", rel, nil, bytes, sha256(bytes))

    assert {:ok, %{assets: [asset]}} = Assets.list(:food)
    assert asset.record_id == id
    assert asset.state == :unavailable
    assert {:error, :invalid_locator} = Assets.content(:food_photo, id)
  end

  test "archived food assets proxy a bounded S3 GET and verify the expected digest" do
    body = <<0xFF, 0xD8, 0xFF>> <> String.duplicate("a", 100)
    key = "images/2026-07/#{sha256(body)}.jpg"

    Application.put_env(:mcp, :food_storage, Mcp.Inspector.AssetsTest.StorageStub)
    Application.put_env(:mcp, :inspector_asset_test_pid, self())
    Application.put_env(:mcp, :inspector_asset_test_body, body)

    id = insert_food_photo("archived", nil, key, body, sha256(body))

    assert {:ok, %{state: :unverified, storage: :archived}} = Assets.get(:food_photo, id)
    assert {:ok, %{state: :verified}, ^body} = Assets.content(:food_photo, id)
    assert_receive {:s3_get, ^key, max_bytes, opts}
    assert max_bytes == byte_size(body)
    assert opts == [timeout: 2_000]

    Application.put_env(:mcp, :inspector_asset_test_result, {:error, :too_large})
    assert {:error, :size_mismatch} = Assets.content(:food_photo, id)
  end

  test "asset cursors are versioned, opaque, and bound to their context" do
    Enum.each(1..51, fn index ->
      sha = index |> Integer.to_string() |> String.pad_leading(64, "0")

      insert_document(
        %{sha256: sha, byte_size: index, rel_path: "2026-07/#{sha}.enc"},
        "#{index}.pdf",
        "application/pdf"
      )
    end)

    assert {:ok, %{assets: first_page, next_cursor: cursor}} = Assets.list(:documents)
    assert length(first_page) == 50
    assert is_binary(cursor)
    refute cursor =~ ~r/\A\d+\z/

    assert {:ok, %{assets: [%{record_id: 1}], next_cursor: nil}} =
             Assets.list(:documents, cursor: cursor)

    assert {:error, :invalid_cursor} = Assets.list(:food, cursor: cursor)
    assert {:error, :invalid_cursor} = Assets.list(:documents, cursor: "not-a-cursor")

    tampered = cursor <> "x"
    assert {:error, :invalid_cursor} = Assets.list(:documents, cursor: tampered)
  end

  test "unknown kinds, malformed ids, and hash mismatches never broaden resolution" do
    assert {:error, :unknown_kind} = Assets.get("../../secrets", 1)
    assert {:error, :invalid_id} = Assets.get(:document, "1 OR 1=1")
    assert {:error, :unknown_context} = Assets.list(:auth)

    bytes = <<0xFF, 0xD8, 0xFF>> <> "wrong-digest"
    rel = "2026-07/bad.jpg"
    path = Mcp.Food.Image.local_path(rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    id = insert_food_photo("local", rel, nil, bytes, String.duplicate("0", 64))

    assert {:error, :hash_mismatch} = Assets.verify(:food_photo, id)
  end

  test "missing integrity metadata can never be promoted to verified" do
    bytes = <<0xFF, 0xD8, 0xFF>> <> "missing-integrity-metadata"
    rel = "2026-07/unverified.jpg"
    path = Mcp.Food.Image.local_path(rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)

    id =
      insert!(
        database(Food),
        """
        INSERT INTO food_entries (
          logged_at, eaten_at, local_date, input_modality, status,
          image_storage, image_local_path, image_mime
        ) VALUES (?, ?, '2026-07-14', 'image', 'analyzed', 'local', ?, 'image/jpeg')
        """,
        [System.system_time(:millisecond), System.system_time(:millisecond), rel]
      )

    assert {:ok, %{state: :unavailable}} = Assets.get(:food_photo, id)
    assert {:error, :unavailable} = Assets.content(:food_photo, id)
    assert {:error, :unavailable} = Assets.verify(:food_photo, id)
  end

  defp insert_document(saved, filename, content_type) do
    insert!(
      database(Documents),
      """
      INSERT INTO documents (sha256, filename, content_type, byte_size, rel_path)
      VALUES (?, ?, ?, ?, ?)
      """,
      [saved.sha256, filename, content_type, saved.byte_size, saved.rel_path]
    )
  end

  defp insert_food_photo(storage, rel, key, bytes, sha) do
    now = System.system_time(:millisecond)

    insert!(
      database(Food),
      """
      INSERT INTO food_entries (
        logged_at, eaten_at, local_date, input_modality, status,
        image_storage, image_local_path, image_key, image_mime, image_bytes, image_sha256
      ) VALUES (?, ?, '2026-07-14', 'image', 'analyzed', ?, ?, ?, 'image/jpeg', ?, ?)
      """,
      [now, now, storage, rel, key, byte_size(bytes), sha]
    )
  end

  defp create_asset_databases(document_db, food_db) do
    create!(document_db, """
    CREATE TABLE documents (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      sha256 TEXT NOT NULL,
      filename TEXT NOT NULL,
      content_type TEXT NOT NULL,
      byte_size INTEGER NOT NULL,
      rel_path TEXT NOT NULL,
      title TEXT,
      doc_date TEXT,
      status TEXT NOT NULL DEFAULT 'received',
      deleted_at TEXT,
      inserted_at TEXT NOT NULL DEFAULT (datetime('now'))
    )
    """)

    create!(food_db, """
    CREATE TABLE food_entries (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      logged_at INTEGER NOT NULL,
      eaten_at INTEGER NOT NULL,
      local_date TEXT NOT NULL,
      input_modality TEXT NOT NULL,
      meal_type TEXT,
      status TEXT NOT NULL,
      image_storage TEXT,
      image_local_path TEXT,
      image_key TEXT,
      image_mime TEXT,
      image_bytes INTEGER,
      image_sha256 TEXT
    )
    """)
  end

  defp create!(path, sql) do
    {:ok, connection} = Sqlite3.open(path)
    :ok = Sqlite3.execute(connection, sql)
    :ok = Sqlite3.close(connection)
  end

  defp insert!(path, sql, args) do
    {:ok, connection} = Sqlite3.open(path)
    {:ok, statement} = Sqlite3.prepare(connection, sql)
    :ok = Sqlite3.bind(statement, args)
    :done = Sqlite3.step(connection, statement)
    {:ok, id} = Sqlite3.last_insert_rowid(connection)
    :ok = Sqlite3.release(connection, statement)
    :ok = Sqlite3.close(connection)
    id
  end

  defp write!(path, sql, args) do
    {:ok, connection} = Sqlite3.open(path)
    {:ok, statement} = Sqlite3.prepare(connection, sql)
    :ok = Sqlite3.bind(statement, args)
    :done = Sqlite3.step(connection, statement)
    :ok = Sqlite3.release(connection, statement)
    :ok = Sqlite3.close(connection)
  end

  defp database(repo),
    do: Application.fetch_env!(:mcp, repo) |> Keyword.fetch!(:database)

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
