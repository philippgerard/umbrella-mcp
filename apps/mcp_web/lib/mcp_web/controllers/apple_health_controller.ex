defmodule McpWeb.AppleHealthController do
  @moduledoc """
  Versioned, write-only Apple Health companion intake.

  The authenticated companion installation is supplied in a dedicated header,
  not trusted as a transport selector inside the Health payload. Successful
  responses disclose only bounded receipt state, counts, and ordinal revision
  acknowledgements. A queue failure returns the same bounded durable receipt
  with a retryable 503.
  """

  use McpWeb, :controller

  alias Mcp.Health.AppleHealth.{Adapter, ScanReport}

  def create(conn, params) do
    with {:ok, installation_id} <- installation_id(conn),
         {:ok, receipt} <- Adapter.submit_batch(installation_id, params) do
      conn
      |> put_status(success_status(receipt))
      |> json(receipt_response(receipt))
    else
      {:error, %{"code" => code, "revision_hints" => revision_hints}} ->
        conn
        |> put_status(error_status(code))
        |> json(%{error: error_code(code), revision_hints: revision_hints})

      {:error, %{"code" => code, "receipt" => receipt}} ->
        conn
        |> put_status(error_status(code))
        |> json(receipt |> receipt_response() |> Map.put(:error, error_code(code)))

      {:error, reason} ->
        conn
        |> maybe_retry_after(reason)
        |> put_status(error_status(reason))
        |> json(%{error: error_code(reason)})
    end
  end

  def put_series_chunk(conn, params) do
    with {:ok, installation_id} <- installation_id(conn),
         {:ok, receipt} <- Adapter.put_quantity_series_chunk(installation_id, params) do
      status = if receipt["operation"] == "duplicate", do: 200, else: 201

      conn
      |> put_status(status)
      |> json(receipt)
    else
      {:error, reason} ->
        conn
        |> maybe_retry_after(reason)
        |> put_status(error_status(reason))
        |> json(%{error: error_code(reason)})
    end
  end

  @doc """
  Record the companion's unverified scan progress.

  This is a side channel: it carries no health values, and a failure here must
  never influence batch acceptance, projection, or the client's HealthKit
  anchor.
  """
  def put_scan_status(conn, params) do
    with {:ok, installation_id} <- installation_id(conn),
         {:ok, result} <- ScanReport.put_report(params, installation_id) do
      json(conn, result)
    else
      {:error, %{"code" => code}} ->
        conn
        |> put_status(error_status(code))
        |> json(%{error: error_code(code)})

      {:error, reason} ->
        conn
        |> put_status(error_status(reason))
        |> json(%{error: error_code(reason)})
    end
  end

  defp installation_id(conn) do
    case get_req_header(conn, "x-apple-health-installation-id") do
      [installation_id] when is_binary(installation_id) and installation_id != "" ->
        {:ok, installation_id}

      _ ->
        {:error, "missing_installation_id"}
    end
  end

  defp success_status(%{"status" => "projected"}), do: 200
  defp success_status(_receipt), do: 202

  defp receipt_response(receipt) do
    %{
      accepted: true,
      receipt_id: receipt["id"],
      status: receipt["status"],
      operation: receipt["operation"],
      queue_state: receipt["queue_state"],
      object_count: receipt["object_count"],
      projected_count: receipt["projected_count"],
      unmapped_count: receipt["unmapped_count"],
      object_revisions: receipt["object_revisions"] || []
    }
  end

  defp error_status(reason)
       when reason in [
              "idempotency_conflict",
              "source_revision_conflict",
              "mapping_nondeterminism",
              "stale_revision",
              "stale_base_revision",
              "source_object_tombstoned",
              "series_chunk_conflict",
              "series_header_conflict",
              "series_hash_conflict",
              "series_binding_conflict",
              "series_finalized",
              "series_incomplete",
              "series_prefix_missing",
              "series_transport_conflict"
            ],
       do: 409

  defp error_status("series_too_large"), do: 413
  defp error_status("series_source_capacity"), do: 429

  defp error_status(reason)
       when reason in [
              "apple_health_intake_failed",
              "projection_queue_unavailable",
              "scan_report_failed",
              "storage_error"
            ],
       do: 503

  defp error_status(_reason), do: 400

  defp error_code(reason) when is_binary(reason) do
    if Regex.match?(~r/\A[a-z0-9_]{1,80}\z/, reason), do: reason, else: "invalid_batch"
  end

  defp error_code(_reason), do: "invalid_batch"

  defp maybe_retry_after(conn, "series_source_capacity"),
    do: put_resp_header(conn, "retry-after", "60")

  defp maybe_retry_after(conn, _reason), do: conn
end
