defmodule Mcp.Food.Archiver do
  @moduledoc """
  Offload old food photos off the data volume to S3 (cold storage), mirroring the
  earlier TypeScript server's archiver. Eligible entries: `image_storage = 'local'`, older
  than `archive_after_days` (default 7), fully `analyzed`, with NO LLM/low-confidence
  items and NO recent edits (last 48h) — so a photo that might still be re-analyzed
  stays on local disk.

  For each: PUT the bytes to `images/<rel_path>`, HEAD-verify the size, flip the row
  to `archived` (recording `image_key` + `image_archived_at`, clearing
  `image_local_path`), then delete the local file once no other entry references
  it. Self-gating: a no-op unless
  `Mcp.Food.Storage.configured?/0`. Oban cron, every 6h. The storage module is
  injectable (`:food_storage`) for tests.

  Missing or invalid local files are quarantined for recovery and excluded from
  future batches. Other local I/O failures remain eligible.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 3600, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias Mcp.Food.Image
  alias Mcp.Repos.Food, as: Repo

  @batch 50
  @recent_edit_ms 48 * 60 * 60 * 1000

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _stats} = run()
    :ok
  end

  @doc "Archive one batch of eligible entries (or no-op when S3 is unconfigured). Returns counts."
  def run do
    run_started(System.monotonic_time(:millisecond))
  end

  defp run_started(started_ms) do
    storage = storage_mod()

    if storage.configured?() do
      archive_batch(storage)
    else
      {:ok, %{processed: 0, archived: 0, failed: 0, status: :not_configured}}
    end
  rescue
    exception ->
      record_run_exception(exception_kind(exception), started_ms)
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      record_run_exception(to_string(kind), started_ms)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp archive_batch(storage) do
    started_ms = System.monotonic_time(:millisecond)
    occurred_at = System.system_time(:millisecond)
    now = System.system_time(:millisecond)
    rows = eligible(now - days_ms(), now - @recent_edit_ms)

    {archived, failures} =
      Enum.reduce(rows, {0, []}, fn row, {archived, failures} ->
        case archive_one(storage, row, now) do
          :ok -> {archived + 1, failures}
          :skipped -> {archived, failures}
          {:error, error} -> {archived, [error | failures]}
        end
      end)

    failures = Enum.reverse(failures)
    failed = length(failures)

    record_failures(
      failures,
      length(rows),
      archived,
      occurred_at,
      started_ms
    )

    {:ok, %{processed: length(rows), archived: archived, failed: failed}}
  end

  defp archive_one(
         storage,
         %{"id" => id, "image_local_path" => rel, "image_mime" => mime, "image_bytes" => bytes},
         now
       ) do
    key = storage.key_for(rel)

    with {:read, {:ok, data}} <- {:read, File.read(Image.local_path(rel))},
         {:upload, :ok} <-
           {:upload, storage.put_object(key, data, mime || "application/octet-stream")},
         {:verify, {:ok, len}} <- {:verify, storage.head_object(key)},
         {:size, :ok} <- {:size, verify_size(len, bytes)} do
      mark_archived(id, rel, key, now)
    else
      {:read, {:error, reason}} -> local_read_failed(id, rel, reason, now)
      {:upload, _result} -> {:error, archive_error("object_upload", "storage_upload", true)}
      {:verify, _result} -> {:error, archive_error("object_verify", "storage_verify", true)}
      {:size, _result} -> {:error, archive_error("object_verify", "size_mismatch", true)}
    end
  end

  defp mark_archived(id, rel, key, now) do
    %{num_rows: updated} =
      Repo.query!(
        """
        UPDATE food_entries
        SET image_storage='archived', image_key=?, image_archived_at=?, image_local_path=NULL
        WHERE id=? AND image_storage='local' AND image_local_path=?
          AND image_archive_quarantined_at IS NULL
        """,
        [key, now, id, rel],
        log: false
      )

    case updated do
      1 ->
        _ = Image.delete_image_file(rel)
        :ok

      0 ->
        :skipped
    end
  end

  defp local_read_failed(id, rel, reason, now) do
    error =
      "local_read"
      |> archive_error("local_io", true)
      |> Map.merge(%{entry_id: id, code: reason})

    if reason in [:enoent, :enotdir, :eisdir] and match?({:ok, _}, File.ls(Image.store_path())) do
      case quarantine(id, rel, now) do
        1 ->
          {:error,
           %{error | retryable: false, message: "An unreadable local photo was quarantined"}}

        0 ->
          :skipped
      end
    else
      {:error, error}
    end
  end

  defp quarantine(id, rel, now) do
    %{num_rows: updated} =
      Repo.query!(
        """
        UPDATE food_entries SET image_archive_quarantined_at=?
        WHERE id=? AND image_storage='local' AND image_local_path=?
          AND image_archive_quarantined_at IS NULL
        """,
        [now, id, rel],
        log: false
      )

    updated
  end

  defp archive_error(phase, kind, retryable) do
    %{
      phase: phase,
      kind: kind,
      message: archive_error_message(kind),
      retryable: retryable
    }
  end

  defp archive_error_message("local_io"), do: "An eligible local photo could not be read"

  defp archive_error_message("storage_upload"),
    do: "A photo could not be uploaded to archive storage"

  defp archive_error_message("storage_verify"), do: "An archived photo could not be verified"

  defp archive_error_message("size_mismatch"),
    do: "An archived object's size did not match local metadata"

  defp archive_error_message(_kind), do: "A photo could not be archived"

  defp record_failures([], _processed, _archived, _occurred_at, _started_ms), do: :ok

  defp record_failures(failures, processed, archived, occurred_at, started_ms) do
    persist_failure(%{
      mcp: "food",
      source_id: "photo-archive",
      resource: "photo_batch",
      outcome: if(archived > 0, do: "partial", else: "failed"),
      summary:
        "Food photo archive failed for #{length(failures)} of #{processed} eligible photo(s)",
      errors: failures,
      row_count: archived,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: occurred_at
    })
  rescue
    _ -> :ok
  end

  defp record_run_exception(kind, started_ms) do
    persist_failure(%{
      mcp: "food",
      source_id: "photo-archive",
      resource: "photo_batch",
      outcome: "failed",
      summary: "Food photo archive failed before the batch completed",
      errors: [
        %{
          phase: "archive",
          kind: "exception",
          message: "Food photo archive terminated unexpectedly (#{kind})",
          retryable: true
        }
      ],
      row_count: nil,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: System.system_time(:millisecond)
    })
  rescue
    _ -> :ok
  end

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp exception_kind(exception) do
    exception.__struct__
    |> Module.split()
    |> Enum.join(".")
  end

  # Don't trust the archive unless S3 confirms it stored exactly what we sent.
  defp verify_size(_len, nil), do: :ok
  defp verify_size(len, bytes) when is_integer(len) and len == bytes, do: :ok

  defp verify_size(len, bytes),
    do: {:error, "S3 size mismatch (expected #{bytes}, got #{inspect(len)})"}

  defp eligible(cutoff_ms, recent_edit_ms) do
    Repo.query!(
      """
      SELECT id, image_local_path, image_mime, image_bytes
      FROM food_entries
      WHERE image_storage = 'local'
        AND image_local_path IS NOT NULL
        AND image_archive_quarantined_at IS NULL
        AND eaten_at < ?
        AND status = 'analyzed'
        AND NOT EXISTS (
          SELECT 1 FROM food_items i
          WHERE i.entry_id = food_entries.id
            AND (i.nutrition_source = 'llm' OR i.nutrition_confidence = 'low')
        )
        AND NOT EXISTS (
          SELECT 1 FROM item_revisions r
          JOIN food_items i ON i.id = r.item_id
          WHERE i.entry_id = food_entries.id AND r.revised_at > ?
        )
      ORDER BY eaten_at ASC
      LIMIT ?
      """,
      [cutoff_ms, recent_edit_ms, @batch]
    )
    |> rows_to_maps()
  end

  defp rows_to_maps(%{rows: rows, columns: cols}),
    do: Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)

  defp days_ms, do: Application.get_env(:mcp, :archive_after_days, 7) * 86_400 * 1000

  defp storage_mod, do: Application.get_env(:mcp, :food_storage, Mcp.Food.Storage)
end
