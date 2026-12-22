defmodule Mcp.Todos.SyncWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :todos,
    max_attempts: 1,
    unique: [
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Repos.Oban, as: Repo

  def enqueue(params, owner_key) when is_binary(owner_key) do
    job = new(%{"calendar" => params[:calendar], "owner_key" => owner_key})

    # SQLite's Oban engine checks uniqueness before inserting. Serialize both
    # steps so simultaneous retries reuse the same in-flight job.
    case Repo.transact(fn -> Oban.insert(job) end, mode: :immediate) do
      {:ok, job} ->
        {:ok, %{"status" => "accepted", "job_id" => job.id, "poll_with" => "todo_status"}}

      {:error, _reason} ->
        {:error, "Todo sync could not be queued"}
    end
  end

  def enqueue(_params, _owner_key), do: {:error, "Todo sync requires a connection identity"}

  def status(job_id, owner_key)
      when is_integer(job_id) and job_id > 0 and job_id <= 9_223_372_036_854_775_807 and
             is_binary(owner_key) do
    worker = Oban.Worker.to_string(__MODULE__)

    case Repo.get_by(Oban.Job, id: job_id, worker: worker) do
      %Oban.Job{args: %{"owner_key" => ^owner_key}, state: state} ->
        {:ok, %{"job_id" => job_id, "status" => public_state(state)}}

      _ ->
        {:error, "No such Todo sync job"}
    end
  end

  def status(_job_id, _owner_key), do: {:error, "No such Todo sync job"}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Mcp.Todos.sync(args) do
      {:ok, %{"complete" => true}} -> :ok
      {:ok, %{"complete" => false}} -> {:error, "Todo sync did not complete"}
      {:error, _reason} -> {:error, "Todo sync failed"}
    end
  catch
    # Write-phase interruptions are already recorded in the sync ledger.
    # Keep exception terms out of Oban errors because they can contain task data.
    _, _ -> {:error, "Todo sync was interrupted"}
  end

  defp public_state("executing"), do: "running"
  defp public_state("discarded"), do: "failed"
  defp public_state(state) when state in ["completed", "cancelled"], do: state
  defp public_state(_state), do: "queued"
end
