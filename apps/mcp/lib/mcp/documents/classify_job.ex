defmodule Mcp.Documents.ClassifyJob do
  @moduledoc """
  Pipeline stage 2: classify the OCR'd text — doctype, title, correspondent,
  document date, language, summary, tags — via the LLM gateway. The vault
  route is pinned to Mistral FIRST-PARTY (same key as the OCR call) by owner
  decision: vault content never transits OpenRouter.

  Classification FILLS EMPTY metadata fields only — owner edits always win —
  and merges (never replaces) tags. On success the document goes `ready` and
  `vault.document.classified` is emitted for the triggers context. A
  classification failure marks the document failed at stage `classify`; the
  extracted text is already stored, so `vault_reprocess stage classify` retries
  cheaply.
  """
  use Oban.Worker,
    queue: :documents,
    max_attempts: 3,
    unique: [
      period: 900,
      keys: [:document_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Documents

  @text_budget 6_000
  @max_tokens 700

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"document_id" => id}, attempt: attempt, max_attempts: max}) do
    case Documents.get(id) do
      {:error, _} ->
        :ok

      {:ok, %{"deleted_at" => deleted}} when not is_nil(deleted) ->
        :ok

      {:ok, doc} ->
        Documents.mark_processing(id, "classify")
        classify(doc, attempt, max)
    end
  end

  defp classify(doc, attempt, max) do
    id = doc["id"]
    t0 = System.monotonic_time(:millisecond)
    text = Documents.pages_text(id, @text_budget)

    if text == "" do
      Documents.fail_doc(id, "classify", "no extracted text to classify (re-run OCR first)")
      :ok
    else
      case request_classification(doc, text) do
        {:ok, meta} ->
          Documents.apply_classification(id, meta, System.monotonic_time(:millisecond) - t0)
          :ok

        {:error, msg} ->
          if attempt >= max do
            Documents.fail_doc(id, "classify", msg)
            :ok
          else
            Documents.record_event(id, "classify", "retry", "attempt #{attempt}: #{msg}", nil)
            {:error, msg}
          end
      end
    end
  end

  defp request_classification(doc, text) do
    prompt = """
    You classify documents from their OCR text for a personal document vault.
    Reply with ONLY a JSON object with exactly these keys:
    - "doctype": snake_case type — one of lab_report, invoice, receipt, contract,
      insurance, tax, bank_statement, payslip, letter, medical, certificate,
      manual, ticket, other (pick the closest)
    - "title": a short human title in the document's own language
    - "correspondent": the organization or person the document is from, or null
    - "doc_date": the document's own date as YYYY-MM-DD, or null when unclear
    - "language": ISO 639-1 code of the document language
    - "summary": one or two sentences, max 280 characters
    - "tags": up to 5 short lowercase keyword tags (no commas)

    Filename: #{doc["filename"]}
    OCR text (truncated):
    #{text}
    """

    case Mcp.Llm.complete([%{role: "user", content: prompt}],
           context: "vault",
           task: "classify",
           response_format: %{"type" => "json_object"},
           max_tokens: @max_tokens,
           temperature: 0
         ) do
      {:ok, %{text: reply}} -> parse_meta(reply)
      {:error, reason} -> {:error, to_string_safe(reason)}
    end
  end

  # Defensive parse: strip code fences, find the outermost JSON object.
  defp parse_meta(reply) when is_binary(reply) do
    cleaned =
      reply
      |> String.replace(~r/```(json)?/i, "")
      |> String.trim()

    case Jason.decode(cleaned) do
      {:ok, %{} = meta} ->
        {:ok, meta}

      _ ->
        with start when not is_nil(start) <- find_brace(cleaned),
             {:ok, %{} = meta} <- Jason.decode(String.slice(cleaned, start..-1//1)) do
          {:ok, meta}
        else
          _ -> {:error, "classification reply was not valid JSON"}
        end
    end
  end

  defp find_brace(s) do
    case :binary.match(s, "{") do
      {pos, _} -> pos
      :nomatch -> nil
    end
  end

  defp to_string_safe(r) when is_binary(r), do: r
  defp to_string_safe(r), do: inspect(r)
end
