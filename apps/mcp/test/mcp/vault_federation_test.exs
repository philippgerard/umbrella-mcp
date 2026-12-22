defmodule Mcp.VaultFederationTest do
  @moduledoc """
  The vault's cross-context read surfaces: the SCOPE-GATED knowledge corpus
  (document text must not become readable through knowledge:read alone), the
  timeline day source (ingested-that-day summaries), and the mcp.get_context
  vault section.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  @pdf "%PDF-1.4\nfederation test\n%%EOF\n"

  setup do
    pids =
      for repo <- [
            Mcp.Repos.Documents,
            Mcp.Repos.Oban,
            Mcp.Repos.Triggers,
            Mcp.Repos.Zettel,
            Mcp.Repos.Logbook,
            Mcp.Repos.Crm
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store = Path.join(System.tmp_dir!(), "vault_fed_#{System.unique_integer([:positive])}")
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

  defp ingest_with_text! do
    {:ok, doc} = Mcp.Documents.ingest(%{bytes: @pdf, filename: "steuerbescheid.pdf"})

    Mcp.Documents.put_pages(
      doc["id"],
      %{
        pages: [%{page_no: 1, markdown: "Steuerbescheid 2025 Finanzamt"}],
        model: "m",
        pages_processed: 1
      },
      1
    )

    doc
  end

  # ── knowledge federation (scope-gated) ────────────────────────────────────────

  test "knowledge_search includes the vault corpus ONLY when vault:read is granted" do
    doc = ingest_with_text!()

    # knowledge:read alone: vault absent from the default corpora
    {:ok, without} =
      call_tool(
        Mcp.Tools.KnowledgeSearch,
        %{query: "steuerbescheid"},
        frame(["knowledge:read"])
      )

    refute "vault" in without["scopes"]
    refute Map.has_key?(without["results"], "vault")

    # explicitly requesting the vault corpus without the scope: unavailable
    {:ok, denied} =
      call_tool(
        Mcp.Tools.KnowledgeSearch,
        %{query: "steuerbescheid", scopes: ["vault"]},
        frame(["knowledge:read"])
      )

    assert denied["results"]["vault"]["status"] == "unavailable"
    assert denied["results"]["vault"]["reason"] =~ "vault:read"

    # with vault:read granted: the corpus joins the default set and hits
    {:ok, with_vault} =
      call_tool(
        Mcp.Tools.KnowledgeSearch,
        %{query: "steuerbescheid"},
        frame(["knowledge:read", "vault:read"])
      )

    assert "vault" in with_vault["scopes"]
    %{"items" => [hit | _]} = with_vault["results"]["vault"]
    assert hit["ref"] == doc["ref"]
    assert hit["source"] == "vault"
  end

  test "Mcp.Knowledge.search fails closed when granted_scopes is absent" do
    ingest_with_text!()

    result = Mcp.Knowledge.search("steuerbescheid", %{"scopes" => ["vault"]})
    # direct context calls keep atom keys (the tool layer JSON-serializes)
    assert %{status: "unavailable"} = result["results"]["vault"]

    default = Mcp.Knowledge.search("steuerbescheid", %{})
    refute "vault" in default["scopes"]
  end

  # ── timeline day source ───────────────────────────────────────────────────────

  test "the timeline day view lists documents ingested that day (summaries only)" do
    ingest_with_text!()
    today = Mcp.Timeline.today_local() |> Date.to_iso8601()

    assert [row] = Mcp.Documents.ingested_on(today, 10)
    assert row["filename"] == "steuerbescheid.pdf"
    refute Map.has_key?(row, "markdown")

    assert "vault" in Mcp.Timeline.sources()
  end

  # ── get_context section ───────────────────────────────────────────────────────

  test "mcp.get_context includes the vault section only under vault:read" do
    ingest_with_text!()

    {:ok, ctx} = call_tool(Mcp.Tools.GetContext, %{}, frame(["mcp:read", "vault:read"]))
    assert ctx["vault"]["documents"] == 1

    {:ok, without} = call_tool(Mcp.Tools.GetContext, %{}, frame(["mcp:read"]))
    refute Map.has_key?(without, "vault")
  end
end
