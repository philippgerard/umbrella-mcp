defmodule McpWeb.Console.InspectorLiveTest do
  use McpWeb.ConnCase, async: false

  @endpoint McpWeb.ConsoleEndpoint

  import Phoenix.LiveViewTest

  alias Exqlite.Sqlite3
  alias Mcp.Auth.WebauthnCredential
  alias Mcp.Repos.{Documents, Food}
  alias Mcp.Security.InspectorGrants
  alias McpWeb.Console.InspectorAccess

  setup %{conn: conn} do
    suffix = System.unique_integer([:positive])
    database = Path.join(System.tmp_dir!(), "inspector_live_#{suffix}.db")
    food_database = Path.join(System.tmp_dir!(), "inspector_live_food_#{suffix}.db")
    store = Path.join(System.tmp_dir!(), "inspector_live_store_#{suffix}")
    File.mkdir_p!(store)
    create_database!(database)
    create_food_database!(food_database)

    secret_locator = "owner/private/do-not-render-#{suffix}.enc"
    insert_fixture_rows!(database, secret_locator)
    insert_food_fixture_row!(food_database)

    previous_documents = Application.get_env(:mcp, Documents)
    previous_food = Application.get_env(:mcp, Food)
    previous_store = Application.get_env(:mcp, :document_store_path)

    Application.put_env(
      :mcp,
      Documents,
      Keyword.put(previous_documents, :database, database)
    )

    Application.put_env(
      :mcp,
      Food,
      Keyword.put(previous_food, :database, food_database)
    )

    Application.put_env(:mcp, :document_store_path, store)

    credential_id = "inspector-live-#{suffix}"

    credential =
      Mcp.Repos.Auth.insert!(%WebauthnCredential{
        credential_id: credential_id,
        public_key: <<0>>,
        aaguid: "00000000",
        sign_count: 0,
        created_at: System.system_time(:second)
      })

    session_id = InspectorAccess.new_console_session_id()
    access_until = InspectorAccess.now() + 900
    :ok = InspectorGrants.grant(session_id, access_until, credential_id, credential.id)

    conn =
      init_test_session(conn, %{
        console_authed: true,
        console_session_id: session_id,
        inspector_access_until: access_until,
        inspector_credential_id: credential_id,
        inspector_credential_row_id: credential.id
      })

    on_exit(fn ->
      InspectorGrants.revoke(session_id)
      restore_env(Documents, previous_documents)
      restore_env(Food, previous_food)
      restore_env(:document_store_path, previous_store)
      File.rm(database)
      File.rm(food_database)
      File.rm_rf(store)
    end)

    {:ok, conn: conn, database: database, secret_locator: secret_locator}
  end

  test "record navigation includes the expanded curated contexts", %{conn: conn} do
    {:ok, view, _html} =
      live(conn, "/inspector?view=records&context=documents&collection=documents")

    for context <- ~w(health food mood environment music bank parqet documents) do
      assert has_element?(
               view,
               "#inspector-mobile-context option[value='#{context}']"
             )
    end

    {:ok, parqet, _html} =
      live(conn, "/inspector?view=records&context=parqet&collection=holdings")

    assert has_element?(parqet, "#inspector-collection-title", "Holdings")
    assert has_element?(parqet, ".tc-inspector-collection", "Rent schedules")

    {:ok, environment, _html} =
      live(conn, "/inspector?view=records&context=environment&collection=days")

    assert has_element?(environment, "#inspector-collection-title", "Daily summaries")
    assert has_element?(environment, ".tc-inspector-collection", "Hourly conditions")
    assert has_element?(environment, ".tc-inspector-collection", "Inferred location hours")
    assert has_element?(environment, ".tc-inspector-collection", "Places")
  end

  test "lazy OCR stays out of list HTML and is escaped after explicit expansion", %{
    conn: conn,
    secret_locator: secret_locator
  } do
    {:ok, view, html} =
      live(conn, "/inspector?view=records&context=documents&collection=ocr_pages")

    assert has_element?(view, "#inspector-record-table")
    assert has_element?(view, "#inspector-mobile-record-nav")
    assert html =~ "OCR pages"
    refute html =~ "stored-ocr-marker"
    refute html =~ secret_locator

    html =
      view
      |> element("#inspector-record-table tbody tr[phx-click='select_row']:last-child")
      |> render_click()

    assert html =~ "stored-ocr-marker"
    assert html =~ "&lt;script&gt;alert(&#39;stored&#39;)&lt;/script&gt;"
    refute html =~ "<script>alert('stored')</script>"
    refute html =~ secret_locator
    assert has_element?(view, "a", "related Documents / Documents")
  end

  test "detail grids preserve whitespace only on actual raw values", %{conn: conn} do
    {:ok, records, _html} =
      live(conn, "/inspector?view=records&context=documents&collection=documents")

    records
    |> element("#inspector-record-table tbody tr[phx-click='select_row']")
    |> render_click()

    assert has_element?(
             records,
             ".tc-inspector-field-value > .tc-inspector-raw-value",
             "first summary line"
           )

    assert has_element?(
             records,
             ".tc-inspector-field-value > .tc-inspector-raw-value",
             "second summary line"
           )

    {:ok, assets, _html} =
      live(conn, "/inspector?view=assets&context=documents&selected=document%3A1")

    assert has_element?(
             assets,
             ".tc-inspector-asset-detail .tc-inspector-field-value > .tc-inspector-raw-value",
             "application/pdf"
           )

    assert has_element?(
             assets,
             ".tc-inspector-asset-detail .tc-inspector-field-value[role='status']",
             "missing"
           )
  end

  test "catalog-approved filters and ordering are reconstructed from URL state", %{conn: conn} do
    {:ok, view, _html} =
      live(
        conn,
        "/inspector?view=records&context=documents&collection=ocr_pages&q=second-marker&filter_field=page_no&filter_op=gte&filter_value=2&sort=page_no&direction=asc"
      )

    assert has_element?(view, "#inspector-search[value='second-marker']")
    assert has_element?(view, "select[name='filter_field'] option[value='page_no'][selected]")
    assert has_element?(view, "select[name='filter_op'] option[value='gte'][selected]")
    assert has_element?(view, "select[name='sort'] option[value='page_no'][selected]")
    assert has_element?(view, "select[name='direction'] option[value='asc'][selected]")

    assert has_element?(
             view,
             "#inspector-record-table tbody tr[phx-click='select_row']",
             "222"
           )

    refute has_element?(
             view,
             "#inspector-record-table tbody tr[phx-click='select_row']",
             "111"
           )
  end

  test "a selected record outside the current keyset page is resolved and rendered", %{
    conn: conn,
    database: database
  } do
    insert_additional_ocr_rows!(database, 3..52)
    selected = encoded_identity("documents", "ocr_pages", [1])

    {:ok, view, html} =
      live(
        conn,
        "/inspector?" <>
          URI.encode_query(%{
            "view" => "records",
            "context" => "documents",
            "collection" => "ocr_pages",
            "selected" => selected
          })
      )

    assert page_element_count(view, "#inspector-record-table tbody tr[phx-click='select_row']") ==
             50

    refute has_element?(
             view,
             "#inspector-record-table tbody tr[phx-click='select_row']",
             "111"
           )

    assert has_element?(view, "#inspector-selected-record", "111")

    assert has_element?(
             view,
             "#inspector-record-table tbody tr[phx-click='select_row']:first-child",
             "5200"
           )

    assert has_element?(
             view,
             "#inspector-record-table tbody tr[phx-click='select_row']:last-child",
             "300"
           )

    assert html =~ "stored-ocr-marker"
    assert html =~ "&lt;script&gt;alert(&#39;stored&#39;)&lt;/script&gt;"
    refute html =~ "<script>alert('stored')</script>"
  end

  test "search state is capped at the query engine's 256-byte limit", %{conn: conn} do
    {:ok, view, _html} =
      live(conn, "/inspector?view=records&context=documents&collection=ocr_pages")

    assert has_element?(view, "#inspector-search[maxlength='256']")

    render_change(view, "filter", %{"q" => String.duplicate("x", 300)})
    patched_path = assert_patch(view)
    query = patched_path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert byte_size(query["q"]) == 256
    assert query["q"] == String.duplicate("x", 256)
    assert has_element?(view, "#inspector-search[value='#{query["q"]}']")

    render_change(view, "filter", %{"q" => String.duplicate("é", 200)})
    patched_path = assert_patch(view)
    query = patched_path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert byte_size(query["q"]) == 256
    assert String.valid?(query["q"])
    assert String.length(query["q"]) == 128
  end

  test "asset UI exposes only a logical content route and never the storage locator", %{
    conn: conn,
    secret_locator: secret_locator
  } do
    {:ok, view, html} =
      live(conn, "/inspector?view=assets&context=documents&selected=document%3A1")

    assert has_element?(view, "#inspector-assets")

    assert has_element?(
             view,
             "#inspector-asset-list a[href='/inspector/assets/document/1/content']"
           )

    assert html =~ "owner-record.pdf"
    assert has_element?(view, ".tc-inspector-asset-detail [role='status']", "missing")
    refute html =~ secret_locator
  end

  test "document originals and food photos use the same compact expandable asset list", %{
    conn: conn
  } do
    {:ok, documents, _html} = live(conn, "/inspector?view=assets&context=documents")

    assert has_element?(documents, "#inspector-asset-list[role='list']")
    assert has_element?(documents, "#inspector-asset-list-head", "Asset")
    assert has_element?(documents, "#inspector-asset-list-head", "Filename")
    assert has_element?(documents, "#inspector-asset-list-head", "Bytes")
    assert has_element?(documents, "#inspector-asset-list-head", "Storage")
    assert has_element?(documents, "#inspector-asset-list-head", "Integrity")

    assert has_element?(
             documents,
             "#inspector-asset-list > article[role='listitem'] button.tc-inspector-asset-summary[aria-expanded='false']",
             "Owner record"
           )

    refute has_element?(
             documents,
             "#inspector-asset-list a[href='/inspector/assets/document/1/content']"
           )

    documents
    |> element("#inspector-asset-list button[phx-value-id='document:1']")
    |> render_click()

    patched_query =
      documents
      |> assert_patch()
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()

    assert patched_query == %{
             "context" => "documents",
             "selected" => "document:1",
             "view" => "assets"
           }

    assert has_element?(
             documents,
             "#inspector-asset-list button[phx-value-id='document:1'][aria-expanded='true']"
           )

    assert has_element?(
             documents,
             "#inspector-asset-list a[href='/inspector/assets/document/1/content']",
             "open"
           )

    {:ok, food, _html} = live(conn, "/inspector?view=assets&context=food")

    assert has_element?(food, "#inspector-asset-list[role='list']")

    assert has_element?(
             food,
             "#inspector-asset-list > article[role='listitem'] button.tc-inspector-asset-summary",
             "2026-07-14 · lunch"
           )

    assert has_element?(food, "#inspector-asset-list", "food-7.jpg")
    assert has_element?(food, "#inspector-asset-list", "archived")
    assert has_element?(food, "#inspector-asset-list", "unverified")
  end

  test "asset next-page links preserve signed cursors longer than 100 bytes", %{
    conn: conn,
    database: database
  } do
    insert_additional_documents!(database, 2..52)

    {:ok, view, _html} = live(conn, "/inspector?view=assets&context=documents")

    assert page_element_count(view, "#inspector-asset-list > article") == 50
    assert has_element?(view, "#inspector-assets-next-page")

    view
    |> element("#inspector-assets-next-page")
    |> render_click()

    patched_path = assert_patch(view)
    query = patched_path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert byte_size(query["cursor"]) > 100
    refute has_element?(view, "#inspector-asset-error")
    assert page_element_count(view, "#inspector-asset-list > article") == 2
    assert has_element?(view, "#inspector-asset-list > article:first-of-type", "asset-2.pdf")
    assert has_element?(view, "#inspector-asset-list > article:last-of-type", "owner-record.pdf")
  end

  test "a selected asset outside the current keyset page renders without changing the page", %{
    conn: conn,
    database: database
  } do
    insert_additional_documents!(database, 2..52)

    {:ok, view, _html} =
      live(conn, "/inspector?view=assets&context=documents&selected=document%3A1")

    assert page_element_count(view, "#inspector-asset-list > article") == 50
    assert has_element?(view, "#inspector-selected-asset", "owner-record.pdf")
    refute has_element?(view, "#inspector-asset-list > article", "owner-record.pdf")
    assert has_element?(view, "#inspector-asset-list > article:first-of-type", "asset-52.pdf")
    assert has_element?(view, "#inspector-asset-list > article:last-of-type", "asset-3.pdf")
  end

  test "asset verification runs asynchronously and maps success and task exits", %{conn: conn} do
    test_pid = self()

    put_asset_verifier(fn kind, id ->
      send(test_pid, {:verification_started, self(), kind, id})

      receive do
        {:finish_verification, result} -> result
      end
    end)

    {:ok, view, _html} =
      live(conn, "/inspector?view=assets&context=documents&selected=document%3A1")

    html =
      view
      |> element("button[phx-click='verify_asset'][phx-value-id='1']")
      |> render_click()

    assert html =~ "verifying…"
    assert_receive {:verification_started, task, :document, 1}
    send(task, {:finish_verification, {:error, :hash_mismatch}})

    _html = render_async(view, 1_000)
    assert has_element?(view, ".tc-inspector-asset-detail [role='status']", "mismatch")
    refute has_element?(view, "button", "verifying…")

    put_asset_verifier(fn _kind, _id -> raise "verification crashed" end)

    view
    |> element("button[phx-click='verify_asset'][phx-value-id='1']")
    |> render_click()

    _html = render_async(view, 1_000)
    assert has_element?(view, ".tc-inspector-asset-detail [role='status']", "unavailable")
  end

  test "verification results are discarded after navigation", %{conn: conn} do
    test_pid = self()

    put_asset_verifier(fn kind, id ->
      send(test_pid, {:verification_started, self(), kind, id})

      receive do
        {:finish_verification, result} -> result
      end
    end)

    {:ok, view, _html} =
      live(conn, "/inspector?view=assets&context=documents&selected=document%3A1")

    view
    |> element("button[phx-click='verify_asset'][phx-value-id='1']")
    |> render_click()

    assert_receive {:verification_started, task, :document, 1}

    html =
      render_patch(
        view,
        "/inspector?view=assets&context=documents"
      )

    assert html =~ ~s(id="inspector-assets")
    assert has_element?(view, "#inspector-asset-list .tc-pill", "missing")
    refute html =~ "verifying…"

    send(task, {:finish_verification, {:error, :hash_mismatch}})
    html = render_async(view, 1_000)

    assert html =~ ~s(id="inspector-assets")
    assert has_element?(view, "#inspector-asset-list .tc-pill", "missing")
    refute has_element?(view, "#inspector-asset-list .tc-pill", "mismatch")
  end

  test "verification results are discarded when expected metadata changes", %{
    conn: conn,
    database: database
  } do
    test_pid = self()

    put_asset_verifier(fn kind, id ->
      send(test_pid, {:verification_started, self(), kind, id})

      receive do
        {:finish_verification, result} -> result
      end
    end)

    {:ok, view, _html} =
      live(conn, "/inspector?view=assets&context=documents&selected=document%3A1")

    view
    |> element("button[phx-click='verify_asset'][phx-value-id='1']")
    |> render_click()

    assert_receive {:verification_started, task, :document, 1}

    execute!(database, "UPDATE documents SET sha256 = ? WHERE id = 1", [String.duplicate("1", 64)])

    send(task, {:finish_verification, {:error, :hash_mismatch}})

    _html = render_async(view, 1_000)
    assert has_element?(view, ".tc-inspector-asset-detail [role='status']", "missing")
    refute has_element?(view, ".tc-inspector-asset-detail [role='status']", "mismatch")
    refute has_element?(view, "button", "verifying…")
  end

  defp create_database!(path) do
    {:ok, connection} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(connection, """
      CREATE TABLE document_pages (
        id INTEGER PRIMARY KEY,
        document_id INTEGER NOT NULL,
        page_no INTEGER NOT NULL,
        markdown TEXT NOT NULL
      );

      CREATE TABLE documents (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        sha256 TEXT NOT NULL,
        filename TEXT NOT NULL,
        content_type TEXT NOT NULL,
        byte_size INTEGER NOT NULL,
        page_count INTEGER,
        status TEXT NOT NULL,
        stage TEXT,
        last_error TEXT,
        title TEXT,
        doc_date TEXT,
        correspondent TEXT,
        doctype TEXT,
        language TEXT,
        summary TEXT,
        ingest_source TEXT NOT NULL,
        rel_path TEXT NOT NULL,
        ocr_model TEXT,
        deleted_at TEXT,
        inserted_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
      """)

    :ok = Sqlite3.close(connection)
  end

  defp create_food_database!(path) do
    {:ok, connection} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(connection, """
      CREATE TABLE food_entries (
        id INTEGER PRIMARY KEY,
        local_date TEXT,
        input_modality TEXT,
        meal_type TEXT,
        image_storage TEXT,
        image_local_path TEXT,
        image_key TEXT,
        image_mime TEXT,
        image_bytes INTEGER,
        image_sha256 TEXT
      );
      """)

    :ok = Sqlite3.close(connection)
  end

  defp insert_fixture_rows!(path, secret_locator) do
    {:ok, connection} = Sqlite3.open(path)

    insert!(
      connection,
      "INSERT INTO document_pages (id, document_id, page_no, markdown) VALUES (?, ?, ?, ?)",
      [1, 111, 1, "<script>alert('stored')</script> stored-ocr-marker"]
    )

    insert!(
      connection,
      "INSERT INTO document_pages (id, document_id, page_no, markdown) VALUES (?, ?, ?, ?)",
      [2, 222, 2, "second-marker"]
    )

    insert!(
      connection,
      """
      INSERT INTO documents (
        id, sha256, filename, content_type, byte_size, page_count, status, stage,
        title, summary, ingest_source, rel_path, inserted_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        1,
        String.duplicate("0", 64),
        "owner-record.pdf",
        "application/pdf",
        20,
        2,
        "ready",
        "complete",
        "Owner record",
        "first summary line\nsecond summary line",
        "console",
        secret_locator,
        "2026-07-14 10:00:00",
        "2026-07-14 10:00:00"
      ]
    )

    :ok = Sqlite3.close(connection)
  end

  defp insert_food_fixture_row!(path) do
    {:ok, connection} = Sqlite3.open(path)

    insert!(
      connection,
      """
      INSERT INTO food_entries (
        id, local_date, input_modality, meal_type, image_storage,
        image_key, image_mime, image_bytes, image_sha256
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        7,
        "2026-07-14",
        "image",
        "lunch",
        "archived",
        "images/2026/07/food-7.jpg",
        "image/jpeg",
        400_000,
        String.duplicate("7", 64)
      ]
    )

    :ok = Sqlite3.close(connection)
  end

  defp insert_additional_ocr_rows!(path, range) do
    {:ok, connection} = Sqlite3.open(path)

    Enum.each(range, fn id ->
      insert!(
        connection,
        "INSERT INTO document_pages (id, document_id, page_no, markdown) VALUES (?, ?, ?, ?)",
        [id, id * 100, id, "page-#{id}"]
      )
    end)

    :ok = Sqlite3.close(connection)
  end

  defp insert_additional_documents!(path, range) do
    {:ok, connection} = Sqlite3.open(path)

    Enum.each(range, fn id ->
      insert!(
        connection,
        """
        INSERT INTO documents (
          id, sha256, filename, content_type, byte_size, page_count, status, stage,
          title, ingest_source, rel_path, inserted_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
          id,
          String.duplicate("0", 64),
          "asset-#{id}.pdf",
          "application/pdf",
          id,
          1,
          "ready",
          "complete",
          "Asset #{id}",
          "console",
          "owner/private/asset-#{id}.enc",
          "2026-07-14 10:00:00",
          "2026-07-14 10:00:00"
        ]
      )
    end)

    :ok = Sqlite3.close(connection)
  end

  defp page_element_count(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.count()
  end

  defp encoded_identity(context, collection, values) do
    Jason.encode!(%{
      "v" => 1,
      "context" => context,
      "collection" => collection,
      "values" => values
    })
    |> Base.url_encode64(padding: false)
  end

  defp put_asset_verifier(verifier) do
    previous = Application.get_env(:mcp_web, :inspector_asset_verifier)
    Application.put_env(:mcp_web, :inspector_asset_verifier, verifier)

    on_exit(fn ->
      if previous do
        Application.put_env(:mcp_web, :inspector_asset_verifier, previous)
      else
        Application.delete_env(:mcp_web, :inspector_asset_verifier)
      end
    end)
  end

  defp execute!(path, sql, args) do
    {:ok, connection} = Sqlite3.open(path)
    insert!(connection, sql, args)
    :ok = Sqlite3.close(connection)
  end

  defp insert!(connection, sql, args) do
    {:ok, statement} = Sqlite3.prepare(connection, sql)
    :ok = Sqlite3.bind(statement, args)
    :done = Sqlite3.step(connection, statement)
    :ok = Sqlite3.release(connection, statement)
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
