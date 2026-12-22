defmodule Mcp.Documents.OcrJob do
  @moduledoc """
  Pipeline stage 1: decrypt the stored original, OCR it via Mistral, store the
  per-page markdown, then enqueue classification. Runs on the `:documents`
  queue (concurrency 2 — bounds simultaneous Mistral calls, keeps the minutely
  cron tick unblocked on :default).

  `max_attempts: 3` — deliberately unlike the family's max_attempts-1 workers,
  because OCR is a flaky external HTTP call. Only TRANSIENT errors (429/5xx/
  network) ride Oban's retry; permanent rejections (bad file, missing key)
  mark the document failed immediately. The final transient failure also marks
  the document failed — the domain tables are the record, Oban rows prune in
  24h. Uniqueness spans all retry attempts (period > total backoff span).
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

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"document_id" => id}, attempt: attempt, max_attempts: max}) do
    case Documents.get(id) do
      {:error, _} ->
        :ok

      {:ok, %{"deleted_at" => deleted}} when not is_nil(deleted) ->
        :ok

      {:ok, doc} ->
        Documents.mark_processing(id, "ocr")
        run_ocr(doc, attempt, max)
    end
  end

  defp run_ocr(doc, attempt, max) do
    id = doc["id"]
    t0 = System.monotonic_time(:millisecond)

    with {:ok, bytes} <- read_bytes(doc),
         {:ok, result} <- Documents.Ocr.run(bytes, doc["content_type"], doc["filename"]) do
      Documents.put_pages(id, result, System.monotonic_time(:millisecond) - t0)
      Documents.enqueue_classify(id)
      :ok
    else
      {:error, {:permanent, msg}} ->
        Documents.fail_doc(id, "ocr", msg)
        :ok

      {:error, {:transient, msg}} ->
        if attempt >= max do
          Documents.fail_doc(id, "ocr", msg)
          :ok
        else
          Documents.record_event(id, "ocr", "retry", "attempt #{attempt}: #{msg}", nil)
          {:error, msg}
        end
    end
  end

  defp read_bytes(doc) do
    case Mcp.Documents.Store.read(doc["rel_path"], doc["sha256"]) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, msg} -> {:error, {:permanent, "stored original unreadable: #{msg}"}}
    end
  end
end
