# This file is responsible for configuring your umbrella
# and **all applications** and their dependencies with the
# help of the Config module.
#
# Note that all applications in your umbrella share the
# same configuration and dependencies, which is why they
# all use the same configuration file. If you want different
# configurations or dependencies per app, it is best to
# move said applications out of the umbrella.
import Config

# Configure Mix tasks and generators — one SQLite file per context (multi-repo).
mcp_repos = [
  Mcp.Repos.Auth,
  Mcp.Repos.Oban,
  Mcp.Repos.Logbook,
  Mcp.Repos.Zettel,
  Mcp.Repos.Health,
  Mcp.Repos.Music,
  Mcp.Repos.Mood,
  Mcp.Repos.Persona,
  Mcp.Repos.Insights,
  Mcp.Repos.Environment,
  Mcp.Repos.Todos,
  Mcp.Repos.Parqet,
  Mcp.Repos.Scalable,
  Mcp.Repos.Cron,
  Mcp.Repos.Approvals,
  Mcp.Repos.Llm,
  Mcp.Repos.Food,
  Mcp.Repos.Email,
  Mcp.Repos.Bank,
  Mcp.Repos.Crm,
  Mcp.Repos.Documents,
  Mcp.Repos.Triggers,
  Mcp.Repos.Audit,
  Mcp.Repos.SyncDiagnostics,
  Mcp.Repos.Secrets
]

config :mcp, ecto_repos: mcp_repos

# These options merge across envs; env files add db path/pool/journal_mode.
# One shared prefix lets the dashboard subscribe once and distinguish repos by
# the standard Ecto `metadata.repo` tag.
for repo <- mcp_repos do
  config :mcp, repo, busy_timeout: 5_000, telemetry_prefix: [:mcp, :repo]
end

config :mcp, Mcp.Repos.Auth, priv: "priv/repos/auth"
config :mcp, Mcp.Repos.Oban, priv: "priv/repos/oban"
config :mcp, Mcp.Repos.Logbook, priv: "priv/repos/logbook"
config :mcp, Mcp.Repos.Zettel, priv: "priv/repos/zettel"
# health/foodlog/bank adopt a LIVE TS SQLite file that already carries a TS-owned
# `schema_migrations` ledger (different shape than Ecto's). Point Ecto at its own
# ledger table so its migrator never reads the legacy one (which crashed boot with
# `no such column: version`). Idempotent: migrations are CREATE TABLE IF NOT EXISTS.
config :mcp, Mcp.Repos.Health,
  priv: "priv/repos/health",
  migration_source: "ecto_schema_migrations",
  log: false

config :mcp, Mcp.Repos.Music, priv: "priv/repos/music"
config :mcp, Mcp.Repos.Mood, priv: "priv/repos/mood"
config :mcp, Mcp.Repos.Persona, priv: "priv/repos/persona"
config :mcp, Mcp.Repos.Insights, priv: "priv/repos/insights"

config :mcp, Mcp.Repos.Environment, priv: "priv/repos/environment"

config :mcp, Mcp.Repos.Todos, priv: "priv/repos/todos"

config :mcp, Mcp.Repos.Parqet, priv: "priv/repos/parqet"
config :mcp, Mcp.Repos.Scalable, priv: "priv/repos/scalable"
config :mcp, Mcp.Repos.Cron, priv: "priv/repos/cron"
config :mcp, Mcp.Repos.Approvals, priv: "priv/repos/approvals"
config :mcp, Mcp.Repos.Llm, priv: "priv/repos/llm"

config :mcp, Mcp.Repos.Food,
  priv: "priv/repos/foodlog",
  migration_source: "ecto_schema_migrations"

config :mcp, Mcp.Repos.Email, priv: "priv/repos/email"

config :mcp, Mcp.Repos.Bank,
  priv: "priv/repos/bank",
  migration_source: "ecto_schema_migrations"

config :mcp, Mcp.Repos.Crm, priv: "priv/repos/crm"
config :mcp, Mcp.Repos.Documents, priv: "priv/repos/documents"
config :mcp, Mcp.Repos.Triggers, priv: "priv/repos/triggers"
config :mcp, Mcp.Repos.Audit, priv: "priv/repos/audit"

config :mcp, Mcp.Repos.SyncDiagnostics, priv: "priv/repos/sync_diagnostics"

config :mcp, Mcp.Repos.Secrets, priv: "priv/repos/secrets"

# Public DCR rows are individually bounded and tokenless registrations share a
# serialized global capacity so unauthenticated clients cannot grow oauth.db
# without limit. Tests may override this application setting at the boundary.
config :mcp, :oauth_dcr_max_pending_clients, 1_024

