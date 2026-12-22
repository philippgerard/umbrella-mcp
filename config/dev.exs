import Config

# Configure your databases (one SQLite file per context, WAL).
config :mcp, Mcp.Repos.Auth,
  database: Path.expand("../mcp_auth_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal,
  stacktrace: true,
  show_sensitive_data_on_connection_error: true

config :mcp, Mcp.Repos.Oban,
  database: Path.expand("../mcp_oban_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Logbook,
  database: Path.expand("../mcp_logbook_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Zettel,
  database: Path.expand("../mcp_zettel_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Health,
  database: Path.expand("../mcp_health_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Music,
  database: Path.expand("../mcp_music_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Mood,
  database: Path.expand("../mcp_mood_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Persona,
  database: Path.expand("../mcp_persona_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Insights,
  database: Path.expand("../mcp_insights_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Environment,
  database: Path.expand("../mcp_environment_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Todos,
  database: Path.expand("../mcp_todos_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Parqet,
  database: Path.expand("../mcp_parqet_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Scalable,
  database: Path.expand("../mcp_scalable_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Cron,
  database: Path.expand("../mcp_cron_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Approvals,
  database: Path.expand("../mcp_approvals_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Llm,
  database: Path.expand("../mcp_llm_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Food,
  database: Path.expand("../mcp_foodlog_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Email,
  database: Path.expand("../mcp_email_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Bank,
  database: Path.expand("../mcp_bank_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Crm,
  database: Path.expand("../mcp_crm_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Documents,
  database: Path.expand("../mcp_documents_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Triggers,
  database: Path.expand("../mcp_triggers_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

# Dev document-store directory (prod: <DATA_DIR>/documents on its own volume).
config :mcp, :document_store_path, Path.expand("../tmp/documents_dev_store", __DIR__)

config :mcp, Mcp.Repos.Audit,
  database: Path.expand("../mcp_audit_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.SyncDiagnostics,
  database: Path.expand("../mcp_sync_diagnostics_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

config :mcp, Mcp.Repos.Secrets,
  database: Path.expand("../mcp_secrets_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal

exposed_host =
  case System.get_env("PHX_HOST") do
    host when is_binary(host) ->
      case String.trim(host) do
        "" -> nil
        host -> host
      end

    _ ->
      nil
  end

public_url =
  if exposed_host do
    case System.get_env("PUBLIC_URL", "") |> String.trim() do
      "" -> "https://#{exposed_host}"
      url -> url
    end
  end

public_uri =
  if public_url do
    invalid_origin =
      "PUBLIC_URL must match PHX_HOST and be an absolute HTTPS origin " <>
        "(or an OrbStack local HTTP origin) without credentials, a path, query, or fragment"

    orb_suffix = Enum.join(["orb", "local"], ".")

    case URI.new(public_url) do
      {:ok,
       %URI{
         scheme: scheme,
         host: host,
         path: path,
         userinfo: nil,
         query: nil,
         fragment: nil
       } = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and path in [nil, ""] ->
        host_matches? = String.downcase(host) == String.downcase(exposed_host)
        scheme_allowed? = scheme == "https" or String.ends_with?(host, "." <> orb_suffix)

        if host_matches? and scheme_allowed? do
          uri
        else
          raise ArgumentError, invalid_origin
        end

      _ ->
        raise ArgumentError, invalid_origin
    end
  end

if public_uri do
  config :mcp, :public_url, public_url

  config :mcp_web, McpWeb.Endpoint,
    url: [scheme: public_uri.scheme, host: public_uri.host, port: public_uri.port]
end

endpoint_secret_key_base =
  if exposed_host do
    case System.get_env("SECRET_KEY_BASE") do
      value when is_binary(value) and byte_size(value) >= 64 ->
        value

      _ ->
        raise "SECRET_KEY_BASE must contain at least 64 bytes in exposed development"
    end
  else
    String.duplicate("dev-only-not-for-production-", 3)
  end

config :anubis_mcp,
       :request_state_secret,
       :crypto.mac(:hmac, :sha256, endpoint_secret_key_base, "mcp.approval.continuation.v1")

endpoint_watchers =
  if exposed_host do
    []
  else
    [
      esbuild: {Esbuild, :install_and_run, [:mcp_web, ~w(--sourcemap=inline --watch)]},
      tailwind: {Tailwind, :install_and_run, [:mcp_web, ~w(--watch)]}
    ]
  end

# For development, we disable any cache and enable
# debugging and code reloading.
#
# The watchers configuration can be used to run external
# watchers to your application. For example, we can use it
# to bundle .js and .css sources.
config :mcp_web, McpWeb.Endpoint,
  # Exposed development is an explicit PHX_HOST opt-in; local development stays
  # on loopback and retains Phoenix's local-only debugging conveniences.
  http: [ip: if(exposed_host, do: {0, 0, 0, 0}, else: {127, 0, 0, 1})],
  check_origin: if(public_url, do: [public_url], else: false),
  code_reloader: is_nil(exposed_host),
  debug_errors: is_nil(exposed_host),
  secret_key_base: endpoint_secret_key_base,
  watchers: endpoint_watchers

# Console endpoint (dev) — loopback :4001.
config :mcp_web, McpWeb.ConsoleEndpoint,
  url: [host: "localhost", port: 4001, scheme: "http"],
  http: [ip: {127, 0, 0, 1}, port: 4001],
  check_origin: false,
  debug_errors: true,
  secret_key_base: String.duplicate("dev-only-not-for-production-", 3)

# ## SSL Support
#
# In order to use HTTPS in development, a self-signed
# certificate can be generated by running the following
# Mix task:
#
#     mix phx.gen.cert
#
# Run `mix help phx.gen.cert` for more information.
#
# The `http:` config above can be replaced with:
#
#     https: [
#       port: 4001,
#       cipher_suite: :strong,
#       keyfile: "priv/cert/selfsigned_key.pem",
#       certfile: "priv/cert/selfsigned.pem"
#     ],
#
# If desired, both `http:` and `https:` keys can be
# configured to run both http and https servers on
# different ports.

# Reload browser tabs when matching files change.
if is_nil(exposed_host) do
  config :mcp_web, McpWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/mcp_web/router\.ex$"E,
        ~r"lib/mcp_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

# Keep Phoenix's development-only routes off any externally reachable endpoint.
config :mcp_web, dev_routes: is_nil(exposed_host)

# Do not include metadata nor timestamps in development logs
config :logger, :default_formatter, format: "[$level] $message\n"

# Initialize plugs at runtime for faster development compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  # Exposed development omits source locations and expensive debug checks.
  # Changing this configuration will require mix clean and a full recompile.
  debug_heex_annotations: is_nil(exposed_host),
  debug_attributes: is_nil(exposed_host),
  enable_expensive_runtime_checks: is_nil(exposed_host)

# Set a higher stacktrace during development. Avoid configuring such
# in production as building large stacktraces may be expensive.
config :phoenix, :stacktrace_depth, 20
