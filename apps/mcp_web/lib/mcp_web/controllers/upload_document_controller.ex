defmodule McpWeb.UploadDocumentController do
  @moduledoc """
  `POST /upload-document` — the out-of-band document upload into the vault. A
  host uploads the raw file as multipart/form-data (field `document`, up to
  50 MB via the endpoint's per-path parser override); the server ingests it
  directly — encrypted store + metadata row — and returns the document record.
  Unlike the food-photo flow there is no ref indirection: upload IS the ingest,
  and metadata is edited afterwards (vault_update_document / Console). Gated by
  `McpWeb.RequireDocUploadToken`; dedup by content sha256.
  """
  use McpWeb, :controller

  def create(conn, params) do
    with {:ok, upload} <- fetch_upload(params),
         {:ok, raw} <- read_upload(upload) do
      case Mcp.Documents.ingest(%{
             bytes: raw,
             filename: params["filename"] || upload.filename,
             content_type: upload.content_type,
             source: "upload"
           }) do
        {:ok, doc} ->
          json(conn, %{document: Map.drop(doc, ["rel_path", "deleted_at"])})

        {:error, msg} ->
          fail(conn, 422, "document rejected: #{msg}")
      end
    else
      {:error, :no_document} ->
        fail(
          conn,
          400,
          "no document — send multipart/form-data with a file field named 'document'"
        )

      {:error, :read_failed} ->
        fail(conn, 400, "could not read the uploaded file")
    end
  end

  defp fetch_upload(%{"document" => %Plug.Upload{} = up}), do: {:ok, up}
  defp fetch_upload(_), do: {:error, :no_document}

  # The path is Plug's OWN multipart temp file (%Plug.Upload{} is constructed by
  # Plug.Parsers, never from request values), so there is no traversal surface.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_upload(%Plug.Upload{path: path}) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> {:error, :read_failed}
    end
  end

  defp fail(conn, status, msg), do: conn |> put_status(status) |> json(%{error: msg})
end
