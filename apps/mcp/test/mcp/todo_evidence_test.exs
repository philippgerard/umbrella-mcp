defmodule Mcp.TodoEvidenceTest do
  use ExUnit.Case, async: false

  alias Mcp.{Documents, Ref, Todos}
  alias Mcp.Repos.Todos, as: TodosRepo
  alias Mcp.TestSupport.ConfiguredRefTarget
  import Mcp.ToolHelpers

  @pdf "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n%%EOF\n"
  @fixture_ref "life://fixture/item/00000000-0000-4000-8000-000000000001"

  setup do
    owners =
      for repo <- [Mcp.Repos.Todos, Mcp.Repos.Documents, Mcp.Repos.Oban, Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    Todos.install_schema!()
    TodosRepo.query!("DELETE FROM todo_evidence_links")
    TodosRepo.query!("DELETE FROM todos")

    store =
      Path.join(System.tmp_dir!(), "todo_evidence_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(store)
    previous_store = Application.get_env(:mcp, :document_store_path)
    Application.put_env(:mcp, :document_store_path, store)

    on_exit(fn ->
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)

      if previous_store,
        do: Application.put_env(:mcp, :document_store_path, previous_store),
        else: Application.delete_env(:mcp, :document_store_path)

      File.rm_rf(store)
    end)

    :ok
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

  defp create_todo_and_document! do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Check evidence"})
    assert {:ok, doc} = Documents.ingest(%{bytes: @pdf, filename: "report.pdf", source: "test"})

    {todo, doc}
  end

  test "Todo and Vault use stable typed refs across database boundaries" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Read the report"})
    assert {:ok, doc} = Documents.ingest(%{bytes: @pdf, filename: "report.pdf", source: "test"})

    assert todo["ref"] == "life://todo/item/#{todo["id"]}"
    assert {:ok, todo_ref} = Ref.parse(todo["ref"])
    assert todo_ref.target_type == :todo_item
    assert {:ok, "todo:read"} = Ref.required_scope(todo["ref"])

    assert {:ok, %{"link" => link}} =
             Todos.link_evidence(todo["id"], doc["ref"], %{
               relation: "source",
               proposed: true,
               confidence: 0.8
             })

    assert link["todo_ref"] == todo["ref"]
    assert link["target_ref"] == doc["ref"]
    assert link["relation"] == "source"
    assert link["state"] == "proposed"
    assert link["target"]["status"] == "active"

    assert {:ok, %{"count" => 1, "links" => [listed]}} = Todos.list_evidence(todo["id"])
    assert listed["id"] == link["id"]

    assert {:ok, _deleted} = Documents.soft_delete(doc["id"])
    assert {:ok, %{"links" => [dangling]}} = Todos.list_evidence(todo["id"])
    assert dangling["target"]["status"] == "deleted"

    assert {:ok, %{"unlinked" => true}} = Todos.unlink_evidence(todo["id"], link["id"])
    assert {:ok, %{"count" => 0, "links" => []}} = Todos.list_evidence(todo["id"])
  end

  test "linking rejects unknown, missing, and unsupported refs" do
    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Check evidence"})

    missing = "life://vault/document/00000000-0000-4000-8000-000000000000"
    assert {:error, _} = Todos.link_evidence(todo["id"], missing)

    assert {:error, "invalid or unavailable evidence link attributes"} =
             Todos.link_evidence(todo["id"], todo["ref"])

    assert {:error, _} = Todos.link_evidence(todo["id"], "vault:123")
  end

  test "evidence tools enforce vault target read scope dynamically" do
    {todo, doc} = create_todo_and_document!()

    assert {:error, message} =
             call_tool(
               Mcp.Tools.TodoLinkEvidence,
               %{id: todo["id"], target_ref: doc["ref"]},
               frame(["todo:write"])
             )

    assert message =~ "insufficient scope"
    assert {:ok, %{"count" => 0}} = Todos.list_evidence(todo["id"])

    assert {:ok, %{"link" => link}} =
             call_tool(
               Mcp.Tools.TodoLinkEvidence,
               %{id: todo["id"], target_ref: doc["ref"]},
               frame(["todo:write", "vault:read"])
             )

    assert {:error, message} =
             call_tool(
               Mcp.Tools.TodoListEvidence,
               %{id: todo["id"]},
               frame(["todo:read"])
             )

    assert message =~ "insufficient scope"

    assert {:ok, %{"count" => 1, "links" => [_]}} =
             call_tool(
               Mcp.Tools.TodoListEvidence,
               %{id: todo["id"]},
               frame(["todo:read", "vault:read"])
             )

    assert {:error, message} =
             call_tool(
               Mcp.Tools.TodoUnlinkEvidence,
               %{id: todo["id"], link_id: link["id"]},
               frame(["todo:write"])
             )

    assert message =~ "insufficient scope"

    assert {:ok, %{"unlinked" => true}} =
             call_tool(
               Mcp.Tools.TodoUnlinkEvidence,
               %{id: todo["id"], link_id: link["id"]},
               frame(["todo:write", "vault:read"])
             )
  end

  test "evidence tools use configured target scopes without a vault dependency" do
    restore_app_env(:mcp, Ref)

    Application.put_env(:mcp, Ref,
      targets: [ConfiguredRefTarget, Mcp.Ref.VaultDocument, Mcp.Ref.TodoItem]
    )

    assert {:ok, %{"todo" => todo}} = Todos.create(%{"title" => "Check fixture evidence"})

    assert {:error, message} =
             call_tool(
               Mcp.Tools.TodoLinkEvidence,
               %{id: todo["id"], target_ref: @fixture_ref},
               frame(["todo:write", "vault:read"])
             )

    assert message =~ "insufficient scope"

    assert {:ok, %{"link" => link}} =
             call_tool(
               Mcp.Tools.TodoLinkEvidence,
               %{id: todo["id"], target_ref: @fixture_ref},
               frame(["todo:write", "fixture:read"])
             )

    assert link["target_ref"] == @fixture_ref

    assert {:ok, %{"count" => 1, "links" => [listed]}} =
             call_tool(
               Mcp.Tools.TodoListEvidence,
               %{id: todo["id"]},
               frame(["todo:read", "fixture:read"])
             )

    assert listed["target"]["target_type"] == "fixture.item"

    assert {:ok, %{"unlinked" => true}} =
             call_tool(
               Mcp.Tools.TodoUnlinkEvidence,
               %{id: todo["id"], link_id: link["id"]},
               frame(["todo:write", "fixture:read"])
             )
  end
end
