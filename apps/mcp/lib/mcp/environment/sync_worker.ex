defmodule Mcp.Environment.SyncWorker do
  @moduledoc """
  Six-hourly weather, air-quality, pollen, and daily-summary refresh from the
  stored location timeline. A bounded manual location correction may enqueue the
  same worker for its affected dates. Identical jobs are deduplicated (including
  suspended jobs), while `Mcp.Environment.Sync` serializes this work with the
  independent calendar location forecast. Retryable partial results fail the job
  for bounded Oban retry; permanent partial results are retained and discarded
  without repeated attempts.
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

    runner = Application.get_env(:mcp, :environment_weather_sync, &Mcp.Environment.Sync.run/1)

    case runner.(opts) do
      {:ok, %{status: :partial, retryable?: true}} ->
        {:error, "Weather sync completed partially; retryable gaps remain"}

      {:ok, %{status: :partial}} ->
        {:discard, "Weather sync completed partially with permanent errors"}

      {:ok, _stats} ->
        :ok

      {:error, reason} ->
        if Sync.retryable_error?(reason),
          do: {:error, "Weather sync failed with a retryable error"},
          else: {:discard, "Weather sync failed with a permanent error"}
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
