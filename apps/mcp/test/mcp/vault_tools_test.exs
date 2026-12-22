defmodule Mcp.VaultToolsTest do
  @moduledoc """
  Vault tool wrappers over Mcp.Documents: input resolution (base64 / missing
  input), response shaping ({documents, count}, rel_path never leaks), the
  deleted-document guard on get, and delete/update passthrough. The
  document_url path (SSRF-guarded fetch) is exercised only for its error
  envelope — the pinned fetch itself is shared infrastructure.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  @pdf "%PDF-1.4\nvault tool test\n%%EOF\n"

  setup do
    pids =
      for repo <- [Mcp.Repos.Documents, Mcp.Repos.Oban, Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store = Path.join(System.tmp_dir!(), "vault_tools_#{System.unique_integer([:positive])}")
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

    :ok
  end

  defp ingest_via_tool!(filename \\ "report.pdf") do
    {:ok, doc} =
      call_tool(Mcp.Tools.VaultIngest, %{
        document_base64: Base.encode64(@pdf),
        filename: filename,
        tags: ["Lab"]
      })

    doc
  end

  test "vault.ingest with base64 stores and returns the document without rel_path" do
    doc = ingest_via_tool!()

    assert doc["status"] == "received"
    assert doc["content_type"] == "application/pdf"
    assert doc["ingest_source"] == "mcp"
    assert doc["tags"] == ["lab"]
    refute Map.has_key?(doc, "rel_path")
  end

  test "vault.ingest validates its inputs" do
    assert {:error, msg} = call_tool(Mcp.Tools.VaultIngest, %{document_base64: "!!!not-b64"})
    assert msg =~ "not valid base64"

    assert {:error, msg} =
             call_tool(Mcp.Tools.VaultIngest, %{document_base64: Base.encode64(@pdf)})

    assert msg =~ "filename is required"

    assert {:error, msg} = call_tool(Mcp.Tools.VaultIngest, %{})
    assert msg =~ "document_url or document_base64"

    assert {:error, msg} =
             call_tool(Mcp.Tools.VaultIngest, %{
               document_base64: Base.encode64("just text"),
               filename: "a.txt"
             })

    assert msg =~ "unsupported"
  end

  test "vault.ingest document_url fails with a clear error on an unusable url" do
    assert {:error, msg} =
             call_tool(Mcp.Tools.VaultIngest, %{document_url: "ftp://example.com/a.pdf"})

    assert msg =~ "could not fetch"
  end

  test "vault.list_documents returns {documents, count} and applies filters" do
    ingest_via_tool!()

    assert {:ok, %{"count" => 1, "documents" => [doc]}} =
             call_tool(Mcp.Tools.VaultListDocuments, %{})

    refute Map.has_key?(doc, "rel_path")

    assert {:ok, %{"count" => 0}} = call_tool(Mcp.Tools.VaultListDocuments, %{q: "nomatch"})
    assert {:ok, %{"count" => 1}} = call_tool(Mcp.Tools.VaultListDocuments, %{tag: "lab"})
    assert {:error, _} = call_tool(Mcp.Tools.VaultListDocuments, %{status: "bogus"})
  end

  test "vault.get_document returns metadata, guards deleted documents" do
    doc = ingest_via_tool!()

    assert {:ok, got} = call_tool(Mcp.Tools.VaultGetDocument, %{id: doc["id"]})
    assert got["filename"] == "report.pdf"
    refute Map.has_key?(got, "rel_path")

    assert {:ok, by_ref} = call_tool(Mcp.Tools.VaultGetDocument, %{ref: doc["ref"]})
    assert by_ref["id"] == doc["id"]

    assert {:error, exclusive_msg} =
             call_tool(Mcp.Tools.VaultGetDocument, %{id: doc["id"], ref: doc["ref"]})

    assert exclusive_msg =~ "id or ref, not both"
    assert {:error, missing_msg} = call_tool(Mcp.Tools.VaultGetDocument, %{})
    assert missing_msg =~ "pass id or ref"

    assert {:ok, _} = call_tool(Mcp.Tools.VaultDeleteDocument, %{id: doc["id"]})
    assert {:error, msg} = call_tool(Mcp.Tools.VaultGetDocument, %{id: doc["id"]})
    assert msg =~ "deleted"

    assert {:error, _} = call_tool(Mcp.Tools.VaultGetDocument, %{id: 99_999})
  end

  test "vault.update_document edits metadata and replaces tags" do
    doc = ingest_via_tool!()

    assert {:ok, updated} =
             call_tool(Mcp.Tools.VaultUpdateDocument, %{
               id: doc["id"],
               title: "Blutbild",
               doctype: "lab_report",
               doc_date: "2026-07-01",
               tags: ["health", "2026"]
             })

    assert updated["title"] == "Blutbild"
    assert updated["doctype"] == "lab_report"
    assert updated["tags"] == ["2026", "health"]

    assert {:error, msg} =
             call_tool(Mcp.Tools.VaultUpdateDocument, %{id: doc["id"], doc_date: "bogus"})

    assert msg =~ "YYYY-MM-DD"
  end

  test "vault.search ranks metadata matches" do
    doc = ingest_via_tool!("steuerbescheid.pdf")

    assert {:ok, %{"count" => 1, "documents" => [hit]}} =
             call_tool(Mcp.Tools.VaultSearch, %{query: "steuer"})

    assert hit["id"] == doc["id"]
    assert {:error, _} = call_tool(Mcp.Tools.VaultSearch, %{query: "  "})
  end

  test "vault.delete_document soft-deletes and reports missing ids" do
    doc = ingest_via_tool!()

    assert {:ok, %{"deleted" => true}} =
             call_tool(Mcp.Tools.VaultDeleteDocument, %{id: doc["id"]})

    assert {:error, _} = call_tool(Mcp.Tools.VaultDeleteDocument, %{id: doc["id"]})
  end

  test "every vault tool declares scopes and derives sane annotations" do
    for mod <- [
          Mcp.Tools.VaultIngest,
          Mcp.Tools.VaultListDocuments,
          Mcp.Tools.VaultGetDocument,
          Mcp.Tools.VaultSearch,
          Mcp.Tools.VaultUpdateDocument,
          Mcp.Tools.VaultDeleteDocument
        ] do
      assert mod.__scopes__() not in [nil, []]
      assert String.starts_with?(mod.name(), "vault.")
    end

    assert Mcp.Tools.VaultListDocuments.annotations()["readOnlyHint"] == true
    assert Mcp.Tools.VaultDeleteDocument.annotations()["destructiveHint"] == true
    assert Mcp.Tools.VaultIngest.annotations()["readOnlyHint"] == false
  end
end
