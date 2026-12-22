defmodule McpWeb.Console.DocumentController do
  @moduledoc """
  Console-only download of a vault original. Lives on the CONSOLE endpoint
  behind `RequireConsoleAuth` — deliberately NOT on the public router, where a
  plain controller route would carry no OAuth gate. Bytes are decrypted from
  the store on the fly (`Mcp.Documents.original_bytes/1`); the AEAD binding to
  the row's sha256 means a tampered file fails closed instead of downloading.
  """
  use McpWeb, :controller

  def download(conn, %{"id" => id}) do
    with {int, ""} <- Integer.parse(to_string(id)),
         {:ok, doc, bytes} <- Mcp.Documents.original_bytes(int) do
      send_download(conn, {:binary, bytes},
        filename: doc["filename"],
        content_type: doc["content_type"]
      )
    else
      _ -> conn |> put_status(404) |> text("not found")
    end
  end
end
