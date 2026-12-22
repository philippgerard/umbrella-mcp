defmodule Mcp.CaldavTest do
  use ExUnit.Case, async: true

  alias Mcp.Caldav
  alias Mcp.Caldav.Xml
  alias Mcp.Caldav.ICal

  describe "Xml.parse_multistatus" do
    test "rejects an oversized document before xmerl tree parsing" do
      xml =
        ~s(<d:multistatus xmlns:d="DAV:"><d:response><d:href>/ok</d:href></d:response></d:multistatus>) <>
          String.duplicate(" ", 128)

      assert Xml.parse_multistatus(xml, 128) == []

      assert {:error, error} = Xml.parse_multistatus_strict(xml, 128)
      assert error =~ "exceeds the 128-byte limit"
    end

    test "rejects excessive element nesting but preserves normal DAV nesting" do
      normal =
        ~s(<d:multistatus xmlns:d="DAV:"><d:response><d:href>/ok</d:href></d:response></d:multistatus>)

      assert [%{href: "/ok"}] = Xml.parse_multistatus(normal, 1_024)

      deeply_nested =
        ~s(<d:multistatus xmlns:d="DAV:">) <>
          String.duplicate("<x>", 129) <>
          String.duplicate("</x>", 129) <>
          "</d:multistatus>"

      assert Xml.parse_multistatus(deeply_nested, 8_192) == []

      assert {:error, error} = Xml.parse_multistatus_strict(deeply_nested, 8_192)
      assert error =~ "nesting exceeds 128 elements"
    end

    test "calendars PROPFIND: extracts resourcetype, components, displayname, color" do
      xml = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:cs="http://apple.com/ns/ical/">
        <d:response>
          <d:href>/SOGo/dav/user/Calendar/</d:href>
          <d:propstat><d:prop>
            <d:resourcetype><d:collection/></d:resourcetype>
            <d:displayname>Calendars</d:displayname>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        </d:response>
        <d:response>
          <d:href>/SOGo/dav/user/Calendar/personal/</d:href>
          <d:propstat><d:prop>
            <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
            <d:displayname>Personal</d:displayname>
            <cs:calendar-color>#FF0000</cs:calendar-color>
            <c:supported-calendar-component-set><c:comp name="VEVENT"/><c:comp name="VTODO"/></c:supported-calendar-component-set>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        </d:response>
      </d:multistatus>
      """

      [home, cal] = Xml.parse_multistatus(xml)
      assert home.href == "/SOGo/dav/user/Calendar/"
      assert home.resourcetype == ["collection"]
      assert home.components == []

      assert cal.href == "/SOGo/dav/user/Calendar/personal/"
      assert cal.displayname == "Personal"
      assert cal.color == "#FF0000"
      assert "calendar" in cal.resourcetype
      assert cal.components == ["VEVENT", "VTODO"]
    end

    test "home PROPFIND: extracts calendar-home-set + current-user-principal hrefs" do
      xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/SOGo/dav/user/</d:href>
          <d:propstat><d:prop>
            <d:current-user-principal><d:href>/SOGo/dav/user/</d:href></d:current-user-principal>
            <c:calendar-home-set><d:href>/SOGo/dav/user/Calendar/</d:href></c:calendar-home-set>
          </d:prop></d:propstat>
        </d:response>
      </d:multistatus>
      """

      [r] = Xml.parse_multistatus(xml)
      assert r.home_href == "/SOGo/dav/user/Calendar/"
      assert r.principal_href == "/SOGo/dav/user/"
    end

    test "UTF-8 content (German umlauts) parses without choking xmerl" do
      xml = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/caldav/x/ev.ics</d:href>
          <d:propstat><d:prop>
            <d:getetag>"e1"</d:getetag>
            <c:calendar-data>BEGIN:VEVENT
      UID:u1
      SUMMARY:Jährliche Übung
      END:VEVENT</c:calendar-data>
          </d:prop></d:propstat>
        </d:response>
      </d:multistatus>
      """

      [r] = Xml.parse_multistatus(xml)
      assert r.calendar_data =~ "Jährliche Übung"
    end

    test "events REPORT: extracts href, etag, and calendar-data" do
      xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/SOGo/dav/user/Calendar/personal/abc.ics</d:href>
          <d:propstat><d:prop>
            <d:getetag>"etag-123"</d:getetag>
            <c:calendar-data>BEGIN:VCALENDAR
      BEGIN:VEVENT
      UID:abc
      SUMMARY:Hi
      DTSTART:20260615T080000Z
      DTEND:20260615T090000Z
      END:VEVENT
      END:VCALENDAR</c:calendar-data>
          </d:prop></d:propstat>
        </d:response>
      </d:multistatus>
      """

      [r] = Xml.parse_multistatus(xml)
      assert r.href == "/SOGo/dav/user/Calendar/personal/abc.ics"
      assert r.etag == "\"etag-123\""
      assert r.calendar_data =~ "BEGIN:VEVENT"
      assert r.calendar_data =~ "UID:abc"
    end
  end

  describe "ICal.parse_events" do
    test "UTC, TZID, and all-day events; unescaping" do
      ical = """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:evt-1
      SUMMARY:Standup \\, daily
      DESCRIPTION:line1\\nline2
      LOCATION:Room 1
      DTSTART:20260615T080000Z
      DTEND:20260615T083000Z
      END:VEVENT
      BEGIN:VEVENT
      UID:evt-2
      SUMMARY:Berlin mtg
      DTSTART;TZID=Europe/Berlin:20260615T100000
      DTEND;TZID=Europe/Berlin:20260615T110000
      END:VEVENT
      BEGIN:VEVENT
      UID:evt-3
      SUMMARY:Holiday
      DTSTART;VALUE=DATE:20260615
      DTEND;VALUE=DATE:20260616
      END:VEVENT
      END:VCALENDAR
      """

      [e1, e2, e3] = ICal.parse_events(ical)

      assert e1["uid"] == "evt-1"
      assert e1["start"] == "2026-06-15T08:00:00Z"
      assert e1["end"] == "2026-06-15T08:30:00Z"
      assert e1["all_day"] == false
      assert e1["summary"] == "Standup , daily"
      assert e1["description"] == "line1\nline2"
      assert e1["location"] == "Room 1"

      # 10:00 Europe/Berlin in June (CEST, UTC+2) -> 08:00 UTC
      assert e2["start"] == "2026-06-15T08:00:00Z"
      assert e2["end"] == "2026-06-15T09:00:00Z"
      assert e2["all_day"] == false

      assert e3["all_day"] == true
      assert e3["start"] == "2026-06-15T00:00:00Z"
    end

    test "unfolds folded lines" do
      ical =
        "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:f1\r\nSUMMARY:A\r\n B\r\nDTSTART:20260101T000000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

      [e] = ICal.parse_events(ical)
      assert e["summary"] == "AB"
      assert e["uid"] == "f1"
    end

    test "no VEVENTs -> empty list" do
      assert ICal.parse_events("BEGIN:VCALENDAR\nEND:VCALENDAR") == []
    end

    test "strict parsing rejects malformed events that best-effort reads drop" do
      invalid_start = """
      BEGIN:VCALENDAR
      BEGIN:VEVENT
      UID:broken
      DTSTART:not-a-date
      END:VEVENT
      END:VCALENDAR
      """

      truncated = """
      BEGIN:VCALENDAR
      BEGIN:VEVENT
      UID:truncated
      DTSTART:20260717T120000Z
      END:VCALENDAR
      """

      assert ICal.parse_events(
               invalid_start,
               {~U[2026-07-17 00:00:00Z], ~U[2026-07-18 00:00:00Z]}
             ) ==
               []

      assert {:error, invalid_reason} =
               ICal.parse_events_strict(invalid_start, {
                 ~U[2026-07-17 00:00:00Z],
                 ~U[2026-07-18 00:00:00Z]
               })

      assert invalid_reason =~ "invalid DTSTART"
      assert {:error, truncated_reason} = ICal.parse_events_strict(truncated)
      assert truncated_reason =~ "unterminated VEVENT"
    end

    test "retains cancellation, transparency, timezone, recurrence, and attendance metadata" do
      ical = """
      BEGIN:VCALENDAR
      BEGIN:VEVENT
      UID:cancelled-trip
      SUMMARY:Cancelled train
      STATUS:CANCELLED
      TRANSP:TRANSPARENT
      DTSTART;TZID=Europe/Vienna:20260717T120000
      DTEND;TZID=Europe/Vienna:20260717T140000
      RECURRENCE-ID;TZID=Europe/Vienna:20260710T120000
      ATTENDEE;PARTSTAT=DECLINED:mailto:owner@example.test
      ATTENDEE;PARTSTAT=ACCEPTED:mailto:guest@example.test
      ATTENDEE;PARTSTAT=ACCEPTED:mailto:other@example.test
      END:VEVENT
      END:VCALENDAR
      """

      [event] = ICal.parse_events(ical)

      assert event["status"] == "CANCELLED"
      assert event["transp"] == "TRANSPARENT"
      assert event["start_tzid"] == "Europe/Vienna"
      assert event["recurring"] == true
      assert event["recurrence_id"] == "2026-07-10T10:00:00Z"
      assert event["attendee_partstats"] == ["DECLINED", "ACCEPTED"]
    end

    test "normalizes RFC GEO and X-APPLE structured-location coordinates" do
      ical = """
      BEGIN:VCALENDAR
      BEGIN:VEVENT
      UID:vienna
      DTSTART:20260717T120000Z
      GEO:48.208174;16.373819
      END:VEVENT
      BEGIN:VEVENT
      UID:berlin
      DTSTART:20260718T120000Z
      X-APPLE-STRUCTURED-LOCATION;VALUE=URI;X-TITLE=Berlin:geo:52.520008,13.404954
      END:VEVENT
      END:VCALENDAR
      """

      [vienna, berlin] = ICal.parse_events(ical)

      assert vienna["geo"] == %{
               "latitude" => 48.208174,
               "longitude" => 16.373819,
               "source" => "GEO"
             }

      assert berlin["geo"] == %{
               "latitude" => 52.520008,
               "longitude" => 13.404954,
               "source" => "X-APPLE-STRUCTURED-LOCATION"
             }
    end
  end

  describe "Recur.expand" do
    alias Mcp.Caldav.Recur

    test "YEARLY birthday expands to the in-window instance (1604 -> 2026)" do
      dtstart = ~U[1604-01-15 00:00:00Z]
      win = {~U[2026-01-10 00:00:00Z], ~U[2026-01-20 00:00:00Z]}
      {ws, we} = win

      assert Recur.expand(dtstart, 86_400, %{"FREQ" => "YEARLY"}, [], ws, we) ==
               [{~U[2026-01-15 00:00:00Z], ~U[2026-01-16 00:00:00Z]}]
    end

    test "YEARLY birthday outside the window -> no instances" do
      dtstart = ~U[1604-01-15 00:00:00Z]

      assert Recur.expand(
               dtstart,
               86_400,
               %{"FREQ" => "YEARLY"},
               [],
               ~U[2026-06-23 00:00:00Z],
               ~U[2026-06-30 00:00:00Z]
             ) == []
    end

    test "WEEKLY;BYDAY=MO,WE yields both weekdays in the window" do
      dtstart = ~U[2026-01-05 09:00:00Z]
      rrule = %{"FREQ" => "WEEKLY", "BYDAY" => "MO,WE"}

      assert Recur.expand(
               dtstart,
               3600,
               rrule,
               [],
               ~U[2026-01-05 00:00:00Z],
               ~U[2026-01-09 00:00:00Z]
             ) ==
               [
                 {~U[2026-01-05 09:00:00Z], ~U[2026-01-05 10:00:00Z]},
                 {~U[2026-01-07 09:00:00Z], ~U[2026-01-07 10:00:00Z]}
               ]
    end

    test "UNTIL caps the series" do
      dtstart = ~U[2026-01-01 09:00:00Z]
      rrule = %{"FREQ" => "DAILY", "UNTIL" => "20260103T000000Z"}

      got =
        Recur.expand(dtstart, 3600, rrule, [], ~U[2026-01-01 00:00:00Z], ~U[2026-01-10 00:00:00Z])

      assert Enum.map(got, fn {s, _} -> DateTime.to_date(s) end) == [
               ~D[2026-01-01],
               ~D[2026-01-02]
             ]
    end

    test "EXDATE removes a specific instance" do
      dtstart = ~U[2026-01-01 09:00:00Z]
      rrule = %{"FREQ" => "DAILY"}
      ex = [~U[2026-01-02 09:00:00Z]]

      got =
        Recur.expand(dtstart, 3600, rrule, ex, ~U[2026-01-01 00:00:00Z], ~U[2026-01-04 00:00:00Z])

      assert Enum.map(got, fn {s, _} -> DateTime.to_date(s) end) == [
               ~D[2026-01-01],
               ~D[2026-01-03]
             ]
    end
  end

  describe "parse_events with a window (recurrence expansion)" do
    test "a yearly all-day birthday materializes to the windowed year" do
      ical = """
      BEGIN:VEVENT
      UID:bday
      SUMMARY:🎂 Test
      DTSTART;VALUE=DATE:16040115
      DTEND;VALUE=DATE:16040116
      RRULE:FREQ=YEARLY
      END:VEVENT
      """

      [e] = ICal.parse_events(ical, {~U[2026-01-10 00:00:00Z], ~U[2026-01-20 00:00:00Z]})
      assert e["start"] == "2026-01-15T00:00:00Z"
      assert e["all_day"] == true
      assert e["summary"] == "🎂 Test"
      assert e["recurring"] == true

      # same birthday, a window months away -> dropped
      assert ICal.parse_events(ical, {~U[2026-06-23 00:00:00Z], ~U[2026-06-30 00:00:00Z]}) == []
    end
  end

  describe "resolve/2" do
    test "same-origin absolute, absolute-path, and relative hrefs" do
      base = "https://dav.example.test/SOGo/dav/user/Calendar/"

      # a same-origin absolute href is preserved verbatim
      assert Caldav.resolve(base, "https://dav.example.test/SOGo/dav/user/Calendar/p/x.ics") ==
               "https://dav.example.test/SOGo/dav/user/Calendar/p/x.ics"

      assert Caldav.resolve(base, "/SOGo/dav/user/Calendar/personal/") ==
               "https://dav.example.test/SOGo/dav/user/Calendar/personal/"

      assert Caldav.resolve(base, "sub/") ==
               "https://dav.example.test/SOGo/dav/user/Calendar/sub/"
    end

    test "pins a foreign absolute href to the base origin (no credential leak / SSRF)" do
      base = "https://dav.example.test/SOGo/dav/user/Calendar/"

      # an off-origin href keeps only its path+query, re-anchored to the base host
      assert Caldav.resolve(base, "https://evil.test/steal?x=1") ==
               "https://dav.example.test/steal?x=1"

      # an https->http downgrade to the same host is refused (re-anchored to https)
      assert Caldav.resolve(base, "http://dav.example.test/x") == "https://dav.example.test/x"
    end
  end

  test "fails closed when CalDAV is not configured" do
    # test env sets no caldav_* config
    assert {:error, msg} = Caldav.list_calendars()
    assert msg =~ "not configured"
  end

  describe "ICal.build_vevent (write path)" do
    test "serializes a timed event in UTC with CRLF + a generated UID" do
      {uid, ical} =
        ICal.build_vevent(%{
          summary: "Meeting",
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      assert is_binary(uid) and uid =~ "@mcp-umbrella"
      assert ical =~ "BEGIN:VCALENDAR\r\n"
      assert ical =~ "BEGIN:VEVENT\r\n"
      assert ical =~ "DTSTART:20260701T100000Z"
      assert ical =~ "DTEND:20260701T110000Z"
      assert ical =~ "SUMMARY:Meeting"
      assert ical =~ "UID:#{uid}"
      assert String.ends_with?(ical, "END:VCALENDAR\r\n")
    end

    test "escapes TEXT values (comma, semicolon, newline, backslash)" do
      {_uid, ical} =
        ICal.build_vevent(%{
          summary: "Lunch, with; notes\nline2",
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      assert ical =~ "SUMMARY:Lunch\\, with\\; notes\\nline2"
    end

    test "strips raw CR so a TEXT value cannot inject a spoofed VEVENT" do
      {_uid, ical} =
        ICal.build_vevent(%{
          summary: "Real\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nSUMMARY:Spoofed",
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      # no raw CR immediately before a VEVENT boundary survives in the output
      refute ical =~ "\rEND:VEVENT"
      # the reader sees exactly ONE event — the injection stayed inside the value
      assert length(ICal.parse_events(ical)) == 1
    end

    test "strips CR/LF from an agent-supplied UID" do
      {uid, ical} =
        ICal.build_vevent(%{
          uid: "abc\r\nBEGIN:VEVENT\r\nUID:spoof",
          summary: "x",
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      refute uid =~ "\r"
      refute uid =~ "\n"
      assert length(ICal.parse_events(ical)) == 1
    end

    test "all-day events use VALUE=DATE with an exclusive DTEND (last day + 1)" do
      {_uid, ical} =
        ICal.build_vevent(%{
          summary: "Holiday",
          start_dt: ~U[2026-07-01 00:00:00Z],
          end_dt: ~U[2026-07-01 00:00:00Z],
          all_day: true
        })

      assert ical =~ "DTSTART;VALUE=DATE:20260701"
      assert ical =~ "DTEND;VALUE=DATE:20260702"
    end

    test "folds lines longer than 75 octets" do
      {_uid, ical} =
        ICal.build_vevent(%{
          summary: "x",
          description: String.duplicate("a", 120),
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      # a continuation line begins with CRLF + a single space
      assert ical =~ "\r\n "
    end

    test "round-trips through the reader" do
      {uid, ical} =
        ICal.build_vevent(%{
          uid: "fixed@mcp-umbrella",
          summary: "Dentist",
          location: "Clinic",
          description: "bring card",
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      assert uid == "fixed@mcp-umbrella"
      [ev] = ICal.parse_events(ical)
      assert ev["uid"] == "fixed@mcp-umbrella"
      assert ev["summary"] == "Dentist"
      assert ev["location"] == "Clinic"
      assert ev["description"] == "bring card"
      assert ev["start"] == "2026-07-01T10:00:00Z"
      assert ev["end"] == "2026-07-01T11:00:00Z"
    end
  end

  describe "merge_event_fields" do
    test "keeps current values for omitted fields and applies provided changes" do
      cur = %{
        "uid" => "u1",
        "summary" => "Old title",
        "start" => "2026-07-01T10:00:00Z",
        "end" => "2026-07-01T11:00:00Z",
        "location" => "Old loc",
        "all_day" => false
      }

      merged = Caldav.merge_event_fields(cur, %{summary: "New title"})
      assert merged.uid == "u1"
      assert merged.summary == "New title"
      assert merged.location == "Old loc"
      assert merged.start_dt == ~U[2026-07-01 10:00:00Z]
      assert merged.end_dt == ~U[2026-07-01 11:00:00Z]
      assert merged.all_day == false

      moved = Caldav.merge_event_fields(cur, %{start_dt: ~U[2026-07-02 09:00:00Z], all_day: true})
      assert moved.start_dt == ~U[2026-07-02 09:00:00Z]
      assert moved.all_day == true
      assert moved.summary == "Old title"
    end
  end

  test "create_event / prepare_update fail closed when CalDAV is not configured" do
    assert {:error, msg} =
             Caldav.create_event(%{
               calendar: "Personal",
               summary: "x",
               start_dt: ~U[2026-07-01 10:00:00Z]
             })

    assert msg =~ "not configured"

    assert {:error, msg2} = Caldav.prepare_update("https://dav/x.ics", %{summary: "y"})
    assert msg2 =~ "not configured"
  end
end
