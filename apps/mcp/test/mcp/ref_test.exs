defmodule Mcp.RefTest do
  use ExUnit.Case, async: false

  alias Mcp.Documents
  alias Mcp.Ref
  alias Mcp.Repos.Documents, as: DocumentsRepo
  alias Mcp.TestSupport.ConfiguredRefTarget

  @pdf "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n%%EOF\n"

  setup do
    pids =
      for repo <- [Mcp.Repos.Documents, Mcp.Repos.Oban, Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store =
      Path.join(System.tmp_dir!(), "ref_test_#{System.unique_integer([:positive])}")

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

  defp ingest!(attrs \\ %{}) do
    {:ok, doc} =
      Documents.ingest(
        Map.merge(%{bytes: @pdf, filename: "report.pdf", source: "console"}, attrs)
      )

    doc
  end

  defp restore_app_env(app, key) do
    previous = Application.fetch_env(app, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  test "parses canonical vault document refs strictly" do
    doc = ingest!()
    uri = doc["ref"]

    assert {:ok, ref} = Ref.parse(uri)
    assert ref.uri == uri
    assert ref.target_type == :vault_document
    assert ref.id == doc["public_uuid"]

    assert {:error, :invalid_ref} = Ref.parse(String.upcase(uri))
    assert {:error, :invalid_ref} = Ref.parse(uri <> "?x=1")
    assert {:error, :invalid_ref} = Ref.parse("life://vault/document/#{doc["id"]}")
    assert {:error, :invalid_ref} = Ref.parse("life:/document/#{doc["public_uuid"]}")
    assert {:error, :unknown_target} = Ref.parse("life://vault/todo/#{doc["public_uuid"]}")
    assert {:error, :invalid_ref} = Ref.parse("vault:#{doc["id"]}")
  end

  test "roundtrips a stable document ref without using integer id as public identity" do
    doc = ingest!(%{title: "Private title"})

    assert doc["ref"] == "life://vault/document/#{doc["public_uuid"]}"
    assert {:ok, same} = Documents.get_by_public_uuid(doc["public_uuid"])
    assert same["id"] == doc["id"]
    assert same["ref"] == doc["ref"]

    assert {:ok, resolved} = Ref.resolve(doc["ref"])

    assert resolved == %{
             "ref" => doc["ref"],
             "target_type" => "vault.document",
             "public_uuid" => doc["public_uuid"],
             "status" => "active"
           }

    assert Ref.exists?(doc["ref"])
    assert {:ok, "vault:read"} = Ref.required_scope(doc["ref"])
    assert {:ok, [:evidence]} = Ref.capabilities(doc["ref"])
    assert Ref.supports?(doc["ref"], :evidence)
  end

  test "configured ref targets dispatch from app config and expose capabilities" do
    restore_app_env(:mcp, Ref)

    Application.put_env(:mcp, Ref,
      targets: [ConfiguredRefTarget, Mcp.Ref.VaultDocument, Mcp.Ref.TodoItem]
    )

    uri = "life://fixture/item/00000000-0000-4000-8000-000000000001"

    assert {:ok, ref} = Ref.parse(uri)
    assert ref.uri == uri
    assert ref.target_type == :fixture_item
    assert ref.module == ConfiguredRefTarget
    assert {:ok, "fixture:read"} = Ref.required_scope(ref)
    assert {:ok, [:evidence]} = Ref.capabilities(ref)
    assert Ref.supports?(ref, :evidence)
    assert {:ok, %{"status" => "active"}} = Ref.resolve(ref)
  end

  test "summaries are metadata-only and mark soft-deleted refs as deleted" do
    doc = ingest!(%{title: "Do not expose this title"})
    {:ok, _} = Documents.update(doc["id"], %{summary: "Do not expose this summary"})
    {:ok, _} = Documents.soft_delete(doc["id"])

    assert {:ok, summary} = Ref.summary(doc["ref"])
    assert summary["status"] == "deleted"
    assert summary["target_type"] == "vault.document"
    assert summary["public_uuid"] == doc["public_uuid"]
    assert summary["content_type"] == "application/pdf"
    refute Map.has_key?(summary, "title")
    refute Map.has_key?(summary, "summary")
    refute Ref.exists?(doc["ref"])

    assert {:ok, resolved} = Ref.resolve(doc["ref"])
    assert resolved["status"] == "deleted"
  end

  test "missing targets resolve as not_found and summarize as missing" do
    missing = "life://vault/document/00000000-0000-5000-8000-000000000000"

    assert {:error, :not_found} = Ref.resolve(missing)
    refute Ref.exists?(missing)
    assert {:ok, summary} = Ref.summary(missing)
    assert summary["status"] == "missing"
    assert summary["public_uuid"] == "00000000-0000-5000-8000-000000000000"
  end

  test "legacy rows receive one persisted random public UUID without changing updated_at" do
    doc = ingest!()
    previous_updated_at = doc["updated_at"]

    DocumentsRepo.query!("UPDATE documents SET public_uuid = NULL WHERE id = ?", [doc["id"]])

    assert {:ok, backfilled} = Documents.get(doc["id"])
    assert Documents.valid_public_uuid?(backfilled["public_uuid"])
    refute backfilled["public_uuid"] == doc["public_uuid"]
    assert backfilled["ref"] == "life://vault/document/#{backfilled["public_uuid"]}"
    assert backfilled["updated_at"] == previous_updated_at

    assert {:ok, read_again} = Documents.get(doc["id"])
    assert read_again["public_uuid"] == backfilled["public_uuid"]
    assert read_again["ref"] == backfilled["ref"]

    assert %{rows: [[stored]]} =
             DocumentsRepo.query!("SELECT public_uuid FROM documents WHERE id = ?", [doc["id"]])

    assert stored == backfilled["public_uuid"]
  end
end
