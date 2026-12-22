defmodule McpWeb.ConsoleSystemDashboardTest do
  @moduledoc """
  Regression coverage for the authenticated system dashboard, its CSP nonce,
  and the routing boundary between the public and Console endpoints.
  """

  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint McpWeb.ConsoleEndpoint
  @public_endpoint McpWeb.Endpoint

  test "unauthenticated dashboard redirects to login and remembers the requested path" do
    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{})
      |> get("/dashboard")

    assert redirected_to(conn) == "/login"
    assert Plug.Conn.get_session(conn, :console_return_to) == "/dashboard"
  end

  test "authenticated dashboard renders LiveDashboard with its response CSP nonce" do
    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    response = get(conn, "/dashboard/home")
    document = response |> html_response(200) |> LazyHTML.from_document()

    assert [csp] = Plug.Conn.get_resp_header(response, "content-security-policy")

    assert [nonce] =
             Regex.run(~r/script-src [^;]*'nonce-([^']+)'/, csp, capture: :all_but_first)

    rendered_nonces =
      document
      |> LazyHTML.query("[nonce]")
      |> LazyHTML.attribute("nonce")
      |> Enum.uniq()

    assert rendered_nonces == [nonce]
    inline_scripts = LazyHTML.query(document, "script:not([src])")
    refute Enum.empty?(inline_scripts)

    nonce_scripts =
      LazyHTML.query(document, "script:not([src])[nonce='#{nonce}']")

    assert Enum.count(nonce_scripts) == Enum.count(inline_scripts)

    assert {:ok, view, _html} = live(conn, "/dashboard/home")
    assert has_element?(view, "#menu")
    assert has_element?(view, "#main")
    assert has_element?(view, "#node-select")
  end

  test "public endpoint cannot route Console login or dashboard paths" do
    for path <- ["/login", "/dashboard"] do
      assert dispatch(build_conn(), @public_endpoint, :get, path).status == 404
    end
  end

  test "Console endpoint cannot route MCP or protected-resource discovery paths" do
    assert dispatch(build_conn(), @endpoint, :post, "/mcp", %{}).status == 404

    assert dispatch(
             build_conn(),
             @endpoint,
             :get,
             "/.well-known/oauth-protected-resource/mcp"
           ).status == 404
  end
end
