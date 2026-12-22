defmodule Mcp.DocumentsTest do
  @moduledoc """
  Documents vault domain logic: encrypted content-addressed storage (roundtrip,
  AEAD binding, traversal guards), ingest (sniffing, dedup, resurrect,
  filename sanitization), metadata updates + tags, soft delete / purge,
  metadata FTS, and stats. Pure local SQLite + a per-test tmp store dir.
  """
  use ExUnit.Case, async: false

  alias Mcp.Documents
  alias Mcp.Documents.Store
  alias Mcp.Repos.Documents, as: DocumentsRepo

  @pdf "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n%%EOF\n"
  @png <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1>>

  setup do
    # Oban + Triggers join the sandbox because ingest enqueues the OCR job and
    # emits vault.document.ingested.
    pids =
      for repo <- [Mcp.Repos.Documents, Mcp.Repos.Oban, Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store =
      Path.join(System.tmp_dir!(), "vault_test_#{System.unique_integer([:positive])}")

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

    {:ok, store: store}
  end

  defp ingest!(attrs \\ %{}) do
    {:ok, doc} =
      Documents.ingest(
        Map.merge(%{bytes: @pdf, filename: "report.pdf", source: "console"}, attrs)
      )

    doc
  end

  # ── encrypted store ───────────────────────────────────────────────────────────

  test "store roundtrip: bytes are encrypted on disk and decrypt via the row sha" do
    saved = Store.put(@pdf)
    on_disk = File.read!(Store.local_path(saved.rel_path))

    assert String.starts_with?(on_disk, "MDOC1")
    refute on_disk =~ "%PDF"
    assert byte_size(on_disk) > byte_size(@pdf)

    assert {:ok, @pdf} = Store.read(saved.rel_path, saved.sha256)
  end

  test "store read fails closed on a wrong sha (AEAD binding) and on traversal paths" do
    saved = Store.put(@pdf)
    wrong_sha = String.duplicate("0", 64)
    assert {:error, msg} = Store.read(saved.rel_path, wrong_sha)
    assert msg =~ "decryption failed"

    assert {:error, "invalid rel_path"} = Store.read("../oauth.db", saved.sha256)
    refute Store.delete("../oauth.db")
    assert Store.delete(saved.rel_path)
  end

  test "bounded reads authenticate exact expected bytes and reject growth before allocation" do
    saved = Store.put(@pdf)

    assert {:ok, @pdf} =
             Store.read_bounded(saved.rel_path, saved.sha256, saved.byte_size, 1024)

    assert {:error, :size_mismatch} =
             Store.read_bounded(saved.rel_path, saved.sha256, saved.byte_size + 1, 1024)

    path = Store.local_path(saved.rel_path)
    File.write!(path, File.read!(path) <> String.duplicate("x", 2_048))

    assert {:error, :size_mismatch} =
             Store.read_bounded(saved.rel_path, saved.sha256, saved.byte_size, 1024)

    File.write!(path, "truncated")

    assert {:error, :size_mismatch} =
             Store.read_bounded(saved.rel_path, saved.sha256, saved.byte_size, 1024)

    assert {:error, :invalid_locator} =
             Store.read_bounded("../oauth.db", saved.sha256, saved.byte_size, 1024)
  end

  test "bounded reads report same-size replacement authentication failures structurally" do
    saved = Store.put(@pdf)
    path = Store.local_path(saved.rel_path)
    <<head::binary-size(33), byte, rest::binary>> = File.read!(path)
    File.write!(path, head <> <<Bitwise.bxor(byte, 1)>> <> rest)

    assert {:error, :decrypt_failed} =
             Store.read_bounded(saved.rel_path, saved.sha256, saved.byte_size, 1024)
  end

  test "content addressing: same bytes land at the same rel_path" do
    assert Store.put(@pdf).rel_path == Store.put(@pdf).rel_path
  end

  # ── sniffing ──────────────────────────────────────────────────────────────────

  test "sniff detects pdf/png/jpeg and disambiguates office zips by extension" do
    assert Store.sniff_mime(@pdf) == "application/pdf"
    assert Store.sniff_mime(@png) == "image/png"
    assert Store.sniff_mime(<<0xFF, 0xD8, 0xFF, 0xE0>>) == "image/jpeg"

    zip = <<"PK", 3, 4, 20, 0>>
    assert Store.sniff_mime(zip, "letter.docx") =~ "wordprocessingml"
    assert Store.sniff_mime(zip, "deck.pptx") =~ "presentationml"
    assert Store.sniff_mime(zip, "archive.zip") == nil
    assert Store.sniff_mime("hello world") == nil
  end

  # ── ingest ────────────────────────────────────────────────────────────────────

  test "ingest stores encrypted bytes + a metadata row (status received)", %{store: store} do
    doc = ingest!(%{title: "Blood work", tags: ["Lab", "health "]})

    assert doc["status"] == "received"
    assert doc["content_type"] == "application/pdf"
    assert doc["byte_size"] == byte_size(@pdf)
    assert doc["title"] == "Blood work"
    assert doc["tags"] == ["health", "lab"]
    assert byte_size(doc["sha256"]) == 64

    on_disk = File.read!(Path.join(store, doc["rel_path"]))
    assert String.starts_with?(on_disk, "MDOC1")
  end

  test "ingest rejects unsupported bytes, empty bytes, and missing filename" do
    assert {:error, msg} = Documents.ingest(%{bytes: "plain text", filename: "a.txt"})
    assert msg =~ "unsupported"

    assert {:error, "no file content"} = Documents.ingest(%{bytes: "", filename: "a.pdf"})
    assert {:error, msg} = Documents.ingest(%{bytes: @pdf, filename: "   "})
    assert msg =~ "filename"
  end

  test "ingest sanitizes traversal-y filenames to their basename" do
    doc = ingest!(%{filename: "../../etc/passwd.pdf"})
    assert doc["filename"] == "passwd.pdf"
  end

  test "re-ingesting known bytes returns the existing document (duplicate)" do
    first = ingest!()
    {:ok, second} = Documents.ingest(%{bytes: @pdf, filename: "renamed.pdf"})

    assert second["duplicate"] == true
    assert second["id"] == first["id"]
    # the original filename is kept — dedup returns the EXISTING record
    assert second["filename"] == "report.pdf"
  end

  test "re-ingesting a soft-deleted document resurrects it" do
    doc = ingest!()
    {:ok, _} = Documents.soft_delete(doc["id"])
    assert {:ok, []} = Documents.list(%{})

    {:ok, restored} = Documents.ingest(%{bytes: @pdf, filename: "report.pdf"})
    assert restored["restored"] == true
    assert restored["id"] == doc["id"]
    assert restored["deleted_at"] == nil
    assert {:ok, [_]} = Documents.list(%{})
  end

  # ── update / tags ─────────────────────────────────────────────────────────────

  test "update sets, keeps (nil), and clears (empty string) metadata fields" do
    doc = ingest!()

    {:ok, updated} =
      Documents.update(doc["id"], %{
        title: "Q2 lab panel",
        doctype: "lab_report",
        correspondent: "Example Lab",
        doc_date: "2026-07-01",
        language: "de"
      })

    assert updated["title"] == "Q2 lab panel"
    assert updated["doctype"] == "lab_report"
    assert updated["doc_date"] == "2026-07-01"

    # nil keeps, "" clears
    {:ok, updated} = Documents.update(doc["id"], %{title: nil, correspondent: ""})
    assert updated["title"] == "Q2 lab panel"
    assert updated["correspondent"] == nil
  end

  test "update validates doc_date, requires a change, and errors on unknown ids" do
    doc = ingest!()

    assert {:error, msg} = Documents.update(doc["id"], %{doc_date: "01.07.2026"})
    assert msg =~ "YYYY-MM-DD"

    assert {:error, msg} = Documents.update(doc["id"], %{})
    assert msg =~ "at least one field"

    assert {:error, _} = Documents.update(99_999, %{title: "x"})
  end

  test "tags: replace-set semantics, normalization, and validation" do
    doc = ingest!(%{tags: ["alpha"]})

    {:ok, updated} = Documents.update(doc["id"], %{tags: ["Beta", "GAMMA", "beta"]})
    assert updated["tags"] == ["beta", "gamma"]

    {:ok, updated} = Documents.update(doc["id"], %{tags: []})
    assert updated["tags"] == []

    assert {:error, msg} = Documents.update(doc["id"], %{tags: ["with,comma"]})
    assert msg =~ "comma"
  end

  # ── list / filters ────────────────────────────────────────────────────────────

  test "list filters by q (filename/title), tag, doctype, and status" do
    a = ingest!(%{filename: "invoice-acme.pdf", tags: ["billing"]})
    b = ingest!(%{bytes: @pdf <> "2", filename: "labs.pdf", title: "Blood panel"})
    {:ok, _} = Documents.update(b["id"], %{doctype: "lab_report"})

    {:ok, [only]} = Documents.list(%{q: "acme"})
    assert only["id"] == a["id"]

    {:ok, [only]} = Documents.list(%{q: "blood"})
    assert only["id"] == b["id"]

    {:ok, [only]} = Documents.list(%{tag: "billing"})
    assert only["id"] == a["id"]

    {:ok, [only]} = Documents.list(%{doctype: "lab_report"})
    assert only["id"] == b["id"]

    {:ok, both} = Documents.list(%{status: "received"})
    assert length(both) == 2

    assert {:error, msg} = Documents.list(%{status: "bogus"})
    assert msg =~ "unknown status"
  end

  test "doctype counts drive exact type folders and retain an unfiled bucket" do
    invoice = ingest!(%{filename: "invoice-acme.pdf"})
    lab = ingest!(%{bytes: @pdf <> "2", filename: "labs.pdf", title: "Blood panel"})
    unfiled = ingest!(%{bytes: @pdf <> "3", filename: "letter.pdf"})

    {:ok, _} = Documents.update(invoice["id"], %{doctype: "invoice"})
    {:ok, _} = Documents.update(lab["id"], %{doctype: "lab_report"})

    assert {:ok,
            [
              %{"doctype" => "invoice", "count" => 1},
              %{"doctype" => "lab_report", "count" => 1},
              %{"doctype" => nil, "count" => 1}
            ]} = Documents.doctype_counts()

    DocumentsRepo.query!("UPDATE documents SET doctype = ? WHERE id = ?", [
      " lab_report ",
      lab["id"]
    ])

    assert {:ok, [%{"id" => id}]} = Documents.list(%{doctype: " lab_report "})
    assert id == lab["id"]

    assert {:ok,
            [
              %{"doctype" => "invoice", "count" => 1},
              %{"doctype" => "lab_report", "count" => 1},
              %{"doctype" => nil, "count" => 1}
            ]} = Documents.doctype_counts()

    assert {:ok, [only]} = Documents.list(%{missing_doctype: true})
    assert only["id"] == unfiled["id"]

    assert {:ok, _} = Documents.soft_delete(invoice["id"])

    assert {:ok,
            [
              %{"doctype" => "lab_report", "count" => 1},
              %{"doctype" => nil, "count" => 1}
            ]} = Documents.doctype_counts()

    assert {:ok, [%{"doctype" => "lab_report", "count" => 1}]} =
             Documents.doctype_counts(%{q: "blood"})

    assert {:error, message} = Documents.doctype_counts(%{status: "bogus"})
    assert message =~ "unknown status"
  end

  test "metadata updates, soft deletes, and restorations broadcast folder changes" do
    Phoenix.PubSub.subscribe(Mcp.PubSub, "documents:updates")

    doc = ingest!()
    assert_receive {:document_updated, id}
    assert id == doc["id"]

    assert {:ok, _} = Documents.update(id, %{doctype: "lab_report"})
    assert_receive {:document_updated, ^id}

    assert {:ok, _} = Documents.soft_delete(id)
    assert_receive {:document_updated, ^id}

    assert {:ok, %{"restored" => true}} =
             Documents.ingest(%{bytes: @pdf, filename: "restored.pdf", source: "console"})

    assert_receive {:document_updated, ^id}
  end

  # ── delete / purge ────────────────────────────────────────────────────────────

  test "soft delete hides; the trash view shows; purge needs delete first", %{store: store} do
    doc = ingest!()
    rel = doc["rel_path"]

    assert {:error, msg} = Documents.purge(doc["id"])
    assert msg =~ "not deleted"

    {:ok, %{"deleted" => true}} = Documents.soft_delete(doc["id"])
    assert {:error, _} = Documents.soft_delete(doc["id"])

    {:ok, [trashed]} = Documents.list(%{deleted: true})
    assert trashed["id"] == doc["id"]

    assert File.exists?(Path.join(store, rel))
    {:ok, %{"purged" => true}} = Documents.purge(doc["id"])
    refute File.exists?(Path.join(store, rel))
    assert {:error, _} = Documents.get(doc["id"])
  end

  test "original_bytes decrypts the stored file for download" do
    doc = ingest!()
    assert {:ok, got, @pdf} = Documents.original_bytes(doc["id"])
    assert got["id"] == doc["id"]
  end

  # ── search ────────────────────────────────────────────────────────────────────

  test "FTS search matches title, correspondent, and filename with prefixes" do
    a = ingest!(%{filename: "steuerbescheid-2025.pdf"})
    b = ingest!(%{bytes: @pdf <> "2", filename: "x.pdf", title: "Blutbild Quartal"})
    {:ok, _} = Documents.update(b["id"], %{correspondent: "Example Lab"})

    {:ok, [hit]} = Documents.search("steuer")
    assert hit["id"] == a["id"]

    {:ok, [hit]} = Documents.search("blutbild")
    assert hit["id"] == b["id"]

    {:ok, [hit]} = Documents.search("example lab")
    assert hit["id"] == b["id"]

    # deleted documents drop out of search
    {:ok, _} = Documents.soft_delete(b["id"])
    assert {:ok, []} = Documents.search("blutbild")

    assert {:error, _} = Documents.search("   ")
    assert {:ok, []} = Documents.search("!!!")
  end

  # ── stats ─────────────────────────────────────────────────────────────────────

  test "stats counts live documents by status" do
    assert Documents.stats() == %{"documents" => 0, "by_status" => %{}}
    assert Documents.storage_stats() == %{files: 0, bytes: 0}

    ingest!()
    ingest!(%{bytes: @pdf <> "2", filename: "b.pdf"})

    assert %{"documents" => 2, "by_status" => %{"received" => 2}} = Documents.stats()
    assert Documents.storage_stats() == %{files: 2, bytes: byte_size(@pdf) * 2 + 1}
  end
end
