defmodule McpWeb.Console.InspectorAssetController do
  @moduledoc """
  Inspector-gated delivery of logical document originals and food photos.

  The route accepts only a cataloged asset kind and numeric owning-record id.
  Resolution, integrity checks, and storage access happen in `Mcp.Inspector.Assets`;
  physical paths and object keys never enter the URL or response metadata.
  """
  use McpWeb, :controller

  alias Mcp.Inspector.Assets
  alias McpWeb.Console.InspectorAccess

  def content(conn, %{"kind" => kind, "id" => id}) do
    conn = InspectorAccess.no_store(conn)

    case Assets.content(kind, id) do
      {:ok, asset, bytes} ->
        if InspectorAccess.valid?(get_session(conn)) do
          send_download(conn, {:binary, bytes},
            filename: safe_filename(asset.filename, asset.record_id),
            content_type: asset.content_type,
            disposition: asset.disposition
          )
        else
          return_to = InspectorAccess.request_return_to(conn)

          conn
          |> InspectorAccess.revoke_console_session()
          |> redirect(to: InspectorAccess.unlock_path(return_to))
          |> halt()
        end

      {:error, reason} ->
        conn
        |> put_status(error_status(reason))
        |> text(error_message(reason))
    end
  end

  defp safe_filename(filename, record_id) when is_binary(filename) do
    filename
    |> String.replace("\\", "/")
    |> Path.basename()
    |> String.replace(~r/[\x00-\x1f\x7f]/u, "")
    |> String.slice(0, 200)
    |> case do
      "" -> "asset-#{record_id}"
      safe -> safe
    end
  end

  defp safe_filename(_filename, record_id), do: "asset-#{record_id}"

  defp error_status(reason) when reason in [:not_found, :missing, :invalid_id, :unknown_kind],
    do: 404

  defp error_status(reason) when reason in [:size_mismatch, :hash_mismatch], do: 409
  defp error_status(:too_large), do: 413
  defp error_status(_), do: 503

  defp error_message(reason) when reason in [:size_mismatch, :hash_mismatch],
    do: "asset integrity mismatch"

  defp error_message(:too_large), do: "asset exceeds the Inspector byte limit"

  defp error_message(reason) when reason in [:not_found, :missing, :invalid_id, :unknown_kind],
    do: "not found"

  defp error_message(_), do: "asset unavailable"
end
