defmodule McpWeb.Console.InspectorAssetControllerTest.ExpiringStorage do
  @moduledoc false

  def configured?, do: true

  def get_object(_key, _max_bytes, _opts) do
    %{session_id: session_id, body: body} =
      Application.fetch_env!(:mcp, :inspector_expiring_storage)

    :ok = Mcp.Security.InspectorGrants.revoke(session_id)
    {:ok, body}
  end
end

defmodule McpWeb.Console.InspectorAssetControllerTest do
  use McpWeb.ConnCase, async: false

  alias Exqlite.Sqlite3
  alias Mcp.Auth.WebauthnCredential
  alias Mcp.Repos.{Documents, Food}
  alias Mcp.Security.InspectorGrants
  alias McpWeb.Console.InspectorAccess
  alias McpWeb.Console.InspectorAssetController

  setup %{conn: conn} do
    suffix = System.unique_integer([:positive, :monotonic])
    document_db = Path.join(System.tmp_dir!(), "inspector_web_documents_#{suffix}.db")
    food_db = Path.join(System.tmp_dir!(), "inspector_web_food_#{suffix}.db")
    document_store = Path.join(System.tmp_dir!(), "inspector_web_document_store_#{suffix}")
    image_store = Path.join(System.tmp_dir!(), "inspector_web_image_store_#{suffix}")
    File.mkdir_p!(document_store)
    File.mkdir_p!(image_store)
    create_databases(document_db, food_db)

    previous = %{
      Documents => Application.fetch_env!(:mcp, Documents),
      Food => Application.fetch_env!(:mcp, Food),
      document_store_path: Application.get_env(:mcp, :document_store_path),
      image_store_path: Application.get_env(:mcp, :image_store_path),
      food_storage: Application.get_env(:mcp, :food_storage),
      inspector_expiring_storage: Application.get_env(:mcp, :inspector_expiring_storage)
    }

    Application.put_env(:mcp, Documents, Keyword.put(previous[Documents], :database, document_db))
    Application.put_env(:mcp, Food, Keyword.put(previous[Food], :database, food_db))
    Application.put_env(:mcp, :document_store_path, document_store)
    Application.put_env(:mcp, :image_store_path, image_store)

    credential_id = "inspector-asset-controller-#{suffix}"

    credential =
      Mcp.Repos.Auth.insert!(%WebauthnCredential{
        credential_id: credential_id,
        public_key: <<0>>,
        sign_count: 0,
        created_at: System.system_time(:second)
      })

    session_id = InspectorAccess.new_console_session_id()
    access_until = InspectorAccess.now() + 900
    :ok = InspectorGrants.grant(session_id, access_until, credential_id, credential.id)

    inspector_session = %{
      console_authed: true,
      console_session_id: session_id,
      inspector_access_until: access_until,
      inspector_credential_id: credential_id,
      inspector_credential_row_id: credential.id
    }

    conn = init_test_session(conn, inspector_session)

    on_exit(fn ->
      InspectorGrants.revoke(session_id)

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
     conn: conn,
     document_db: document_db,
     food_db: food_db,
     image_store: image_store,
     inspector_session: inspector_session,
     inspector_session_id: session_id}
  end

  test "encrypted PDF content is integrity-checked and sent inline with private headers", %{
    conn: conn,
    document_db: document_db
  } do
    bytes = "%PDF-1.7\ninspector controller\n"
    saved = Mcp.Documents.Store.put(bytes)

    id =
      insert!(
        document_db,
        "INSERT INTO documents (sha256, filename, content_type, byte_size, rel_path) VALUES (?, ?, ?, ?, ?)",
        [saved.sha256, "proof.pdf", "application/pdf", saved.byte_size, saved.rel_path]
      )

    response =
      InspectorAssetController.content(conn, %{"kind" => "document", "id" => to_string(id)})

    assert response.status == 200
    assert response.resp_body == bytes
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]
    assert ["application/pdf"] = get_resp_header(response, "content-type")
    assert [disposition] = get_resp_header(response, "content-disposition")
    assert disposition =~ "inline"
    assert disposition =~ "proof.pdf"
  end

  test "food photos use a pinned image MIME and mismatch responses never contain bytes", %{
    conn: conn,
    food_db: food_db,
    image_store: image_store,
    inspector_session: inspector_session
  } do
    bytes = <<0xFF, 0xD8, 0xFF>> <> String.duplicate("i", 80)
    sha = sha256(bytes)
    rel = "2026-07/#{sha}.jpg"
    File.mkdir_p!(Path.join(image_store, "2026-07"))
    File.write!(Path.join(image_store, rel), bytes)

    id =
      insert!(
        food_db,
        """
        INSERT INTO food_entries (
          logged_at, eaten_at, local_date, input_modality, status,
          image_storage, image_local_path, image_mime, image_bytes, image_sha256
        ) VALUES (1, 1, '2026-07-14', 'image', 'analyzed', 'local', ?, 'text/html', ?, ?)
        """,
        [rel, byte_size(bytes), sha]
      )

    response =
      InspectorAssetController.content(conn, %{"kind" => "food_photo", "id" => to_string(id)})

    assert response.status == 200
    assert response.resp_body == bytes
    assert ["image/jpeg"] = get_resp_header(response, "content-type")

    write!(food_db, "UPDATE food_entries SET image_sha256 = ? WHERE id = ?", [
      String.duplicate("0", 64),
      id
    ])

    mismatch =
      InspectorAssetController.content(authorized_conn(inspector_session), %{
        "kind" => "food_photo",
        "id" => to_string(id)
      })

    assert mismatch.status == 409
    assert mismatch.resp_body == "asset integrity mismatch"
    assert get_resp_header(mismatch, "cache-control") == ["private, no-store"]
  end

  test "unknown logical kinds and injection-shaped ids are indistinguishable from missing",
       %{conn: conn, inspector_session: inspector_session} do
    unknown = InspectorAssetController.content(conn, %{"kind" => "../../secrets", "id" => "1"})
    assert unknown.status == 404
    assert unknown.resp_body == "not found"

    injected =
      InspectorAssetController.content(authorized_conn(inspector_session), %{
        "kind" => "document",
        "id" => "1 OR 1=1"
      })

    assert injected.status == 404
    assert injected.resp_body == "not found"
  end

  test "an Inspector window expiring during a remote read sends no asset bytes", %{
    conn: conn,
    food_db: food_db,
    inspector_session_id: session_id
  } do
    bytes = <<0xFF, 0xD8, 0xFF>> <> "expires-during-read"

    id =
      insert!(
        food_db,
        """
        INSERT INTO food_entries (
          logged_at, eaten_at, local_date, input_modality, status,
          image_storage, image_key, image_mime, image_bytes, image_sha256
        ) VALUES (1, 1, '2026-07-14', 'image', 'analyzed', 'archived', ?, 'image/jpeg', ?, ?)
        """,
        ["images/expiry.jpg", byte_size(bytes), sha256(bytes)]
      )

    Application.put_env(
      :mcp,
      :food_storage,
      McpWeb.Console.InspectorAssetControllerTest.ExpiringStorage
    )

    Application.put_env(:mcp, :inspector_expiring_storage, %{
      session_id: session_id,
      body: bytes
    })

    response =
      InspectorAssetController.content(conn, %{
        "kind" => "food_photo",
        "id" => to_string(id)
      })

    assert response.halted
    assert response.status == 302

    assert get_resp_header(response, "location") == [
             InspectorAccess.unlock_path("/inspector")
           ]

    refute response.resp_body =~ bytes
  end

  defp create_databases(document_db, food_db) do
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

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp authorized_conn(session), do: init_test_session(build_conn(), session)
end
