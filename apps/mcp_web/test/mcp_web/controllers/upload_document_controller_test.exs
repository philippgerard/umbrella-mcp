defmodule McpWeb.UploadDocumentControllerTest do
  @moduledoc """
  POST /upload-document: the static-token gate (503 unconfigured / 401 bad),
  the direct-ingest happy path (encrypted store + metadata row, no ref
  indirection), content dedup, and type rejection.
  """
  use McpWeb.ConnCase, async: false

  @token "test-doc-upload-token"
  @pdf "%PDF-1.4\nupload controller test\n%%EOF\n"

  setup do
    # ConnCase already owns Oban (+ the other family repos); only the vault's
    # own repos join here.
    pids =
      for repo <- [Mcp.Repos.Triggers] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Documents, shared: true)

    store = Path.join(System.tmp_dir!(), "doc_upload_#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)
    prev_token = Application.get_env(:mcp, :doc_upload_token)
    prev_store = Application.get_env(:mcp, :document_store_path)
    Application.put_env(:mcp, :doc_upload_token, @token)
    Application.put_env(:mcp, :document_store_path, store)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
      restore(:doc_upload_token, prev_token)
      restore(:document_store_path, prev_store)
      File.rm_rf(store)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, val), do: Application.put_env(:mcp, key, val)

  defp upload(bytes \\ @pdf, filename \\ "scan.pdf") do
    path = Path.join(System.tmp_dir!(), "doc_#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    %Plug.Upload{path: path, filename: filename, content_type: "application/pdf"}
  end

  test "ingests a document directly and returns its record (no rel_path leak)" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/upload-document", %{"document" => upload()})

    body = json_response(conn, 200)
    doc = body["document"]

    assert doc["status"] == "received"
    assert doc["filename"] == "scan.pdf"
    assert doc["ingest_source"] == "upload"
    refute Map.has_key?(doc, "rel_path")

    # second upload of the same bytes dedups
    conn2 =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/upload-document", %{"document" => upload()})

    dup = json_response(conn2, 200)["document"]
    assert dup["id"] == doc["id"]
    assert dup["duplicate"] == true
  end

  test "rejects unsupported file types with 422" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/upload-document", %{"document" => upload("plain text", "notes.txt")})

    assert json_response(conn, 422)["error"] =~ "unsupported"
  end

  test "missing or wrong bearer token is 401" do
    assert build_conn()
           |> post("/upload-document", %{"document" => upload()})
           |> json_response(401)

    assert build_conn()
           |> put_req_header("authorization", "Bearer nope")
           |> post("/upload-document", %{"document" => upload()})
           |> json_response(401)
  end

  test "503 when no upload token is configured server-side" do
    Application.delete_env(:mcp, :doc_upload_token)

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{@token}")
           |> post("/upload-document", %{"document" => upload()})
           |> json_response(503)
  end

  test "400 when no document field is present" do
    assert build_conn()
           |> put_req_header("authorization", "Bearer #{@token}")
           |> post("/upload-document", %{})
           |> json_response(400)
  end
end
