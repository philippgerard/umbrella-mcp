import Config

# config/runtime.exs is executed for all environments, including during releases.
# It runs after compilation and before the system starts.

if System.get_env("PHX_SERVER") do
  config :mcp_web, McpWeb.Endpoint, server: true
  config :mcp_web, McpWeb.ConsoleEndpoint, server: true
end

config :mcp_web, McpWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :prod do
  # One directory holds all per-context SQLite files (on a mounted volume).
  data_dir =
    System.get_env("DATA_DIR") ||
      raise """
      environment variable DATA_DIR is missing.
      It is the directory holding the per-context SQLite files, e.g. /data
      """

  pool_size = String.to_integer(System.get_env("POOL_SIZE") || "5")

  config :mcp, Mcp.Repos.Auth,
    database: Path.join(data_dir, "oauth.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Oban,
    database: Path.join(data_dir, "oban.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Logbook,
    database: Path.join(data_dir, "logbook.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Zettel,
    database: Path.join(data_dir, "zettel.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Health,
    database: Path.join(data_dir, "health.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Music,
    database: Path.join(data_dir, "music.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Mood,
    database: Path.join(data_dir, "mood.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Persona,
    database: Path.join(data_dir, "persona.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Insights,
    database: Path.join(data_dir, "insights.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Environment,
    database: Path.join(data_dir, "environment.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Todos,
    database: Path.join(data_dir, "todos.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Parqet,
    database: Path.join(data_dir, "parqet.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Scalable,
    database: Path.join(data_dir, "scalable.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Cron,
    database: Path.join(data_dir, "cron.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Approvals,
    database: Path.join(data_dir, "approvals.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Llm,
    database: Path.join(data_dir, "llm.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Food,
    database: Path.join(data_dir, "foodlog.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Email,
    database: Path.join(data_dir, "email.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Bank,
    database: Path.join(data_dir, "bank.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Crm,
    database: Path.join(data_dir, "crm.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Documents,
    database: Path.join(data_dir, "documents.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Triggers,
    database: Path.join(data_dir, "triggers.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Audit,
    database: Path.join(data_dir, "audit.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.SyncDiagnostics,
    database: Path.join(data_dir, "sync_diagnostics.db"),
    pool_size: pool_size,
    journal_mode: :wal

  config :mcp, Mcp.Repos.Secrets,
    database: Path.join(data_dir, "secrets.db"),
    pool_size: pool_size,
    journal_mode: :wal

  # Food photo store (archival JPEGs) lives on the data volume alongside the DBs.
  config :mcp, :image_store_path, Path.join(data_dir, "images")

  # Documents-vault original files — a DEDICATED volume mounted at
  # <DATA_DIR>/documents (compose: umbrella-documents), every file encrypted at
  # rest (AES-256-GCM, Mcp.Documents.Store).
  config :mcp, :document_store_path, Path.join(data_dir, "documents")
end

if config_env() in [:dev, :prod] do
  # Optional integer env reads MUST treat "" as absent. Docker Compose passes an
  # unset `${VAR:-}` to the container as an empty string (not nil), and "" is
  # truthy in Elixir — so `if x = System.get_env(name)` would call
  # `String.to_integer("")` and crash the release at boot. Use this everywhere.
  read_int = fn name ->
    case System.get_env(name) do
      v when is_binary(v) and v != "" -> String.to_integer(v)
      _ -> nil
    end
  end

  # Shared bearer token for POST /upload-document (out-of-band document upload,
  # multipart up to 50 MB). Unset = the endpoint is disabled (503).
  config :mcp, :doc_upload_token, System.get_env("DOC_UPLOAD_TOKEN")

  # Mistral API key — the vault's OCR (/v1/ocr) AND its classification pass
  # (first-party chat, single-vendor by owner decision). Also settable live via
  # Console -> Settings (the secrets store overrides env). Unset = the pipeline
  # fails closed at the OCR stage with a clear error.
  config :mcp, :mistral_api_key, System.get_env("MISTRAL_API_KEY")

  # Shared bearer token for direct out-of-band food-photo intake from an
  # external automation. /food-photo creates/reuses a Food entry and queues
  # analysis. Unset = the endpoint is disabled (503).
  config :mcp, :image_upload_token, System.get_env("IMAGE_UPLOAD_TOKEN")

  # Public location ingest accepts this value as the Basic-auth password or as
  # a Bearer token. Unset disables the endpoint with 503; the encrypted Settings
  # override may enable it live.
  config :mcp, :location_ingest_token, System.get_env("LOCATION_INGEST_TOKEN")

  # Write-only bearer for versioned Apple Health companion batches. The route
  # persists an accepted Health receipt and queues projection; unset disables
  # the endpoint with 503. The encrypted Settings override may enable it live.
  config :mcp, :apple_health_ingest_token, System.get_env("APPLE_HEALTH_INGEST_TOKEN")

  # Write-only bearer for the metadata-only Beeper bridge. Unset keeps the
  # intake route disabled; the encrypted Settings override may enable it live.
  config :mcp, :beeper_ingest_token, System.get_env("BEEPER_INGEST_TOKEN")

  # Food-photo S3 archiver — bucket + credentials (an existing bucket can be reused).
  # Unset S3_* = the archiver self-disables (Mcp.Food.Storage.configured? false);
  # the image GC still runs (it needs no S3).
  if s3_endpoint = System.get_env("S3_ENDPOINT") do
    uri = URI.parse(s3_endpoint)

    config :ex_aws, :s3,
      scheme: "#{uri.scheme}://",
      host: uri.host,
      port: uri.port,
      region: System.get_env("S3_REGION") || "us-east-1"

    config :mcp, :s3_bucket, System.get_env("S3_BUCKET")
  end

  config :ex_aws,
    access_key_id: System.get_env("S3_ACCESS_KEY_ID"),
    secret_access_key: System.get_env("S3_SECRET_ACCESS_KEY")

  if days = read_int.("ARCHIVE_AFTER_DAYS"),
    do: config(:mcp, :archive_after_days, days)

  # Operator-allowlisted cron actions (JSON array). Empty/unset = no actions
  # configured (jobs can still be created but reference no runnable action).
  config :mcp, :cron_actions_json, System.get_env("ACTIONS")

  # Optional external agent wake endpoint (base URL + bearer token;
  # the LETHE_* names are historical). Both set = the built-in cron "prompt"
  # action becomes available (scheduled natural-language tasks).
  # Also settable live via Console → Settings (the secrets store overrides env).
  config :mcp, :lethe_api_url, System.get_env("LETHE_API_URL")
  config :mcp, :lethe_api_token, System.get_env("LETHE_API_TOKEN")

  # Kagi API key (kagi.search / kagi.extract). Unset = those tools return a
  # clear "KAGI_API_KEY is not set" error instead of calling out.
  config :mcp, :kagi_api_key, System.get_env("KAGI_API_KEY")

  # Food external food databases. USDA FoodData Central key (the foodlog
  # lookup tools fail closed without it); Open Food Facts wants a descriptive
  # User-Agent; OFF_LANG biases search to a locale (e.g. "de").
  config :mcp, :usda_api_key, System.get_env("USDA_API_KEY")
  config :mcp, :off_user_agent, System.get_env("OFF_USER_AGENT")
  config :mcp, :off_lang, System.get_env("OFF_LANG")

  # Alpaca (native REST). Unset = the alpaca.* tools return a clear "not set"
  # error. ALPACA_PAPER=false switches the trading API to live (market data is
  # shared); default is paper.
  config :mcp, :alpaca_api_key, System.get_env("ALPACA_API_KEY")
  config :mcp, :alpaca_secret_key, System.get_env("ALPACA_SECRET_KEY")
  config :mcp, :alpaca_paper, System.get_env("ALPACA_PAPER") != "false"

  # Real-time owner notification for auto-executed sensitive actions (delegated
  # policies). Point at an ntfy topic / Telegram webhook / etc.; unset ⇒ logs only.
  config :mcp, :notify_webhook_url, System.get_env("NOTIFY_WEBHOOK_URL")

  if capacity = read_int.("CONSOLE_LOGIN_CHALLENGE_CAPACITY"),
    do: config(:mcp, :console_login_challenge_capacity, capacity)

  # LLM gateway (§11) — OpenRouter (OpenAI-compatible). API key only; internal.
  # OPENROUTER_MODEL overrides the default route model; unset ⇒ the built-in.
  config :mcp, :openrouter_api_key, System.get_env("OPENROUTER_API_KEY")
  config :mcp, :openrouter_model, System.get_env("OPENROUTER_MODEL")

  if ms = read_int.("OPENROUTER_TIMEOUT_MS"),
    do: config(:mcp, :openrouter_timeout_ms, ms)

  # Ceiling for the food day summary's workout eat-back bonus (default 1200
  # kcal) — guards a duplicated import / wearable spike; a capped day is
  # flagged in the response rather than silently truncated.
  if n = read_int.("FOOD_EATBACK_CAP_KCAL"),
    do: config(:mcp, :food_eatback_cap_kcal, n)

  # Last.fm scrobble archive. Username + API key are also settable live from
  # Console Settings; the scheduled worker self-gates when either is absent.
  config :mcp, :lastfm_api_key, System.get_env("LASTFM_API_KEY")

  case System.get_env("LASTFM_USERNAME") do
    username when is_binary(username) and username != "" ->
      config :mcp, :lastfm_username, username

    _ ->
      :ok
  end

  config :mcp,
         :lastfm_adapter_enabled,
         System.get_env("LASTFM_ADAPTER_ENABLED") != "false"

  if hours = read_int.("LASTFM_SYNC_OVERLAP_HOURS"),
    do: config(:mcp, :lastfm_sync_overlap_hours, hours)

  if pages = read_int.("LASTFM_SYNC_MAX_PAGES"),
    do: config(:mcp, :lastfm_sync_max_pages, pages)

  if pages = read_int.("LASTFM_BACKFILL_PAGES_PER_JOB"),
    do: config(:mcp, :lastfm_backfill_pages_per_job, pages)

  if ms = read_int.("LASTFM_REQUEST_DELAY_MS"),
    do: config(:mcp, :lastfm_request_delay_ms, ms)

  # Whoop / Withings health-data sync adapters (Mcp.Health.Providers + OAuth flow).
  # Flat app-keys so client_id/client_secret are also settable from Console Settings
  # (the Secrets store overrides these live). Unset client id/secret ⇒ connect +
  # tools fail closed. *_ADAPTER_ENABLED gates the scheduled Oban sync (manual
  # force-sync + connect still work when configured). Redirect URI is derived from
  # PUBLIC_URL: <public_url>/oauth/<p>/callback.
  config :mcp, :whoop_client_id, System.get_env("WHOOP_CLIENT_ID")
  config :mcp, :whoop_client_secret, System.get_env("WHOOP_CLIENT_SECRET")
  config :mcp, :whoop_adapter_enabled, System.get_env("WHOOP_ADAPTER_ENABLED") == "true"
  config :mcp, :whoop_lookback_days, read_int.("WHOOP_LOOKBACK_DAYS") || 14
  config :mcp, :whoop_backfill_days, read_int.("WHOOP_BACKFILL_DAYS") || 60

  config :mcp, :withings_client_id, System.get_env("WITHINGS_CLIENT_ID")
  config :mcp, :withings_client_secret, System.get_env("WITHINGS_CLIENT_SECRET")
  config :mcp, :withings_adapter_enabled, System.get_env("WITHINGS_ADAPTER_ENABLED") == "true"
  config :mcp, :withings_lookback_days, read_int.("WITHINGS_LOOKBACK_DAYS") || 30
  config :mcp, :withings_backfill_days, read_int.("WITHINGS_BACKFILL_DAYS") || 365

  # Parqet Connect (outbound OAuth — the push/live-read tier). PARQET_CLIENT_ID is
  # a PUBLIC PKCE client id (no secret); also settable via Console Settings. Unset
  # ⇒ connect + the Connect-tier tools fail closed (the local store still works).
  # Redirect URI is derived from PUBLIC_URL: <public_url>/oauth/parqet/callback —
  # register THAT exact URI on the Parqet integration.
  config :mcp, :parqet_client_id, System.get_env("PARQET_CLIENT_ID")
  config :mcp, :parqet_scope, System.get_env("PARQET_SCOPE") || "portfolio:read portfolio:write"
  config :mcp, :parqet_oauth_authorize, System.get_env("PARQET_OAUTH_AUTHORIZE")
  config :mcp, :parqet_oauth_token, System.get_env("PARQET_OAUTH_TOKEN")
  config :mcp, :parqet_api_base, System.get_env("PARQET_API_BASE")

  # CalDAV — point CALDAV_BASE_URL at the principal/home collection. Calendar
  # event writes remain approval-gated; Todos uses the same credentials for
  # preconditioned VTODO sync. Unset = both surfaces fail closed.
  config :mcp, :caldav_base_url, System.get_env("CALDAV_BASE_URL")
  config :mcp, :caldav_username, System.get_env("CALDAV_USERNAME")
  config :mcp, :caldav_password, System.get_env("CALDAV_PASSWORD")

  case System.get_env("TODOS_DEFAULT_CALENDAR") do
    value when is_binary(value) and value != "" ->
      config :mcp, :todos_default_calendar, value

    _ ->
      :ok
  end

  if ms = read_int.("CALDAV_REQUEST_TIMEOUT_MS"),
    do: config(:mcp, :caldav_timeout_ms, ms)

  if bytes = read_int.("CALDAV_MAX_RESPONSE_BYTES"),
    do: config(:mcp, :caldav_max_response_bytes, bytes)

  if bytes = read_int.("CALDAV_XML_MAX_TEXT_BYTES"),
    do: config(:mcp, :caldav_xml_max_text_bytes, bytes)

  if words = read_int.("CALDAV_XML_MAX_HEAP_WORDS"),
    do: config(:mcp, :caldav_xml_max_heap_words, words)

  if ms = read_int.("CALDAV_XML_PARSE_TIMEOUT_MS"),
    do: config(:mcp, :caldav_xml_parse_timeout_ms, ms)

  # Independent calendar-location and stored-location Weather refreshes. No
  # Open-Meteo API key is required for this personal/non-commercial use. The
  # integration is opt-in: an unset or empty flag remains disabled, and the
  # workers also self-gate until their required location/provider settings exist.
  config :mcp,
         :environment_sync_enabled,
         System.get_env("ENVIRONMENT_SYNC_ENABLED") == "true"

  case System.get_env("ENVIRONMENT_HOME_LOCATION") do
    value when is_binary(value) and value != "" ->
      config :mcp, :environment_home_location, value

    _ ->
      :ok
  end

  case System.get_env("ENVIRONMENT_TRAVEL_CALENDARS") do
    value when is_binary(value) and value != "" ->
      calendars =
        value
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      config :mcp, :environment_travel_calendars, calendars

    _ ->
      :ok
  end

  # Left as the raw string: Mcp.Secrets validates it as a date at the boot
  # barrier and aborts startup on a malformed one, which is the house behaviour
  # for stored settings and better than a backfill that silently never runs.
  case System.get_env("ENVIRONMENT_LOCATION_BACKFILL_FLOOR") do
    value when is_binary(value) and value != "" ->
      config :mcp, :environment_location_backfill_floor, String.trim(value)

    _ ->
      :ok
  end

  if days = read_int.("ENVIRONMENT_RECONCILE_DAYS_BACK"),
    do: config(:mcp, :environment_reconcile_days_back, days)

  if days = read_int.("ENVIRONMENT_RECONCILE_DAYS_FORWARD"),
    do: config(:mcp, :environment_reconcile_days_forward, days)

  # CardDAV contacts (read-only) — point CARDDAV_BASE_URL at the principal/home
  # collection. Unset = the contacts.* tools return a clear "not configured" error.
  config :mcp, :carddav_base_url, System.get_env("CARDDAV_BASE_URL")
  config :mcp, :carddav_username, System.get_env("CARDDAV_USERNAME")
  config :mcp, :carddav_password, System.get_env("CARDDAV_PASSWORD")

  if ms = read_int.("CARDDAV_REQUEST_TIMEOUT_MS"),
    do: config(:mcp, :carddav_timeout_ms, ms)

  if bytes = read_int.("CARDDAV_MAX_RESPONSE_BYTES"),
    do: config(:mcp, :carddav_max_response_bytes, bytes)

  if bytes = read_int.("CARDDAV_XML_MAX_TEXT_BYTES"),
    do: config(:mcp, :carddav_xml_max_text_bytes, bytes)

  if words = read_int.("CARDDAV_XML_MAX_HEAP_WORDS"),
    do: config(:mcp, :carddav_xml_max_heap_words, words)

  if ms = read_int.("CARDDAV_XML_PARSE_TIMEOUT_MS"),
    do: config(:mcp, :carddav_xml_parse_timeout_ms, ms)

  # Cards per addressbook-multiget REPORT batch (default 50). Lower it if a
  # photo-heavy addressbook still outruns CARDDAV_REQUEST_TIMEOUT_MS per batch.
  if n = read_int.("CARDDAV_MULTIGET_BATCH"),
    do: config(:mcp, :carddav_multiget_batch, n)

  # TTL of the contacts read cache in ms (default 5 minutes; 0 disables). The
  # cache holds the full vCard fetch; writes flush it on success.
  if ms = read_int.("CARDDAV_CACHE_TTL_MS"),
    do: config(:mcp, :contacts_cache_ttl_ms, ms)

  # Email — generic IMAP/SMTP over an app-password. Unset =
  # the email.* tools return a clear "not configured" error (fail-closed). EMAIL_FROM
  # is the pinned sender; EMAIL_ALLOWED_RECIPIENTS is a comma-separated global
  # boundary of exact addresses or whole domains (@example.com). Missing/blank =
  # unrestricted (`[]`); malformed non-empty values fail closed during the
  # supervised Settings boot barrier. A delegated Automation policy can further
  # restrict auto-execution but cannot expand this boundary.
  config :mcp, :email_from, System.get_env("EMAIL_FROM")
  config :mcp, :email_smtp_relay, System.get_env("EMAIL_SMTP_RELAY")
  config :mcp, :email_smtp_username, System.get_env("EMAIL_SMTP_USERNAME")
  config :mcp, :email_smtp_password, System.get_env("EMAIL_SMTP_PASSWORD")

  # IMAP (read + drafts). Defaults to the SMTP username/password when only those
  # are set (many providers use one app-password for both). EMAIL_IMAP_TLS_VERIFY=none
  # downgrades cert verification if a host's chain misbehaves.
  config :mcp, :email_imap_host, System.get_env("EMAIL_IMAP_HOST")

  config :mcp,
         :email_imap_username,
         System.get_env("EMAIL_IMAP_USERNAME") || System.get_env("EMAIL_SMTP_USERNAME")

  config :mcp,
         :email_imap_password,
         System.get_env("EMAIL_IMAP_PASSWORD") || System.get_env("EMAIL_SMTP_PASSWORD")

  # Guard against "" (compose's unset form) so it doesn't override the defaults.
  if (v = System.get_env("EMAIL_IMAP_TLS_VERIFY")) not in [nil, ""],
    do: config(:mcp, :email_imap_tls_verify, v)

  # EMAIL_SMTP_TLS_VERIFY=none downgrades SMTP cert verification (default: peer).
  if (v = System.get_env("EMAIL_SMTP_TLS_VERIFY")) not in [nil, ""],
    do: config(:mcp, :email_smtp_tls_verify, v)

  if (d = System.get_env("EMAIL_DRAFTS_MAILBOX")) not in [nil, ""],
    do: config(:mcp, :email_drafts_mailbox, d)

  # Opt-in read sandbox: confine agent email reads to this folder + its subfolders
  # (spell it exactly as email_list_mailboxes prints it). Unset/empty = full access.
  if (m = System.get_env("EMAIL_READ_MAILBOX")) not in [nil, ""],
    do: config(:mcp, :email_read_mailbox, m)

  # Optional provider Sent folder used only to reconcile SMTP attempts whose
  # transport outcome was lost. The folder is verified byte-exactly against the
  # server's LIST response; unset/empty keeps evidence checks disabled.
  if (m = System.get_env("EMAIL_SENT_MAILBOX")) not in [nil, ""],
    do: config(:mcp, :email_sent_mailbox, m)

  # Opt-in vault-ingest sweep: document attachments in this folder flow to the
  # documents vault (cron, read-only on the mailbox). Unset/empty = off.
  if (m = System.get_env("EMAIL_VAULT_INGEST_MAILBOX")) not in [nil, ""],
    do: config(:mcp, :email_vault_ingest_mailbox, m)

  if port = read_int.("EMAIL_SMTP_PORT"), do: config(:mcp, :email_smtp_port, port)
  if port = read_int.("EMAIL_IMAP_PORT"), do: config(:mcp, :email_imap_port, port)

  if bytes = read_int.("EMAIL_IMAP_MAX_LINE_BYTES"),
    do: config(:mcp, :email_imap_max_line_bytes, bytes)

  if bytes = read_int.("EMAIL_IMAP_MAX_RESPONSE_BYTES"),
    do: config(:mcp, :email_imap_max_response_bytes, bytes)

  if lines = read_int.("EMAIL_IMAP_MAX_RESPONSE_LINES"),
    do: config(:mcp, :email_imap_max_response_lines, lines)

  if cap = read_int.("EMAIL_DAILY_SEND_CAP"), do: config(:mcp, :email_daily_send_cap, cap)

  email_allowed_recipients =
    case System.get_env("EMAIL_ALLOWED_RECIPIENTS") do
      v when is_binary(v) ->
        v
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.downcase/1)
        |> Enum.uniq()

      _ ->
        []
    end

  config :mcp, :email_allowed_recipients, email_allowed_recipients

  case System.get_env("LOCAL_TZ") do
    tz when is_binary(tz) and tz != "" -> config(:mcp, :local_tz, tz)
    _ -> :ok
  end
end

if config_env() == :prod do
  # A blank value counts as missing: Compose forwards an unset variable as an
  # empty string, and an empty or short SECRET_KEY_BASE would otherwise derive
  # every key below from next to nothing. The values themselves are used
  # unchanged.
  blank? = fn value -> is_nil(value) or String.trim(value) == "" end

  owner_password = System.get_env("OWNER_PASSWORD")

  if blank?.(owner_password) do
    raise "environment variable OWNER_PASSWORD is missing."
  end

  config :mcp, :owner,
    username: System.get_env("OWNER_USERNAME") || "owner",
    password: owner_password

  secret_key_base = System.get_env("SECRET_KEY_BASE")

  if blank?.(secret_key_base) do
    raise """
    environment variable SECRET_KEY_BASE is missing.
    You can generate one by calling: mix phx.gen.secret
    """
  end

  if byte_size(String.trim(secret_key_base)) < 64 do
    raise """
    environment variable SECRET_KEY_BASE must be at least 64 bytes.
    You can generate one by calling: mix phx.gen.secret
    """
  end

  config :anubis_mcp,
         :request_state_secret,
         :crypto.mac(:hmac, :sha256, secret_key_base, "mcp.approval.continuation.v1")

  # Secrets-store master key: prefer a dedicated SECRETS_KEY (base64, 32 bytes,
  # independently rotatable); when UNSET, derive a stable 32-byte key from
  # SECRET_KEY_BASE so the encrypted store works out of the box. A SECRETS_KEY
  # that is set but MALFORMED raises (fail-fast) rather than silently downgrading
  # to the derived key — a silent fallback would mint a different vault key and
  # render every previously-stored secret undecryptable without any signal.
  secrets_key =
    case System.get_env("SECRETS_KEY") do
      blank when blank in [nil, ""] ->
        :crypto.hash(:sha256, secret_key_base)

      v ->
        case Base.decode64(v) do
          {:ok, raw} when byte_size(raw) == 32 ->
            raw

          _ ->
            raise """
            SECRETS_KEY is set but is not a base64-encoded 32-byte key.
            Generate one with: openssl rand -base64 32
            Or unset SECRETS_KEY to derive the vault key from SECRET_KEY_BASE.
            """
        end
    end

  config :mcp, Mcp.Vault, key: secrets_key

  # Documents-vault file cipher key (AES-256-GCM at rest for original files).
  # Prefer a dedicated DOCUMENTS_CIPHER_KEY (base64, 32 bytes, independently
  # rotatable and living apart from the data volume); when UNSET, derive a
  # DOMAIN-SEPARATED 32-byte key from SECRET_KEY_BASE (HMAC-labelled, so it can
  # never equal the secrets-vault key). A key that is set but MALFORMED raises
  # (fail-fast) — a silent fallback would encrypt new files under a different
  # key and strand the old ones without any signal.
  documents_cipher_key =
    case System.get_env("DOCUMENTS_CIPHER_KEY") do
      blank when blank in [nil, ""] ->
        :crypto.mac(:hmac, :sha256, "mcp.documents.store.v1", secret_key_base)

      v ->
        case Base.decode64(v) do
          {:ok, raw} when byte_size(raw) == 32 ->
            raw

          _ ->
            raise """
            DOCUMENTS_CIPHER_KEY is set but is not a base64-encoded 32-byte key.
            Generate one with: openssl rand -base64 32
            Or unset it to derive the key from SECRET_KEY_BASE.
            """
        end
    end

  config :mcp, :documents_cipher_key, documents_cipher_key

  host =
    case System.get_env("PHX_HOST") do
      nil ->
        "example.com"

      value ->
        if String.trim(value) == "" do
          raise "environment variable PHX_HOST is set but blank."
        end

        value
    end

  # OAuth issuer must equal the public URL exactly.
  config :mcp, :public_url, System.get_env("PUBLIC_URL") || "https://#{host}"
  config :mcp, :trust_x_forwarded_for, System.get_env("TRUST_X_FORWARDED_FOR") == "true"

  config :mcp_web, McpWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: String.to_integer(System.get_env("PORT", "4000"))
    ],
    secret_key_base: secret_key_base

  # Console — bound to LOOPBACK (fail-closed). A Tailscale sidecar (network_mode:
  # service:app) reaches 127.0.0.1:CONSOLE_PORT and `serve`s it onto the tailnet.
  config :mcp_web, McpWeb.ConsoleEndpoint,
    url: [host: System.get_env("CONSOLE_HOST") || "localhost", port: 443, scheme: "https"],
    http: [
      ip: {127, 0, 0, 1},
      port: String.to_integer(System.get_env("CONSOLE_PORT", "4001"))
    ],
    secret_key_base: secret_key_base

  # WebAuthn origin / approval-challenge origin = the Tailscale `serve` TLS origin
  # (the stable MagicDNS name, so passkeys never break, §13.5.1/§13.12). The
  # rpId derives from this host. 443 ⇒ no port in the origin string.
  if console_host = System.get_env("CONSOLE_HOST"),
    do: config(:mcp, :console_origin, "https://#{console_host}")

  config :mcp, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")
end
