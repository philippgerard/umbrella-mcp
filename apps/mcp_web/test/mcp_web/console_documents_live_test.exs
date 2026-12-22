defmodule McpWeb.Console.DocumentsLiveTest do
  @moduledoc """
  Console documents page: the codebase's first LiveView upload (entries stream
  over the socket and are ingested as each one lands — auto_upload, no submit),
  lazy doctype folders, flat filtered results, edit-in-place metadata, soft
  delete, and the authed download route (decrypt-on-the-fly).
  """
  # async: false — mutates global app env (store path) and shared sandboxes.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint McpWeb.ConsoleEndpoint

  @pdf "%PDF-1.4\nconsole live test\n%%EOF\n"

  setup do
    pids =
      for repo <- [Mcp.Repos.Documents, Mcp.Repos.Approvals, Mcp.Repos.Oban, Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store = Path.join(System.tmp_dir!(), "docs_live_#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)
    prev = Application.get_env(:mcp, :document_store_path)
    Application.put_env(:mcp, :document_store_path, store)

    on_exit(fn ->
      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)

      if prev,
        do: Application.put_env(:mcp, :document_store_path, prev),
        else: Application.delete_env(:mcp, :document_store_path)

      File.rm_rf(store)
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  # auto_upload consumes each entry the moment it completes, so render_upload/2
  # alone ingests — there is no submit to follow it with.
  defp upload_pdf(view, name \\ "scan.pdf", content \\ @pdf) do
    view
    |> file_input("#doc-upload", :document, [
      %{name: name, content: content, type: "application/pdf"}
    ])
    |> render_upload(name)
  end

  defp folder_key(nil), do: "unfiled"
  defp folder_key(doctype), do: Base.url_encode64(doctype, padding: false)

  defp open_folder(view, doctype) do
    view
    |> element("#document-folder-toggle-#{folder_key(doctype)}")
    |> render_click()
  end

  defp expand_document(view, id) do
    view
    |> element("#doc-#{id} button[phx-click=expand]")
    |> render_click()
  end

  # NOTE: a single file_input drives ONE test UploadClient, which joins a channel
  # per entry and links to each. Consuming an entry stops its UploadChannel with
  # {:shutdown, :closed}, which kills that client, which in turn kills its sibling
  # channels — so the first consume tears down the whole selection. A multi-entry
  # drop can therefore only be driven one entry deep here, and the "others still
  # in flight" state is not observable. Both are artifacts of consuming on
  # progress under LiveViewTest; in a browser every entry uploads on its own
  # channel and is unaffected by a sibling being consumed.

  test "renders the empty state", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/documents")

    assert has_element?(view, "#document-results-empty", "no documents")
    assert has_element?(view, "#doc-upload")
    assert render(view) =~ "encrypted at rest"
  end

  test "uploads a document into Unfiled and loads it only when the folder opens", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/documents")

    html = upload_pdf(view)
    assert html =~ "1 stored"
    assert has_element?(view, "#document-folder-unfiled[role=listitem]")
    assert has_element?(view, "#document-folder-count-unfiled", "1 document")
    {:ok, [doc]} = Mcp.Documents.list(%{})
    refute has_element?(view, "#doc-#{doc["id"]}")

    open_folder(view, nil)
    assert has_element?(view, "#document-folder-toggle-unfiled[aria-expanded=true]")
    assert has_element?(view, "#document-folder-contents-unfiled[role=region]")
    assert has_element?(view, "#doc-upload-tally", "1 stored")
    assert has_element?(view, "#doc-#{doc["id"]}", "scan.pdf")
    assert has_element?(view, "#doc-#{doc["id"]}", "received")

    # a re-upload of the same bytes reports the dedup instead of duplicating
    html = upload_pdf(view, "again.pdf")
    assert html =~ "already in the vault"
    assert has_element?(view, "#document-folder-count-unfiled", "1 document")
    assert has_element?(view, "#document-list #doc-#{doc["id"]}")
  end

  test "accepts a selection far larger than the old five-file cap, ingesting as each lands",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/documents")

    files =
      for i <- 1..15,
          do: %{name: "scan_#{i}.pdf", content: @pdf <> to_string(i), type: "application/pdf"}

    input = file_input(view, "#doc-upload", :document, files)

    # Preflight covers the whole selection, so a cap below 15 fails right here
    # with {:error, [[ref, "too_many_files"]]} rather than a rendered page.
    html = render_upload(input, "scan_1.pdf")
    assert is_binary(html), "a 15-file selection was rejected: #{inspect(html)}"
    refute html =~ "too many files"

    # One entry of the fifteen completed, and it is already in the vault with no
    # submit anywhere in this test: ingest is driven by that entry's own progress,
    # which is exactly the drain the old consume-everything-on-submit could not do.
    assert html =~ "1 stored"
    assert has_element?(view, "#document-folder-count-unfiled", "1 document")
    refute has_element?(view, "#document-list")

    {:ok, docs} = Mcp.Documents.list(%{})
    assert Enum.map(docs, & &1["filename"]) == ["scan_1.pdf"]
  end

  test "a rejected file is counted and named rather than flashed away", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/documents")

    # the mime is sniffed from magic bytes, so a .pdf that is not a PDF is
    # rejected by ingest itself, after the entry has streamed in fine
    html = upload_pdf(view, "bogus.pdf", "not a pdf at all")

    assert html =~ "1 failed"
    assert html =~ "bogus.pdf"
    assert {:ok, []} = Mcp.Documents.list(%{})
  end

  test "the tally accumulates across drops", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/documents")

    assert upload_pdf(view, "a.pdf", @pdf <> "a") =~ "1 stored"

    html = upload_pdf(view, "b.pdf", @pdf <> "b")
    assert html =~ "2 stored"
    assert has_element?(view, "#document-folder-count-unfiled", "2 documents")

    open_folder(view, nil)
    assert has_element?(view, "#document-list", "a.pdf")
    assert has_element?(view, "#document-list", "b.pdf")
  end

  test "filename filtering uses flat results and clearing restores collapsed folders", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/documents")
    upload_pdf(view, "steuer.pdf")
    upload_pdf(view, "labs.pdf", @pdf <> "2")
    {:ok, docs} = Mcp.Documents.list(%{})
    steuer = Enum.find(docs, &(&1["filename"] == "steuer.pdf"))

    view |> element("#doc-filter") |> render_change(%{"q" => "steuer"})
    assert has_element?(view, "#document-filter-results #doc-#{steuer["id"]}", "steuer.pdf")
    refute has_element?(view, "#document-folders")
    refute has_element?(view, "#document-filter-results", "labs.pdf")

    view |> element("#doc-filter") |> render_change(%{"q" => ""})
    assert has_element?(view, "#document-folders[role=list]")
    refute has_element?(view, "#document-filter-results")
    refute has_element?(view, "#doc-#{steuer["id"]}")

    open_folder(view, nil)
    assert has_element?(view, "#document-list", "labs.pdf")
  end

  test "edits metadata in place", %{conn: conn} do
    {:ok, view, _} = live(conn, "/documents")
    upload_pdf(view)
    {:ok, [doc]} = Mcp.Documents.list(%{})

    open_folder(view, nil)
    expand_document(view, doc["id"])
    view |> element("#doc-#{doc["id"]} button", "edit") |> render_click()

    html =
      view
      |> element("#doc-edit-#{doc["id"]}")
      |> render_submit(%{
        "doc" => %{
          "id" => to_string(doc["id"]),
          "title" => "Blutbild Q2",
          "doctype" => "lab_report",
          "correspondent" => "Example Lab",
          "doc_date" => "2026-07-01",
          "language" => "de",
          "summary" => "Quartals-Panel",
          "tags" => "health, lab"
        }
      })

    assert html =~ "updated"
    assert has_element?(view, "#document-folder-#{folder_key("lab_report")}", "Lab reports")
    refute has_element?(view, "#doc-#{doc["id"]}")

    open_folder(view, "lab_report")
    assert has_element?(view, "#doc-#{doc["id"]}", "Blutbild Q2")
    assert has_element?(view, "#doc-#{doc["id"]}", "lab_report")

    {:ok, updated} = Mcp.Documents.get(doc["id"])
    assert updated["tags"] == ["health", "lab"]
  end

  test "soft-deletes from the list", %{conn: conn} do
    {:ok, view, _} = live(conn, "/documents")
    upload_pdf(view)
    {:ok, [doc]} = Mcp.Documents.list(%{})

    open_folder(view, nil)
    expand_document(view, doc["id"])
    html = view |> element("#doc-#{doc["id"]} button", "delete") |> render_click()
    assert html =~ "deleted"
    assert {:ok, []} = Mcp.Documents.list(%{})
    refute has_element?(view, "#document-folder-unfiled")
  end

  test "download route decrypts and serves the original when authed", %{conn: conn} do
    {:ok, doc} =
      Mcp.Documents.ingest(%{bytes: @pdf, filename: "scan.pdf", source: "console"})

    resp = get(conn, "/documents/#{doc["id"]}/download")
    assert resp.status == 200
    assert resp.resp_body == @pdf

    assert Plug.Conn.get_resp_header(resp, "content-disposition") |> hd() =~ "scan.pdf"

    assert get(conn, "/documents/99999/download").status == 404
  end

  test "download route requires Console auth" do
    resp = build_conn() |> get("/documents/1/download")
    assert resp.status in [302, 401]
  end

  test "shows extracted text and offers reprocess once pages exist", %{conn: conn} do
    {:ok, doc} = Mcp.Documents.ingest(%{bytes: @pdf, filename: "scan.pdf", source: "console"})

    Mcp.Documents.put_pages(
      doc["id"],
      %{pages: [%{page_no: 1, markdown: "# Blutbild\nLDL 3.0"}], model: "m", pages_processed: 1},
      1
    )

    {:ok, view, _html} = live(conn, "/documents")

    open_folder(view, nil)
    html = expand_document(view, doc["id"])
    assert html =~ "re-classify"

    html = view |> element("#doc-#{doc["id"]} button[phx-click=text]") |> render_click()
    assert html =~ "Blutbild"
    assert html =~ "1 pages extracted"

    html =
      view
      |> element("#doc-#{doc["id"]} button", "re-run ocr")
      |> render_click()

    assert html =~ "Reprocess queued"
  end

  test "the filter bar narrows by status and doctype", %{conn: conn} do
    {:ok, a} = Mcp.Documents.ingest(%{bytes: @pdf, filename: "rechnung.pdf", source: "console"})
    {:ok, _} = Mcp.Documents.update(a["id"], %{doctype: "invoice"})

    {:ok, _} =
      Mcp.Documents.ingest(%{bytes: @pdf <> "2", filename: "brief.pdf", source: "console"})

    {:ok, view, _html} = live(conn, "/documents")
    assert has_element?(view, "#document-folder-#{folder_key("invoice")}", "Invoices")
    assert has_element?(view, "#document-folder-unfiled", "Unfiled")
    refute has_element?(view, "#doc-#{a["id"]}")

    view
    |> element("#doc-filter")
    |> render_change(%{"q" => "", "status" => "", "doctype" => "invoice"})

    assert has_element?(view, "#document-filter-results #doc-#{a["id"]}", "rechnung.pdf")
    refute has_element?(view, "#document-filter-results", "brief.pdf")

    html =
      view
      |> element("#doc-filter")
      |> render_change(%{"q" => "", "status" => "failed", "doctype" => ""})

    refute html =~ "rechnung.pdf"
    assert has_element?(view, "#document-results-empty", "no documents match")
  end

  test "groups exact doctypes into lazy human-readable folders", %{conn: conn} do
    {:ok, lab_a} =
      Mcp.Documents.ingest(%{bytes: @pdf, filename: "lab-a.pdf", source: "console"})

    {:ok, lab_b} =
      Mcp.Documents.ingest(%{bytes: @pdf <> "2", filename: "lab-b.pdf", source: "console"})

    {:ok, invoice} =
      Mcp.Documents.ingest(%{bytes: @pdf <> "3", filename: "invoice.pdf", source: "console"})

    {:ok, _} = Mcp.Documents.update(lab_a["id"], %{doctype: "lab_report"})
    {:ok, _} = Mcp.Documents.update(lab_b["id"], %{doctype: "lab_report"})
    {:ok, _} = Mcp.Documents.update(invoice["id"], %{doctype: "invoice"})

    {:ok, view, _html} = live(conn, "/documents")
    lab_key = folder_key("lab_report")

    assert has_element?(view, "#document-folders[role=list]")
    assert has_element?(view, "#document-folder-#{lab_key}[role=listitem]", "Lab reports")
    assert has_element?(view, "#document-folder-count-#{lab_key}", "2 documents")
    assert has_element?(view, "#document-folder-toggle-#{lab_key}[aria-expanded=false]")
    refute has_element?(view, "#doc-#{lab_a["id"]}")
    refute has_element?(view, "#document-folder-contents-#{lab_key}")

    open_folder(view, "lab_report")
    assert has_element?(view, "#document-folder-toggle-#{lab_key}[aria-expanded=true]")
    assert has_element?(view, "#document-folder-contents-#{lab_key}[role=region]")
    assert has_element?(view, "#doc-#{lab_a["id"]}", "lab-a.pdf")
    assert has_element?(view, "#doc-#{lab_b["id"]}", "lab-b.pdf")
    refute has_element?(view, "#doc-#{invoice["id"]}")

    open_folder(view, "lab_report")
    assert has_element?(view, "#document-folder-toggle-#{lab_key}[aria-expanded=false]")
    refute has_element?(view, "#document-folder-contents-#{lab_key}")
    refute has_element?(view, "#doc-#{lab_a["id"]}")
  end

  test "classification updates folder membership over PubSub without a page refresh", %{
    conn: conn
  } do
    {:ok, doc} = Mcp.Documents.ingest(%{bytes: @pdf, filename: "pending.pdf", source: "console"})
    {:ok, view, _html} = live(conn, "/documents")

    open_folder(view, nil)
    assert has_element?(view, "#doc-#{doc["id"]}", "pending.pdf")

    assert :ok =
             Mcp.Documents.apply_classification(
               doc["id"],
               %{"doctype" => "lab_report", "title" => "Panel", "tags" => []},
               1
             )

    render(view)
    lab_key = folder_key("lab_report")
    assert has_element?(view, "#document-folder-#{lab_key}", "Lab reports")
    refute has_element?(view, "#document-folder-unfiled")
    refute has_element?(view, "#doc-#{doc["id"]}")

    open_folder(view, "lab_report")
    assert has_element?(view, "#doc-#{doc["id"]}", "Panel")
  end

  test "live classification defers folder refresh while metadata is being edited", %{conn: conn} do
    {:ok, editing} =
      Mcp.Documents.ingest(%{bytes: @pdf, filename: "editing.pdf", source: "console"})

    {:ok, _remaining} =
      Mcp.Documents.ingest(%{bytes: @pdf <> "2", filename: "remaining.pdf", source: "console"})

    {:ok, view, _html} = live(conn, "/documents")
    open_folder(view, nil)
    expand_document(view, editing["id"])
    view |> element("#doc-#{editing["id"]} button[phx-click=edit]") |> render_click()
    assert has_element?(view, "#doc-edit-#{editing["id"]}")

    assert :ok =
             Mcp.Documents.apply_classification(
               editing["id"],
               %{"doctype" => "lab_report", "title" => "Background title", "tags" => []},
               1
             )

    render(view)
    assert has_element?(view, "#doc-edit-#{editing["id"]}")
    assert has_element?(view, "#doc-edit-#{editing["id"]}", "a live update arrived")

    Phoenix.PubSub.broadcast(
      Mcp.PubSub,
      "documents:updates",
      {:document_updated, editing["id"]}
    )

    render(view)
    assert has_element?(view, "#doc-edit-#{editing["id"]}")
    assert has_element?(view, "#doc-edit-#{editing["id"]}", "a live update arrived")

    view |> element("#doc-edit-#{editing["id"]} button", "cancel") |> render_click()
    refute has_element?(view, "#doc-#{editing["id"]}")
    assert has_element?(view, "#document-folder-unfiled", "1 document")
    assert has_element?(view, "#document-folder-#{folder_key("lab_report")}", "Lab reports")
  end
end
