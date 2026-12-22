defmodule Mcp.DocumentsPipelineTest do
  @moduledoc """
  The OCR/classify pipeline: the Mistral OCR client (inline + Files API paths,
  transient/permanent error mapping, ledger rows) via the :mistral_request
  seam, the two Oban workers driven directly, classification fill-empty-only
  semantics, the classified-event -> trigger fire wiring, reprocess clamping,
  page windows, and page-text search. The Mistral chat provider and the vault
  LLM route are covered at the bottom.
  """
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Documents

  @pdf "%PDF-1.4\npipeline test\n%%EOF\n"

  setup do
    pids =
      for repo <- [Mcp.Repos.Documents, Mcp.Repos.Oban, Mcp.Repos.Triggers, Mcp.Repos.Llm] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store = Path.join(System.tmp_dir!(), "vault_pipe_#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)
    prev = Application.get_env(:mcp, :document_store_path)
    Application.put_env(:mcp, :document_store_path, store)
    Application.put_env(:mcp, :mistral_api_key, "test-key")
    prev_emits = Application.get_env(:mcp, :trigger_emits)
    Application.put_env(:mcp, :trigger_emits, :enabled)

    on_exit(fn ->
      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)

      if prev,
        do: Application.put_env(:mcp, :document_store_path, prev),
        else: Application.delete_env(:mcp, :document_store_path)

      if prev_emits,
        do: Application.put_env(:mcp, :trigger_emits, prev_emits),
        else: Application.delete_env(:mcp, :trigger_emits)

      Application.delete_env(:mcp, :mistral_api_key)
      Application.delete_env(:mcp, :mistral_request)
      Application.delete_env(:mcp, :llm_request)
      Application.delete_env(:mcp, :vault_ocr_inline_max)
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

  defp ocr_json(pages \\ [%{"index" => 0, "markdown" => "# Blutbild\nLDL 3.0 mmol/L"}]) do
    Jason.encode!(%{
      "pages" => pages,
      "model" => "mistral-ocr-latest",
      "usage_info" => %{"pages_processed" => length(pages)}
    })
  end

  defp stub_ocr_ok(pages \\ nil) do
    json = if pages, do: ocr_json(pages), else: ocr_json()

    Application.put_env(:mcp, :mistral_request, fn :post, url, _h, _b, _t ->
      assert url =~ "/v1/ocr"
      {:ok, %Finch.Response{status: 200, body: json, headers: []}}
    end)
  end

  defp stub_status(status, body) do
    Application.put_env(:mcp, :mistral_request, fn _m, _u, _h, _b, _t ->
      {:ok, %Finch.Response{status: status, body: body, headers: []}}
    end)
  end

  defp latest_ocr_cost do
    %{rows: [[cost]]} =
      Mcp.Repos.Llm.query!(
        "SELECT cost_usd FROM llm_calls WHERE task = 'ocr' ORDER BY id DESC LIMIT 1"
      )

    cost
  end

  # ── OCR client ────────────────────────────────────────────────────────────────

  test "ocr inline path parses pages and writes a ledger row" do
    stub_ocr_ok()

    assert {:ok, %{pages: [%{page_no: 1, markdown: md}], pages_processed: 1}} =
             Documents.Ocr.run(@pdf, "application/pdf", "report.pdf")

    assert md =~ "Blutbild"

    %{rows: [[provider, task, status]]} =
      Mcp.Repos.Llm.query!(
        "SELECT provider, task, status FROM llm_calls ORDER BY id DESC LIMIT 1"
      )

    assert {provider, task, status} == {"mistral", "ocr", "ok"}
  end

  test "ocr inlines extracted tables and neutralizes image placeholders" do
    # table_format=markdown makes Mistral externalize tables to pages[].tables[] and
    # leave a [tbl-0.md] placeholder; images leave a ![img-0.jpeg] placeholder.
    stub_ocr_ok([
      %{
        "index" => 0,
        "markdown" => "# Blutbild\n\n[tbl-0.md](tbl-0.md)\n\n![img-0.jpeg](img-0.jpeg)\n\nEnde",
        "tables" => [
          %{
            "id" => "tbl-0.md",
            "format" => "markdown",
            "content" => "| Marker | Value |\n| --- | --- |\n| LDL | 3.0 mmol/L |"
          }
        ],
        "images" => [%{"id" => "img-0.jpeg"}]
      }
    ])

    assert {:ok, %{pages: [%{markdown: md}]}} =
             Documents.Ocr.run(@pdf, "application/pdf", "report.pdf")

    # the table content is inlined where its placeholder was — no data lost
    assert md =~ "| LDL | 3.0 mmol/L |"
    # no dangling table/image references remain
    refute md =~ "tbl-0.md"
    refute md =~ "img-0.jpeg"
    # the image collapses to a neutral marker, not a broken link
    assert md =~ "[image]"
  end

  test "ocr inlines the bbox image annotation as readable text" do
    stub_ocr_ok([
      %{
        "index" => 0,
        "markdown" => "# Scan\n\n![img-0.jpeg](img-0.jpeg)\n\nend",
        # json_schema annotations come back as a JSON string
        "images" => [
          %{
            "id" => "img-0.jpeg",
            "image_annotation" =>
              Jason.encode!(%{
                "image_type" => "chart",
                "description" => "LDL trending down from 4.0 to 3.0 mmol/L"
              })
          }
        ]
      }
    ])

    assert {:ok, %{pages: [%{markdown: md}]}} =
             Documents.Ocr.run(@pdf, "application/pdf", "scan.pdf")

    assert md =~ "[image: chart]"
    assert md =~ "LDL trending down from 4.0 to 3.0 mmol/L"
    refute md =~ "img-0.jpeg"
  end

  test "the ledger uses the annotation tier by default, basic tier when disabled" do
    stub_ocr_ok()
    Documents.Ocr.run(@pdf, "application/pdf", "a.pdf")
    assert_in_delta latest_ocr_cost(), 0.005, 1.0e-9

    Application.put_env(:mcp, :vault_ocr_image_annotations, false)
    on_exit(fn -> Application.delete_env(:mcp, :vault_ocr_image_annotations) end)
    stub_ocr_ok()
    Documents.Ocr.run(@pdf, "application/pdf", "b.pdf")
    assert_in_delta latest_ocr_cost(), 0.004, 1.0e-9
  end

  test "ocr large files take the Files API round-trip" do
    Application.put_env(:mcp, :vault_ocr_inline_max, 4)
    parent = self()

    Application.put_env(:mcp, :mistral_request, fn method, url, _h, _b, _t ->
      send(parent, {:mistral, method, url})

      cond do
        method == :post and String.ends_with?(url, "/v1/files") ->
          {:ok, %Finch.Response{status: 200, body: ~s({"id":"file-1"}), headers: []}}

        method == :get and url =~ "/v1/files/file-1/url" ->
          {:ok,
           %Finch.Response{status: 200, body: ~s({"url":"https://signed.example/x"}), headers: []}}

        method == :post and String.ends_with?(url, "/v1/ocr") ->
          {:ok, %Finch.Response{status: 200, body: ocr_json(), headers: []}}

        method == :delete ->
          {:ok, %Finch.Response{status: 200, body: "{}", headers: []}}
      end
    end)

    assert {:ok, %{pages_processed: 1}} = Documents.Ocr.run(@pdf, "application/pdf", "big.pdf")

    assert_received {:mistral, :post, url1} when url1 != nil
    assert_received {:mistral, :get, _}
    assert_received {:mistral, :post, _}
    assert_received {:mistral, :delete, _}
  end

  test "ocr maps 429/5xx to transient and 4xx to permanent; missing key is permanent" do
    stub_status(429, ~s({"message":"slow down"}))
    assert {:error, {:transient, msg}} = Documents.Ocr.run(@pdf, "application/pdf", "a.pdf")
    assert msg =~ "429"

    stub_status(422, ~s({"message":"bad file"}))
    assert {:error, {:permanent, _}} = Documents.Ocr.run(@pdf, "application/pdf", "a.pdf")

    Application.delete_env(:mcp, :mistral_api_key)
    assert {:error, {:permanent, msg}} = Documents.Ocr.run(@pdf, "application/pdf", "a.pdf")
    assert msg =~ "MISTRAL_API_KEY"
  end

  # ── OcrJob ────────────────────────────────────────────────────────────────────

  test "ingest enqueues the OcrJob; performing it stores pages and chains classify" do
    stub_ocr_ok()
    doc = ingest!()

    assert_enqueued(worker: Mcp.Documents.OcrJob, args: %{"document_id" => doc["id"]})

    assert :ok =
             Mcp.Documents.OcrJob.perform(%Oban.Job{
               args: %{"document_id" => doc["id"]},
               attempt: 1,
               max_attempts: 3
             })

    {:ok, after_ocr} = Documents.get(doc["id"])
    assert after_ocr["page_count"] == 1
    assert after_ocr["ocr_model"] == "mistral-ocr-latest"

    assert Documents.pages_text(doc["id"], 1000) =~ "LDL"
    assert_enqueued(worker: Mcp.Documents.ClassifyJob, args: %{"document_id" => doc["id"]})

    assert Enum.any?(Documents.events_for(doc["id"]), &(&1["stage"] == "ocr"))
  end

  test "a permanent OCR error fails the document immediately" do
    stub_status(400, ~s({"message":"unsupported"}))
    doc = ingest!()

    assert :ok =
             Mcp.Documents.OcrJob.perform(%Oban.Job{
               args: %{"document_id" => doc["id"]},
               attempt: 1,
               max_attempts: 3
             })

    {:ok, failed} = Documents.get(doc["id"])
    assert failed["status"] == "failed"
    assert failed["stage"] == "ocr"
    assert failed["last_error"] =~ "unsupported"
  end

  test "a transient OCR error retries, then fails the document on the final attempt" do
    stub_status(503, "oops")
    doc = ingest!()

    job = %Oban.Job{args: %{"document_id" => doc["id"]}, attempt: 1, max_attempts: 3}
    assert {:error, _} = Mcp.Documents.OcrJob.perform(job)

    {:ok, mid} = Documents.get(doc["id"])
    assert mid["status"] == "processing"

    assert :ok = Mcp.Documents.OcrJob.perform(%{job | attempt: 3})
    {:ok, failed} = Documents.get(doc["id"])
    assert failed["status"] == "failed"
  end

  # ── ClassifyJob ───────────────────────────────────────────────────────────────

  defp put_pages!(doc) do
    Documents.put_pages(
      doc["id"],
      %{
        pages: [%{page_no: 1, markdown: "# Blutbild\nExample Lab\nLDL 3.0"}],
        model: "mistral-ocr-latest",
        pages_processed: 1
      },
      5
    )
  end

  defp stub_classify(meta) do
    Application.put_env(:mcp, :llm_request, fn _mod, model, _messages, _opts ->
      {:ok, %{text: Jason.encode!(meta), usage: %{}, model: model}}
    end)
  end

  test "classify fills empty fields only, merges tags, readies the doc, fires triggers" do
    # a trigger listening on classified events, filtered to lab reports
    {:ok, trigger} =
      Mcp.Triggers.create(%{
        name: "pipe-lab-#{System.unique_integer([:positive])}",
        event_topic: "vault.document.classified",
        filters: ["doctype eq lab_report"],
        action: "echo",
        payload_template: "doc {{id}}"
      })

    doc = ingest!(%{title: "Owner title wins"})
    put_pages!(doc)

    stub_classify(%{
      "doctype" => "Lab Report",
      "title" => "Model title (must NOT overwrite)",
      "correspondent" => "Example Lab",
      "doc_date" => "2026-07-01",
      "language" => "de",
      "summary" => "Quartals-Blutbild.",
      "tags" => ["health", "labs"]
    })

    assert :ok =
             Mcp.Documents.ClassifyJob.perform(%Oban.Job{
               args: %{"document_id" => doc["id"]},
               attempt: 1,
               max_attempts: 3
             })

    {:ok, ready} = Documents.get(doc["id"])
    assert ready["status"] == "ready"
    assert ready["title"] == "Owner title wins"
    assert ready["doctype"] == "lab_report"
    assert ready["correspondent"] == "Example Lab"
    assert ready["doc_date"] == "2026-07-01"
    assert "health" in ready["tags"] and "labs" in ready["tags"]

    assert_enqueued(
      worker: Mcp.Triggers.FireJob,
      args: %{"trigger_id" => trigger["id"], "subject" => to_string(doc["id"])}
    )
  end

  test "classify parses fenced JSON and fails the doc when no text exists" do
    doc = ingest!()
    put_pages!(doc)
    stub_classify_raw("```json\n{\"doctype\":\"invoice\",\"tags\":[]}\n```")

    assert :ok =
             Mcp.Documents.ClassifyJob.perform(%Oban.Job{
               args: %{"document_id" => doc["id"]},
               attempt: 1,
               max_attempts: 3
             })

    {:ok, ready} = Documents.get(doc["id"])
    assert ready["doctype"] == "invoice"

    textless = ingest!(%{bytes: @pdf <> "2", filename: "b.pdf"})

    assert :ok =
             Mcp.Documents.ClassifyJob.perform(%Oban.Job{
               args: %{"document_id" => textless["id"]},
               attempt: 1,
               max_attempts: 3
             })

    {:ok, failed} = Documents.get(textless["id"])
    assert failed["status"] == "failed"
    assert failed["last_error"] =~ "no extracted text"
  end

  defp stub_classify_raw(reply) do
    Application.put_env(:mcp, :llm_request, fn _mod, model, _messages, _opts ->
      {:ok, %{text: reply, usage: %{}, model: model}}
    end)
  end

  # ── reprocess / pages / search ────────────────────────────────────────────────

  test "reprocess clamps classify to documents with extracted text" do
    doc = ingest!()

    assert {:error, msg} = Documents.reprocess(doc["id"], "classify")
    assert msg =~ "no extracted text"

    assert {:ok, %{"queued" => true, "stage" => "ocr"}} = Documents.reprocess(doc["id"], "ocr")

    put_pages!(doc)
    assert {:ok, %{"stage" => "classify"}} = Documents.reprocess(doc["id"], "classify")
    assert {:error, _} = Documents.reprocess(doc["id"], "shred")
  end

  test "get_pages windows and flags truncation" do
    doc = ingest!()

    pages = for n <- 1..8, do: %{page_no: n, markdown: "page #{n} text"}
    Documents.put_pages(doc["id"], %{pages: pages, model: "m", pages_processed: 8}, 1)

    window = Documents.get_pages(doc["id"], 1, 5)
    assert length(window["pages"]) == 5
    assert window["total_pages"] == 8
    assert window["truncated"] == true

    tail = Documents.get_pages(doc["id"], 6, 5)
    assert length(tail["pages"]) == 3
    assert tail["truncated"] == false
  end

  test "search finds page text with page-numbered snippets; knowledge shape has refs" do
    doc = ingest!()
    put_pages!(doc)

    {:ok, [hit]} = Documents.search("blutbild")
    assert [%{"page_no" => 1, "snippet" => snip} | _] = hit["matches"]
    assert snip =~ "Blutbild"

    {:ok, [k]} = Documents.search_knowledge("blutbild", 10)
    assert k["ref"] == doc["ref"]
    assert k["page_no"] == 1
    assert k["text"] =~ "Blutbild"
  end

  # ── the Mistral chat provider + vault route ───────────────────────────────────

  test "the vault LLM route is pinned to Mistral and ignores OpenRouter overrides" do
    assert {:mistral, "mistral-small-latest"} = Mcp.Llm.resolve_route("vault", "classify", nil)
  end

  test "Mistral provider builds OpenAI-shaped bodies and parses replies" do
    body =
      Mcp.Llm.Providers.Mistral.build_body(
        "mistral-small-latest",
        [%{role: "user", content: "hi"}],
        response_format: %{"type" => "json_object"},
        max_tokens: 10
      )

    assert body["model"] == "mistral-small-latest"
    assert body["response_format"]["type"] == "json_object"

    raw = Jason.encode!(%{"choices" => [%{"message" => %{"content" => "{}"}}], "usage" => %{}})
    assert {:ok, %{text: "{}"}} = Mcp.Llm.Providers.Mistral.parse_response("m", raw)

    # fails closed without a key (delete the setup key so no HTTP is attempted)
    Application.delete_env(:mcp, :mistral_api_key)
    assert {:error, msg} = Mcp.Llm.Providers.Mistral.chat("m", [], [])
    assert msg =~ "MISTRAL_API_KEY"
  end
end
