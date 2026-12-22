defmodule Mcp.Food.LogFoodWorker do
  @moduledoc """
  Runs durable background analysis for logged food entries.

  Both modalities land here. A photo entry loads its stored bytes and runs the
  vision pipeline; a text entry runs the same pipeline with `image_bytes: nil`,
  which is exactly the input `Mcp.Food.Pipeline.run/1` used to receive on the
  old inline text path. Barcode entries resolve at log time and are skipped.
  """

  use Oban.Worker,
    queue: :food,
    max_attempts: 3,
    unique: [
      period: 86_400,
      keys: [:entry_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  import Ecto.Query
  require Logger

  alias Mcp.Food.{AnalysisError, Entry, Image}
  alias Mcp.Repos.Food, as: Repo

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) when attempt <= 1, do: 30
  def backoff(%Oban.Job{}), do: 120

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"entry_id" => entry_id}} = job) when is_integer(entry_id) do
    started_ms = System.monotonic_time(:millisecond)
    occurred_at = System.system_time(:millisecond)

    case Repo.get(Entry, entry_id) do
      nil ->
        :ok

      %Entry{input_modality: modality} when modality not in ["image", "text"] ->
        :ok

      %Entry{status: status} when status != "unanalyzed" ->
        Mcp.Food.notify_analysis_completed(entry_id)
        :ok

      %Entry{} = entry ->
        run(entry, job, started_ms, occurred_at)
    end
  end

  def perform(%Oban.Job{}), do: :ok

  @doc false
  def record_enqueue_failure(entry_id, reason) do
    record_failure(
      entry_id,
      "failed",
      "queue",
      "food analysis could not be queued",
      safe_exception(reason),
      false,
      0,
      System.system_time(:millisecond)
    )
  end

  defp run(entry, job, started_ms, occurred_at) do
    case acquire(entry.id, job.attempt) do
      :already_running ->
        :ok

      :acquired ->
        with {:ok, bytes} <- analysis_input(entry),
             {:ok, pipeline} <- run_pipeline(entry, bytes) do
          handle_pipeline(entry, pipeline, job, started_ms, occurred_at)
        else
          {:terminal, message} ->
            finalize_failure(entry, message, job, started_ms, occurred_at)

          {:error, reason} ->
            handle_exception(entry, reason, job, started_ms, occurred_at)
        end
    end
  end

  defp acquire(entry_id, attempt) do
    running = "analysis running (attempt #{attempt} of 3)"

    {count, _} =
      from(e in Entry,
        where:
          e.id == ^entry_id and e.status == "unanalyzed" and
            (is_nil(e.status_reason) or e.status_reason != ^running)
      )
      |> Repo.update_all(set: [status_reason: running])

    if count == 1, do: :acquired, else: :already_running
  end

  # A text entry has nothing to load — the description on the row is the input.
  defp analysis_input(%Entry{input_modality: "text"}), do: {:ok, nil}

  defp analysis_input(%Entry{image_storage: "local", image_local_path: rel})
       when is_binary(rel) do
    case File.read(Image.local_path(rel)) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _reason} -> {:terminal, "the stored food photo is no longer readable"}
    end
  end

  defp analysis_input(%Entry{image_storage: "archived"}),
    do: {:terminal, "the food photo was archived before analysis completed"}

  defp analysis_input(_entry), do: {:terminal, "the food entry has no stored photo"}

  defp run_pipeline(entry, bytes) do
    {:ok,
     Mcp.Food.Pipeline.run(%{
       description: entry.raw_input,
       image_bytes: bytes,
       entry_id: entry.id
     })}
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp handle_pipeline(entry, pipeline, job, started_ms, occurred_at) do
    case AnalysisError.classify_pipeline(pipeline) do
      :complete ->
        finalize_result(entry, pipeline, job, started_ms, occurred_at)

      {:retryable, message} ->
        retry_or_fail(entry, message, job, started_ms, occurred_at)

      {:terminal, message} ->
        finalize_failure(entry, message, job, started_ms, occurred_at)
    end
  end

  defp handle_exception(entry, reason, job, started_ms, occurred_at) do
    {:terminal, message, error_kind} = AnalysisError.classify_exception(reason)

    Logger.error("Food analysis encountered an internal error",
      entry_id: entry.id,
      error_kind: error_kind
    )

    finalize_failure(
      entry,
      message,
      job,
      started_ms,
      occurred_at,
      %{kind: error_kind}
    )
  end

  defp finalize_result(entry, pipeline, job, started_ms, occurred_at) do
    case Mcp.Food.finalize_entry(entry.id, pipeline) do
      {:ok, :finalized} ->
        if pipeline["status"] == "partial" do
          record_failure(
            entry.id,
            "partial",
            "pipeline",
            "food analysis completed partially",
            "one or more meal items could not be resolved",
            false,
            elapsed(started_ms),
            occurred_at
          )
        end

        :ok

      {:ok, :already_finalized} ->
        Mcp.Food.notify_analysis_completed(entry.id)
        :ok

      {:error, reason} ->
        retry_or_fail(
          entry,
          "food analysis could not persist its result",
          job,
          started_ms,
          occurred_at,
          reason
        )
    end
  end

  defp retry_or_fail(entry, message, job, started_ms, occurred_at, error_reason \\ nil) do
    if job.attempt < job.max_attempts do
      mark_retrying(entry.id, message)

      record_failure(
        entry.id,
        "failed",
        "pipeline",
        "food analysis will retry",
        message,
        true,
        elapsed(started_ms),
        occurred_at
      )

      {:error, error_reason || message}
    else
      finalize_failure(
        entry,
        AnalysisError.terminal_message(message),
        job,
        started_ms,
        occurred_at
      )
    end
  end

  defp finalize_failure(entry, message, _job, started_ms, occurred_at, error_fields \\ %{}) do
    pipeline = %{"status" => "failed", "status_reason" => message, "items" => []}

    case Mcp.Food.finalize_entry(entry.id, pipeline) do
      {:ok, _state} ->
        record_failure(
          entry.id,
          "failed",
          "pipeline",
          "food analysis failed",
          message,
          false,
          elapsed(started_ms),
          occurred_at,
          error_fields
        )

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp mark_retrying(entry_id, message) do
    from(e in Entry, where: e.id == ^entry_id and e.status == "unanalyzed")
    |> Repo.update_all(set: [status_reason: "analysis retry scheduled: #{message}"])

    :ok
  end

  defp record_failure(
         entry_id,
         outcome,
         phase,
         summary,
         message,
         retryable,
         duration_ms,
         occurred_at,
         error_fields \\ %{}
       ) do
    attrs = %{
      mcp: "food",
      source_id: "photo-analysis",
      resource: "image_analysis",
      outcome: outcome,
      summary: summary,
      errors: [
        Map.merge(
          %{
            component: "entry:#{entry_id}",
            phase: phase,
            retryable: retryable,
            message: message
          },
          error_fields
        )
      ],
      row_count: 1,
      duration_ms: duration_ms,
      occurred_at: occurred_at
    }

    persist_failure(attrs)
  end

  defp persist_failure(attrs) do
    Mcp.SyncFailures.record(attrs)
    :ok
  rescue
    _ -> :ok
  end

  defp safe_exception(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_exception(_reason), do: "analysis queue unavailable"

  defp elapsed(started_ms),
    do: max(System.monotonic_time(:millisecond) - started_ms, 0)
end
