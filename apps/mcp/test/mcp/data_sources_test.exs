defmodule Mcp.DataSourcesTest do
  @moduledoc """
  The data-source registry + `Mcp.Provider` adapter conformance. Guards the
  rendering contract the Console depends on (the source key set, group structure,
  disconnect routing) so the adapter regrouping can't silently break the screen.
  """
  use ExUnit.Case, async: false

  alias Mcp.DataSources
  alias Mcp.Environment
  alias Mcp.Health.Providers, as: HealthProviders
  alias Mcp.Music
  alias Mcp.Repos.Environment, as: EnvironmentRepo
  alias Mcp.Repos.Food, as: FoodRepo
  alias Mcp.Repos.Health, as: HealthRepo
  alias Mcp.Repos.Music, as: MusicRepo
  alias Mcp.Repos.Crm, as: CrmRepo
  alias Mcp.Repos.Parqet, as: ParqetRepo
  alias Mcp.Repos.Scalable, as: ScalableRepo
  alias Mcp.Repos.SyncDiagnostics, as: SyncDiagnosticsRepo

  # Every key DataSourcesLive reads off every source map — the common rendering contract.
  @source_keys ~w(mcp id name blurb source_type configured schedule direction
                  status_tracked last_run_at last_success_at last_error manage_url failure_history)a
  @oauth_keys ~w(connected token_expired token_expires_at scope)a
  @scheduled_sync_keys ~w(enabled)a
  @push_intake_keys ~w(enabled)a

  setup do
    h = Ecto.Adapters.SQL.Sandbox.start_owner!(HealthRepo, shared: true)
    p = Ecto.Adapters.SQL.Sandbox.start_owner!(ParqetRepo, shared: true)
    s = Ecto.Adapters.SQL.Sandbox.start_owner!(ScalableRepo, shared: true)
    m = Ecto.Adapters.SQL.Sandbox.start_owner!(MusicRepo, shared: true)
    e = Ecto.Adapters.SQL.Sandbox.start_owner!(EnvironmentRepo, shared: true)
    f = Ecto.Adapters.SQL.Sandbox.start_owner!(FoodRepo, shared: true)
    d = Ecto.Adapters.SQL.Sandbox.start_owner!(SyncDiagnosticsRepo, shared: true)
    c = Ecto.Adapters.SQL.Sandbox.start_owner!(CrmRepo, shared: true)
    Application.put_env(:mcp, :parqet_client_id, "test-client")

    on_exit(fn ->
      Application.delete_env(:mcp, :parqet_client_id)
      Application.delete_env(:mcp, :whoop_refresh_lock_trans)
      Application.put_env(:mcp, :lastfm_adapter_enabled, false)
      Application.delete_env(:mcp, :lastfm_username)
      Application.delete_env(:mcp, :lastfm_api_key)
      Ecto.Adapters.SQL.Sandbox.stop_owner(h)
      Ecto.Adapters.SQL.Sandbox.stop_owner(p)
      Ecto.Adapters.SQL.Sandbox.stop_owner(s)
      Ecto.Adapters.SQL.Sandbox.stop_owner(m)
      Ecto.Adapters.SQL.Sandbox.stop_owner(e)
      Ecto.Adapters.SQL.Sandbox.stop_owner(f)
      Ecto.Adapters.SQL.Sandbox.stop_owner(d)
      Ecto.Adapters.SQL.Sandbox.stop_owner(c)
    end)

    :ok
  end

  test "groups/0 separates display categories from canonical MCP contexts" do
    groups = DataSources.groups()

    assert [%{id: "health"}, %{id: "finance"}, %{id: "other"}] =
             Enum.map(groups, &Map.take(&1, [:id]))

    for g <- groups do
      assert is_binary(g.title) and is_binary(g.blurb)
      assert g.sources != []
    end

    health = Enum.find(groups, &(&1.id == "health"))
    assert Enum.map(health.sources, & &1.id) == ["whoop", "withings"]

    finance = Enum.find(groups, &(&1.id == "finance"))
    assert Enum.map(finance.sources, & &1.id) == ["parqet", "scalable"]
    assert Enum.map(finance.sources, & &1.mcp) == ["parqet", "scalable"]

    other = Enum.find(groups, &(&1.id == "other"))

    assert Enum.map(other.sources, & &1.id) == [
             "lastfm",
             "location-forecast",
             "weather",
             "vault-ingest",
             "chat-activity",
             "photo-analysis",
             "photo-archive",
             "openrouter-models"
           ]

    assert Enum.map(other.sources, & &1.mcp) == [
             "music",
             "environment",
             "environment",
             "email",
             "crm",
             "food",
             "food",
             "llm"
           ]
  end

  test "registry contains every fixed periodic remote integration" do
    assert DataSources.groups()
           |> Enum.flat_map(& &1.sources)
           |> Enum.map(& &1.id)
           |> MapSet.new() ==
             MapSet.new(
               ~w(whoop withings parqet scalable lastfm location-forecast weather vault-ingest chat-activity photo-analysis photo-archive openrouter-models)
             )
  end

  test "Scalable is an always-configured read-only hosted MCP connection" do
    source = source_in_groups("scalable")

    assert source.mcp == "scalable"
    assert source.source_type == :oauth
    assert source.configured
    refute source.connected
    refute source.status_tracked
    assert source.schedule == "live on demand"
    assert source.direction == :inbound

    assert source.details == [
             %{label: "transport", value: "hosted MCP · OAuth + PKCE"},
             %{label: "local access", value: "published read operations only"}
           ]

    assert %URI{path: "/oauth/scalable/start", query: "k=" <> key} =
             URI.parse(source.manage_url)

    assert Mcp.Scalable.OAuth.verify_connect_key(key) == :ok
    assert DataSources.disconnect("scalable", "scalable") == :ok
  end

  test "every source map carries the full rendering contract" do
    for g <- DataSources.groups(), src <- g.sources do
      assert MapSet.subset?(MapSet.new(@source_keys), MapSet.new(Map.keys(src))),
             "#{src.id} is missing keys: #{inspect(@source_keys -- Map.keys(src))}"

      assert is_binary(src.mcp) and is_binary(src.id) and is_binary(src.name)
      assert is_boolean(src.configured)
      assert is_binary(src.schedule) and src.schedule != ""
      assert src.direction in [:inbound, :outbound, :bidirectional]
      assert is_boolean(src.status_tracked)
      assert is_binary(src.manage_url)
      assert %{count: count, latest_at: latest_at} = src.failure_history
      assert is_integer(count) and count >= 0
      assert is_nil(latest_at) or is_integer(latest_at)

      case src.source_type do
        :oauth ->
          assert MapSet.subset?(MapSet.new(@oauth_keys), MapSet.new(Map.keys(src)))
          assert is_boolean(src.connected)

        :scheduled_sync ->
          assert MapSet.subset?(MapSet.new(@scheduled_sync_keys), MapSet.new(Map.keys(src)))
          assert is_boolean(src.enabled)

        :push_intake ->
          assert MapSet.subset?(MapSet.new(@push_intake_keys), MapSet.new(Map.keys(src)))
          assert is_boolean(src.enabled)
      end
    end
  end

  test "Chat activity keeps identity review out of the Data Sources contract" do
    previous = Application.get_env(:mcp, :beeper_ingest_token)

    on_exit(fn ->
      if previous do
        Application.put_env(:mcp, :beeper_ingest_token, previous)
      else
        Application.delete_env(:mcp, :beeper_ingest_token)
      end
    end)

    Application.delete_env(:mcp, :beeper_ingest_token)
    source = source_in_groups("chat-activity")
    refute source.configured
    assert source.manage_url == "/settings"
    refute Map.has_key?(source, :pending_review)
    refute Enum.any?(source.details, &(&1.label == "review queue"))

    Application.put_env(:mcp, :beeper_ingest_token, String.duplicate("a", 32))
    source = source_in_groups("chat-activity")
    assert source.configured
    assert source.manage_url == "/settings"
    refute Map.has_key?(source, :manage_label)
  end

  test "successful current status preserves bounded recent failure metadata" do
    now = System.system_time(:millisecond)

    assert {:ok, _failure} =
             Mcp.SyncFailures.record(%{
               mcp: "health",
               source_id: "whoop",
               resource: "cycles_workouts",
               outcome: "failed",
               summary: "upstream request failed",
               errors: [%{resource: "recovery", phase: "fetch", message: "HTTP 503"}],
               occurred_at: now
             })

    {:ok, _state} =
      HealthProviders.record_sync("whoop", "cycles_workouts", %{
        last_run_at: now + 1,
        last_success_at: now + 1,
        last_error: nil,
        last_row_count: 4
      })

    source = source_in_groups("whoop")

    assert source.last_error == nil
    assert source.last_outcome == :ok
    assert source.last_success_at == div(now + 1, 1_000)
    assert source.failure_history == %{count: 1, latest_at: now}
  end

  test "health owns the current partial outcome while diagnostics retain its history" do
    now = System.system_time(:millisecond)

    assert {:ok, _failure} =
             Mcp.SyncFailures.record(%{
               mcp: "health",
               source_id: "withings",
               resource: "measures_and_sleep",
               outcome: "partial",
               summary: "sleep fetch failed after measure rows were stored",
               errors: [%{resource: "sleep", phase: "fetch", message: "HTTP 503"}],
               row_count: 3,
               occurred_at: now
             })

    {:ok, _state} =
      HealthProviders.record_sync("withings", "measures_and_sleep", %{
        last_run_at: now,
        last_success_at: nil,
        last_error: "sleep fetch failed after measure rows were stored",
        last_row_count: 3
      })

    source = source_in_groups("withings")

    assert source.last_outcome == :partial
    assert source.last_error =~ "sleep fetch failed"
    assert source.failure_history == %{count: 1, latest_at: now}
  end

  test "Weather reports its historical cache window and durable Environment outcome" do
    Application.put_env(:mcp, :environment_sync_enabled, true)
    Application.put_env(:mcp, :environment_home_location, "Berlin, DE")
    Application.put_env(:mcp, :environment_reconcile_days_back, 7)
    Application.put_env(:mcp, :environment_reconcile_days_forward, 4)

    on_exit(fn ->
      Application.delete_env(:mcp, :environment_sync_enabled)
      Application.delete_env(:mcp, :environment_home_location)
      Application.delete_env(:mcp, :environment_reconcile_days_back)
      Application.delete_env(:mcp, :environment_reconcile_days_forward)
    end)

    {:ok, _state} =
      Environment.record_sync_state("weather", %{
        last_run_at: 12_000_000,
        last_success_at: 11_000_000,
        last_error: "Open-Meteo unavailable",
        last_row_count: 42
      })

    source = source_in_groups("weather")

    assert source.mcp == "environment"
    assert source.configured and source.enabled
    assert source.schedule == "every 6 hours"
    assert source.direction == :inbound
    assert source.account == "Berlin, DE"
    assert source.last_run_at == 12_000
    assert source.last_success_at == 11_000
    assert source.last_error == "Open-Meteo unavailable"
    assert source.last_outcome == :partial

    assert source.details == [
             %{label: "window", value: "7d history · completed days · missing hours only"}
           ]
  end

  test "Location forecast reports CalDAV status separately from Weather" do
    failure_at = System.system_time(:millisecond)

    previous =
      for key <- [
            :caldav_base_url,
            :caldav_username,
            :caldav_password,
            :environment_sync_enabled,
            :environment_home_location
          ],
          into: %{} do
        {key, Application.get_env(:mcp, key)}
      end

    Application.put_env(:mcp, :caldav_base_url, "https://calendar.example.test")
    Application.put_env(:mcp, :caldav_username, "owner")
    Application.put_env(:mcp, :caldav_password, "secret")
    Application.put_env(:mcp, :environment_sync_enabled, true)
    Application.put_env(:mcp, :environment_home_location, "Example City, XA")

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:mcp, key)
        {key, value} -> Application.put_env(:mcp, key, value)
      end)
    end)

    {:ok, _location_state} =
      Environment.record_sync_state("location", %{
        last_run_at: failure_at,
        last_success_at: failure_at - 3_000_000,
        last_error: "CalDAV calendar request failed",
        last_row_count: 24
      })

    {:ok, _weather_state} =
      Environment.record_sync_state("weather", %{
        last_run_at: failure_at + 1_000,
        last_success_at: failure_at + 1_000,
        last_error: nil,
        last_row_count: 48
      })

    assert {:ok, _failure} =
             Mcp.SyncFailures.record(%{
               mcp: "environment",
               source_id: "location-forecast",
               resource: "calendar_reconciliation",
               outcome: "partial",
               summary: "Location forecast sync completed with one error",
               errors: [%{phase: "calendar", message: "CalDAV calendar request failed"}],
               row_count: 24,
               occurred_at: failure_at
             })

    location = source_in_groups("location-forecast")
    weather = source_in_groups("weather")

    assert location.configured and location.enabled
    assert location.last_outcome == :partial
    assert location.last_error == "CalDAV calendar request failed"
    assert location.failure_history == %{count: 1, latest_at: failure_at}
    assert weather.last_outcome == :ok
    assert weather.last_error == nil
    assert weather.failure_history == %{count: 0, latest_at: nil}
  end

  test "sources without complete attempt ledgers report outcomes as untracked" do
    openrouter = source_in_groups("openrouter-models")
    archive = source_in_groups("photo-archive")
    ingest = source_in_groups("vault-ingest")

    refute openrouter.status_tracked
    refute archive.status_tracked
    refute ingest.status_tracked
    assert openrouter.last_run_at == nil
    assert openrouter.last_success_at == nil
  end

  test "food photo analysis exposes current state and retained safe failures" do
    now = System.system_time(:millisecond)
    previous_key = Application.get_env(:mcp, :openrouter_api_key)
    Application.put_env(:mcp, :openrouter_api_key, "configured-for-test")

    on_exit(fn ->
      if previous_key,
        do: Application.put_env(:mcp, :openrouter_api_key, previous_key),
        else: Application.delete_env(:mcp, :openrouter_api_key)
    end)

    FoodRepo.insert!(%Mcp.Food.Entry{
      logged_at: now,
      eaten_at: now,
      local_date: "2026-07-20",
      input_modality: "image",
      status: "failed",
      status_reason: "OpenRouter is temporarily rate limited"
    })

    assert {:ok, _failure} =
             Mcp.SyncFailures.record(%{
               mcp: "food",
               source_id: "photo-analysis",
               resource: "image_analysis",
               outcome: "failed",
               summary: "food photo analysis failed",
               errors: [%{phase: "pipeline", message: "OpenRouter is temporarily rate limited"}],
               occurred_at: now
             })

    source = source_in_groups("photo-analysis")

    assert source.configured and source.enabled
    assert source.status_tracked
    assert source.last_outcome == :failed
    assert source.last_error == "OpenRouter is temporarily rate limited"
    assert source.last_run_at == div(now, 1_000)
    assert source.details == [%{label: "pending", value: "0"}]
    assert source.failure_history == %{count: 1, latest_at: now}
  end

  test "Last.fm reports scheduled state and durable history progress without OAuth fields" do
    Application.put_env(:mcp, :lastfm_adapter_enabled, true)
    Application.put_env(:mcp, :lastfm_username, "example_listener")
    Application.put_env(:mcp, :lastfm_api_key, "must-not-leak")

    {:ok, _state} = Music.begin_backfill(1_600_000_000, username: "example_listener")

    {:ok, _state} =
      Music.put_sync_state("backfill", %{
        status: "running",
        next_page: 5,
        total_pages: 20,
        last_run_at: 10_000_000,
        last_success_at: 10_000_000
      })

    {:ok, _state} =
      Music.record_sync("incremental", %{
        status: "complete",
        last_run_at: 11_000_000,
        last_success_at: 11_000_000,
        last_error: nil
      })

    source = source_in_groups("lastfm")

    assert source.source_type == :scheduled_sync
    assert source.configured and source.enabled
    assert source.account == "example_listener"
    assert source.last_success_at == 11_000
    assert_in_delta source.sync.backfill.progress, 0.2, 0.001
    refute Map.has_key?(source, :connected)
    refute Map.has_key?(source, :token_expires_at)
    refute inspect(source) =~ "must-not-leak"

    {:ok, _state} =
      Music.record_sync("backfill", %{
        status: "error",
        last_run_at: 12_000_000,
        last_error: "rate limited"
      })

    assert source_in_groups("lastfm").last_error == "rate limited"
    assert DataSources.disconnect("music", "lastfm") == :error
  end

  test "seeded health tokens surface as connected in the registry view" do
    refute connected_in_groups?("whoop")

    {:ok, _} =
      HealthProviders.save_tokens(:whoop, %{
        access_token: "a",
        refresh_token: "r",
        expires_at: HealthProviders.now_ms() + 3_600_000,
        scope: "read:recovery"
      })

    assert connected_in_groups?("whoop")
  end

  test "disconnect/2 routes to the matching adapter and forgets its tokens" do
    {:ok, _} =
      HealthProviders.save_tokens(:withings, %{
        access_token: "a",
        refresh_token: "r",
        expires_at: HealthProviders.now_ms() + 3_600_000,
        scope: "s"
      })

    assert HealthProviders.connected?(:withings)
    assert DataSources.disconnect("health", "withings") == :ok
    refute HealthProviders.connected?(:withings)
  end

  test "a failed Whoop token lock does not report a successful disconnect" do
    {:ok, _} =
      HealthProviders.save_tokens(:whoop, %{
        access_token: "a",
        refresh_token: "r",
        expires_at: HealthProviders.now_ms() + 3_600_000,
        scope: "s"
      })

    Application.put_env(:mcp, :whoop_refresh_lock_trans, fn _lock_id, _fun -> :aborted end)

    assert DataSources.disconnect("health", "whoop") == :error
    assert HealthProviders.connected?(:whoop)
  end

  test "Parqet disconnect remains canonical after moving its card under Finance" do
    assert DataSources.disconnect("finance", "parqet") == :error
    assert DataSources.disconnect("parqet", "parqet") == :ok
  end

  test "disconnect/2 rejects unknown mcp/source pairs" do
    assert DataSources.disconnect("health", "nope") == :error
    assert DataSources.disconnect("nope", "whoop") == :error
    assert DataSources.disconnect(nil, nil) == :error
  end

  defp connected_in_groups?(id) do
    id
    |> source_in_groups()
    |> case do
      nil -> false
      src -> src.connected
    end
  end

  defp source_in_groups(id) do
    DataSources.groups()
    |> Enum.flat_map(& &1.sources)
    |> Enum.find(&(&1.id == id))
  end
end
