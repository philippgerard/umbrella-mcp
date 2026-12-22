defmodule Mcp.TimelineTest do
  @moduledoc """
  Timeline (derived cross-context day view): per-day aggregation across the
  health/food/bank/logbook/zettel/calendar/crm contexts, range windows, and the
  sources_skipped degradation when a source fails.
  """
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers
  alias Mcp.Tools

  # 2026-06-15 in Europe/Berlin (the test :local_tz) is UTC+2, so the local day
  # covers [2026-06-14 22:00, 2026-06-15 22:00) UTC — what the zettel/utc rows
  # below are pinned against.
  @day "2026-06-15"

  setup do
    owners =
      for repo <- [
            Mcp.Repos.Health,
            Mcp.Repos.Mood,
            Mcp.Repos.Food,
            Mcp.Repos.Bank,
            Mcp.Repos.Logbook,
            Mcp.Repos.Zettel,
            Mcp.Repos.Crm,
            Mcp.Repos.Documents,
            Mcp.Repos.Environment
          ] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    # Hermeticity: shell CALDAV_* config must not send tests to a real server —
    # calendar is exercised via the :caldav_request seam only.
    caldav_keys = [:caldav_base_url, :caldav_username, :caldav_password, :caldav_request]
    prev = Map.new(caldav_keys, &{&1, Application.get_env(:mcp, &1)})
    Enum.each(caldav_keys, &Application.delete_env(:mcp, &1))

    on_exit(fn ->
      Enum.each(caldav_keys, fn k ->
        case prev[k] do
          nil -> Application.delete_env(:mcp, k)
          v -> Application.put_env(:mcp, k, v)
        end
      end)

      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  # ── seed helpers (public context writes where they exist) ────────────────────

  defp seed_activity(date, kcal) do
    Mcp.Health.upsert_activity(%{
      "source" => "test",
      "source_event_id" => "act-#{date}-#{kcal}",
      "started_at" => "#{date}T07:00:00Z",
      "ended_at" => "#{date}T08:00:00Z",
      "local_date" => date,
      "activity_kind" => "strength",
      "active_kcal" => kcal,
      "raw_payload" => %{"secret" => "blob"}
    })
  end

  defp seed_biometric(date) do
    Mcp.Health.upsert_biometric_daily(
      %{
        "source" => "whoop",
        "local_date" => date,
        "sleep_minutes" => 420,
        "recovery_score" => 66
      },
      provider_compatibility: true
    )
  end

  defp seed_food(date, kcal, notes) do
    {:ok, dt, _} = DateTime.from_iso8601("#{date}T10:00:00Z")

    Mcp.Repos.Food.insert!(%Mcp.Food.Entry{
      logged_at: DateTime.to_unix(dt, :millisecond),
      eaten_at: DateTime.to_unix(dt, :millisecond),
      local_date: date,
      input_modality: "text",
      status: "analyzed",
      notes: notes,
      total_kcal: kcal
    })
  end

  defp seed_bank_txn(ref, date, cents, merchant) do
    Mcp.Repos.Bank.insert!(%Mcp.Bank.Transaction{
      account_uid: "acc-1",
      entry_reference: ref,
      booking_date: date,
      amount_cents: cents,
      currency: "EUR",
      status: "BOOK",
      creditor_name: merchant,
      raw_json: ~s({"x":1}),
      fetched_at: "#{date}T12:00:00Z"
    })
  end

  defp seed_bank_account do
    Mcp.Repos.Bank.insert!(%Mcp.Bank.Session{
      session_id: "sess-1",
      aspsp_name: "Test Bank",
      aspsp_country: "DE",
      psu_type: "personal",
      created_at: "2026-06-01",
      status: "active"
    })

    Mcp.Repos.Bank.insert!(%Mcp.Bank.Account{
      uid: "acc-1",
      session_id: "sess-1",
      name: "Checking",
      currency: "EUR",
      iban: "DE00"
    })
  end

  # log_date / created_at default to UTC "now" in the public writes, so pin
  # explicit dates for deterministic day bucketing.
  defp seed_logbook(date, agent, content) do
    # created_at pinned to 12:00 UTC = mid local day in Berlin, so the row's
    # creation instant unambiguously belongs to `date` under the created_at
    # window that entries_between filters on.
    Mcp.Repos.Logbook.query!(
      "INSERT INTO log_entries (agent, content, log_date, created_at) VALUES (?, ?, ?, ?)",
      [agent, content, date, "#{date} 12:00:00"]
    )
  end

  defp seed_zettel(created_at_utc, content) do
    Mcp.Repos.Zettel.query!(
      "INSERT INTO notes (from_agent, to_agent, content, created_at) VALUES ('lethe', '*', ?, ?)",
      [content, created_at_utc]
    )
  end

  defp seed_environment(date) do
    {:ok, place} =
      Mcp.Environment.upsert_place(%{
        canonical_label: "Vienna, Austria",
        country_code: "AT",
        latitude: 48.2082,
        longitude: 16.3738,
        timezone: "Europe/Vienna",
        provider: "open_meteo",
        provider_id: "vienna"
      })

    {:ok, _day} =
      Mcp.Environment.upsert_environment_day(%{
        local_date: date,
        primary_place_id: place.id,
        locations: [%{"place_id" => place.id, "label" => "Vienna, Austria", "hours" => 24}],
        sunshine_hours: 8.5,
        temperature_min_c: 15.0,
        temperature_mean_c: 20.0,
        temperature_max_c: 25.0,
        european_aqi_mean: 32.0,
        european_aqi_max: 45.0,
        grass_pollen_max_grains_m3: 3.0,
        location_hours: 24,
        weather_hours: 24,
        air_quality_hours: 24,
        pollen_hours: 24,
        missing: [],
        provider: "open_meteo",
        attribution: Mcp.Environment.OpenMeteo.attribution(),
        modeled: true
      })
  end

  defp seed_full_day(date) do
    seed_activity(date, 350)
    seed_biometric(date)
    seed_food(date, 500.0, "Lunch at desk")
    seed_bank_account()
    seed_bank_txn("e1", date, -1250, "GROCER")
    seed_logbook(date, "lethe", "reviewed the deploy")
    seed_zettel("#{date} 10:00:00", "note from that day")
    seed_environment(date)
  end

  # ── get_day ──────────────────────────────────────────────────────────────────

  test "get_day aggregates all sources for the local day, compact rows only" do
    seed_full_day(@day)

    caller = %{
      "source" => "mcp:timeline-test",
      "recorded_by" => "owner",
      "connection_id" => "timeline-test"
    }

    assert {:ok, _} =
             Mcp.Health.report_symptom(
               %{
                 "symptom" => "headache",
                 "severity" => 4,
                 "observed_at" => "#{@day}T12:00:00Z",
                 "client_request_id" => "timeline-symptom-confirmed"
               },
               caller
             )

    assert {:ok, _} =
             Mcp.Health.observe_symptom(
               %{
                 "symptom" => "nausea",
                 "confidence" => 0.6,
                 "observed_at" => "#{@day}T13:00:00Z",
                 "client_request_id" => "timeline-symptom-unconfirmed"
               },
               caller
             )

    assert {:ok, _} =
             Mcp.Mood.report(
               %{
                 "valence" => 4,
                 "labels" => ["Sad"],
                 "observed_at" => "#{@day}T14:00:00Z",
                 "client_request_id" => "timeline-mood-confirmed"
               },
               caller
             )

    assert {:ok, _} =
             Mcp.Mood.observe(
               %{
                 "labels" => ["anxious"],
                 "confidence" => 0.7,
                 "observed_at" => "#{@day}T15:00:00Z",
                 "client_request_id" => "timeline-mood-unconfirmed"
               },
               caller
             )

    assert {:ok, %{"date" => @day, "sources" => sources} = res} =
             call_tool(Tools.TimelineGetDay, %{date: @day})

    # health: activity + daily biometric + confirmed symptom, no inferred symptom
    assert [activity, biometric, symptom] = Enum.sort_by(sources["health"], & &1["type"])
    assert activity["type"] == "activity"
    assert activity["kind"] == "strength"
    assert activity["active_kcal"] == 350.0
    refute Map.has_key?(activity, "raw_payload")
    assert biometric["type"] == "biometric"
    assert biometric["sleep_minutes"] == 420.0
    assert biometric["recovery_score"] == 66.0
    refute Map.has_key?(biometric, "raw_payload")
    assert symptom["type"] == "symptom"
    assert symptom["symptom"] == "headache"
    assert symptom["canonical_symptom"] == "headache"
    assert symptom["normalization_status"] == "accepted"

    assert [mood] = sources["mood"]
    assert mood["labels"] == ["Sad"]
    assert mood["canonical_labels"] == ["sadness"]
    assert mood["normalization_review_count"] == 0
    assert mood["valence"] == 4.0

    # food: compact label/kcal/time (10:00Z = 12:00 in Europe/Berlin)
    assert [food] = sources["food"]
    assert food["label"] == "Lunch at desk"
    assert food["kcal"] == 500.0
    assert food["time"] == "12:00"

    # bank / logbook / zettel
    assert [txn] = sources["bank"]
    assert txn["merchant"] == "GROCER"
    assert txn["amount_cents"] == -1250
    assert txn["account"] == "Checking"

    assert [log] = sources["logbook"]
    assert log["agent"] == "lethe"
    assert log["content"] == "reviewed the deploy"

    assert [note] = sources["zettel"]
    assert note["content"] == "note from that day"

    assert [environment] = sources["environment"]
    assert environment["location"]["primary"]["label"] == "Vienna, Austria"
    assert environment["weather"]["sunshine_hours"] == 8.5

    assert environment["weather"]["temperature_c"] == %{
             "min" => 15.0,
             "mean" => 20.0,
             "max" => 25.0
           }

    assert environment["air_quality"]["european_aqi"]["max"] == 45.0
    assert environment["pollen"]["grass_max_grains_m3"] == 3.0

    # calendar unconfigured -> skipped with a reason, not an error
    assert sources["calendar"] == []
    assert [%{"source" => "calendar", "reason" => reason}] = res["sources_skipped"]
    assert reason =~ "not configured"
  end

  test "get_day defaults to today and only includes that day's rows" do
    seed_full_day(@day)

    # neighbors on other days must not leak in
    seed_food("2026-06-14", 900.0, "Yesterday dinner")
    seed_bank_txn("e0", "2026-06-14", -999, "ACME")
    seed_logbook("2026-06-16", "lethe", "tomorrow entry")
    # 23:30 UTC on the 15th is already 01:30 local on the 16th
    seed_zettel("2026-06-15 23:30:00", "late note -> next local day")

    assert {:ok, %{"sources" => sources}} = call_tool(Tools.TimelineGetDay, %{date: @day})
    assert Enum.map(sources["food"], & &1["label"]) == ["Lunch at desk"]
    assert Enum.map(sources["bank"], & &1["merchant"]) == ["GROCER"]
    assert Enum.map(sources["logbook"], & &1["content"]) == ["reviewed the deploy"]
    assert Enum.map(sources["zettel"], & &1["content"]) == ["note from that day"]

    assert {:ok, %{"sources" => next}} = call_tool(Tools.TimelineGetDay, %{date: "2026-06-16"})
    assert Enum.map(next["zettel"], & &1["content"]) == ["late note -> next local day"]

    # no date -> today in LOCAL_TZ
    assert {:ok, %{"date" => today}} = call_tool(Tools.TimelineGetDay, %{})
    assert today == Date.to_iso8601(Mcp.Timeline.today_local())

    assert {:error, msg} = call_tool(Tools.TimelineGetDay, %{date: "junk"})
    assert msg =~ "Invalid date"
  end

  # ── get_range ────────────────────────────────────────────────────────────────

  test "get_range returns one day map per day and caps rows per source" do
    seed_full_day(@day)
    seed_logbook(@day, "lethe", "entry two")
    seed_logbook(@day, "lethe", "entry three")

    assert {:ok, %{"from" => "2026-06-14", "to" => @day, "days" => [d1, d2]}} =
             call_tool(Tools.TimelineGetRange, %{
               from: "2026-06-14",
               to: @day,
               per_source_limit: 2
             })

    assert d1["date"] == "2026-06-14"
    assert Enum.all?(d1["sources"], fn {_src, rows} -> rows == [] end)

    assert d2["date"] == @day
    assert length(d2["sources"]["logbook"]) == 2
    assert [_] = d2["sources"]["food"]
  end

  test "get_range groups the batched bank read per day and caps rows PER DAY, not per range" do
    seed_bank_account()

    Mcp.Repos.Bank.insert!(%Mcp.Bank.Account{
      uid: "acc-2",
      session_id: "sess-1",
      name: "Savings",
      currency: "EUR"
    })

    seed_bank_txn("d1-a", "2026-06-14", -100, "GROCER")
    seed_bank_txn("d1-b", "2026-06-14", -200, "DELI")
    seed_bank_txn("d2-a", @day, -300, "BAKERY")
    seed_bank_txn("d2-b", @day, -400, "KIOSK")

    Mcp.Repos.Bank.insert!(%Mcp.Bank.Transaction{
      account_uid: "acc-2",
      entry_reference: "d2-c",
      booking_date: @day,
      amount_cents: -500,
      currency: "EUR",
      status: "BOOK",
      creditor_name: "PHARMACY",
      raw_json: ~s({"x":1}),
      fetched_at: "#{@day}T12:00:00Z"
    })

    seed_bank_txn("d3-a", "2026-06-16", -600, "GYM")

    # per-day grouping: each day sees exactly its own booking date's rows,
    # accounts in list order (Checking before Savings)
    assert {:ok, %{"days" => [d1, d2, d3]}} =
             call_tool(Tools.TimelineGetRange, %{from: "2026-06-14", to: "2026-06-16"})

    assert d1["date"] == "2026-06-14"

    assert d1["sources"]["bank"] |> Enum.map(& &1["merchant"]) |> Enum.sort() ==
             ["DELI", "GROCER"]

    assert d2["date"] == @day

    assert Enum.map(d2["sources"]["bank"], & &1["account"]) ==
             ["Checking", "Checking", "Savings"]

    assert d2["sources"]["bank"] |> Enum.map(& &1["merchant"]) |> Enum.sort() ==
             ["BAKERY", "KIOSK", "PHARMACY"]

    assert d3["date"] == "2026-06-16"
    assert [%{"merchant" => "GYM", "account" => "Checking"}] = d3["sources"]["bank"]

    # the 1-day get_day path is exactly the same read (range default limit 20)
    assert Mcp.Timeline.day(~D[2026-06-15], 20) == d2

    # per_source_limit caps PER DAY, not per range: every day still has a row
    assert {:ok, %{"days" => [c1, c2, c3]}} =
             call_tool(Tools.TimelineGetRange, %{
               from: "2026-06-14",
               to: "2026-06-16",
               per_source_limit: 1
             })

    assert [c1_row] = c1["sources"]["bank"]
    assert c1_row["merchant"] in ["GROCER", "DELI"]
    # the first account (by name) wins the day cap
    assert [%{"account" => "Checking"} = c2_row] = c2["sources"]["bank"]
    assert c2_row["merchant"] in ["BAKERY", "KIOSK"]
    assert [%{"merchant" => "GYM"}] = c3["sources"]["bank"]
  end

  test "range fetches each calendar once and buckets occurrences by overlapping local day" do
    base = "https://dav.example.test/"
    owner = self()
    Application.put_env(:mcp, :caldav_base_url, base)
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")

    Application.put_env(:mcp, :caldav_request, fn method, url, _headers, body ->
      send(owner, {:calendar_request, method, url})

      response =
        case method do
          "PROPFIND" ->
            if body =~ "calendar-home-set" do
              dav_xml("/", "<c:calendar-home-set><d:href>/</d:href></c:calendar-home-set>")
            else
              dav_xml("/events/", "<d:resourcetype><c:calendar/></d:resourcetype>")
            end

          "REPORT" ->
            dav_xml("/events/test.ics", "<c:calendar-data>#{range_ical()}</c:calendar-data>")
        end

      {:ok, %Finch.Response{status: 207, body: response}}
    end)

    # Europe/Berlin skips an hour on March 29. DTEND at local midnight is exclusive.
    assert {:ok, %{"days" => days}} = Mcp.Timeline.range(~D[2026-03-28], ~D[2026-03-30], 3)

    assert Enum.map(days, fn day -> Enum.map(day["sources"]["calendar"], & &1["summary"]) end) ==
             [
               ["Daily", "Overnight"],
               ["Overnight", "All day", "Daily"],
               ["Midnight", "Daily"]
             ]

    assert_received {:calendar_request, "PROPFIND", ^base}
    assert_received {:calendar_request, "PROPFIND", ^base}
    events_url = base <> "events/"
    assert_received {:calendar_request, "REPORT", ^events_url}
    refute_received {:calendar_request, _, _}
  end

  for leaf_status <- [207, 503] do
    @tag leaf_status: leaf_status
    test "split range uses complete daily reads and marks only failed windows (HTTP #{leaf_status})",
         %{leaf_status: leaf_status} do
      Application.put_env(:mcp, :caldav_base_url, "https://dav.example.test/")
      Application.put_env(:mcp, :caldav_username, "user")
      Application.put_env(:mcp, :caldav_password, "pass")

      Application.put_env(:mcp, :caldav_request, fn method, url, _headers, body ->
        empty = ~s(<d:multistatus xmlns:d="DAV:"/>)
        collection = "<d:resourcetype><c:calendar/></d:resourcetype>"

        event = fn summary ->
          ical = """
          BEGIN:VCALENDAR
          BEGIN:VEVENT
          UID:sample
          SUMMARY:#{summary}
          DTSTART:20260328T090000Z
          DTEND:20260330T090000Z
          END:VEVENT
          END:VCALENDAR
          """

          dav_xml("/objects/example.ics", "<c:calendar-data>#{ical}</c:calendar-data>")
        end

        {status, xml} =
          cond do
            method == "PROPFIND" and body =~ "calendar-home-set" ->
              {207, dav_xml("/", "<c:calendar-home-set><d:href>/</d:href></c:calendar-home-set>")}

            method == "PROPFIND" ->
              both =
                String.replace(
                  dav_xml("/healthy/", collection),
                  "</d:multistatus>",
                  "<d:response><d:href>/limited/</d:href><d:propstat><d:prop>#{collection}</d:prop></d:propstat></d:response></d:multistatus>"
                )

              {207, both}

            String.ends_with?(url, "/healthy/") ->
              {207, event.("Healthy sibling")}

            body =~ "20260327T225959Z" and body =~ "20260330T000000Z" ->
              marker =
                "<d:response><d:href>/limited/</d:href><d:error><d:number-of-matches-within-limits/></d:error></d:response>"

              {207,
               String.replace(
                 event.("Partial snapshot"),
                 "</d:multistatus>",
                 marker <> "</d:multistatus>"
               )}

            body =~ "20260327T225959Z" ->
              {207, empty}

            true ->
              {leaf_status, if(leaf_status == 207, do: empty, else: "private provider details")}
          end

        {:ok, %Finch.Response{status: status, body: xml}}
      end)

      assert {:ok, %{"days" => [first, second]}} =
               Mcp.Timeline.range(~D[2026-03-28], ~D[2026-03-29])

      assert Enum.map(first["sources"]["calendar"], & &1["summary"]) == ["Healthy sibling"]
      assert first["sources_skipped"] == []

      if leaf_status == 503 do
        assert Enum.map(second["sources"]["calendar"], & &1["summary"]) == [
                 "Healthy sibling",
                 "Partial snapshot"
               ]

        assert second["sources_skipped"] == [
                 %{"source" => "calendar", "reason" => "Calendar event data is incomplete"}
               ]
      else
        assert Enum.map(second["sources"]["calendar"], & &1["summary"]) == ["Healthy sibling"]
        assert second["sources_skipped"] == []
      end
    end
  end

  defp dav_xml(href, properties) do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>#{href}</d:href><d:propstat><d:prop>
        #{properties}
      </d:prop></d:propstat></d:response>
    </d:multistatus>
    """
  end

  defp range_ical do
    """
    BEGIN:VCALENDAR
    BEGIN:VEVENT
    UID:recurring
    SUMMARY:Daily
    DTSTART:20260328T080000Z
    DTEND:20260328T090000Z
    RRULE:FREQ=DAILY;COUNT=3
    END:VEVENT
    BEGIN:VEVENT
    UID:overnight
    SUMMARY:Overnight
    DTSTART:20260328T223000Z
    DTEND:20260328T233000Z
    END:VEVENT
    BEGIN:VEVENT
    UID:all-day
    SUMMARY:All day
    DTSTART;VALUE=DATE:20260329
    DTEND;VALUE=DATE:20260330
    END:VEVENT
    BEGIN:VEVENT
    UID:late
    SUMMARY:Ends at midnight
    DTSTART:20260329T210000Z
    DTEND:20260329T220000Z
    END:VEVENT
    BEGIN:VEVENT
    UID:point
    SUMMARY:Midnight
    DTSTART:20260329T220000Z
    END:VEVENT
    END:VCALENDAR
    """
  end

  test "get_range validates the window" do
    assert {:error, msg} = call_tool(Tools.TimelineGetRange, %{from: @day, to: "2026-06-01"})
    assert msg =~ "from must be <= to"

    assert {:error, msg} = call_tool(Tools.TimelineGetRange, %{from: "2026-01-01", to: @day})
    assert msg =~ "max 31 days"

    assert {:error, msg} = call_tool(Tools.TimelineGetRange, %{from: "junk", to: @day})
    assert msg =~ "Invalid date"
  end

  # ── degradation ──────────────────────────────────────────────────────────────

  test "logbook rows carry a compact corrected marker and stay visible" do
    seed_logbook(@day, "lethe", "deploy window is 14:00")
    seed_logbook(@day, "lethe", "rollback plan is manual")
    seed_logbook(@day, "lethe", "open question: who approves")
    seed_logbook(@day, "lethe", "deploy window is 16:00, plan fully replaced")

    %{rows: [[first], [second], [question], [third]]} =
      Mcp.Repos.Logbook.query!("SELECT id FROM log_entries ORDER BY id")

    assert {:ok, _} = Mcp.Logbook.link("lethe", third, first, "corrects", quote: "14:00")
    assert {:ok, _} = Mcp.Logbook.link("lethe", third, second, "corrects")
    assert {:ok, _} = Mcp.Logbook.link("lethe", third, question, "resolves")

    assert {:ok, %{"sources" => %{"logbook" => rows}}} =
             call_tool(Tools.TimelineGetDay, %{date: @day})

    by_content = Map.new(rows, &{&1["content"], &1})
    assert map_size(by_content) == 4
    assert by_content["deploy window is 14:00"]["corrected"] == "partial"
    assert by_content["rollback plan is manual"]["corrected"] == "full"

    # Only corrects links mark a timeline row; a resolved entry stays unmarked.
    resolved = by_content["open question: who approves"]
    assert Map.keys(resolved) |> Enum.sort() == ~w(agent content created_at)

    correcting = by_content["deploy window is 16:00, plan fully replaced"]
    assert Map.keys(correcting) |> Enum.sort() == ~w(agent content created_at)
  end

  test "logbook buckets by the LOCAL day of the creation instant, not UTC log_date" do
    # 23:30 UTC on the 14th is already 01:30 local on the 15th; SQLite stamped
    # log_date with the UTC date (the 14th) at write time.
    Mcp.Repos.Logbook.query!(
      "INSERT INTO log_entries (agent, content, log_date, created_at) VALUES ('lethe', 'late-night note', '2026-06-14', '2026-06-14 23:30:00')",
      []
    )

    assert {:ok, %{"sources" => on_15th}} = call_tool(Tools.TimelineGetDay, %{date: @day})
    assert Enum.any?(on_15th["logbook"], &(&1["content"] =~ "late-night note"))

    assert {:ok, %{"sources" => on_14th}} =
             call_tool(Tools.TimelineGetDay, %{date: "2026-06-14"})

    refute Enum.any?(on_14th["logbook"], &(&1["content"] =~ "late-night note"))
  end

  test "a source throwing a bare value degrades to sources_skipped, not a crash" do
    Application.put_env(:mcp, :caldav_base_url, "https://dav.example.test/")
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")
    Application.put_env(:mcp, :caldav_request, fn _m, _u, _h, _b -> throw(:kaboom) end)

    on_exit(fn ->
      for k <- [:caldav_base_url, :caldav_username, :caldav_password, :caldav_request],
          do: Application.delete_env(:mcp, k)
    end)

    assert {:ok, %{"sources_skipped" => skipped}} =
             call_tool(Tools.TimelineGetDay, %{date: @day})

    assert [%{"source" => "calendar", "reason" => reason}] = skipped
    assert reason == "Calendar data is unavailable"
  end

  test "a raising source is skipped with its reason and never breaks the rest" do
    seed_full_day(@day)

    # calendar configured but the transport blows up
    Application.put_env(:mcp, :caldav_base_url, "https://dav.example.test/")
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")
    Application.put_env(:mcp, :caldav_request, fn _m, _u, _h, _b -> raise "caldav boom" end)

    assert {:ok, %{"sources" => sources, "sources_skipped" => skipped}} =
             call_tool(Tools.TimelineGetDay, %{date: @day})

    assert sources["calendar"] == []
    assert [%{"source" => "calendar", "reason" => reason}] = skipped
    assert reason == "Calendar data is unavailable"

    # every other source still delivered
    assert length(sources["health"]) == 2
    assert [_] = sources["food"]
    assert [_] = sources["bank"]
    assert [_] = sources["logbook"]
    assert [_] = sources["zettel"]
  end

  test "crm interactions land on their occurred_on day, compact rows only" do
    {:ok, _} =
      Mcp.Crm.log_interaction(%{
        contact_uid: "u-tl-anna",
        contact_name: "Anna Timeline",
        kind: "met",
        summary: "lunch at the market",
        occurred_on: @day
      })

    {:ok, _} =
      Mcp.Crm.log_interaction(%{
        contact_uid: "u-tl-anna",
        kind: "call",
        summary: "different day",
        occurred_on: "2026-06-14"
      })

    assert {:ok, %{"sources" => sources}} = call_tool(Tools.TimelineGetDay, %{date: @day})

    assert [row] = sources["crm"]

    assert row == %{
             "contact" => "Anna Timeline",
             "kind" => "met",
             "summary" => "lunch at the market"
           }
  end
end
