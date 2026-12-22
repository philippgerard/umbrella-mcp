import Config

config :anubis_mcp,
       :request_state_secret,
       :crypto.mac(
         :hmac,
         :sha256,
         String.duplicate("test-only-", 5),
         "mcp.approval.continuation.v1"
       )

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :mcp, Mcp.Repos.Auth,
  database: Path.expand("../mcp_auth_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Oban,
  database: Path.expand("../mcp_oban_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Logbook,
  database: Path.expand("../mcp_logbook_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Zettel,
  database: Path.expand("../mcp_zettel_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Health,
  database: Path.expand("../mcp_health_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Music,
  database: Path.expand("../mcp_music_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Mood,
  database: Path.expand("../mcp_mood_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Persona,
  database: Path.expand("../mcp_persona_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Insights,
  database: Path.expand("../mcp_insights_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Environment,
  database: Path.expand("../mcp_environment_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Todos,
  database: Path.expand("../mcp_todos_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Parqet,
  database: Path.expand("../mcp_parqet_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Scalable,
  database: Path.expand("../mcp_scalable_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Cron,
  database: Path.expand("../mcp_cron_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Approvals,
  database: Path.expand("../mcp_approvals_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Llm,
  database: Path.expand("../mcp_llm_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Food,
  database: Path.expand("../mcp_foodlog_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Email,
  database: Path.expand("../mcp_email_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Bank,
  database: Path.expand("../mcp_bank_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Crm,
  database: Path.expand("../mcp_crm_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Documents,
  database: Path.expand("../mcp_documents_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Triggers,
  database: Path.expand("../mcp_triggers_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# Document-store directory for tests; store-touching tests may override with a
# per-test tmp dir (put_env + on_exit) when they need isolation.
config :mcp, :document_store_path, Path.expand("../tmp/documents_test_store", __DIR__)

# Trigger emits are a no-op in tests by default so context tests that write
# through emitting chokepoints (health upserts, food logs, approvals, zettel,
# vault) don't each need Triggers-repo sandbox ownership. The trigger/emit
# test files re-enable with put_env(:mcp, :trigger_emits, :enabled) + on_exit.
config :mcp, :trigger_emits, :disabled

config :mcp, Mcp.Repos.Audit,
  database: Path.expand("../mcp_audit_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.SyncDiagnostics,
  database: Path.expand("../mcp_sync_diagnostics_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

config :mcp, Mcp.Repos.Secrets,
  database: Path.expand("../mcp_secrets_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# Email send (Email context) — fixed test config so the send safety logic is
# exercisable with no network. The SMTP sender is stubbed per-test via the
# :email_smtp_sender app env; these make `configured?/0` true.
config :mcp,
  email_from: "owner@example.com",
  email_allowed_recipients: ["owner@example.com", "@trusted.example"],
  email_smtp_relay: "smtp.example.test",
  email_smtp_username: "owner@example.com",
  email_smtp_password: "test-app-password",
  email_smtp_port: 465,
  email_daily_send_cap: 20

# Fixed Console origin for the WebAuthn challenge/origin checks in approval tests.
config :mcp, :console_origin, "https://console.test"
# Disable the human-impossible-speed gate by default in tests (a dedicated test
# re-enables it to assert the speed block).
config :mcp, :approvals_min_human_seconds, 0

# A no-network command action so cron fire/run_now is testable end-to-end.
config :mcp,
       :cron_actions_json,
       ~s([{"name":"echo","type":"command","command":["/bin/echo","{{payload}}"],"description":"echo the payload"}])

# Don't run Oban queues/plugins during tests.
config :mcp, Oban, testing: :manual

# Oban.Met backs the Console's jobs dashboard and auto-starts only for testing
# mode :disabled (i.e. production) by default, so the page cannot render in the
# suite without this. Opting :manual in is what lets the dashboard route be
# tested for real instead of assumed to work.
config :oban_met, auto_testing_modes: [:disabled, :manual]

# Music sync tests inject Last.fm transport and never wait between backfill pages.
config :mcp, :lastfm_adapter_enabled, false
config :mcp, :lastfm_request_delay_ms, 0

# Public URL / OAuth issuer for tests.
config :mcp, :public_url, "http://localhost:4002"

# Intentional DST fixture for tests whose expected local dates predate the
# privacy-neutral Etc/UTC fresh-install default.
config :mcp, :local_tz, "Europe/Berlin"

# Bypass the auth-endpoint rate-limit PLUG in tests: the whole suite runs inside
# one fixed-minute window and shares the loopback IP, so accumulated hits would
# otherwise trip the per-IP caps. The Mcp.Security.RateLimiter module itself is
# still exercised directly by its own unit test.
config :mcp, :rate_limit_enabled, false

# Don't actually sleep the global owner-password tarpit in tests (the suite shares
# one bucket/window, so cumulative failures would otherwise add real delay). The
# delay LOGIC is unit-tested directly via RateLimiter.global_delay_ms/1.
config :mcp, :rate_limiter_tarpit, false

# A low image pixel cap so the decompression-bomb guard is exercisable with a
# modest test image (prod default is 40MP). Every image the suite feeds to
# Mcp.Food.Image.normalize/2 is <= 120x120, comfortably under this.
config :mcp, :image_max_pixels, 5_000_000

# Disable the contacts read cache (TTL 0 = always miss) so the seam-stubbed
# contacts tests stay hermetic and deterministic — every read dials the stub.
# Cache-specific tests opt in by putting a positive TTL (with on_exit cleanup).
config :mcp, :contacts_cache_ttl_ms, 0

# Disable the food day summary's cross-context health read (the workout
# eat-back) so the hermetic food tests keep their exact response shapes.
# Eat-back tests opt in by putting a 1-arity fun seam (with on_exit cleanup).
config :mcp, :food_activity_source, :disabled

# Disable the sleep projector's cross-context environment read (the capture
# timezone it falls back to when no sample carried one) so composing a session
# never needs the environment repo checked out. Dating tests opt in by putting a
# 1-arity fun seam (with on_exit cleanup).
config :mcp, :health_capture_timezone_source, :disabled

# Pin the mirror-authority policy OFF for the suite, independent of what this
# installation configures in config.exs. The resolver's documented baseline is
# that a declared mirror pair reports a conflict and chooses nothing; the tests
# that assert the policy's effect opt in explicitly (prefer_direct_origin as a
# request flag, or put_env with on_exit cleanup). Without this pin, enabling the
# policy for the installation would silently rewrite what those tests measure.
config :mcp, :health_prefer_direct_origin, false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :mcp_web, McpWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: String.duplicate("test-only-not-for-production-", 3),
  server: false

config :mcp_web, McpWeb.ConsoleEndpoint,
  http: [ip: {127, 0, 0, 1}, port: 4003],
  secret_key_base: String.duplicate("test-only-not-for-production-", 3),
  server: false

# The documents list coalesces its PubSub-driven reloads. Zero makes the reload
# land in the mailbox before the next render/1, so tests need no sleep.
config :mcp_web, documents_reload_debounce_ms: 0

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
