defmodule McpWeb.HealthControllerTest do
  @moduledoc "Liveness/readiness probes are public + unauthenticated — they must not leak internals."
  use ExUnit.Case, async: true
  import Phoenix.ConnTest

  @endpoint McpWeb.Endpoint

  test "GET /health returns a minimal ok" do
    conn = get(build_conn(), "/health")
    assert json_response(conn, 200) == %{"status" => "ok"}
  end

  test "GET /ready returns a status only — no internal component names" do
    conn = get(build_conn(), "/ready")
    assert conn.status in [200, 503]
    assert conn.resp_body =~ "status"

    # The per-component breakdown (repo/process/registry names) is internal
    # architecture detail and must not be serialized to an unauthenticated caller.
    for leak <- ~w(auth_repo oban_repo finch registry checks) do
      refute conn.resp_body =~ leak, "readiness response leaked #{leak}"
    end
  end
end
