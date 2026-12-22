defmodule Mcp.EnvironmentHomeTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Environment
  alias Mcp.Environment.Home
  alias Mcp.Environment.Home.Candidate
  alias Mcp.Environment.{LocationProvider, Provider, Sync}
  alias Mcp.Repos.Environment, as: Repo

  @config_keys [
    :environment_geocode,
    :environment_home_location,
    :environment_sync_enabled,
    :caldav_base_url,
    :caldav_username,
    :caldav_password
  ]

  setup do
    owners =
      for repo <- [Repo, Mcp.Repos.Oban, Mcp.Repos.Approvals] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous = Map.new(@config_keys, &{&1, Application.fetch_env(:mcp, &1)})

    Enum.each(@config_keys, &Application.delete_env(:mcp, &1))

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)

      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  describe "preview/2" do
    test "normalizes the country suffix and returns at most five deterministic candidates" do
      parent = self()

      geocode = fn query, country_code ->
        send(parent, {:geocode, query, country_code})

        {:ok,
         [
           place("z", "Zulu"),
           place("e", "Echo"),
           place("d", "Delta"),
           place("c", "Charlie"),
           place("b", "Bravo"),
           place("a", "Alpha")
         ]}
      end

      assert {:ok, preview} = Home.preview("  Sample City, xb  ", geocode: geocode)
      assert_received {:geocode, "Sample City", "XB"}

      assert preview.query == "Sample City, xb"
      assert preview.ambiguous?
      assert preview.truncated?

      assert Enum.map(preview.candidates, & &1.canonical_label) == [
               "Alpha",
               "Bravo",
               "Charlie",
               "Delta",
               "Echo"
             ]

      assert Enum.all?(preview.candidates, &match?(%Candidate{}, &1))

      assert preview.candidates
             |> hd()
             |> Map.from_struct()
             |> Map.keys()
             |> Enum.sort() ==
               [
                 :canonical_label,
                 :country_code,
                 :latitude,
                 :longitude,
                 :provider,
                 :provider_id,
                 :timezone
               ]
    end

    test "reports ambiguity without choosing or persisting a candidate" do
      assert {:ok, preview} =
               Home.preview("Springfield",
                 geocode: fn "Springfield", nil ->
                   {:ok, [place("one", "Springfield, One"), place("two", "Springfield, Two")]}
                 end
               )

      assert preview.ambiguous?
      assert length(preview.candidates) == 2
      assert Home.current() == nil
      assert Environment.list_places() == []
    end

    test "rejects empty, non-string, oversized, and invalid country inputs before geocoding" do
      geocode = fn _, _ -> flunk("invalid input must not reach the geocoder") end

      assert {:error, :empty} = Home.preview(" \n\t ", geocode: geocode)
      assert {:error, :invalid_query} = Home.preview(nil, geocode: geocode)
      assert {:error, :invalid_query} = Home.preview(<<255>>, geocode: geocode)

      assert {:error, :too_long} =
               Home.preview(String.duplicate("x", 201), geocode: geocode)

      assert {:error, :invalid_country_code} =
               Home.preview("Sample City", geocode: geocode, country_code: "XXX")

      assert {:error, :invalid_options} = Home.preview("Sample City", %{})
    end

    test "supports an explicit country and removes no ordinary comma suffix" do
      parent = self()

      assert {:ok, _preview} =
               Home.preview("District, Sample City",
                 country_code: "xb",
                 geocode: fn query, country_code ->
                   send(parent, {:geocode, query, country_code})
                   {:ok, [place("sample", "Sample City")]}
                 end
               )

      assert_received {:geocode, "District, Sample City", "XB"}
    end

    test "distinguishes no match, provider failure, exceptions, and malformed replies" do
      assert {:error, :not_found} =
               Home.preview("Missing", geocode: fn _, _ -> {:ok, []} end)

      assert {:error, {:geocoder_failed, "temporary outage"}} =
               Home.preview("Sample", geocode: fn _, _ -> {:error, "temporary outage"} end)

      assert {:error, {:geocoder_failed, "boom"}} =
               Home.preview("Sample", geocode: fn _, _ -> raise "boom" end)

      assert {:error, :invalid_geocoder_response} =
               Home.preview("Sample", geocode: fn _, _ -> {:ok, %{}} end)

      assert {:error, :invalid_geocoder_response} =
               Home.preview("Sample",
                 geocode: fn _, _ ->
                   {:ok, [Map.delete(place("sample", "Sample"), :provider_id)]}
                 end
               )
    end

    test "rejects invalid coordinates, timezone, and oversized provider fields" do
      invalid_candidates = [
        %{place("bad-lat", "Bad latitude") | latitude: 91},
        %{place("bad-lon", "Bad longitude") | longitude: -181},
        %{place("bad-tz", "Bad timezone") | timezone: "Mars/Olympus"},
        %{place("bad-provider", "Bad provider") | provider: String.duplicate("p", 101)},
        %{place("bad-id", "Bad id") | provider_id: String.duplicate("i", 201)},
        %{place("bad-label", "Bad label") | display_name: <<255>>, name: <<255>>}
      ]

      Enum.each(invalid_candidates, fn candidate ->
        assert {:error, :invalid_geocoder_response} =
                 Home.preview("Invalid", geocode: fn _, _ -> {:ok, [candidate]} end)
      end)
    end

    test "rejects an unexpectedly unbounded geocoder response" do
      candidates =
        for index <- 1..51 do
          place("place-#{index}", "Place #{index}")
        end

      assert {:error, :invalid_geocoder_response} =
               Home.preview("Too many", geocode: fn _, _ -> {:ok, candidates} end)
    end
  end

  describe "set/2" do
    test "persists the selected candidate as sole home and audits metadata only" do
      old_home = persist_home!("old", "Old Home")
      parent = self()
      candidate = preview_one!("New Home")

      audit = fn actor, action, target ->
        send(parent, {:audit, actor, action, target})
        :ok
      end

      assert {:ok, result} = Home.set(candidate, actor: "owner", audit: audit)
      assert result.audit == :ok
      assert result.queue == %{location: :disabled, weather: :disabled}
      assert result.home.canonical_label == "New Home"
      assert result.home.home
      refute Environment.get_place(old_home.id).home
      assert Home.current().id == result.home.id

      assert_received {:audit, "owner", "environment_home_set", "environment.home"}
      refute_received {:audit, _, _, "New Home"}
    end

    test "the default audit chain contains no home label or coordinates" do
      assert {:ok, %{audit: :ok}} =
               Home.set(preview_one!("Private Home"), actor: "console:owner")

      assert [entry] =
               Mcp.Repos.Approvals.all(Mcp.Approvals.ConsoleAuditEntry)

      assert entry.actor == "console:owner"
      assert entry.action == "environment_home_set"
      assert entry.target == "environment.home"
      refute entry.target =~ "Private Home"
      refute entry.target =~ "10.43"
      refute entry.target =~ "-20.87"
    end

    test "rejects ordinary maps, missing actors, and modified preview structs" do
      candidate = preview_one!("Sample Home")

      assert {:error, :invalid_candidate} =
               Home.set(Map.from_struct(candidate), actor: "owner")

      assert {:error, :invalid_actor} = Home.set(candidate)
      assert {:error, :invalid_actor} = Home.set(candidate, actor: " ")
      assert {:error, :invalid_options} = Home.set(candidate, %{})

      modified = %{candidate | canonical_label: String.duplicate("x", 241)}
      assert {:error, :invalid_candidate} = Home.set(modified, actor: "owner")
      assert Home.current() == nil
    end

    test "queues location first and delayed weather when both integrations are configured" do
      parent = self()
      Application.put_env(:mcp, :environment_sync_enabled, true)
      Application.put_env(:mcp, :caldav_base_url, "https://calendar.example.test")
      Application.put_env(:mcp, :caldav_username, "owner")
      Application.put_env(:mcp, :caldav_password, "secret")

      enqueue = fn kind, args, delay ->
        send(parent, {:enqueue, kind, args, delay})
        {:ok, %{kind: kind}}
      end

      assert {:ok, result} =
               Home.set(preview_one!("Sample Home"),
                 actor: "owner",
                 audit: fn _, _, _ -> :ok end,
                 enqueue: enqueue
               )

      assert result.queue == %{location: :queued, weather: :queued}
      assert_received {:enqueue, :location, %{"force" => true}, 0}
      assert_received {:enqueue, :weather, %{"force" => true}, 30}
    end

    test "queues weather immediately and reports Location as unconfigured without CalDAV" do
      parent = self()
      Application.put_env(:mcp, :environment_sync_enabled, true)

      enqueue = fn kind, args, delay ->
        send(parent, {:enqueue, kind, args, delay})
        :ok
      end

      assert {:ok, result} =
               Home.set(preview_one!("Sample Home"),
                 actor: "owner",
                 audit: fn _, _, _ -> :ok end,
                 enqueue: enqueue
               )

      assert result.queue == %{location: :not_configured, weather: :queued}
      refute_received {:enqueue, :location, _, _}
      assert_received {:enqueue, :weather, %{"force" => true}, 0}
    end

    test "the default queue writes ordered, bounded Oban jobs" do
      Application.put_env(:mcp, :environment_sync_enabled, true)
      Application.put_env(:mcp, :caldav_base_url, "https://calendar.example.test")
      Application.put_env(:mcp, :caldav_username, "owner")
      Application.put_env(:mcp, :caldav_password, "secret")

      assert {:ok, %{queue: %{location: :queued, weather: :queued}}} =
               Home.set(preview_one!("Sample Home"),
                 actor: "owner",
                 audit: fn _, _, _ -> :ok end
               )

      assert [location] = all_enqueued(worker: Mcp.Environment.LocationSyncWorker)
      assert [weather] = all_enqueued(worker: Mcp.Environment.SyncWorker)
      assert location.args == %{"force" => true}
      assert weather.args == %{"force" => true}
      assert DateTime.diff(weather.scheduled_at, location.scheduled_at, :second) in 29..31
    end

    test "returns audit and queue failures without undoing the persisted setting" do
      Application.put_env(:mcp, :environment_sync_enabled, true)

      assert {:ok, result} =
               Home.set(preview_one!("Durable Home"),
                 actor: "owner",
                 audit: fn _, _, _ -> raise "audit unavailable" end,
                 enqueue: fn :weather, _, _ -> {:error, "queue unavailable"} end
               )

      assert result.audit == {:error, "audit unavailable"}
      assert result.queue.location == :not_configured
      assert result.queue.weather == {:error, "queue unavailable"}
      assert Home.current().canonical_label == "Durable Home"
    end
  end

  describe "persisted authority and bootstrap" do
    test "a persisted home wins over a changed environment query without geocoding" do
      home = persist_home!("persisted", "Persisted Home")
      Application.put_env(:mcp, :environment_home_location, "Different Place, XB")

      assert {:ok, returned} =
               Home.ensure(geocode: fn _, _ -> flunk("persisted home must not be geocoded") end)

      assert returned.id == home.id
      assert Home.configured?()
      assert Home.account_label() == "Persisted Home"
      assert Provider.source().configured
      assert Provider.source().account == "Persisted Home"
    end

    test "the environment query bootstraps once and is then no longer authoritative" do
      parent = self()
      Application.put_env(:mcp, :environment_home_location, "Bootstrap City, xb")

      geocode = fn query, country_code ->
        send(parent, {:geocode, query, country_code})
        {:ok, [place("bootstrap", "Bootstrap City")]}
      end

      assert {:ok, home} = Home.ensure(geocode: geocode)
      assert home.home
      assert home.canonical_label == "Bootstrap City"
      assert_received {:geocode, "Bootstrap City", "XB"}

      Application.put_env(:mcp, :environment_home_location, "Changed City, YC")

      assert {:ok, same_home} =
               Home.ensure(geocode: fn _, _ -> flunk("bootstrap runs only once") end)

      assert same_home.id == home.id
      assert Home.account_label() == "Bootstrap City"
    end

    test "a late bootstrap lookup cannot overwrite a Console-selected home" do
      parent = self()
      Application.put_env(:mcp, :environment_home_location, "Bootstrap City, XB")

      bootstrap_pid =
        start_supervised!(
          {Task,
           fn ->
             result =
               Home.ensure(
                 geocode: fn "Bootstrap City", "XB" ->
                   send(parent, {:bootstrap_geocode_started, self()})

                   receive do
                     :release_bootstrap ->
                       {:ok, [place("bootstrap", "Bootstrap Home")]}
                   end
                 end
               )

             send(parent, {:bootstrap_result, self(), result})
           end}
        )

      monitor = Process.monitor(bootstrap_pid)
      assert_receive {:bootstrap_geocode_started, ^bootstrap_pid}

      selected = preview_one!("Console Home")

      assert {:ok, %{home: console_home}} =
               Home.set(selected,
                 actor: "console:owner",
                 audit: fn _, _, _ -> :ok end
               )

      send(bootstrap_pid, :release_bootstrap)

      assert_receive {:bootstrap_result, ^bootstrap_pid, {:ok, returned_home}}
      assert_receive {:DOWN, ^monitor, :process, ^bootstrap_pid, :normal}

      assert returned_home.id == console_home.id
      assert Home.current().id == console_home.id
      assert Home.current().canonical_label == "Console Home"
      assert Environment.find_place("open_meteo", "bootstrap") == nil
    end

    test "bootstrap uses deterministic candidate ordering and reports empty and failed lookups" do
      Application.put_env(:mcp, :environment_home_location, "Ambiguous, XB")

      assert {:ok, selected} =
               Home.ensure(
                 geocode: fn _, _ ->
                   {:ok, [place("z", "Zulu"), place("a", "Alpha")]}
                 end
               )

      assert selected.canonical_label == "Alpha"

      Repo.delete_all(Environment.Place)
      Application.put_env(:mcp, :environment_home_location, "Missing, XB")

      assert {:error, "home location could not be resolved"} =
               Home.ensure(geocode: fn _, _ -> {:ok, []} end)

      assert {:error, "home location could not be resolved: provider unavailable"} =
               Home.ensure(geocode: fn _, _ -> {:error, "provider unavailable"} end)
    end

    test "without a persisted home, blank or oversized bootstrap values are not configuration" do
      assert Home.bootstrap_query() == nil
      refute Home.configured?()
      assert {:error, "environment home location is not configured"} = Home.ensure()

      Application.put_env(:mcp, :environment_home_location, "  ")
      refute Home.configured?()

      Application.put_env(:mcp, :environment_home_location, String.duplicate("x", 201))
      refute Home.configured?()
      assert Home.account_label() == nil
    end

    test "Location provider also uses persisted home authority" do
      persist_home!("persisted", "Persisted Home")
      Application.delete_env(:mcp, :environment_home_location)
      Application.put_env(:mcp, :caldav_base_url, "https://calendar.example.test")
      Application.put_env(:mcp, :caldav_username, "owner")
      Application.put_env(:mcp, :caldav_password, "secret")

      source = LocationProvider.source()

      assert source.configured
      assert source.account == "Persisted Home"
    end

    test "scheduled reconciliation self-gates from persisted home without the bootstrap env" do
      home = persist_home!("persisted", "Persisted Home")
      Application.delete_env(:mcp, :environment_home_location)
      Application.put_env(:mcp, :environment_sync_enabled, true)
      Application.put_env(:mcp, :caldav_base_url, "https://calendar.example.test")
      Application.put_env(:mcp, :caldav_username, "owner")
      Application.put_env(:mcp, :caldav_password, "secret")

      calendar = fn _range ->
        {:ok, %{complete?: true, calendar_results: [], events: []}}
      end

      assert {:ok, %{status: :ok, location_hours: 24}} =
               Sync.reconcile_locations(
                 now: ~U[2000-01-07 12:00:00Z],
                 timezone: "Etc/UTC",
                 from: ~D[2000-01-07],
                 to: ~D[2000-01-07],
                 calendar: calendar,
                 geocode: fn _, _ -> flunk("persisted home must not be geocoded") end
               )

      assert Environment.get_location_hour(~U[2000-01-07 10:00:00Z]).place_id == home.id
    end
  end

  defp preview_one!(label) do
    assert {:ok, %{candidates: [candidate], ambiguous?: false}} =
             Home.preview(label, geocode: fn _, _ -> {:ok, [place("preview", label)]} end)

    candidate
  end

  defp persist_home!(id, label) do
    assert {:ok, home} =
             Environment.upsert_place(
               place(id, label)
               |> Map.put(:canonical_label, label)
               |> Map.put(:home, true)
             )

    home
  end

  defp place(id, label) do
    %{
      provider: "open_meteo",
      provider_id: id,
      name: label,
      display_name: label,
      country_code: "XB",
      latitude: 10.43,
      longitude: -20.87,
      timezone: "Etc/UTC"
    }
  end
end
