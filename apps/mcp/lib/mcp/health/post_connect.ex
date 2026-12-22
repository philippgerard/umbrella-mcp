defmodule Mcp.Health.PostConnect do
  @moduledoc """
  Durable handoff from a completed wearable OAuth callback to its first sync.

  The callback has already consumed a single-use authorization code by the time
  this runs, so queue failures never invalidate the newly stored connection.
  Scheduled sync remains the fallback.
  """

  require Logger

  alias Mcp.Health.OAuth
  alias Mcp.Health.Whoop.SyncWorker, as: WhoopSyncWorker
  alias Mcp.Health.Withings.SyncWorker, as: WithingsSyncWorker

  @type outcome :: :queued | :disabled | :deferred

  @spec enqueue(:whoop | :withings, pos_integer()) :: outcome()
  def enqueue(provider, authorization_version)
      when provider in [:whoop, :withings] and is_integer(authorization_version) and
             authorization_version > 0 do
    if OAuth.config(provider).enabled do
      provider
      |> worker()
      |> apply(:new, [%{"authorization_version" => authorization_version}])
      |> Oban.insert()
      |> queue_outcome(provider)
    else
      :disabled
    end
  rescue
    exception ->
      log_deferred(provider, exception.__struct__)
      :deferred
  catch
    kind, _reason ->
      log_deferred(provider, kind)
      :deferred
  end

  defp worker(:whoop), do: WhoopSyncWorker
  defp worker(:withings), do: WithingsSyncWorker

  defp queue_outcome({:ok, %Oban.Job{state: "suspended"}}, _provider), do: :deferred
  defp queue_outcome({:ok, %Oban.Job{}}, _provider), do: :queued

  defp queue_outcome({:error, reason}, provider) do
    log_deferred(provider, error_kind(reason))
    :deferred
  end

  defp log_deferred(provider, kind) do
    Logger.warning(
      "post-connect health sync was deferred",
      provider: provider,
      reason: inspect(kind)
    )
  end

  defp error_kind(%{__struct__: module}), do: module
  defp error_kind(reason) when is_atom(reason), do: reason
  defp error_kind(_reason), do: :queue_error
end
