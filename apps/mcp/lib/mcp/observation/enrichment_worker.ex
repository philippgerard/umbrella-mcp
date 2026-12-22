defmodule Mcp.Observation.EnrichmentWorker do
  @moduledoc """
  Resolves pending terminology outside the observation write. The original
  observation is the durable work marker. Jobs carry only its kind and ID.
  """

  use Oban.Worker,
    queue: :terminology,
    max_attempts: 3,
    unique: [
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Observation.{Normalize, Terms}

  # Evidence and jobs live in separate SQLite stores. A missed notification is
  # repaired by the scheduled sweep; the observation is already committed.
  def notify(kind, id) do
    enqueue(kind, id)
    :ok
  rescue
    _enqueue_failure -> :ok
  catch
    :exit, _reason -> :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"kind" => kind, "id" => id}})
      when kind in ["mood", "symptom"] and is_integer(id) do
    {context, repo} = domain(kind)

    case context.pending_terminology(id) do
      nil ->
        :ok

      item ->
        entries = normalize(kind, repo, item, false)
        by_key = Map.new(entries, &{&1["raw_key"], &1})

        # Re-read both the evidence and terminology under the write lock. An
        # owner review or a new taxonomy while the gateway ran wins the race.
        {:ok, outcome} =
          repo.transaction(
            fn ->
              commit_current(kind, id, context, repo, by_key)
            end,
            mode: :immediate
          )

        outcome
    end
  end

  def perform(%Oban.Job{args: args}) when map_size(args) == 0 do
    for kind <- ["mood", "symptom"] do
      {context, _repo} = domain(kind)
      Enum.each(context.pending_terminology_ids(), fn id -> {:ok, _job} = enqueue(kind, id) end)
    end

    :ok
  end

  defp commit_current(kind, id, context, repo, by_key) do
    case context.pending_terminology(id) do
      nil ->
        :ok

      current ->
        updates =
          for local <- normalize(kind, repo, current, true),
              candidate = current_decision(local, by_key[local["raw_key"]]),
              candidate["status"] != "pending",
              into: %{},
              do: {candidate["raw_key"], candidate}

        if map_size(updates) > 0 do
          context.apply_terminology(id, current, updates)
          Terms.upsert_all(kind, repo, Map.values(updates), current.recorded_by)
        end

        if map_size(updates) == length(current.labels), do: :ok, else: {:snooze, 1}
    end
  end

  defp enqueue(kind, id), do: %{"kind" => kind, "id" => id} |> new() |> Oban.insert()

  defp normalize(kind, repo, item, defer?) do
    inputs = Terms.inputs(Terms.list(kind, repo))

    {:ok, entries} =
      Normalize.normalize(kind, item.labels, inputs.catalog, inputs.aliases,
        cache: inputs.cache,
        connection_id: item.connection_id,
        defer_llm: defer?
      )

    entries
  end

  defp current_decision(
         %{"status" => "pending", "catalog_revision" => rev},
         %{"catalog_revision" => rev} = candidate
       ),
       do: candidate

  defp current_decision(local, _candidate), do: local

  defp domain("mood"), do: {Mcp.Mood, Mcp.Repos.Mood}
  defp domain("symptom"), do: {Mcp.Health.Symptoms, Mcp.Repos.Health}
end