# Public passkey-login page loads share a separate bounded challenge capacity.
# Inspector and approval challenges do not consume these slots.
config :mcp, :console_login_challenge_capacity, 4_096

# Secrets-store master key. Dev/test default (NOT a production secret); prod
# overrides in runtime.exs from SECRETS_KEY or a SECRET_KEY_BASE-derived key.
config :mcp, Mcp.Vault, key: :crypto.hash(:sha256, "mcp-dev-secrets-key")

# Documents-vault file cipher key (AES-256-GCM at rest). Dev/test default (NOT
# a production secret); prod overrides in runtime.exs from DOCUMENTS_CIPHER_KEY
# or a domain-separated SECRET_KEY_BASE-derived key.
config :mcp, :documents_cipher_key, :crypto.hash(:sha256, "mcp-dev-documents-key")

# LLM gateway (§11) — provider-agnostic route table. {context, task} =>
# {provider, model}, most-specific-wins, falling back to default_provider +
# OPENROUTER_MODEL (runtime) or the built-in fallback. Internal-only; no MCP tool.
config :mcp, Mcp.Llm,
  default_provider: :openrouter,
  # Allow-list of selectable models (OpenRouter slugs). The Console per-MCP model
  # picker offers exactly these, and the resolver rejects anything outside it
  # (no free-string model steering). Curate freely — adding a model here makes it
  # selectable; removing one disables it (a stale override silently falls back).
  models: [
    "google/gemini-3.5-flash",
    "google/gemini-3.5-pro",
    "anthropic/claude-sonnet-4.6",
    "anthropic/claude-opus-4.8",
    "openai/gpt-5.1",
    "openai/gpt-5.1-mini"
  ],
  # Every LLM-using context needs a route entry here even if it just names the
  # default model: the Console model picker lists route contexts UNION ledger
  # contexts, so without an entry a context is invisible (and un-pickable) until
  # its first ledgered call. Note a route model outranks the OPENROUTER_MODEL
  # global default for that context.
  routes: %{
    {"foodlog", "identify"} => {:openrouter, "google/gemini-3.5-flash"},
    "foodlog" => {:openrouter, "google/gemini-3.5-flash"},
    # health: regimen and symptom normalization
    {"health", "symptom_normalize"} => {:openrouter, "google/gemini-3.5-flash"},
    "health" => {:openrouter, "google/gemini-3.5-flash"},
    # mood: short-label normalization
    {"mood", "label_normalize"} => {:openrouter, "google/gemini-3.5-flash"},
    "mood" => {:openrouter, "google/gemini-3.5-flash"},
    # environment: last-mile calendar location normalization. Deterministic
    # parsing/geocoding runs first; the model only proposes a city + country.
    {"environment", "location_normalize"} => {:openrouter, "google/gemini-3.5-flash"},
    "environment" => {:openrouter, "google/gemini-3.5-flash"},
    # vault: document classification over OCR'd text. Pinned to Mistral
    # FIRST-PARTY (same key as the OCR call) by owner decision — vault content
    # never transits OpenRouter. Console model overrides don't apply here
    # (they are OpenRouter-allow-list slugs; see Mcp.Llm.resolve_route/3).
    "vault" => {:mistral, "mistral-small-latest"}
  }

# Local timezone for local-day computation. UTC is the privacy-neutral fresh
# install default; deployments should opt into their actual zone via LOCAL_TZ.
config :mcp, :local_tz, "Etc/UTC"
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# Declared mirror pairs defer to the provider that syncs directly.
#
# A provider whose app also writes into HealthKit delivers the same measurement
# twice. Left off, a metric mirrored on every measurement day never resolves at
# all: each day holds two candidates and the resolver correctly refuses to pick,
# so the metric reads as an unbroken run of conflicts rather than as values. The
# mirrored copy is also the weaker record — float32-truncated, no device_ref, and
# completeness=unknown against the direct record's complete.
#
# This stays narrow by construction. It applies only to pairs declared in
# Mcp.Health.AppleHealth.OriginMap, only within one metric, and only when both
# sides are present on the same day. It is not a ranking between unrelated
# providers, it never suppresses Apple's own producer, and the deferred copy is
# still returned under suppressed_candidates rather than dropped. A real
# disagreement between two of one provider's own devices is not a mirror and
# stays a multiple_candidates conflict.
#
# Verify against an installation's own data with health.get_metric_series before
# and after, rather than trusting this comment.
config :mcp, :health_prefer_direct_origin, true

