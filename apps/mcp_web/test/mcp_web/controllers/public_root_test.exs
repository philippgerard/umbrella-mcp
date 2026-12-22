defmodule McpWeb.PublicRootTest do
  @moduledoc "The public host exposes no human-facing landing page — the root 404s."
  use McpWeb.ConnCase

  test "GET / returns 404 with no landing page", %{conn: conn} do
    conn = get(conn, "/")
    assert conn.status == 404
    # the old default Phoenix landing page (and its version fingerprint) is gone
    refute conn.resp_body =~ "Peace of mind"
    refute conn.resp_body =~ "Phoenix Framework"
  end
end
