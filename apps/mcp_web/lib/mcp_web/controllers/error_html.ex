defmodule McpWeb.ErrorHTML do
  @moduledoc """
  Branded error pages for both endpoints (the public OAuth/`/mcp` surface and the
  Console). Phoenix's `render_errors` config points every HTML error at this view;
  in practice only 404 (no route) and 500 (an unhandled crash) reach a human.

  The page is deliberately self-contained — inline CSS, a system monospace stack,
  no external fonts or asset references — so it still renders when the app's own
  CSS/JS pipeline is exactly what failed. It mirrors the login card's terminal
  idiom (`Console.SessionController`); like that page, the markup is a plain string
  rather than HEEx so the inline `{...}` CSS braces are not parsed as interpolation.
  """
  use McpWeb, :html

  # The two statuses that actually surface to a person get the branded card; every
  # other status keeps Phoenix's plain status-message body. `page/4` is built from
  # the compile-time constants below (no assigns, no user input), so the raw/1 is
  # safe — the XSS.Raw flag on it is a false positive.
  # sobelow_skip ["XSS.Raw"]
  def render("404.html", _assigns),
    do:
      Phoenix.HTML.raw(
        page(404, "cat /404", "no such page", "that route is not mapped on this host")
      )

  # sobelow_skip ["XSS.Raw"]
  def render("500.html", _assigns),
    do:
      Phoenix.HTML.raw(
        page(
          500,
          "tail /var/log/mcp",
          "internal error",
          "something broke on our end — the incident is logged"
        )
      )

  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)

  # Self-contained terminal card. `code`/`cmd`/`headline`/`sub` are compile-time
  # constants above (no user input), so no escaping is needed on the interpolations.
  defp page(code, cmd, headline, sub) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>mcp-console · #{code}</title>
      <style>
        *{box-sizing:border-box}
        html,body{margin:0;padding:0}
        ::selection{background:#1f7a3d;color:#f4f2ea}
        body{
          min-height:100vh;background:#eceae1;color:#23261f;
          font-family:ui-monospace,SFMono-Regular,'JetBrains Mono',Menlo,Consolas,monospace;
          background-image:linear-gradient(#0000000a 1px,transparent 1px),linear-gradient(90deg,#0000000a 1px,transparent 1px);
          background-size:22px 22px;
          display:flex;align-items:flex-start;justify-content:center;padding:14vh 1rem 2rem;
        }
        .card{width:460px;max-width:92vw;background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:7px 7px 0 #d4cfc1;overflow:hidden}
        .bar{display:flex;align-items:center;gap:7px;padding:8px 12px;border-bottom:1.5px solid #23261f;background:#e7e4d9}
        .dot{width:11px;height:11px;border-radius:50%;border:1px solid #00000022}
        .dot.r{background:#d24b3a}.dot.y{background:#e3a82b}.dot.g{background:#1f7a3d}
        .bar .t{margin-left:8px;font-size:12px;color:#5f6359}
        .body{padding:26px 26px 30px}
        .cmd{font-size:12.5px;color:#1f7a3d;margin-bottom:16px}
        .cmd .p{color:#5f6359}
        h1{font-size:52px;font-weight:800;margin:0;letter-spacing:-0.02em;line-height:1}
        .msg{font-size:13px;color:#23261f;margin:10px 0 4px}
        .sub{font-size:12px;color:#5f6359;margin-bottom:22px}
        a.back{display:inline-block;text-decoration:none;background:#1f7a3d;border:1.5px solid #23261f;border-radius:6px;padding:11px 16px;color:#f4f2ea;font:700 13px ui-monospace,SFMono-Regular,'JetBrains Mono',monospace;box-shadow:3px 3px 0 #14512a}
        a.back:hover{transform:translate(1px,1px);box-shadow:2px 2px 0 #14512a}
        .foot{margin-top:16px;font-size:10.5px;color:#65685d}
        @media (prefers-reduced-motion:reduce){a.back:hover{transform:none}}
      </style>
    </head>
    <body>
      <div class="card">
        <div class="bar">
          <span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
          <span class="t">owner@mcp-console: ~</span>
        </div>
        <div class="body">
          <div class="cmd"><span class="p">$</span> #{cmd}</div>
          <h1>#{code}</h1>
          <div class="msg"># #{headline}</div>
          <div class="sub">#{sub}</div>
          <a class="back" href="/">&lsaquo; cd ~</a>
          <div class="foot">mcp-console · phoenix framework</div>
        </div>
      </div>
    </body>
    </html>
    """
  end
end