# Date a sleep session from the declared home place when nothing better exists:
# no contributing sample carried a capture timezone AND the hourly location
# timeline does not reach that instant. This is the weakest of the three dating
# bases and the only one that is a guess rather than a derivation — it is wrong
# exactly for a night spent in another zone, which over a long history means
# travel. It is on because years of undated sleep are invisible to every
# day-based read, and the guess is recorded as `dating_state=assumed_home_zone`
# rather than disguised as evidence.
#
# Reversing it costs nothing irreversible. Readers can exclude the basis with
# the `dating_state` filter on health.get_sleep_sessions immediately; setting
# this to false and rebuilding returns those sessions to `timezone_unknown`; and
# the underlying evidence in `health_source_objects` is never modified either
# way, so no later decision is foreclosed.
config :mcp, :health_assume_home_timezone, true

# How far back the location backfill walks the hourly timeline over calendar
# evidence. Unset means it never runs: reading years of calendar history is not a
# reasonable thing to start doing without being asked.
#
# It matters because every consumer that asks where the owner was falls back to
# the home place when the timeline does not reach an instant, and that answer is
# wrong exactly for travel. Accommodation bookings, flights, and events with a
# physical address are already understood by the reconciliation; this points it
# at older windows so those answers come from evidence instead.
#
# Only derived rows (calendar, carry_forward, home) are ever replaced. A manual
# pin and a recorded GPS observation are untouched in any window.
config :mcp, :environment_location_backfill_floor, nil

# Last.fm is a public, read-only source. Each installation must explicitly set
# its username and API key; the worker self-gates until both values are present.
config :mcp,
  lastfm_adapter_enabled: true,
  lastfm_sync_overlap_hours: 168,
  lastfm_sync_max_pages: 25,
  lastfm_backfill_pages_per_job: 5,
  lastfm_request_delay_ms: 5_000,
  lastfm_page_limit: 200,
  lastfm_user_agent: "mcp-umbrella/0.2.0"

config :mcp_web,
  ecto_repos: mcp_repos,
  generators: [context_app: :mcp]

# Single-user owner credentials (dev/test default; prod overrides from env).
config :mcp, :owner, username: "owner", password: "devpassword"

# Public base URL = the OAuth issuer (must equal the URL connectors hit).
# Dev default; test overrides in test.exs, prod from PHX_HOST in runtime.exs.
config :mcp, :public_url, "http://localhost:4000"
config :mcp, :trust_x_forwarded_for, false

# Stored location and environmental history. Independent scheduled workers update
# the calendar forecast and fetch Open-Meteo data from the resulting local
# timeline, so either remote source can fail without poisoning the other's status.
# Calendar names only BOOST travel evidence — route / transport / stay events work
# in any calendar. Fresh installs do not infer a home or inspect calendars until
# the operator explicitly configures and enables the integration.
config :mcp,
  environment_sync_enabled: false,
  environment_home_location: nil,
  environment_travel_calendars: [],
  environment_reconcile_days_back: 7,
  environment_reconcile_days_forward: 4

config :mcp, Mcp.Environment.LocationAdapters,
  adapters: [Mcp.Environment.LocationAdapters.OwnTracks]

config :mcp, Mcp.Ref, targets: [Mcp.Ref.VaultDocument, Mcp.Ref.TodoItem]

