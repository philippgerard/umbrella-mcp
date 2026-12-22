defmodule McpWeb.ErrorHTMLTest do
  use McpWeb.ConnCase, async: true

  # Bring render_to_string/4 for testing custom views
  import Phoenix.Template, only: [render_to_string: 4]

  test "renders a branded, self-contained 404.html" do
    html = render_to_string(McpWeb.ErrorHTML, "404", "html", [])
    assert html =~ "no such page"
    assert html =~ "<h1>404</h1>"
    # dependency-free: no external asset references, so it renders when the
    # asset pipeline is what failed
    assert html =~ "<style>"
    refute html =~ "<link"
    refute html =~ "<script"
    # a way back home
    assert html =~ ~s(href="/")
  end

  test "renders a branded 500.html" do
    html = render_to_string(McpWeb.ErrorHTML, "500", "html", [])
    assert html =~ "internal error"
    assert html =~ "<h1>500</h1>"
  end

  test "falls back to the plain status message for other statuses" do
    assert render_to_string(McpWeb.ErrorHTML, "403", "html", []) == "Forbidden"
  end
end
