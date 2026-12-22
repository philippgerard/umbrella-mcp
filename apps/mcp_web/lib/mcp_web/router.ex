defmodule McpWeb.Router do
  use McpWeb, :router

  @http_intake_pipelines [
    :upload_image,
    :upload_document,
    :location_ingest,
    :apple_health_ingest,
    :apple_health_scan_status,
    :beeper_chat_ingest,
    :beeper_chat_preflight,
    :beeper_chat_writer_lease
  ]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {McpWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug McpWeb.Plugs.Csp
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # No :accepts here — the anubis Streamable HTTP plug validates Accept itself
  # (POST needs application/json, GET SSE needs text/event-stream).
  pipeline :mcp do
    plug McpWeb.RequireMcpAuth
    plug McpWeb.Plugs.McpExtensions
  end

  # Out-of-band direct food-photo intake (external automation side-channel). Multipart
  # parsing is done by the controller; this gates write-only food entry creation
  # on the shared static food-photo token.
  pipeline :upload_image do
    plug McpWeb.Plugs.RateLimit, bucket: :upload_image, limit: 60, window_ms: 60_000
    plug McpWeb.RequireUploadToken
  end

  # Out-of-band document upload into the vault (its own static token; the
  # endpoint's BodyParsers override raises the multipart cap to 50 MB here).
  pipeline :upload_document do
    plug McpWeb.Plugs.RateLimit, bucket: :upload_document, limit: 30, window_ms: 60_000
    plug McpWeb.RequireDocUploadToken
  end

  # Public location observation ingest. Basic auth is accepted for mobile
  # clients; Bearer is also accepted by the plug for easier smoke testing.
  pipeline :location_ingest do
    plug McpWeb.Plugs.RateLimit, bucket: :location_ingest, limit: 240, window_ms: 60_000
    plug McpWeb.RequireLocationIngestToken
  end

  # Write-only Apple Health companion intake. Authentication happens once more
  # in PreBodyGate before JSON parsing so an invalid bearer cannot allocate an
  # attacker-controlled batch body.
  pipeline :apple_health_ingest do
    plug McpWeb.Plugs.RateLimit,
      bucket: :apple_health_ingest,
      limit: 120,
      window_ms: 60_000

    plug McpWeb.RequireAppleHealthIngestToken
  end

  # The unverified scan-status side channel gets its own budget so a flood there
  # cannot starve real Apple Health ingest.
  pipeline :apple_health_scan_status do
    plug McpWeb.Plugs.RateLimit,
      bucket: :apple_health_scan_status,
      limit: 30,
      window_ms: 60_000

    plug McpWeb.RequireAppleHealthIngestToken
  end

  # Write-only metadata intake for the local Beeper bridge. Authentication is
  # repeated in PreBodyGate before the route-specific JSON parser runs.
  pipeline :beeper_chat_ingest do
    plug McpWeb.Plugs.RateLimit,
      bucket: :beeper_chat_ingest,
      limit: 120,
      window_ms: 60_000

    plug McpWeb.RequireBeeperIngestToken
  end

  # Setup and recovery probes have their own smaller budget so they cannot
  # consume the write intake's request allowance. Destination recovery can
  # probe each of the 32 supported account lanes twice in one run.
  pipeline :beeper_chat_preflight do
    plug McpWeb.Plugs.RateLimit,
      bucket: :beeper_chat_preflight,
      limit: 64,
      window_ms: 60_000

    plug McpWeb.RequireBeeperIngestToken
  end

  # Destination-wide writer coordination has its own small budget so standby
  # polling cannot consume batch intake or account-preflight capacity.
  pipeline :beeper_chat_writer_lease do
    plug McpWeb.Plugs.RateLimit,
      bucket: :beeper_chat_writer_lease,
      limit: 30,
      window_ms: 60_000

    plug McpWeb.RequireBeeperIngestToken
  end

  # Per-IP request caps on the internet-facing auth endpoints (H1). The finer
  # failed-password lockout lives in the controllers (Mcp.Security.RateLimiter).
  pipeline :throttle_authorize do
    plug McpWeb.Plugs.RateLimit, bucket: :oauth_authorize, limit: 30, window_ms: 60_000
  end

  pipeline :throttle_token do
    plug McpWeb.Plugs.RateLimit, bucket: :oauth_token, limit: 60, window_ms: 60_000
  end

  pipeline :throttle_register do
    plug McpWeb.Plugs.RateLimit, bucket: :oauth_register, limit: 10, window_ms: 60_000
  end

  pipeline :throttle_oauth_provider do
    plug McpWeb.Plugs.RateLimit, bucket: :oauth_provider, limit: 60, window_ms: 60_000
  end

  # Liveness/readiness (unauthenticated).
  scope "/", McpWeb do
    get "/health", HealthController, :health
    get "/ready", HealthController, :ready
  end

  # No public landing page: the root serves nothing (404). This host exposes only
  # the machine surfaces — /mcp, the OAuth flow, /.well-known, food-photo intake,
  # and the health probes — so there is no human-facing page to fingerprint.
  scope "/", McpWeb do
    pipe_through [:browser, :throttle_authorize]

    get "/oauth/authorize", OAuth.AuthorizeController, :show
    post "/oauth/authorize", OAuth.AuthorizeController, :create
  end

  scope "/", McpWeb do
    pipe_through :api

    get "/.well-known/oauth-authorization-server", WellKnownController, :authorization_server
    get "/.well-known/oauth-authorization-server/mcp", WellKnownController, :authorization_server
    get "/.well-known/openid-configuration", WellKnownController, :authorization_server
    get "/.well-known/oauth-protected-resource", WellKnownController, :protected_resource
    get "/.well-known/oauth-protected-resource/mcp", WellKnownController, :protected_resource
  end

  scope "/", McpWeb do
    pipe_through [:api, :throttle_token]
    post "/oauth/token", OAuth.TokenController, :create
  end

  scope "/", McpWeb do
    pipe_through [:api, :throttle_register]
    post "/oauth/register", OAuth.RegisterController, :create
  end

  # Health data-source providers (Whoop / Withings): public OAuth handshake.
  # /start is gated by an owner-minted connect-key; /callback validates a single-
  # use CSRF state. 3-segment paths, so no overlap with /oauth/{authorize,token}.
  scope "/oauth", McpWeb.OAuth do
    pipe_through [:browser, :throttle_oauth_provider]

    # Outbound Finance-provider handshakes — static routes BEFORE the :provider
    # wildcard so they take precedence over the health data sources.
    get "/parqet/start", ParqetController, :start
    get "/parqet/callback", ParqetController, :callback
    get "/scalable/start", ScalableController, :start, log: false
    get "/scalable/callback", ScalableController, :legacy_callback, log: false
    post "/scalable/complete", ScalableController, :complete, log: false

    get "/:provider/start", ProviderController, :start
    get "/:provider/callback", ProviderController, :callback
  end

  scope "/", McpWeb do
    pipe_through :upload_image

    post "/food-photo", UploadImageController, :create_food_entry,
      metadata: %{
        http_intake: %{
          id: "food-photo",
          auth: "bearer intake token",
          access: "write-only",
          description: "Store a food photo, create or reuse its Food entry, and queue analysis."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through :upload_document

    post "/upload-document", UploadDocumentController, :create,
      metadata: %{
        http_intake: %{
          id: "upload-document",
          auth: "bearer intake token",
          access: "write-only",
          description: "Add a document to the encrypted Vault and start its ingestion pipeline."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through [:api, :location_ingest]

    post "/location", LocationController, :create,
      metadata: %{
        http_intake: %{
          id: "location",
          auth: "basic or bearer intake token",
          access: "write-only",
          description:
            "Store a provider-neutral location observation for Environment and Timeline."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through [:api, :apple_health_ingest]

    post "/health/apple/batches", AppleHealthController, :create,
      log: false,
      metadata: %{
        http_intake: %{
          id: "apple-health-batches",
          auth: "Apple Health bearer token",
          access: "write-only",
          description:
            "Accept a bounded, versioned Apple Health batch and queue normalized projection. Requires the X-Apple-Health-Installation-ID header as transport lineage, not as a credential."
        }
      }

    put "/health/apple/series/chunks", AppleHealthController, :put_series_chunk,
      log: false,
      metadata: %{
        http_intake: %{
          id: "apple-health-series-chunks",
          auth: "Apple Health bearer token",
          access: "write-only",
          description:
            "Stage resumable quantity-series evidence before its parent Health batch is accepted. Requires the X-Apple-Health-Installation-ID header as transport lineage, not as a credential."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through [:api, :apple_health_scan_status]

    post "/health/apple/scan-status", AppleHealthController, :put_scan_status,
      log: false,
      metadata: %{
        http_intake: %{
          id: "apple-health-scan-status",
          auth: "Apple Health bearer token",
          access: "write-only",
          description:
            "Record the companion's bounded, explicitly unverified scan-progress claim without health values. Requires the X-Apple-Health-Installation-ID header as transport lineage, not as a credential."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through [:api, :beeper_chat_ingest]

    post "/crm/chat-activity/batches", BeeperChatActivityController, :create,
      log: false,
      metadata: %{
        http_intake: %{
          id: "beeper-chat-activity",
          auth: "Beeper bridge bearer token",
          access: "write-only",
          description:
            "Accept closed-schema direct-chat daily metadata only. Has no message-content field and requires X-Beeper-Installation-ID as transport lineage, not as a credential."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through [:api, :beeper_chat_preflight]

    post "/crm/chat-activity/preflight", BeeperChatActivityController, :preflight,
      log: false,
      metadata: %{
        http_intake: %{
          id: "beeper-chat-preflight",
          auth: "Beeper bridge bearer token",
          access: "non-mutating",
          description:
            "Return the bridge schema, stable timezone, limits, and expected account-lane sequence without creating a source lane or receipt. Requires X-Beeper-Installation-ID as transport lineage, not as a credential."
        }
      }
  end

  scope "/", McpWeb do
    pipe_through [:api, :beeper_chat_writer_lease]

    post "/crm/chat-activity/writer-lease", BeeperChatActivityController, :writer_lease,
      log: false,
      metadata: %{
        http_intake: %{
          id: "beeper-chat-writer-lease",
          auth: "Beeper bridge bearer token",
          access: "coordinating write",
          description:
            "Acquire, renew, or release the destination-wide fenced writer lease. Requires X-Beeper-Installation-ID and never returns a raw installation or writer grant."
        }
      }
  end

  scope "/" do
    pipe_through :mcp

    # `request_timeout` bounds the plug's `GenServer.call` into the anubis
    # session. On expiry the plug answers HTTP 400 + JSON-RPC -32603 "Server
    # unavailable" while the tool keeps running to completion — so a client
    # reads a *successful* write as a failure and retries into a duplicate.
    # anubis defaults to 30s, which several tools legitimately exceed
    # (kagi.*, health.*_force_sync, food.lookup_food,
    # insights.discover_patterns). Raising the ceiling is a backstop, not a
    # licence: a tool that can outlive a request must return a receipt and
    # finish in a worker instead (see `Mcp.Food.log_food/1`).
    forward "/mcp", Anubis.Server.Transport.StreamableHTTP.Plug,
      server: Mcp.Server,
      request_timeout: :timer.seconds(90)
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:mcp_web, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: McpWeb.Telemetry
    end
  end

  @doc "Returns the Console projection of routes designated as HTTP intake endpoints."
  def http_intakes do
    routes = Phoenix.Router.routes(__MODULE__)
    ensure_http_intake_metadata!(routes)

    intakes =
      for %{
            verb: verb,
            path: path,
            metadata: %{http_intake: metadata}
          } <- routes do
        http_intake!(verb, path, metadata)
      end

    ensure_unique_http_intakes!(intakes)
  end

  defp http_intake!(verb, path, metadata) do
    %{
      id: Map.fetch!(metadata, :id),
      method: verb |> Atom.to_string() |> String.upcase(),
      path: path,
      auth: Map.fetch!(metadata, :auth),
      access: Map.fetch!(metadata, :access),
      description: Map.fetch!(metadata, :description)
    }
  end

  defp ensure_unique_http_intakes!(intakes) do
    ids = Enum.map(intakes, & &1.id)
    routes = Enum.map(intakes, &{&1.method, &1.path})

    if length(ids) != MapSet.size(MapSet.new(ids)) or
         length(routes) != MapSet.size(MapSet.new(routes)) do
      raise "HTTP intake route ids and method/path pairs must be unique"
    end

    intakes
  end

  defp ensure_http_intake_metadata!(routes) do
    pipeline_routes =
      routes
      |> Enum.filter(&http_intake_route?/1)
      |> MapSet.new(&route_key/1)

    catalog_routes =
      routes
      |> Enum.filter(&match?(%{metadata: %{http_intake: _}}, &1))
      |> MapSet.new(&route_key/1)

    if pipeline_routes != catalog_routes do
      raise "routes using HTTP intake pipelines must declare exactly one http_intake catalog entry"
    end
  end

  defp http_intake_route?(%{verb: :*}), do: false

  defp http_intake_route?(%{verb: verb, path: path}) do
    method = verb |> Atom.to_string() |> String.upcase()

    case Phoenix.Router.route_info(__MODULE__, method, path, "") do
      %{pipe_through: pipelines} ->
        Enum.any?(@http_intake_pipelines, &(&1 in pipelines))

      _other ->
        false
    end
  end

  defp route_key(%{verb: verb, path: path}), do: {verb, path}
end
