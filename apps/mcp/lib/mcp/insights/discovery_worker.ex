defmodule Mcp.Insights.DiscoveryWorker do
  @moduledoc """
  Durable delivery for pattern scans.

  Scheduled jobs first create a user-visible canonical receipt. Request jobs
  claim that receipt, run discovery, and attach the terminal run. Retries keep
  the same receipt and Oban job identity, so callers can poll one stable id.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 86_400,
      keys: [:request_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Mcp.Insights.{PatternDiscovery, PatternLedger, ScanRequests}
  alias Mcp.Repos.Oban, as: ObanRepo

  @terminal_job_states ~w(completed discarded cancelled)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"request_id" => request_id}} = job)
      when is_integer(request_id) do
    with {:ok, request} <- ScanRequests.claim(request_id, job.id) do
      perform_claimed(request, job)
    else
      {:terminal, _state} -> :ok
      {:error, _message} = error -> error
    end
  end

  def perform(%Oban.Job{}) do
    case ScanRequests.request(%{}, origin: "scheduled", scan_kind: "canonical") do
      {:ok, _receipt} -> :ok
      {:error, _message} = error -> error
    end
  end

  @doc false
  def reconcile_delivery(%{"id" => request_id, "oban_job_id" => oban_job_id} = request)
      when is_integer(request_id) and is_integer(oban_job_id) do
    cond do
      request["state"] in ~w(completed partial failed) ->
        {:terminal, request}

      terminal_delivery?(oban_job_id) ->
        terminalize_delivery(request_id, oban_job_id)

      true ->
        :active
    end
  rescue
    _error -> :active
  catch
    :exit, _reason -> :active
  end

  def reconcile_delivery(%{"state" => state} = request)
      when state in ~w(completed partial failed),
      do: {:terminal, request}

  def reconcile_delivery(_request), do: :active

  defp perform_claimed(request, job) do
    request_id = request["id"]

    try do
      case reconcile_terminal_run(request_id) do
        :none ->
          case PatternDiscovery.run(request["params"],
                 scan_request_id: request_id,
                 scan_kind: request["scan_kind"]
               ) do
            {:ok, %{"run" => run}} -> finish_from_run(request_id, run)
            {:error, _message} = error -> handle_failure(request_id, job, error)
          end

        result ->
          result
      end
    rescue
      _error -> handle_failure(request_id, job, :worker_crashed)
    catch
      _kind, _reason -> handle_failure(request_id, job, :worker_crashed)
    end
  end

  defp handle_failure(request_id, job, reason) do
    case reconcile_terminal_run(request_id) do
      :none ->
        if job.attempt >= job.max_attempts do
          {:ok, _request} = ScanRequests.fail(request_id, reason)
          {:discard, "pattern scan failed"}
        else
          {:ok, _request} = ScanRequests.retry(request_id, reason)
          {:error, "pattern scan failed"}
        end

      result ->
        result
    end
  end

  defp terminalize_delivery(request_id, oban_job_id) do
    {state, run_id} =
      case PatternLedger.run_for_request(request_id) do
        nil -> {"failed", nil}
        %{"status" => "failed", "id" => run_id} -> {"failed", run_id}
        %{"status" => "partial", "id" => run_id} -> {"partial", run_id}
        %{"id" => run_id} -> {"completed", run_id}
      end

    case ScanRequests.terminalize_delivery(request_id, oban_job_id, state, run_id) do
      {:ok, %{"state" => state} = request} when state in ~w(completed partial failed) ->
        {:terminal, request}

      _other ->
        :active
    end
  end

  defp terminal_delivery?(oban_job_id) do
    case ObanRepo.get(Oban.Job, oban_job_id) do
      nil -> true
      %Oban.Job{state: state} -> state in @terminal_job_states
    end
  end

  defp reconcile_terminal_run(request_id) do
    case PatternLedger.run_for_request(request_id) do
      nil -> :none
      run -> finish_from_run(request_id, run)
    end
  end

  defp finish_from_run(request_id, %{"status" => "failed"} = run) do
    {:ok, _request} = ScanRequests.fail(request_id, :recorded_failure, "scan_failed", run["id"])
    :ok
  end

  defp finish_from_run(request_id, run) do
    terminal_state = if run["status"] == "partial", do: "partial", else: "completed"
    {:ok, _request} = ScanRequests.finish(request_id, terminal_state, run["id"])
    :ok
  end
end
