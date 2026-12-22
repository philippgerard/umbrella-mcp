defmodule McpWeb.ConsoleRouter do
  use McpWeb, :router

  import Phoenix.LiveDashboard.Router
  import Oban.Web.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {McpWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug McpWeb.Plugs.Csp
  end

  pipeline :require_console_auth do
    plug McpWeb.Console.RequireConsoleAuth
  end

  pipeline :require_inspector_access do
    plug McpWeb.Console.RequireInspectorAccess
  end

  pipeline :throttle_oauth_authorize do
    plug McpWeb.Plugs.RateLimit,
      bucket: :console_oauth_authorize,
      limit: 60,
      window_ms: 60_000
  end

  scope "/", McpWeb.Console do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    post "/login/passkey", SessionController, :passkey
    post "/logout", SessionController, :delete
  end

  # The opaque OAuth consent transaction authenticates itself with a fresh
  # passkey (or the bootstrap password when no passkey has ever been required).
  # It deliberately does not accept an ordinary Console session as authority.
  scope "/", McpWeb.Console do
    pipe_through [:browser, :throttle_oauth_authorize]

    get "/oauth/authorize/:id", OAuthAuthorizationController, :show
    post "/oauth/authorize/:id/prepare", OAuthAuthorizationController, :prepare
    post "/oauth/authorize/:id/passkey", OAuthAuthorizationController, :passkey
    post "/oauth/authorize/:id/password", OAuthAuthorizationController, :password
    post "/oauth/authorize/:id/deny", OAuthAuthorizationController, :deny
  end

  scope "/", McpWeb.Console do
    pipe_through [:browser, :require_console_auth]

    # Vault original download (decrypt-on-the-fly) — Console-only by design:
    # a plain controller route on the PUBLIC router would carry no OAuth gate.
    get "/documents/:id/download", DocumentController, :download

    # One-use, session-bound delivery for the stored Beeper ingest token. The
    # request contains a pending-action id plus an origin-only ephemeral
    # capability; request and response bytes are never logged.
    post "/settings/secret-reveal/redeem", SecretRevealController, :redeem, log: false

    # Inspector has a separate fresh-passkey ladder. The ceremony itself needs
    # the ordinary Console session, but not an already-open Inspector window.
    get "/inspector/unlock", InspectorUnlockController, :new
    post "/inspector/unlock", InspectorUnlockController, :create

    live_session :console, on_mount: {McpWeb.Console.OnMount, :default} do
      live "/", HomeLive
      live "/connections", ConnectionsLive
      live "/tools", ToolsLive
      live "/approvals", ApprovalsLive
      live "/approvals/:id", ApprovalsLive
      live "/automation", AutomationLive
      live "/tasks", TasksLive
      live "/documents", DocumentsLive
      live "/triggers", TriggersLive
      live "/crm", CrmLive
      live "/crm/identities", CrmIdentitiesLive
      live "/patterns", PatternsLive
      live "/personas", PersonasLive
      live "/llm", LlmLive
      live "/security", SecurityLive
      live "/requests", RequestsLive
      live "/settings", SettingsLive
      live "/data-sources", DataSourcesLive
      live "/data-sources/email", EmailOperationsLive
      # Backward-compatible owner-only alias for existing bookmarks and Wiki links.
      live "/data-sources/contact-identities", CrmIdentitiesLive
    end
  end

  scope "/", McpWeb.Console do
    pipe_through [:browser, :require_console_auth, :require_inspector_access]

    get "/inspector/assets/:kind/:id/content", InspectorAssetController, :content

    live_session :inspector,
      on_mount: [
        {McpWeb.Console.OnMount, :default},
        {McpWeb.Console.InspectorOnMount, :default}
      ] do
      live "/inspector", InspectorLive
    end
  end

  scope "/" do
    pipe_through [:browser, :require_console_auth]

    live_dashboard "/dashboard",
      metrics: McpWeb.Telemetry,
      metrics_history: {McpWeb.Telemetry.MetricsHistory, :history, []},
      csp_nonce_assign_key: %{img: :csp_nonce, style: :csp_nonce, script: :csp_nonce}

    # Job queues. LiveDashboard has no Oban page and no Oban telemetry is wired
    # into it, so before this there was no way to see a queue at all — which is
    # why an orphaned `executing` job could wedge the serial health_projection
    # queue unnoticed while every other queue kept running.
    #
    # The page is strictly observational. McpWeb.Console.ObanResolver forces
    # read-only access and redacts job args/meta; see its moduledoc for why both
    # of Oban Web's permissive defaults are wrong here.
    oban_dashboard("/oban",
      oban_name: Oban,
      resolver: McpWeb.Console.ObanResolver,
      csp_nonce_assign_key: %{img: :csp_nonce, style: :csp_nonce, script: :csp_nonce}
    )
  end
end
