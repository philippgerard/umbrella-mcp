defmodule McpWeb.UploadImageController do
  @moduledoc """
  Token-gated, out-of-band food-photo intake for an external automation (for
  example a chat-bot workflow that forwards photos).

  `POST /food-photo` stores a photo, creates or reuses its durable Food entry,
  and queues analysis directly, so the automation does not need to wake an
  agent just to call `food.log_food`.

  The endpoint is gated by `McpWeb.RequireUploadToken`.
  """
  use McpWeb, :controller

  alias Mcp.Food
  alias Mcp.Food.Image

  def create_food_entry(conn, params) do
    with {:ok, stored} <- store_upload(params),
         {:ok, receipt} <- Food.log_uploaded_photo(stored.saved) do
      accepted = get_in(receipt, ["analysis", "state"]) != "failed"

      conn
      |> put_status(if(accepted, do: :accepted, else: :service_unavailable))
      |> json(food_photo_response(stored, receipt, accepted))
    else
      error -> render_error(conn, error)
    end
  end

  defp store_upload(params) do
    with {:ok, upload} <- fetch_upload(params),
         {:ok, raw} <- read_upload(upload),
         {:ok, norm} <- Image.normalize(raw, content_type(upload)) do
      saved = Image.save_image(norm.bytes, norm.mime)

      {:ok,
       %{
         saved: saved,
         width: norm.width,
         height: norm.height
       }}
    end
  end

  defp food_photo_response(stored, receipt, accepted) do
    %{
      accepted: accepted,
      entry_id: receipt["entry_id"],
      analysis: receipt["analysis"],
      image: %{
        sha256: stored.saved.sha256,
        mime: stored.saved.mime,
        bytes: stored.saved.bytes,
        width: stored.width,
        height: stored.height
      }
    }
  end

  defp fetch_upload(%{"image" => %Plug.Upload{} = up}), do: {:ok, up}
  defp fetch_upload(_), do: {:error, :no_image}

  # The path is Plug's OWN multipart temp file (%Plug.Upload{} is constructed by
  # Plug.Parsers, never from request values), so there is no traversal surface.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_upload(%Plug.Upload{path: path}) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> {:error, :read_failed}
    end
  end

  # Prefer the sniffed type (Image.normalize re-sniffs anyway); fall back to the
  # multipart-declared content type.
  defp content_type(%Plug.Upload{content_type: ct}), do: ct || "application/octet-stream"

  defp render_error(conn, {:error, :no_image}),
    do: fail(conn, 400, "no image — send multipart/form-data with a file field named 'image'")

  defp render_error(conn, {:error, :read_failed}),
    do: fail(conn, 400, "could not read the uploaded file")

  defp render_error(conn, {:error, %{message: message}}),
    do: fail(conn, 422, "image rejected: #{message}")

  defp render_error(conn, {:error, _reason}),
    do: fail(conn, 503, "food photo could not be accepted; retry the same photo")

  defp fail(conn, status, msg), do: conn |> put_status(status) |> json(%{error: msg})
end