# Oban on SQLite (Lite engine), its own DB (oban.db). The Cron plugin runs the
# scheduler tick every minute (replaces the earlier server's polling loop).
config :mcp, Oban,
  engine: Oban.Engines.Lite,
  repo: Mcp.Repos.Oban,
  # Dedicated paid-provider queues keep long OCR/vision calls from starving
  # minutely cron/trigger work on :default. Food carries every logged meal now
  # that text analysis is asynchronous too, so a serial queue would turn a fast
  # receipt into a long completion latency behind one slow multi-item meal.
  # Kept small: per-item fan-out inside a single analysis already dominates
  # upstream provider load, which is what the serial setting guarded against.
  queues: [
    default: 10,
    health_projection: 1,
    documents: 2,
    music: 1,
    food: 3,
    terminology: 1,
    todos: 1
  ],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 86_400},
    # Rescue jobs orphaned in `executing` by a node stop. Without this they stay
    # executing forever, which is not merely cosmetic: a serial queue keeps its
    # only slot occupied, and any worker whose uniqueness covers `executing`
    # then rejects every later insert as a duplicate. A restart mid-run can
    # therefore wedge a recurring job permanently while the scheduler keeps
    # running everything else, which is exactly how the derived-sleep backfill
    # stalled.
    #
    # The window is a correctness boundary, not a responsiveness knob. Lifeline
    # cannot distinguish a dead node from a slow job, so anything still running
    # past it is made available again and may execute a SECOND time. It must
    # therefore exceed every legitimate worker runtime. The longest bounded work
    # here is a Cron command/agent action, whose built-in budget is 300s and
    # whose operator-configurable `timeoutMs` is clamped to
    # `Mcp.Cron.Actions.max_action_timeout/0` (600s) precisely so this bound
    # stays finite. Oban's own default of 60 minutes keeps a 6x margin over that
    # ceiling and is deliberately kept rather than shortened: a wedged queue
    # recovering within the hour is the fix, and shaving that hour would risk
    # running an external command or webhook twice to save a wait.
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(60)},
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", Mcp.Cron.Tick},
       # Condition-trigger poll sweep (enqueues one EvalJob per due rule).
       {"* * * * *", Mcp.Triggers.Tick},
       {"* * * * *", Mcp.Approvals.ExpirySweeper},
       # Recover pending observation work if the separate Oban database missed a notification.
       {"*/5 * * * *", Mcp.Observation.EnrichmentWorker, queue: :default},
       # OAuth retention: prune expired codes, dead tokens, orphaned DCR clients.
       {"17 * * * *", Mcp.Auth.DcrSweeper},
       # Daily tamper check over both hash-chained audit logs.
       {"7 3 * * *", Mcp.Approvals.ChainVerifier},
       # Physically enforce the 30-day sync-diagnostics retention window.
       {"23 3 * * *", Mcp.SyncFailures.PruneWorker},
       # Remove only expired, incomplete Apple quantity-series staging.
       {"41 3 * * *", Mcp.Health.AppleHealth.QuantitySeriesPruneWorker},
       # Drains the derived-sleep backfill in bounded steps. Once the cursor has
       # caught up this costs one indexed lookup and exits.
       {"*/20 * * * *", Mcp.Health.AppleHealth.SleepBackfillWorker},
       # Health provider syncs — each self-gates on enabled + connected. WHOOP
       # stays off the shared quarter-hour boundaries because its rotating-token
       # endpoint has repeatedly returned gateway failures at the top of the hour.
       {"8,23,38,53 * * * *", Mcp.Health.Whoop.SyncWorker},
       {"0 * * * *", Mcp.Health.Withings.SyncWorker},
       # Last.fm scrobbles — hourly incremental sync also starts/resumes full backfill.
       {"0 * * * *", Mcp.Music.SyncWorker},
       # Calendar-derived location forecast runs first; Weather then consumes the
       # stored timeline. They share a lock but keep independent status/failures.
       {"10 */6 * * *", Mcp.Environment.LocationSyncWorker},
       {"20 */6 * * *", Mcp.Environment.SyncWorker},
       # Fills the timeline over calendar evidence, oldest-first from the
       # configured floor, a few chunks at a time. A no-op unless
       # :environment_location_backfill_floor is set, and it settles once the
       # cursor reaches the window the scheduled forecast owns.
       {"40 */6 * * *", Mcp.Environment.LocationBackfillWorker},
       # Cross-context pattern candidates: refresh after the source sync windows.
       {"35 4 * * 0", Mcp.Insights.DiscoveryWorker},
       # Parqet Connect — keep the OAuth token warm + push due rent. Self-gating.
       {"0 */6 * * *", Mcp.Parqet.KeepaliveWorker},
       {"30 */12 * * *", Mcp.Parqet.RentSyncWorker},
       # Food photos: GC orphaned uploads (hourly, no S3) + archive old photos to
       # S3 (every 6h; self-gates off unless S3 is configured).
       {"15 * * * *", Mcp.Food.ImageGc},
       {"45 */6 * * *", Mcp.Food.Archiver},
       # Email → vault attachment sweep. Self-gates on IMAP + the ingest folder.
       {"*/10 * * * *", Mcp.Email.VaultIngestWorker}
     ]}
  ]

# S3-compatible object storage for the food-photo archiver. ExAws over the
# umbrella's Finch pool (no hackney); endpoint/region/bucket + credentials come
# from the S3_* env in runtime.exs (an existing bucket can be reused).
config :ex_aws,
  http_client: Mcp.Food.S3Finch,
  json_codec: Jason

# Configures the endpoint
config :mcp_web, McpWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: McpWeb.ErrorHTML, json: McpWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Mcp.PubSub,
  live_view: [signing_salt: "pfhdtTp7"]

# The Console — a SEPARATE endpoint (own cookie/CSP/port). Bound loopback so it
# is fail-closed off-box; a Tailscale sidecar publishes it onto the tailnet.
config :mcp_web, McpWeb.ConsoleEndpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: McpWeb.ErrorHTML, json: McpWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Mcp.PubSub,
  live_view: [signing_salt: "console-pfhdtTp7"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.28.2",
  mcp_web: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../apps/mcp_web/assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  mcp_web: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("../apps/mcp_web", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"
