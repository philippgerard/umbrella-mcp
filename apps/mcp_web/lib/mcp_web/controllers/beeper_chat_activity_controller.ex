defmodule McpWeb.BeeperChatActivityController do
  @moduledoc """
  Versioned HTTP surface for privacy-minimized Beeper chat metadata.

  Intake responses contain only an opaque receipt, sequence, operation, and
  counts. Preflight returns the static contract and the next lane sequence.
  The writer-lease action coordinates one destination-wide active installation;
  provider identifiers and identity hints are never echoed by any action.
  """

  use McpWeb, :controller

  alias Mcp.Crm.ChatActivity

  def create(conn, params) do
    with {:ok, installation_id} <- installation_id(conn),
         {:ok, receipt} <-
           ChatActivity.ingest(installation_id, params, writer_fence(conn)) do
      status = if receipt["operation"] == "duplicate", do: 200, else: 201
      conn |> put_status(status) |> json(receipt)
    else
      error -> render_error(conn, error)
    end
  end

  def preflight(conn, params) do
    with {:ok, installation_id} <- installation_id(conn),
         {:ok, response} <- ChatActivity.preflight(installation_id, params) do
      json(conn, response)
    else
      error -> render_error(conn, error)
    end
  end

  def writer_lease(conn, params) do
    with {:ok, installation_id} <- installation_id(conn),
         {:ok, response} <- ChatActivity.writer_lease(installation_id, params) do
      json(conn, response)
    else
      error -> render_error(conn, error)
    end
  end

  defp render_error(conn, {:error, %{"code" => code, "expected_sequence" => expected}}) do
    conn
    |> put_status(error_status(code))
    |> json(%{error: safe_code(code), expected_sequence: expected})
  end

  defp render_error(conn, {:error, reason}) do
    conn |> put_status(error_status(reason)) |> json(%{error: safe_code(reason)})
  end

  defp installation_id(conn) do
    case get_req_header(conn, "x-beeper-installation-id") do
      [installation_id] when is_binary(installation_id) and installation_id != "" ->
        {:ok, installation_id}

      _ ->
        {:error, "missing_installation_id"}
    end
  end

  # Keep parsing behind the durable-receipt lookup. A retained exact duplicate
  # must remain acknowledgeable even if an old client has no fence headers.
  defp writer_fence(conn) do
    case {
      get_req_header(conn, "x-beeper-writer-epoch"),
      get_req_header(conn, "x-beeper-writer-grant")
    } do
      {[], []} -> nil
      {[epoch], [grant_id]} -> %{epoch: epoch, grant_id: grant_id}
      _ -> :invalid
    end
  end

  defp error_status(reason)
       when reason in [
              "idempotency_conflict",
              "sequence_conflict",
              "writer_fence_required",
              "writer_superseded"
            ],
       do: 409

  defp error_status(reason)
       when reason in ["source_capacity", "identity_capacity", "activity_capacity"],
       do: 507

  defp error_status(reason) when reason in ["storage_error", "identity_key_unavailable"], do: 503
  defp error_status(_reason), do: 400

  defp safe_code(reason) when is_binary(reason) do
    if Regex.match?(~r/\A[a-z0-9_]{1,80}\z/, reason), do: reason, else: "invalid_batch"
  end

  defp safe_code(_reason), do: "invalid_batch"
end
