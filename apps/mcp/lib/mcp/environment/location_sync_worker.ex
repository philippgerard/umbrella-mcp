defmodule Mcp.Environment.LocationSyncWorker do
  @moduledoc """
  Six-hourly CalDAV-to-location forecast reconciliation. This worker only updates
  the stored location timeline; Weather consumes that timeline independently.
  Its worker identity and durable status are separate from Weather, while the
  shared sync lock prevents both operations from mutating Environment at once.
  Retryable partial results fail the job for bounded Oban retry; permanent
  partial results are retained and discarded without repeated attempts.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 21_600,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Environment.Sync

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) when attempt <= 1, do: 30
  def backoff(%Oban.Job{}), do: 120

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    opts =
      [force: Map.get(args, "force", false)]
      |> maybe_date(:from, args["from"])
      |> maybe_date(:to, args["to"])

    runner =
      Application.get_env(
        :mcp,
        :environment_location_sync,
        &Mcp.Environment.Sync.reconcile_locations/1
      )

    case runner.(opts) do
      {:ok, %{status: :partial, retryable?: true}} ->
        {:error, "Location forecast sync completed partially; retryable gaps remain"}

      {:ok, %{status: :partial}} ->
        {:discard, "Location forecast sync completed partially with permanent errors"}

      {:ok, _stats} ->
        :ok

      {:error, reason} ->
        if Sync.retryable_error?(reason),
          do: {:error, "Location forecast sync failed with a retryable error"},
          else: {:discard, "Location forecast sync failed with a permanent error"}
    end
  end

  defp maybe_date(opts, _key, nil), do: opts

  defp maybe_date(opts, key, value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> Keyword.put(opts, key, date)
      _ -> opts
    end
  end
end
