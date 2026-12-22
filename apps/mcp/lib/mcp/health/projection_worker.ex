defmodule Mcp.Health.ProjectionWorker do
  @moduledoc """
  Projects one already accepted Health batch outside the caller's request.

  Job arguments contain only the opaque batch id. The accepted source envelope
  stays in the Health repository and is never copied into Oban.
  """

  use Oban.Worker,
    queue: :health_projection,
    max_attempts: 5,
    unique: [
      period: 7 * 24 * 60 * 60,
      keys: [:batch_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Health.Ingest

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) when attempt <= 1, do: 5
  def backoff(%Oban.Job{attempt: attempt}) when attempt <= 3, do: 30
  def backoff(%Oban.Job{}), do: 120

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"batch_id" => batch_id}})
      when is_integer(batch_id) and batch_id > 0 do
    case Ingest.project_batch(batch_id) do
      {:ok, _receipt} ->
        :ok

      {:error, %{"code" => "storage_error"}} ->
        {:error, "health_projection_storage_error"}

      {:error, %{"code" => code}} when is_binary(code) ->
        {:cancel, "health_projection_#{bounded_code(code)}"}

      {:error, "batch_not_found"} ->
        {:cancel, "health_projection_batch_not_found"}

      {:error, _reason} ->
        {:error, "health_projection_failed"}
    end
  rescue
    _exception -> {:error, "health_projection_storage_error"}
  catch
    _kind, _reason -> {:error, "health_projection_storage_error"}
  end

  def perform(%Oban.Job{}), do: {:cancel, "health_projection_invalid_job"}

  defp bounded_code(code) do
    if Regex.match?(~r/\A[a-z0-9_]{1,80}\z/, code), do: code, else: "failed"
  end
end
