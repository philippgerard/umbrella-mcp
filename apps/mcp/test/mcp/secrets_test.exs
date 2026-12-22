defmodule Mcp.SecretsTest do
  @moduledoc "Encrypted secrets store: Cloak round-trip, env override, import, status redaction."
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Secrets
  alias Mcp.Repos.Secrets, as: Repo

  @app_keys [
    :kagi_api_key,
    :caldav_base_url,
    :local_tz,
    :environment_sync_enabled,
    :environment_travel_calendars,
    :environment_location_backfill_floor,
    :email_allowed_recipients,
    :email_sent_mailbox,
    :apple_health_ingest_token,
    :beeper_ingest_token
  ]
  @system_envs [
    "LOCAL_TZ",
    "ENVIRONMENT_SYNC_ENABLED",
    "ENVIRONMENT_TRAVEL_CALENDARS",
    "ENVIRONMENT_LOCATION_BACKFILL_FLOOR",
    "EMAIL_ALLOWED_RECIPIENTS",
    "EMAIL_SENT_MAILBOX"
  ]

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous_app_env = Map.new(@app_keys, &{&1, Application.fetch_env(:mcp, &1)})
    previous_system_env = Map.new(@system_envs, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)

      Enum.each(previous_app_env, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)

      Enum.each(previous_system_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    :ok
  end

  test "enabled? is true with the configured vault key" do
    assert Secrets.enabled?()
  end

  test "put encrypts at rest, decrypts via get, and overrides the live app env" do
    assert :ok = Secrets.put("kagi", "api_key", "sk-secret-123", "console:owner")
    assert Secrets.get("kagi", "api_key") == "sk-secret-123"
    assert Application.get_env(:mcp, :kagi_api_key) == "sk-secret-123"

    # the raw column is ciphertext — never the plaintext
    [raw] = Repo.all(from(s in "secrets", select: s.value))
    assert is_binary(raw)
    refute raw == "sk-secret-123"
    refute String.contains?(raw, "sk-secret-123")
  end

  test "empty values are rejected" do
    assert {:error, :empty} = Secrets.put("kagi", "api_key", "   ", "x")
  end

  test "catalog exposes explicit types, defaults, and timezone step-up" do
    entries = Map.new(Secrets.catalog(), &{{&1.context, &1.key}, &1})

    assert entries[{"environment", "local_tz"}].type == :timezone
    assert entries[{"environment", "local_tz"}].default == "Etc/UTC"
    assert entries[{"environment", "local_tz"}].step_up

    assert entries[{"environment", "sync_enabled"}].type == :boolean
    assert entries[{"environment", "sync_enabled"}].default == false
    refute entries[{"environment", "sync_enabled"}].step_up

    # The only typed entry with a nil default: unset means the backfill never
    # runs, which is a state rather than missing configuration.
    assert entries[{"environment", "location_backfill_floor"}].type == :date
    assert entries[{"environment", "location_backfill_floor"}].default == nil
    # Step-up: it sets the range of an unattended worker that rewrites years of
    # derived location rows, which Timeline, Insights, and Apple sleep dating
    # all read from.
    assert entries[{"environment", "location_backfill_floor"}].step_up
    refute entries[{"environment", "location_backfill_floor"}].secret

    assert entries[{"environment", "travel_calendars"}].type == :string_list
    assert entries[{"environment", "travel_calendars"}].default == []
    assert entries[{"environment", "travel_calendars"}].control == :travel_calendars

    email_recipients = entries[{"email", "allowed_recipients"}]
    assert email_recipients.type == :string_list
    assert email_recipients.default == []
    assert email_recipients.control == :comma_list
    assert email_recipients.step_up

    sent_mailbox = entries[{"email", "sent_mailbox"}]
    assert sent_mailbox.type == :string
    assert sent_mailbox.default == nil
    assert sent_mailbox.step_up

    assert entries[{"kagi", "api_key"}].type == :string
    assert entries[{"kagi", "api_key"}].default == nil
    refute entries[{"kagi", "api_key"}].step_up

    apple_health = entries[{"apple_health", "ingest_token"}]
    assert apple_health.app_key == :apple_health_ingest_token
    assert apple_health.env == "APPLE_HEALTH_INGEST_TOKEN"
    assert apple_health.secret
    assert apple_health.min_bytes == 32
    assert apple_health.bearer_token
    refute apple_health.step_up

    beeper = entries[{"beeper", "ingest_token"}]
    assert beeper.app_key == :beeper_ingest_token
    assert beeper.env == "BEEPER_INGEST_TOKEN"
    assert beeper.secret
    assert beeper.min_bytes == 32
    assert beeper.bearer_token
    refute beeper.step_up
    assert beeper.recoverable

    assert entries
           |> Map.values()
           |> Enum.filter(& &1.recoverable)
           |> Enum.map(&{&1.context, &1.key}) == [{"beeper", "ingest_token"}]

    assert Secrets.recoverable?("beeper", "ingest_token")
    refute Secrets.recoverable?("apple_health", "ingest_token")
    refute Secrets.recoverable?("kagi", "api_key")
    refute Secrets.recoverable?("missing", "key")
  end

  test "Beeper bridge intake credential is encrypted and applied live" do
    token = String.duplicate("b", 32)

    assert :ok = Secrets.put("beeper", "ingest_token", token, "console:owner")
    assert Secrets.get("beeper", "ingest_token") == token
    assert Application.get_env(:mcp, :beeper_ingest_token) == token

    [raw] = Repo.all(from(s in "secrets", select: s.value))
    refute raw == token
    refute String.contains?(raw, token)
  end

  test "Beeper recovery planning is store-only and returns no secret bytes" do
    token = String.duplicate("r", 32)
    Application.put_env(:mcp, :beeper_ingest_token, token)

    assert {:error, :not_stored} = Secrets.reveal_plan("beeper", "ingest_token")
    assert :ok = Secrets.put("beeper", "ingest_token", token, "console:owner")
    assert {:ok, plan} = Secrets.reveal_plan("beeper", "ingest_token")

    assert plan.context == "beeper"
    assert plan.key == "ingest_token"
    assert plan.label == "Bridge ingest token"
    assert plan.source == "store"
    assert is_binary(plan.expected_revision)
    refute Map.has_key?(plan, :value)
    refute inspect(plan) =~ token

    status =
      Secrets.list_status()
      |> Enum.find(&(&1.context == "beeper" and &1.key == "ingest_token"))

    assert status.recoverable
    assert status.source == "store"
    assert status.value == nil
    refute inspect(status) =~ token
  end

  test "stored revisions use a vault-keyed, domain-separated HMAC" do
    token = String.duplicate("w", 32)

    assert :ok = Secrets.put("beeper", "ingest_token", token, "console:owner")
    assert {:ok, plan} = Secrets.reveal_plan("beeper", "ingest_token")
    assert {:ok, repeated_plan} = Secrets.reveal_plan("beeper", "ingest_token")
    assert repeated_plan.expected_revision == plan.expected_revision

    row = Repo.get_by!(Secrets.Secret, context: "beeper", key: "ingest_token")

    legacy_revision =
      ["store", row.id, row.updated_at, row.value]
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.url_encode64(padding: false)

    vault_key =
      :mcp
      |> Application.fetch_env!(Mcp.Vault)
      |> Keyword.fetch!(:key)

    revision_key =
      :crypto.mac(:hmac, :sha256, vault_key, "mcp.secrets.revision.key.v1")

    expected_revision =
      [
        "mcp.secrets.revision.state.v1",
        "beeper",
        "ingest_token",
        "store",
        row.id,
        row.updated_at,
        row.value
      ]
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.mac(:hmac, :sha256, revision_key, &1))
      |> Base.url_encode64(padding: false)

    assert plan.expected_revision == expected_revision
    refute plan.expected_revision == legacy_revision

    assert {:error, :setting_changed} =
             Secrets.reveal_if_revision("beeper", "ingest_token", legacy_revision)
  end

  test "revision operations fail closed without an exact 32-byte vault key" do
    token = String.duplicate("k", 32)
    previous_vault = Application.fetch_env(:mcp, Mcp.Vault)

    assert :ok = Secrets.put("beeper", "ingest_token", token, "console:owner")
    assert {:ok, plan} = Secrets.reveal_plan("beeper", "ingest_token")

    try do
      Application.put_env(:mcp, Mcp.Vault, key: "too-short")

      refute Secrets.enabled?()
      assert {:error, :no_key} = Secrets.mutation_revision("beeper", "ingest_token")
      assert {:error, :no_key} = Secrets.reveal_plan("beeper", "ingest_token")

      assert {:error, :no_key} =
               Secrets.reveal_if_revision(
                 "beeper",
                 "ingest_token",
                 plan.expected_revision
               )

      assert Secrets.get("beeper", "ingest_token") == token
    after
      restore_app_env(Mcp.Vault, previous_vault)
    end
  end

  test "only the exact stored Beeper revision can be recovered" do
    first = String.duplicate("a", 32)
    second = String.duplicate("b", 32)

    assert :ok = Secrets.put("beeper", "ingest_token", first, "console:owner")
    assert {:ok, first_plan} = Secrets.reveal_plan("beeper", "ingest_token")

    assert {:ok, ^first} =
             Secrets.reveal_if_revision(
               "beeper",
               "ingest_token",
               first_plan.expected_revision
             )

    assert :ok = Secrets.put("beeper", "ingest_token", second, "console:owner")

    assert {:error, :setting_changed} =
             Secrets.reveal_if_revision(
               "beeper",
               "ingest_token",
               first_plan.expected_revision
             )

    assert {:ok, second_plan} = Secrets.reveal_plan("beeper", "ingest_token")

    assert {:ok, ^second} =
             Secrets.reveal_if_revision(
               "beeper",
               "ingest_token",
               second_plan.expected_revision
             )

    assert :ok = Secrets.delete("beeper", "ingest_token", "console:owner")

    assert {:error, :not_stored} =
             Secrets.reveal_if_revision(
               "beeper",
               "ingest_token",
               second_plan.expected_revision
             )
  end

  test "other credentials and malformed recovery requests fail closed" do
    assert :ok = Secrets.put("apple_health", "ingest_token", String.duplicate("h", 32), "x")
    assert :ok = Secrets.put("kagi", "api_key", "private-kagi-key", "x")

    assert {:error, :not_recoverable} =
             Secrets.reveal_plan("apple_health", "ingest_token")

    assert {:error, :not_recoverable} = Secrets.reveal_plan("kagi", "api_key")
    assert {:error, :unknown_setting} = Secrets.reveal_plan("missing", "key")

    assert {:error, :not_recoverable} =
             Secrets.reveal_if_revision("kagi", "api_key", opaque_revision())

    assert {:error, :missing_precondition} =
             Secrets.reveal_if_revision("beeper", "ingest_token", nil)
  end

  test "Apple Health intake credential is encrypted and applied live" do
    token = String.duplicate("h", 32)

    assert :ok =
             Secrets.put("apple_health", "ingest_token", token, "console:owner")

    assert Secrets.get("apple_health", "ingest_token") == token
    assert Application.get_env(:mcp, :apple_health_ingest_token) == token

    [raw] = Repo.all(from(s in "secrets", select: s.value))
    refute raw == token
    refute String.contains?(raw, token)
  end

  test "Apple Health intake credential requires at least 32 bytes" do
    for length <- [1, 31] do
      assert {:error, :invalid_string} =
               Secrets.normalize_value(
                 "apple_health",
                 "ingest_token",
                 String.duplicate("x", length)
               )
    end

    token = String.duplicate("x", 32)
    assert {:ok, ^token} = Secrets.normalize_value("apple_health", "ingest_token", token)

    for invalid <- [
          token <> " ",
          " " <> token,
          String.duplicate("x", 16) <> " " <> String.duplicate("x", 16),
          String.duplicate("x", 31) <> "\n"
        ] do
      assert {:error, :invalid_string} =
               Secrets.normalize_value("apple_health", "ingest_token", invalid)
    end

    padded = String.duplicate("x", 31) <> "="
    assert {:ok, ^padded} = Secrets.normalize_value("apple_health", "ingest_token", padded)
  end

  test "Apple Health environment bootstrap imports only a valid bearer credential" do
    Application.put_env(:mcp, :apple_health_ingest_token, String.duplicate("x", 31))

    assert Secrets.import_from_env("apple_health", "bootstrap") == 0
    assert Secrets.get("apple_health", "ingest_token") == nil

    token = String.duplicate("x", 32)
    Application.put_env(:mcp, :apple_health_ingest_token, token)

    assert Secrets.import_from_env("apple_health", "bootstrap") == 1
    assert Secrets.get("apple_health", "ingest_token") == token
  end

  test "sent mailbox is an owner-visible live setting" do
    assert :ok = Secrets.put("email", "sent_mailbox", "Sent Messages", "console:owner")
    assert Secrets.get("email", "sent_mailbox") == "Sent Messages"
    assert Application.get_env(:mcp, :email_sent_mailbox) == "Sent Messages"
  end

  test "normalize_value validates and canonicalizes each typed setting" do
    assert {:ok, "Europe/Berlin"} =
             Secrets.normalize_value("environment", "local_tz", "  Europe/Berlin  ")

    assert {:error, :empty} = Secrets.normalize_value("environment", "local_tz", " ")

    assert {:error, :invalid_timezone} =
             Secrets.normalize_value("environment", "local_tz", "Mars/Olympus_Mons")

    assert {:error, :invalid_timezone} =
             Secrets.normalize_value("environment", "local_tz", <<255>>)

    assert {:ok, "2015-01-01"} =
             Secrets.normalize_value("environment", "location_backfill_floor", " 2015-01-01 ")

    # Canonical form matters beyond tidiness: a stored envelope has to re-encode
    # byte for byte or reading it back raises.
    assert {:ok, "2015-01-01"} =
             Secrets.normalize_value("environment", "location_backfill_floor", "2015-01-01")

    assert {:error, :invalid_date} =
             Secrets.normalize_value("environment", "location_backfill_floor", "2015-1-1")

    assert {:error, :invalid_date} =
             Secrets.normalize_value("environment", "location_backfill_floor", "2015-02-30")

    assert {:error, :invalid_date} =
             Secrets.normalize_value("environment", "location_backfill_floor", <<255>>)

    assert {:error, :empty} =
             Secrets.normalize_value("environment", "location_backfill_floor", " ")

    # Boot normalizes every non-string entry even with no stored row, and this
    # key's configured value is nil, so rejecting nil would stop the node.
    assert {:ok, nil} = Secrets.normalize_value("environment", "location_backfill_floor", nil)

    # A %Date{} in config.exs was valid before this entry existed, because
    # floor_date/0 accepts one. Rejecting it would break that install on upgrade.
    assert {:ok, "2015-01-01"} =
             Secrets.normalize_value("environment", "location_backfill_floor", ~D[2015-01-01])

    assert {:ok, true} = Secrets.normalize_value("environment", "sync_enabled", true)
    assert {:ok, false} = Secrets.normalize_value("environment", "sync_enabled", "false")

    assert {:error, :invalid_boolean} =
             Secrets.normalize_value("environment", "sync_enabled", "TRUE")

    assert {:ok, ["Travel", "Work", "travel"]} =
             Secrets.normalize_value(
               "environment",
               "travel_calendars",
               [" Travel ", "", "Work", "Travel", "travel"]
             )

    assert {:ok, ["Travel", "Work"]} =
             Secrets.normalize_value(
               "environment",
               "travel_calendars",
               " Travel,Work, Travel "
             )

    assert {:ok, []} = Secrets.normalize_value("environment", "travel_calendars", "")

    assert {:ok, ["owner@example.com", "@example.com"]} =
             Secrets.normalize_value(
               "email",
               "allowed_recipients",
               " Owner@Example.com, @EXAMPLE.COM, owner@example.com "
             )

    assert {:ok, []} = Secrets.normalize_value("email", "allowed_recipients", "")

    assert {:error, :invalid_string_list} =
             Secrets.normalize_value("email", "allowed_recipients", "not-an-address")

    assert {:error, :invalid_string_list} =
             Secrets.normalize_value("environment", "travel_calendars", ["Travel", 42])

    assert {:error, :invalid_string_list} =
             Secrets.normalize_value("environment", "travel_calendars", [<<255>>])

    assert {:error, :invalid_string_list} =
             Secrets.normalize_value(
               "environment",
               "travel_calendars",
               List.duplicate("Travel", 101)
             )

    assert {:error, :invalid_string_list} =
             Secrets.normalize_value(
               "environment",
               "travel_calendars",
               [String.duplicate("x", 241)]
             )
  end

  test "unknown context and key mutations fail closed" do
    assert {:error, :unknown_setting} = Secrets.normalize_value("missing", "key", "value")
    assert {:error, :unknown_setting} = Secrets.put("missing", "key", "value", "x")
    assert {:error, :unknown_setting} = Secrets.delete("missing", "key", "x")
    assert Secrets.get("missing", "key") == nil

    assert Repo.aggregate(Secrets.Secret, :count) == 0
  end

  test "typed values use canonical encrypted envelopes and native live values" do
    assert :ok = Secrets.put("environment", "local_tz", " Europe/Berlin ", "x")
    assert :ok = Secrets.put("environment", "sync_enabled", "false", "x")
    assert :ok = Secrets.put("environment", "location_backfill_floor", " 2015-01-01 ", "x")

    assert :ok =
             Secrets.put(
               "environment",
               "travel_calendars",
               [" Travel ", "Work", "Travel"],
               "x"
             )

    assert Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Secrets.get("environment", "sync_enabled") == false
    assert Secrets.get("environment", "travel_calendars") == ["Travel", "Work"]

    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"
    assert Application.get_env(:mcp, :environment_sync_enabled) == false
    assert Application.get_env(:mcp, :environment_travel_calendars) == ["Travel", "Work"]

    decrypted =
      Repo.all(
        from(s in Secrets.Secret,
          where: s.context == "environment",
          select: {s.key, s.value}
        )
      )
      |> Map.new()

    assert decrypted["local_tz"] ==
             ~s(mcp-setting:v1:["timezone","Europe/Berlin"])

    assert decrypted["sync_enabled"] == ~s(mcp-setting:v1:["boolean",false])

    assert decrypted["location_backfill_floor"] ==
             ~s(mcp-setting:v1:["date","2015-01-01"])

    assert decrypted["travel_calendars"] ==
             ~s(mcp-setting:v1:["string_list",["Travel","Work"]])

    raw_values =
      Repo.all(
        from(s in "secrets",
          where: s.context == "environment",
          select: s.value
        )
      )

    assert Enum.all?(raw_values, &is_binary/1)
    refute Enum.any?(raw_values, &String.contains?(&1, "Europe/Berlin"))
    refute Enum.any?(raw_values, &String.contains?(&1, "Travel"))
  end

  test "load_into_env applies stored secrets over the env-derived config" do
    Secrets.put("kagi", "api_key", "stored-key", "x")
    Application.put_env(:mcp, :kagi_api_key, "env-key")

    Secrets.load_into_env()
    assert Application.get_env(:mcp, :kagi_api_key) == "stored-key"
  end

  test "load_into_env decodes typed values before applying them" do
    Secrets.put("environment", "sync_enabled", true, "x")
    Secrets.put("environment", "travel_calendars", ["Travel", "Work"], "x")
    Application.put_env(:mcp, :environment_sync_enabled, false)
    Application.put_env(:mcp, :environment_travel_calendars, [])

    assert :ok = Secrets.load_into_env()
    assert Application.get_env(:mcp, :environment_sync_enabled) == true
    assert Application.get_env(:mcp, :environment_travel_calendars) == ["Travel", "Work"]
  end

  test "load_into_env rejects an invalid unstored typed env fallback before consumers start" do
    System.put_env("LOCAL_TZ", "not/a-timezone")
    Application.put_env(:mcp, :local_tz, "Etc/UTC")

    assert_raise ArgumentError,
                 ~r/invalid env fallback for setting environment.local_tz/,
                 fn ->
                   Secrets.load_into_env()
                 end

    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"
  end

  test "a valid encrypted override safely supersedes an invalid fallback env value" do
    Secrets.put("environment", "local_tz", "Europe/Berlin", "x")
    System.put_env("LOCAL_TZ", "not/a-timezone")
    Application.put_env(:mcp, :local_tz, "not/a-timezone")

    assert :ok = Secrets.load_into_env()
    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"
  end

  test "delete reverts the live config to the env value (nil here)" do
    Secrets.put("kagi", "api_key", "stored", "x")
    Secrets.delete("kagi", "api_key", "x")

    assert Secrets.get("kagi", "api_key") == nil
    assert Application.get_env(:mcp, :kagi_api_key) == nil
  end

  test "typed delete parses and applies validated environment fallbacks" do
    System.put_env("LOCAL_TZ", "America/New_York")
    System.put_env("ENVIRONMENT_SYNC_ENABLED", "false")
    System.put_env("ENVIRONMENT_TRAVEL_CALENDARS", " Travel, Work,Travel ")

    Secrets.put("environment", "local_tz", "Europe/Berlin", "x")
    Secrets.put("environment", "sync_enabled", true, "x")
    Secrets.put("environment", "travel_calendars", ["Other"], "x")

    assert :ok = Secrets.delete("environment", "local_tz", "x")
    assert :ok = Secrets.delete("environment", "sync_enabled", "x")
    assert :ok = Secrets.delete("environment", "travel_calendars", "x")

    assert Application.get_env(:mcp, :local_tz) == "America/New_York"
    assert Application.get_env(:mcp, :environment_sync_enabled) == false
    assert Application.get_env(:mcp, :environment_travel_calendars) == ["Travel", "Work"]
  end

  test "typed delete applies privacy-safe defaults when environment fallbacks are absent" do
    Enum.each(@system_envs, &System.delete_env/1)

    Secrets.put("environment", "local_tz", "Europe/Berlin", "x")
    Secrets.put("environment", "sync_enabled", true, "x")
    Secrets.put("environment", "travel_calendars", ["Travel"], "x")

    assert :ok = Secrets.delete("environment", "local_tz", "x")
    assert :ok = Secrets.delete("environment", "sync_enabled", "x")
    assert :ok = Secrets.delete("environment", "travel_calendars", "x")

    assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"
    assert Application.get_env(:mcp, :environment_sync_enabled) == false
    assert Application.get_env(:mcp, :environment_travel_calendars) == []
  end

  test "email recipient setting preserves store, env, import, clear, and empty-default semantics" do
    System.delete_env("EMAIL_ALLOWED_RECIPIENTS")
    Application.put_env(:mcp, :email_allowed_recipients, [])

    assert :ok = Secrets.load_into_env()
    assert Application.get_env(:mcp, :email_allowed_recipients) == []

    assert :ok =
             Secrets.put(
               "email",
               "allowed_recipients",
               [" Owner@Example.com ", "@EXAMPLE.COM", "owner@example.com"],
               "x"
             )

    assert Secrets.get("email", "allowed_recipients") ==
             ["owner@example.com", "@example.com"]

    assert Application.get_env(:mcp, :email_allowed_recipients) ==
             ["owner@example.com", "@example.com"]

    System.put_env("EMAIL_ALLOWED_RECIPIENTS", " Imported@Example.com, @EXAMPLE.NET ")
    Application.put_env(:mcp, :email_allowed_recipients, ["imported@example.com", "@example.net"])

    assert :ok = Secrets.delete("email", "allowed_recipients", "x")
    assert Secrets.get("email", "allowed_recipients") == nil

    assert Application.get_env(:mcp, :email_allowed_recipients) ==
             ["imported@example.com", "@example.net"]

    assert Secrets.import_from_env("email", "x", include_step_up: true) >= 1

    assert Secrets.get("email", "allowed_recipients") ==
             ["imported@example.com", "@example.net"]

    assert :ok = Secrets.delete("email", "allowed_recipients", "x")
    System.put_env("EMAIL_ALLOWED_RECIPIENTS", "")
    Application.put_env(:mcp, :email_allowed_recipients, [])

    assert :ok = Secrets.load_into_env()
    assert Application.get_env(:mcp, :email_allowed_recipients) == []
  end

  test "malformed typed env fallback leaves the encrypted override and live value intact" do
    Secrets.put("environment", "local_tz", "Europe/Berlin", "x")
    System.put_env("LOCAL_TZ", "not/a-timezone")

    assert {:error, :invalid_timezone} =
             Secrets.delete("environment", "local_tz", "x")

    assert Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"
    assert Repo.get_by(Secrets.Secret, context: "environment", key: "local_tz")
  end

  test "import_from_env seeds an unset secret from the live config" do
    Application.put_env(:mcp, :kagi_api_key, "from-env")
    assert Secrets.import_from_env("kagi", "x") == 1
    assert Secrets.get("kagi", "api_key") == "from-env"
  end

  test "import_from_env stores explicit false and preserves typed values" do
    Secrets.put("environment", "local_tz", "Etc/UTC", "x")
    Secrets.put("environment", "travel_calendars", [], "x")
    System.put_env("ENVIRONMENT_SYNC_ENABLED", "false")
    Application.put_env(:mcp, :environment_sync_enabled, false)

    assert Secrets.import_from_env("environment", "x") == 1
    assert Secrets.get("environment", "sync_enabled") == false
  end

  test "import_from_env cannot overwrite a concurrent explicit save" do
    Application.put_env(:mcp, :kagi_api_key, "from-env")
    resource = {Mcp.Secrets, "kagi", "api_key"}

    :erlang.trace_pattern({:global, :trans, 2}, true, [:local])

    try do
      import_task =
        :global.trans({resource, self()}, fn ->
          task =
            Task.async(fn ->
              receive do
                :import -> Secrets.import_from_env("kagi", "import")
              end
            end)

          task_pid = task.pid
          :erlang.trace(task_pid, true, [:call])
          send(task_pid, :import)

          assert_receive {:trace, ^task_pid, :call,
                          {:global, :trans, [{{Mcp.Secrets, "kagi", "api_key"}, ^task_pid}, _]}},
                         1_000

          insert_stored!("kagi", "api_key", "explicit-save")
          Application.put_env(:mcp, :kagi_api_key, "explicit-save")
          task
        end)

      assert Task.await(import_task, 1_000) == 0
      assert Secrets.get("kagi", "api_key") == "explicit-save"
      assert Application.get_env(:mcp, :kagi_api_key) == "explicit-save"
    after
      :erlang.trace_pattern({:global, :trans, 2}, false, [:local])
    end
  end

  test "step_up_imports cannot bind a stale fallback to a concurrent explicit save" do
    Application.put_env(:mcp, :caldav_base_url, "https://env.example")
    resource = {Mcp.Secrets, "caldav", "base_url"}

    :erlang.trace_pattern({:global, :trans, 2}, true, [:local])

    try do
      candidate_task =
        :global.trans({resource, self()}, fn ->
          task =
            Task.async(fn ->
              receive do
                :candidate -> Secrets.step_up_imports("caldav")
              end
            end)

          task_pid = task.pid
          :erlang.trace(task_pid, true, [:call])
          send(task_pid, :candidate)

          assert_receive {:trace, ^task_pid, :call,
                          {:global, :trans, [{{Mcp.Secrets, "caldav", "base_url"}, ^task_pid}, _]}},
                         1_000

          insert_stored!("caldav", "base_url", "https://saved.example")
          Application.put_env(:mcp, :caldav_base_url, "https://saved.example")
          task
        end)

      assert Task.await(candidate_task, 1_000) == []
      assert Secrets.get("caldav", "base_url") == "https://saved.example"
      assert Application.get_env(:mcp, :caldav_base_url) == "https://saved.example"
    after
      :erlang.trace_pattern({:global, :trans, 2}, false, [:local])
    end
  end

  test "bulk import skips step-up settings by default and exposes normalized staged candidates" do
    Enum.each(@system_envs, &System.delete_env/1)
    System.put_env("LOCAL_TZ", "Europe/Berlin")
    Application.put_env(:mcp, :local_tz, " Europe/Berlin ")

    assert Secrets.import_from_env("environment", "x") == 0
    assert Secrets.get("environment", "local_tz") == nil

    assert [
             %{
               context: "environment",
               key: "local_tz",
               label: "Local timezone",
               value: "Europe/Berlin"
             }
           ] = Secrets.step_up_imports("environment")

    assert Secrets.import_from_env("environment", "x", include_step_up: true) == 1
    assert Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Secrets.step_up_imports("environment") == []
  end

  test "reviewed revisions reject stale set and clear actions without changing live config" do
    Enum.each(@system_envs, &System.delete_env/1)
    Application.put_env(:mcp, :local_tz, "Etc/UTC")

    assert {:ok, initial_revision} =
             Secrets.mutation_revision("environment", "local_tz")

    assert :ok = Secrets.put("environment", "local_tz", "Europe/Berlin", "newer")

    assert {:error, :setting_changed} =
             Secrets.put_if_revision(
               "environment",
               "local_tz",
               "America/New_York",
               initial_revision,
               "stale"
             )

    assert Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"

    System.put_env("LOCAL_TZ", "America/New_York")
    assert {:ok, plan} = Secrets.clear_plan("environment", "local_tz")
    System.put_env("LOCAL_TZ", "Asia/Tokyo")

    assert {:error, :setting_changed} =
             Secrets.delete_if_revision(
               "environment",
               "local_tz",
               plan.fallback,
               plan.expected_revision,
               "stale"
             )

    assert Secrets.get("environment", "local_tz") == "Europe/Berlin"
    assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"
  end

  test "concurrent mutations leave the encrypted row and live config consistent" do
    Enum.each(@system_envs, &System.delete_env/1)

    for _round <- 1..25 do
      tasks = [
        Task.async(fn ->
          Secrets.put("environment", "local_tz", "Europe/Berlin", "one")
        end),
        Task.async(fn ->
          Secrets.put("environment", "local_tz", "America/New_York", "two")
        end)
      ]

      assert Enum.map(tasks, &Task.await(&1, 1_000)) == [:ok, :ok]

      assert Secrets.get("environment", "local_tz") ==
               Application.get_env(:mcp, :local_tz)
    end
  end

  test "config (non-secret) fields expose their live value; secrets never do" do
    Application.put_env(:mcp, :caldav_base_url, "https://dav.example.com")

    status = Mcp.Secrets.list_status()
    url = Enum.find(status, &(&1.context == "caldav" and &1.key == "base_url"))
    pwd = Enum.find(status, &(&1.context == "caldav" and &1.key == "password"))

    assert url.secret == false
    assert url.value == "https://dav.example.com"
    assert pwd.secret == true
    assert pwd.value == nil
  end

  test "list_status reports the source and never leaks the value" do
    Secrets.put("kagi", "api_key", "topsecret", "x")
    status = Secrets.list_status()

    kagi = Enum.find(status, &(&1.context == "kagi" and &1.key == "api_key"))
    assert kagi.source == "store"
    assert kagi.set
    # a secret's value is never surfaced (nil), and the plaintext appears nowhere
    assert kagi.value == nil
    refute Enum.any?(status, fn s -> "topsecret" in Map.values(s) end)
  end

  test "list_status distinguishes typed defaults, env values, and stored false" do
    Enum.each(@system_envs, &System.delete_env/1)
    Application.put_env(:mcp, :local_tz, "Etc/UTC")
    Application.put_env(:mcp, :environment_sync_enabled, false)
    Application.put_env(:mcp, :environment_travel_calendars, [])

    defaults = statuses_by_key()
    assert defaults["local_tz"].source == "default"
    assert defaults["local_tz"].value == "Etc/UTC"
    assert defaults["sync_enabled"].source == "default"
    assert defaults["sync_enabled"].value == false
    assert defaults["travel_calendars"].source == "default"
    assert defaults["travel_calendars"].value == []

    System.put_env("LOCAL_TZ", "Europe/Berlin")
    Application.put_env(:mcp, :local_tz, "Europe/Berlin")
    assert statuses_by_key()["local_tz"].source == "env"

    Secrets.put("environment", "sync_enabled", false, "x")
    stored = statuses_by_key()["sync_enabled"]
    assert stored.source == "store"
    assert stored.set
    assert stored.value == false
  end

  test "malformed and non-canonical typed rows fail closed on get, status, and boot load" do
    insert_stored!("environment", "sync_enabled", ~s(mcp-setting:v1:["boolean","false"]))

    assert_raise ArgumentError,
                 ~r/invalid stored value for setting environment.sync_enabled/,
                 fn ->
                   Secrets.get("environment", "sync_enabled")
                 end

    assert_raise ArgumentError, fn -> Secrets.list_status() end
    assert_raise ArgumentError, fn -> Secrets.load_into_env() end
  end

  test "load validates every stored row before applying any override" do
    insert_stored!("kagi", "api_key", "stored-key")
    insert_stored!("environment", "sync_enabled", "not-an-envelope")
    Application.put_env(:mcp, :kagi_api_key, "runtime-key")

    assert_raise ArgumentError, fn -> Secrets.load_into_env() end
    assert Application.get_env(:mcp, :kagi_api_key) == "runtime-key"
  end

  test "non-canonical normalized typed rows fail closed" do
    insert_stored!(
      "environment",
      "travel_calendars",
      ~s(mcp-setting:v1:["string_list",[" Travel ","Travel"]])
    )

    assert_raise ArgumentError, fn -> Secrets.load_into_env() end
  end

  test "unknown stored rows fail closed during status and boot load" do
    insert_stored!("unknown", "setting", "value")

    assert_raise ArgumentError, ~r/stored row references unknown setting unknown.setting/, fn ->
      Secrets.list_status()
    end

    assert_raise ArgumentError, fn -> Secrets.load_into_env() end
  end

  defp statuses_by_key do
    Secrets.list_status()
    |> Enum.filter(&(&1.context == "environment"))
    |> Map.new(&{&1.key, &1})
  end

  defp insert_stored!(context, key, value) do
    %Secrets.Secret{}
    |> Secrets.Secret.changeset(%{
      context: context,
      key: key,
      value: value,
      updated_at: System.system_time(:second),
      updated_by: "test"
    })
    |> Repo.insert!()
  end

  defp opaque_revision,
    do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_app_env(key, :error), do: Application.delete_env(:mcp, key)
end
