defmodule Mcp.Secrets do
  @moduledoc """
  Encrypted, owner-editable application credentials and runtime settings (the
  Settings tab). Instead of pasting values into environment variables (plaintext
  in the deploy platform's control plane, in `docker inspect`, in backups), the
  owner sets them here: AES-256-GCM at rest via `Mcp.Vault`, in `secrets.db`.

  Design: the store is an **override layer over the application env**. Each catalog
  entry maps a secret to the `Application` config key the contexts already read, so
  setting a value writes the encrypted row AND `Application.put_env`s the
  normalized value live — **no context read-path changes**. On boot,
  `load_into_env/0` applies stored values over the env-derived config. With no
  stored row, a context falls back to its validated env value or catalog default.

  Credentials remain backward-compatible raw strings. Typed settings use a
  versioned canonical envelope inside the encrypted column so a malformed or
  type-confused row fails startup rather than reaching a consumer. Secret values
  are write-only by default; the sole catalogued exception is a fresh-passkey,
  single-copy recovery path for a stored Beeper ingest token. Non-secret settings
  may be rendered back to the owner. Every mutation is Console-gated and audited.
  """
  import Ecto.Query
  alias Mcp.Repos.Secrets, as: Repo
  alias Mcp.Secrets.Secret

  @typed_prefix "mcp-setting:v1:"
  @catalog_defaults %{
    type: :string,
    default: nil,
    min_bytes: 0,
    bearer_token: false,
    step_up: false,
    recoverable: false,
    control: :default,
    help: nil,
    help_id: nil
  }
  @max_string_bytes 65_536
  @max_string_list_items 100
  @max_string_list_item_bytes 240
  @max_string_list_bytes @max_string_list_items * @max_string_list_item_bytes
  @email_addr_re ~r/\A[^\s@,;:<>"]+@[^\s@,;:<>"]+\.[^\s@,;:<>"]+\z/
  @revision_key_domain "mcp.secrets.revision.key.v1"
  @revision_state_domain "mcp.secrets.revision.state.v1"

  # context, key, the Application config key the contexts read, the legacy env var,
  # a label, and `secret`: true → masked credentials that are not rendered back;
  # false → owner-visible config. `recoverable: true` is a deliberately narrow
  # exception used only by the stored Beeper ingest token's one-copy passkey
  # flow. Entries default to raw `:string` values;
  # typed entries declare `type` and a privacy-safe `default`.
  # `step_up: true` (default false) marks endpoint/host fields whose value decides
  # WHERE stored credentials are sent (CalDAV/CardDAV server URL, SMTP relay,
  # IMAP host), plus global settings such as LOCAL_TZ whose mutation changes date
  # semantics. Changing one is staged for a passkey ceremony instead of applying
  # inline. Usernames/passwords are deliberately NOT flagged — gating the hosts
  # blocks redirection, and staging a password would park its plaintext in a
  # pending_actions row.
  @catalog [
    # environment (typed, encrypted runtime settings)
    %{
      context: "environment",
      key: "local_tz",
      app_key: :local_tz,
      env: "LOCAL_TZ",
      label: "Local timezone",
      secret: false,
      type: :timezone,
      default: "Etc/UTC",
      step_up: true,
      help_id: "environment-timezone-explanation",
      help:
        "The stable primary timezone for local-day dates and defaults. Home, travel calendars, and live location store timezone evidence but do not change this setting automatically."
    },
    %{
      context: "environment",
      key: "sync_enabled",
      app_key: :environment_sync_enabled,
      env: "ENVIRONMENT_SYNC_ENABLED",
      label: "Environment data synchronization",
      secret: false,
      type: :boolean,
      default: false,
      help_id: "environment-sync-explanation",
      help:
        "Allows the six-hourly Location Forecast and Weather jobs to run. With CalDAV configured, calendar events can update stored locations; Weather fetches weather, air quality, and pollen for stored locations. It does not synchronize deployment environment variables, and disabling it does not delete stored data. Enabling waits for the next scheduled run."
    },
    %{
      context: "environment",
      key: "travel_calendars",
      app_key: :environment_travel_calendars,
      env: "ENVIRONMENT_TRAVEL_CALENDARS",
      label: "Travel calendars",
      secret: false,
      type: :string_list,
      default: [],
      control: :travel_calendars,
      help_id: "environment-travel-calendars-help",
      help:
        "Choose calendars whose events should count as travel evidence. Discovery only loads names; changes apply when you save."
    },
    %{
      context: "environment",
      key: "location_backfill_floor",
      app_key: :environment_location_backfill_floor,
      env: "ENVIRONMENT_LOCATION_BACKFILL_FLOOR",
      label: "Historical location backfill floor",
      secret: false,
      type: :date,
      default: nil,
      step_up: true,
      help_id: "environment-location-backfill-floor-help",
      help:
        "An ISO date such as 2015-01-01. Unset means the historical location backfill never runs. Setting it starts filling the hourly location timeline from that date forwards over older calendar evidence, up to three monthly chunks per six-hourly run, so a distant floor means days of extra CalDAV reads and geocoding. Only derived location rows are replaced; manual corrections and live observations are never touched. Moving it earlier restarts the walk from the new date; moving it later never re-reads settled months. Saving applies live but does not start a run immediately."
    },
    # email
    %{
      context: "email",
      key: "from",
      app_key: :email_from,
      env: "EMAIL_FROM",
      label: "From address",
      secret: false
    },
    %{
      context: "email",
      key: "allowed_recipients",
      app_key: :email_allowed_recipients,
      env: "EMAIL_ALLOWED_RECIPIENTS",
      label: "Allowed send recipients",
      secret: false,
      type: :string_list,
      default: [],
      control: :comma_list,
      step_up: true,
      help_id: "email-allowed-recipients-help",
      help:
        "Comma-separated exact addresses or whole domains beginning with @. Empty = all recipients. This is the global send boundary; Automation policies can further restrict auto-execution but cannot expand it."
    },
    %{
      context: "email",
      key: "smtp_relay",
      app_key: :email_smtp_relay,
      env: "EMAIL_SMTP_RELAY",
      label: "SMTP server",
      secret: false,
      step_up: true
    },
    %{
      context: "email",
      key: "smtp_username",
      app_key: :email_smtp_username,
      env: "EMAIL_SMTP_USERNAME",
      label: "SMTP username",
      secret: false
    },
    %{
      context: "email",
      key: "smtp_password",
      app_key: :email_smtp_password,
      env: "EMAIL_SMTP_PASSWORD",
      label: "SMTP password",
      secret: true
    },
    %{
      context: "email",
      key: "imap_host",
      app_key: :email_imap_host,
      env: "EMAIL_IMAP_HOST",
      label: "IMAP server",
      secret: false,
      step_up: true
    },
    %{
      context: "email",
      key: "imap_username",
      app_key: :email_imap_username,
      env: "EMAIL_IMAP_USERNAME",
      label: "IMAP username",
      secret: false
    },
    %{
      context: "email",
      key: "imap_password",
      app_key: :email_imap_password,
      env: "EMAIL_IMAP_PASSWORD",
      label: "IMAP password",
      secret: true
    },
    %{
      context: "email",
      key: "read_mailbox",
      app_key: :email_read_mailbox,
      env: "EMAIL_READ_MAILBOX",
      label: "Restricted read folder (+ subfolders; blank = full access)",
      secret: false
    },
    %{
      context: "email",
      key: "sent_mailbox",
      app_key: :email_sent_mailbox,
      env: "EMAIL_SENT_MAILBOX",
      label: "Sent folder (delivery evidence; blank = manual reconciliation only)",
      secret: false,
      step_up: true,
      help_id: "email-sent-mailbox-help",
      help:
        "Exact provider folder used as positive Message-ID evidence for uncertain SMTP outcomes. Changing this evidence source requires passkey review; blank leaves manual reconciliation only."
    },
    %{
      context: "email",
      key: "vault_ingest_mailbox",
      app_key: :email_vault_ingest_mailbox,
      env: "EMAIL_VAULT_INGEST_MAILBOX",
      label: "Vault ingest folder (attachments flow to the documents vault; blank = off)",
      secret: false
    },
    # caldav
    %{
      context: "caldav",
      key: "base_url",
      app_key: :caldav_base_url,
      env: "CALDAV_BASE_URL",
      label: "Server URL",
      secret: false,
      step_up: true
    },
    %{
      context: "caldav",
      key: "username",
      app_key: :caldav_username,
      env: "CALDAV_USERNAME",
      label: "Username",
      secret: false
    },
    %{
      context: "caldav",
      key: "password",
      app_key: :caldav_password,
      env: "CALDAV_PASSWORD",
      label: "Password",
      secret: true
    },
    # todos (local store + explicit CalDAV VTODO write target)
    %{
      context: "todos",
      key: "default_calendar",
      app_key: :todos_default_calendar,
      env: "TODOS_DEFAULT_CALENDAR",
      label: "Default CalDAV task calendar",
      secret: false,
      control: :todo_calendar,
      help:
        "Selects the CalDAV write target for new local-only todos. Reads still span every task-capable calendar."
    },
    # carddav
    %{
      context: "carddav",
      key: "base_url",
      app_key: :carddav_base_url,
      env: "CARDDAV_BASE_URL",
      label: "Server URL",
      secret: false,
      step_up: true
    },
    %{
      context: "carddav",
      key: "username",
      app_key: :carddav_username,
      env: "CARDDAV_USERNAME",
      label: "Username",
      secret: false
    },
    %{
      context: "carddav",
      key: "password",
      app_key: :carddav_password,
      env: "CARDDAV_PASSWORD",
      label: "Password",
      secret: true
    },
    # location (write-only device credential for the public ingest endpoint)
    %{
      context: "location",
      key: "ingest_token",
      app_key: :location_ingest_token,
      env: "LOCATION_INGEST_TOKEN",
      label: "Ingest token",
      secret: true
    },
    # Apple Health (write-only companion credential for the public batch endpoint)
    %{
      context: "apple_health",
      key: "ingest_token",
      app_key: :apple_health_ingest_token,
      env: "APPLE_HEALTH_INGEST_TOKEN",
      label: "Companion ingest token",
      secret: true,
      min_bytes: 32,
      bearer_token: true
    },
    # Beeper (write-only local-bridge credential for metadata-only CRM intake)
    %{
      context: "beeper",
      key: "ingest_token",
      app_key: :beeper_ingest_token,
      env: "BEEPER_INGEST_TOKEN",
      label: "Bridge ingest token",
      secret: true,
      min_bytes: 32,
      bearer_token: true,
      recoverable: true
    },
    # kagi
    %{
      context: "kagi",
      key: "api_key",
      app_key: :kagi_api_key,
      env: "KAGI_API_KEY",
      label: "API key",
      secret: true
    },
    # lastfm (public read API; no user session/shared secret)
    %{
      context: "lastfm",
      key: "username",
      app_key: :lastfm_username,
      env: "LASTFM_USERNAME",
      label: "Username",
      secret: false
    },
    %{
      context: "lastfm",
      key: "api_key",
      app_key: :lastfm_api_key,
      env: "LASTFM_API_KEY",
      label: "API key",
      secret: true
    },
    # alpaca
    %{
      context: "alpaca",
      key: "api_key",
      app_key: :alpaca_api_key,
      env: "ALPACA_API_KEY",
      label: "API key",
      secret: true
    },
    %{
      context: "alpaca",
      key: "secret_key",
      app_key: :alpaca_secret_key,
      env: "ALPACA_SECRET_KEY",
      label: "Secret key",
      secret: true
    },
    # llm
    %{
      context: "llm",
      key: "openrouter_api_key",
      app_key: :openrouter_api_key,
      env: "OPENROUTER_API_KEY",
      label: "OpenRouter API key",
      secret: true
    },
    # documents (vault OCR + first-party classification — single-vendor Mistral)
    %{
      context: "documents",
      key: "mistral_api_key",
      app_key: :mistral_api_key,
      env: "MISTRAL_API_KEY",
      label: "Mistral API key",
      secret: true
    },
    # lethe — the optional external agent wake endpoint (enables the
    # cron "prompt" action / Tasks page). The name is historical: the context,
    # the app keys and the LETHE_* env names are persisted identifiers and stay
    # as they are. Any service implementing the `POST <base>/wake` contract in
    # `Mcp.Cron.Actions` can sit behind them.
    %{
      context: "lethe",
      key: "api_url",
      app_key: :lethe_api_url,
      env: "LETHE_API_URL",
      label: "API base URL",
      secret: false,
      step_up: true,
      help:
        "Optional external agent wake endpoint. The built-in \"prompt\" action for scheduled tasks and triggers posts to this base URL with the token below. The setting name is historical."
    },
    %{
      context: "lethe",
      key: "api_token",
      app_key: :lethe_api_token,
      env: "LETHE_API_TOKEN",
      label: "API token",
      secret: true
    },
    # foodlog
    %{
      context: "foodlog",
      key: "usda_api_key",
      app_key: :usda_api_key,
      env: "USDA_API_KEY",
      label: "USDA API key",
      secret: true
    },
    # whoop (health data-source provider — Data Sources screen)
    %{
      context: "whoop",
      key: "client_id",
      app_key: :whoop_client_id,
      env: "WHOOP_CLIENT_ID",
      label: "Client ID",
      secret: false
    },
    %{
      context: "whoop",
      key: "client_secret",
      app_key: :whoop_client_secret,
      env: "WHOOP_CLIENT_SECRET",
      label: "Client secret",
      secret: true
    },
    # withings (health data-source provider)
    %{
      context: "withings",
      key: "client_id",
      app_key: :withings_client_id,
      env: "WITHINGS_CLIENT_ID",
      label: "Client ID",
      secret: false
    },
    %{
      context: "withings",
      key: "client_secret",
      app_key: :withings_client_secret,
      env: "WITHINGS_CLIENT_SECRET",
      label: "Client secret",
      secret: true
    },
    # parqet (Parqet Connect — public PKCE client id, no secret)
    %{
      context: "parqet",
      key: "client_id",
      app_key: :parqet_client_id,
      env: "PARQET_CLIENT_ID",
      label: "Client ID",
      secret: false
    }
  ]

  defmodule Secret do
    @moduledoc false
    use Ecto.Schema
    import Ecto.Changeset

    schema "secrets" do
      field(:context, :string)
      field(:key, :string)
      field(:value, Mcp.Encrypted.Binary, redact: true)
      field(:updated_at, :integer)
      field(:updated_by, :string)
    end

    def changeset(secret, attrs) do
      secret
      |> cast(attrs, [:context, :key, :value, :updated_at, :updated_by])
      |> validate_required([:context, :key, :value, :updated_at])
    end
  end

  @doc "The settings catalog (no stored values), grouped by context for the Settings UI."
  def catalog, do: Enum.map(@catalog, &catalog_entry/1)

  def catalog_groups,
    do: catalog() |> Enum.group_by(& &1.context) |> Enum.sort_by(&elem(&1, 0))

  @doc """
  Whether changing this catalog entry requires a passkey step-up (staged via the
  approval gate) before it applies. Used for credential destinations and global
  settings whose mutation changes security-relevant semantics; entries without
  the flag default to false.
  """
  def step_up?(context, key) do
    case entry(context, key) do
      %{step_up: true} -> true
      _ -> false
    end
  end

  @doc "Whether this exact secret is eligible for the narrow recovery flow."
  def recoverable?(context, key) do
    case entry(context, key) do
      %{secret: true, recoverable: true} -> true
      _ -> false
    end
  end

  @doc """
  Prepare a value-free recovery plan for a stored recoverable credential.

  Environment fallbacks are deliberately excluded. The existing `import from
  env` action may first copy that exact value into encrypted storage without
  rotating it. The returned map never contains decrypted secret bytes.
  """
  def reveal_plan(context, key) do
    case entry(context, key) do
      nil ->
        {:error, :unknown_setting}

      %{secret: true, recoverable: true} = catalog_entry ->
        with_setting_lock(context, key, fn ->
          with {:ok, _vault_key} <- vault_key(),
               %Secret{} <- Repo.get_by(Secret, context: context, key: key),
               {:ok, expected_revision} <- current_revision(catalog_entry) do
            {:ok,
             %{
               context: context,
               key: key,
               label: catalog_entry.label,
               source: "store",
               expected_revision: expected_revision
             }}
          else
            nil -> {:error, :not_stored}
            {:error, _reason} = error -> error
          end
        end)

      _catalog_entry ->
        {:error, :not_recoverable}
    end
  end

  @doc """
  Decrypt a stored recoverable credential only at the exact reviewed revision.

  Callers must first atomically redeem an independently session-bound,
  single-use reveal grant. Rotation or clear between approval and redemption
  fails closed with no fallback to the environment.
  """
  def reveal_if_revision(context, key, expected_revision)
      when is_binary(expected_revision) do
    case entry(context, key) do
      nil ->
        {:error, :unknown_setting}

      %{secret: true, recoverable: true} = catalog_entry ->
        with_setting_lock(context, key, fn ->
          with {:ok, _vault_key} <- vault_key(),
               %Secret{value: stored} <- Repo.get_by(Secret, context: context, key: key),
               {:ok, current_revision} <- current_revision(catalog_entry),
               true <- current_revision == expected_revision || {:error, :setting_changed} do
            {:ok, decode_stored!(catalog_entry, stored)}
          else
            nil -> {:error, :not_stored}
            {:error, _reason} = error -> error
          end
        end)

      _catalog_entry ->
        {:error, :not_recoverable}
    end
  end

  def reveal_if_revision(_context, _key, _expected_revision),
    do: {:error, :missing_precondition}

  @doc """
  Validate and canonicalize a catalog value without persisting it.

  String credentials preserve their exact bytes. Catalog entries may additionally
  require a minimum byte length or RFC 6750 bearer-token syntax; unconstrained
  strings reject only all-whitespace values. Timezones are trimmed and checked
  against the configured IANA time zone database. Booleans accept native booleans
  or the exact strings `"true"` and `"false"`. String lists accept a list or the
  legacy comma-separated env form; entries are trimmed, blanks removed, and
  duplicates removed while preserving first-seen order.
  """
  def normalize_value(context, key, value) do
    case entry(context, key) do
      nil -> {:error, :unknown_setting}
      catalog_entry -> normalize_entry_value(catalog_entry, value)
    end
  end

  @doc "Whether a usable 32-byte vault key is configured (always true in prod)."
  def enabled?, do: match?({:ok, _key}, vault_key())

  @doc """
  Decrypted value for a stored catalog entry, or nil.

  Typed settings are returned as their native value. An unknown catalog key is
  never read, and a malformed typed row raises so callers cannot continue with a
  type-confused value.
  """
  def get(context, key) do
    case entry(context, key) do
      nil ->
        nil

      catalog_entry ->
        case Repo.get_by(Secret, context: context, key: key) do
          nil -> nil
          %Secret{value: value} -> decode_stored!(catalog_entry, value)
        end
    end
  end

  @doc """
  Set/rotate a catalog value: normalize, encrypt + upsert (via changeset so Cloak
  encrypts), then push the native value into the live `Application` env for the
  mapped config key so it takes effect immediately (no redeploy). Audited.
  """
  def put(context, key, value, actor) do
    with %{} = catalog_entry <- entry(context, key),
         {:ok, normalized} <- normalize_entry_value(catalog_entry, value),
         true <- enabled?() || {:error, :no_key} do
      with_setting_lock(context, key, fn ->
        put_normalized(catalog_entry, normalized, actor)
      end)
    else
      nil -> {:error, :unknown_setting}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Apply a normalized setting only if its current stored-or-fallback revision is
  the one reviewed when a step-up action was staged.
  """
  def put_if_revision(context, key, value, expected_revision, actor)
      when is_binary(expected_revision) do
    with %{} = catalog_entry <- entry(context, key),
         true <- catalog_entry.step_up || {:error, :not_step_up_setting},
         {:ok, normalized} <- normalize_entry_value(catalog_entry, value),
         true <- enabled?() || {:error, :no_key} do
      with_setting_lock(context, key, fn ->
        with {:ok, current_revision} <- current_revision(catalog_entry),
             true <- current_revision == expected_revision || {:error, :setting_changed} do
          put_normalized(catalog_entry, normalized, actor)
        end
      end)
    else
      nil -> {:error, :unknown_setting}
      {:error, _reason} = error -> error
    end
  end

  def put_if_revision(_context, _key, _value, _expected_revision, _actor),
    do: {:error, :missing_precondition}

  @doc """
  Return an opaque revision for the current stored override or validated
  env/default fallback. Staged setting mutations bind this revision so
  conflicting approvals fail closed instead of executing out of order.
  """
  def mutation_revision(context, key) do
    case entry(context, key) do
      nil ->
        {:error, :unknown_setting}

      catalog_entry ->
        with_setting_lock(context, key, fn -> current_revision(catalog_entry) end)
    end
  end

  @doc """
  Prepare a content-bound clear for a step-up setting.

  The returned fallback is the exact normalized value that will take effect, and
  the revision binds the currently stored override. Both are checked again by
  `delete_if_revision/5` after passkey approval.
  """
  def clear_plan(context, key) do
    case entry(context, key) do
      nil ->
        {:error, :unknown_setting}

      %{step_up: false} ->
        {:error, :not_step_up_setting}

      catalog_entry ->
        with_setting_lock(context, key, fn ->
          with %Secret{} <- Repo.get_by(Secret, context: context, key: key),
               {:ok, fallback} <- fallback_value(catalog_entry),
               {:ok, revision} <- current_revision(catalog_entry) do
            {:ok, %{fallback: fallback, expected_revision: revision}}
          else
            nil -> {:error, :not_stored}
            {:error, _reason} = error -> error
          end
        end)
    end
  end

  @doc """
  Clear a stored value and revert the live config to its validated env fallback
  or catalog default.

  The fallback is validated before the row is deleted. A malformed typed env
  value therefore leaves both the encrypted override and live config untouched.
  """
  def delete(context, key, actor) do
    case entry(context, key) do
      nil ->
        {:error, :unknown_setting}

      catalog_entry ->
        with_setting_lock(context, key, fn ->
          with {:ok, fallback} <- fallback_value(catalog_entry) do
            delete_normalized(catalog_entry, fallback, actor)
          end
        end)
    end
  end

  @doc """
  Clear a step-up setting only when both its reviewed revision and exact
  normalized fallback still match current state.
  """
  def delete_if_revision(context, key, fallback, expected_revision, actor)
      when is_binary(expected_revision) do
    case entry(context, key) do
      nil ->
        {:error, :unknown_setting}

      %{step_up: false} ->
        {:error, :not_step_up_setting}

      catalog_entry ->
        with_setting_lock(context, key, fn ->
          with {:ok, current_revision} <- current_revision(catalog_entry),
               true <- current_revision == expected_revision || {:error, :setting_changed},
               {:ok, current_fallback} <- fallback_value(catalog_entry),
               true <- current_fallback === fallback || {:error, :setting_changed} do
            delete_normalized(catalog_entry, fallback, actor)
          end
        end)
    end
  end

  def delete_if_revision(_context, _key, _fallback, _expected_revision, _actor),
    do: {:error, :missing_precondition}

  @doc """
  Apply every stored secret over the app env.

  Called by the supervised boot barrier after repositories and migrations are
  ready. Query or decryption failures intentionally propagate so the application
  cannot start consumers with stale environment-derived values.
  """
  def load_into_env do
    decoded =
      Enum.map(Repo.all(Secret), fn %Secret{
                                      context: context,
                                      key: key,
                                      value: stored
                                    } ->
        catalog_entry =
          entry(context, key) ||
            raise ArgumentError, "stored row references unknown setting #{context}.#{key}"

        {catalog_entry, decode_stored!(catalog_entry, stored)}
      end)

    stored_keys = MapSet.new(decoded, fn {catalog_entry, _value} -> catalog_entry.app_key end)

    fallbacks =
      for catalog_entry <- catalog(),
          catalog_entry.type != :string,
          not MapSet.member?(stored_keys, catalog_entry.app_key) do
        {catalog_entry, normalize_unstored_value!(catalog_entry)}
      end

    Enum.each(fallbacks ++ decoded, fn {catalog_entry, value} ->
      apply_env(catalog_entry, value)
    end)

    :ok
  end

  @doc """
  Seed the store from the current (env-derived) app config for a context. String
  entries import non-empty values. Typed entries import values that differ from
  their default, plus explicitly configured env values such as boolean `false`.
  Step-up entries are skipped by default so a bulk migration cannot bypass
  passkey review; zero-passkey bootstrap may opt in with
  `include_step_up: true`. The owner runs this once per context to migrate
  configuration off the environment, then removes those env vars. Returns the
  number imported.
  """
  def import_from_env(context, actor, opts \\ []) when is_list(opts) do
    include_step_up? = Keyword.get(opts, :include_step_up, false)

    for e <- Enum.filter(catalog(), &(&1.context == context)),
        include_step_up? or not e.step_up,
        :ok <- [import_entry_from_env(e, actor)] do
      e.key
    end
    |> length()
  end

  @doc """
  Return normalized, non-secret step-up values that are eligible to migrate from
  the live deployment environment for a context.

  Console uses this list to stage those imports instead of letting the bulk
  migration path bypass fresh passkey approval. Values already present in the
  encrypted store and catalog defaults without an explicit env value are omitted.
  """
  def step_up_imports(context) do
    for e <- catalog(),
        e.context == context,
        e.step_up,
        not e.secret,
        {:ok, candidate} <- [step_up_import_candidate(e)] do
      candidate
    end
  end

  @doc """
  Per-catalog-entry status for the Settings UI (NEVER the value): whether it is
  set, where the live value comes from (store | env | default | unset), and when/by whom.
  """
  def list_status do
    rows =
      Map.new(Repo.all(Secret), fn %Secret{context: context, key: key, value: stored} = row ->
        catalog_entry =
          entry(context, key) ||
            raise ArgumentError, "stored row references unknown setting #{context}.#{key}"

        _decoded = decode_stored!(catalog_entry, stored)
        {{context, key}, row}
      end)

    Enum.map(catalog(), fn e ->
      stored = Map.get(rows, {e.context, e.key})
      live = live_value(e, stored)
      source = status_source(e, stored, live)

      Map.merge(e, %{
        source: source,
        set: source != "unset",
        # config values are shown + editable; secrets are NEVER surfaced.
        value: if(e.secret, do: nil, else: live),
        updated_at: stored && stored.updated_at,
        updated_by: stored && stored.updated_by
      })
    end)
  end

  def status_groups,
    do: list_status() |> Enum.group_by(& &1.context) |> Enum.sort_by(&elem(&1, 0))

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp now, do: System.system_time(:second)

  defp with_setting_lock(context, key, fun) do
    :global.trans({{__MODULE__, context, key}, self()}, fun)
  end

  defp import_entry_from_env(catalog_entry, actor) do
    with_setting_lock(catalog_entry.context, catalog_entry.key, fn ->
      case Repo.get_by(Secret,
             context: catalog_entry.context,
             key: catalog_entry.key
           ) do
        nil ->
          value = app_value(catalog_entry.app_key)

          with true <- importable?(catalog_entry, value),
               {:ok, normalized} <- normalize_entry_value(catalog_entry, value),
               true <- enabled?(),
               :ok <- put_normalized(catalog_entry, normalized, actor) do
            :ok
          else
            _ -> :skip
          end

        %Secret{} ->
          :skip
      end
    end)
  end

  defp step_up_import_candidate(catalog_entry) do
    with_setting_lock(catalog_entry.context, catalog_entry.key, fn ->
      case Repo.get_by(Secret,
             context: catalog_entry.context,
             key: catalog_entry.key
           ) do
        nil ->
          value = app_value(catalog_entry.app_key)

          with true <- importable?(catalog_entry, value),
               {:ok, normalized} <- normalize_entry_value(catalog_entry, value),
               {:ok, expected_revision} <- current_revision(catalog_entry) do
            {:ok,
             %{
               context: catalog_entry.context,
               key: catalog_entry.key,
               label: catalog_entry.label,
               value: normalized,
               expected_revision: expected_revision
             }}
          else
            _ -> :skip
          end

        %Secret{} ->
          :skip
      end
    end)
  end

  defp put_normalized(catalog_entry, normalized, actor) do
    attrs = %{
      context: catalog_entry.context,
      key: catalog_entry.key,
      value: encode_stored(catalog_entry, normalized),
      updated_at: now(),
      updated_by: actor
    }

    result =
      case Repo.get_by(Secret, context: catalog_entry.context, key: catalog_entry.key) do
        nil -> %Secret{} |> Secret.changeset(attrs) |> Repo.insert()
        row -> row |> Secret.changeset(attrs) |> Repo.update()
      end

    case result do
      {:ok, _} ->
        apply_env(catalog_entry, normalized)
        audit("secret_set", "#{catalog_entry.context}.#{catalog_entry.key}", actor)
        :ok

      error ->
        error
    end
  end

  defp delete_normalized(catalog_entry, fallback, actor) do
    Repo.delete_all(
      from(s in Secret,
        where: s.context == ^catalog_entry.context and s.key == ^catalog_entry.key
      )
    )

    apply_env(catalog_entry, fallback)
    audit("secret_clear", "#{catalog_entry.context}.#{catalog_entry.key}", actor)
    :ok
  end

  defp current_revision(catalog_entry) do
    with {:ok, revision_key} <- revision_key(),
         {:ok, state} <- revision_state(catalog_entry) do
      revision =
        state
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.mac(:hmac, :sha256, revision_key, &1))
        |> Base.url_encode64(padding: false)

      {:ok, revision}
    end
  end

  defp revision_state(catalog_entry) do
    case Repo.get_by(Secret,
           context: catalog_entry.context,
           key: catalog_entry.key
         ) do
      nil ->
        case fallback_value(catalog_entry) do
          {:ok, fallback} ->
            {:ok,
             [
               @revision_state_domain,
               catalog_entry.context,
               catalog_entry.key,
               "fallback",
               encode_revision_value(catalog_entry, fallback)
             ]}

          {:error, _reason} = error ->
            error
        end

      %Secret{} = row ->
        {:ok,
         [
           @revision_state_domain,
           catalog_entry.context,
           catalog_entry.key,
           "store",
           row.id,
           row.updated_at,
           row.value
         ]}
    end
  end

  defp revision_key do
    with {:ok, key} <- vault_key() do
      {:ok, :crypto.mac(:hmac, :sha256, key, @revision_key_domain)}
    end
  end

  defp vault_key do
    case Application.get_env(:mcp, Mcp.Vault, [])[:key] do
      key when is_binary(key) and byte_size(key) == 32 -> {:ok, key}
      _ -> {:error, :no_key}
    end
  end

  defp encode_revision_value(%{type: :string}, nil), do: nil
  defp encode_revision_value(catalog_entry, value), do: encode_stored(catalog_entry, value)

  defp entry(context, key) do
    case Enum.find(@catalog, &(&1.context == context and &1.key == key)) do
      nil -> nil
      value -> catalog_entry(value)
    end
  end

  defp catalog_entry(value), do: Map.merge(@catalog_defaults, value)

  defp normalize_entry_value(%{type: :string} = catalog_entry, value)
       when is_binary(value) do
    cond do
      byte_size(value) > @max_string_bytes or not String.valid?(value) ->
        {:error, :invalid_string}

      String.trim(value) == "" ->
        {:error, :empty}

      byte_size(value) < catalog_entry.min_bytes ->
        {:error, :invalid_string}

      catalog_entry.bearer_token and not bearer_token?(value) ->
        {:error, :invalid_string}

      true ->
        {:ok, value}
    end
  end

  defp normalize_entry_value(%{type: :string}, _value), do: {:error, :invalid_string}

  defp normalize_entry_value(%{type: :timezone}, value) when is_binary(value) do
    cond do
      byte_size(value) > 255 or not String.valid?(value) ->
        {:error, :invalid_timezone}

      true ->
        timezone = String.trim(value)

        case timezone do
          "" ->
            {:error, :empty}

          timezone ->
            case DateTime.now(timezone) do
              {:ok, _datetime} -> {:ok, timezone}
              {:error, _reason} -> {:error, :invalid_timezone}
            end
        end
    end
  end

  defp normalize_entry_value(%{type: :timezone}, _value), do: {:error, :invalid_timezone}

  # The only typed entry whose default is `nil`, because an unset floor is a
  # meaningful state — the backfill never runs — rather than missing
  # configuration. Every non-string entry is normalized at boot even with no
  # stored row, so without this clause a fresh install cannot start.
  defp normalize_entry_value(%{type: :date}, nil), do: {:ok, nil}

  # `LocationBackfill.floor_date/0` has always accepted a `%Date{}`, so an
  # installation that set this key in config.exs as `~D[2015-01-01]` was valid
  # before this entry existed. Boot normalizes the configured value, so
  # rejecting the struct would turn a working setup into a startup failure on
  # upgrade.
  defp normalize_entry_value(%{type: :date}, %Date{} = value),
    do: {:ok, Date.to_iso8601(value)}

  defp normalize_entry_value(%{type: :date}, value) when is_binary(value) do
    cond do
      byte_size(value) > 32 or not String.valid?(value) ->
        {:error, :invalid_date}

      true ->
        case String.trim(value) do
          "" ->
            {:error, :empty}

          trimmed ->
            # Re-rendered rather than stored as given: `decode_stored!/2` requires
            # a stored envelope to re-encode byte for byte, so the canonical form
            # has to be what normalization returns. `Date.from_iso8601/1` already
            # rejects everything but a zero-padded calendar date.
            case Date.from_iso8601(trimmed) do
              {:ok, date} -> {:ok, Date.to_iso8601(date)}
              {:error, _reason} -> {:error, :invalid_date}
            end
        end
    end
  end

  defp normalize_entry_value(%{type: :date}, _value), do: {:error, :invalid_date}

  defp normalize_entry_value(%{type: :boolean}, value) when is_boolean(value),
    do: {:ok, value}

  defp normalize_entry_value(%{type: :boolean}, "true"), do: {:ok, true}
  defp normalize_entry_value(%{type: :boolean}, "false"), do: {:ok, false}
  defp normalize_entry_value(%{type: :boolean}, _value), do: {:error, :invalid_boolean}

  defp normalize_entry_value(
         %{context: "email", key: "allowed_recipients", type: :string_list},
         value
       ) do
    with {:ok, list} <- normalize_string_list(value) do
      normalized = list |> Enum.map(&String.downcase/1) |> Enum.uniq()

      if Enum.all?(normalized, &valid_email_recipient_rule?/1),
        do: {:ok, normalized},
        else: {:error, :invalid_string_list}
    end
  end

  defp normalize_entry_value(%{type: :string_list}, value), do: normalize_string_list(value)

  # RFC 6750's b64token shape: at least one token character followed only by
  # optional padding. This deliberately excludes whitespace and controls.
  defp bearer_token?(value), do: Regex.match?(~r/\A[A-Za-z0-9._~+\/-]+=*\z/, value)

  defp normalize_string_list(value) when is_binary(value) do
    if byte_size(value) <= @max_string_list_bytes and String.valid?(value) do
      normalize_string_list(String.split(value, ",", trim: true))
    else
      {:error, :invalid_string_list}
    end
  end

  defp normalize_string_list(value) when is_list(value) do
    bounded = Enum.take(value, @max_string_list_items + 1)

    if length(bounded) <= @max_string_list_items and
         Enum.all?(bounded, &valid_list_item?/1) do
      normalized =
        bounded
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()

      {:ok, normalized}
    else
      {:error, :invalid_string_list}
    end
  end

  defp normalize_string_list(_value), do: {:error, :invalid_string_list}

  defp valid_list_item?(value) when is_binary(value) do
    byte_size(value) <= @max_string_list_item_bytes and String.valid?(value)
  end

  defp valid_list_item?(_value), do: false

  defp valid_email_recipient_rule?("@" <> _domain = entry),
    do: Regex.match?(@email_addr_re, "recipient" <> entry)

  defp valid_email_recipient_rule?(entry), do: Regex.match?(@email_addr_re, entry)

  defp encode_stored(%{type: :string}, value), do: value

  defp encode_stored(%{type: type}, value) do
    @typed_prefix <> Jason.encode!([typed_name(type), value])
  end

  defp decode_stored!(%{type: :string}, value) when is_binary(value), do: value

  defp decode_stored!(%{context: context, key: key, type: type} = entry, stored)
       when is_binary(stored) do
    with true <- String.starts_with?(stored, @typed_prefix),
         encoded <-
           binary_part(
             stored,
             byte_size(@typed_prefix),
             byte_size(stored) - byte_size(@typed_prefix)
           ),
         {:ok, [stored_type, value]} <- Jason.decode(encoded),
         true <- stored_type == typed_name(type),
         {:ok, normalized} <- normalize_entry_value(entry, value),
         true <- encode_stored(entry, normalized) == stored do
      normalized
    else
      _ -> raise ArgumentError, "invalid stored value for setting #{context}.#{key}"
    end
  end

  defp decode_stored!(%{context: context, key: key}, _stored) do
    raise ArgumentError, "invalid stored value for setting #{context}.#{key}"
  end

  defp typed_name(:timezone), do: "timezone"
  defp typed_name(:date), do: "date"
  defp typed_name(:boolean), do: "boolean"
  defp typed_name(:string_list), do: "string_list"

  defp apply_env(%{app_key: app_key}, value), do: Application.put_env(:mcp, app_key, value)

  defp app_value(app_key), do: Application.get_env(:mcp, app_key)

  defp live_value(%{type: :string, app_key: app_key}, _stored), do: app_value(app_key)
  defp live_value(entry, nil), do: normalize_unstored_value!(entry)
  defp live_value(entry, _stored), do: normalize_live_value!(entry)

  defp normalize_unstored_value!(entry) do
    if explicit_env?(entry.env) do
      case fallback_value(entry) do
        {:ok, normalized} ->
          normalized

        {:error, reason} ->
          raise ArgumentError,
                "invalid env fallback for setting #{entry.context}.#{entry.key}: #{reason}"
      end
    else
      normalize_live_value!(entry)
    end
  end

  defp normalize_live_value!(%{app_key: app_key, default: default} = entry) do
    value =
      case Application.fetch_env(:mcp, app_key) do
        {:ok, configured} -> configured
        :error -> default
      end

    case normalize_entry_value(entry, value) do
      {:ok, normalized} ->
        normalized

      {:error, reason} ->
        raise ArgumentError,
              "invalid live value for setting #{entry.context}.#{entry.key}: #{reason}"
    end
  end

  defp fallback_value(%{env: env, type: :string}) do
    case System.get_env(env) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:ok, nil}
    end
  end

  defp fallback_value(%{env: env, default: default} = entry) do
    case System.get_env(env) do
      value when is_binary(value) and value != "" -> normalize_entry_value(entry, value)
      _ -> {:ok, default}
    end
  end

  defp importable?(%{type: :string}, value), do: is_binary(value) and value != ""

  defp importable?(entry, value) do
    case normalize_entry_value(entry, value) do
      {:ok, normalized} ->
        explicit_env?(entry.env) or normalized != entry.default

      {:error, _reason} ->
        false
    end
  end

  defp status_source(_entry, stored, _live) when not is_nil(stored), do: "store"

  defp status_source(%{type: :string}, nil, live) do
    if is_binary(live) and live != "", do: "env", else: "unset"
  end

  defp status_source(entry, nil, live) do
    case normalize_entry_value(entry, live) do
      {:ok, normalized} ->
        if explicit_env?(entry.env) or normalized != entry.default, do: "env", else: "default"

      {:error, _reason} ->
        "unset"
    end
  end

  defp explicit_env?(env) do
    case System.get_env(env) do
      value when is_binary(value) and value != "" -> true
      _ -> false
    end
  end

  defp audit(event, target, actor) do
    Mcp.Approvals.console_audit(actor, event, target)
  rescue
    _ -> :ok
  end
end
