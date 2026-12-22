defmodule Mcp.CaldavHttpTest do
  @moduledoc """
  The CalDAV HTTP layer (PROPFIND/REPORT/GET/PUT/DELETE) with the network seam
  (`:caldav_request`) stubbed, so parse + response handling is exercised without a
  server. Reuses the SOGo XML + iCal shapes from `caldav_test.exs`.
  """
  use ExUnit.Case, async: false

  alias Mcp.Caldav

  @base "https://dav.example.test/SOGo/dav/user/Calendar/"

  setup do
    on_exit(fn ->
      Application.delete_env(:mcp, :caldav_base_url)
      Application.delete_env(:mcp, :caldav_username)
      Application.delete_env(:mcp, :caldav_password)
      Application.delete_env(:mcp, :caldav_request)
    end)

    :ok
  end

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp configure do
    Application.put_env(:mcp, :caldav_base_url, @base)
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")
  end

  defp stub(fun), do: Application.put_env(:mcp, :caldav_request, fun)

  defp resp(status, body, headers \\ []),
    do: {:ok, %Finch.Response{status: status, body: body, headers: headers}}

  defp closed, do: {:error, %Mint.TransportError{reason: :closed}}

  defp increment(counter) do
    :counters.add(counter, 1, 1)
    :counters.get(counter, 1)
  end

  # The two PROPFINDs (home discovery, then calendar listing) are told apart by the
  # request body: only the home body carries <calendar-home-set>.
  defp propfind_resp(body) do
    if body =~ "calendar-home-set",
      do: resp(207, home_xml()),
      else: resp(207, calendars_xml())
  end

  defp stub_calendar_listing(xml) do
    stub(fn "PROPFIND", _url, _headers, body ->
      if body =~ "calendar-home-set",
        do: resp(207, home_xml()),
        else: resp(207, xml)
    end)
  end

  defp caldav_stamp(dt),
    do: dt |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y%m%dT%H%M%SZ")

  # ── tests ───────────────────────────────────────────────────────────────────────

  test "list_calendars parses the PROPFIND multistatus into VEVENT calendars" do
    configure()
    stub(fn "PROPFIND", _u, _h, body -> propfind_resp(body) end)

    assert {:ok, [cal]} = Caldav.list_calendars()
    assert cal["name"] == "Personal"
    assert cal["color"] == "#FF0000"
    assert cal["url"] == "https://dav.example.test/SOGo/dav/user/Calendar/personal/"
    assert cal["id"] == cal["url"]
  end

  test "an oversized provider response remains a recognizable CalDAV error" do
    configure()

    stub(fn "PROPFIND", _url, _headers, _body ->
      {:error, %Mcp.Dav.ResponseTooLargeError{max_bytes: 8}}
    end)

    assert {:error, error} = Caldav.list_calendars()
    assert error =~ "CalDAV PROPFIND"
    assert error =~ "DAV response exceeds the configured 8-byte limit"
  end

  test "retries a replay-safe PROPFIND once after the socket closes" do
    configure()
    attempts = :counters.new(1, [])

    stub(fn "PROPFIND", _url, _headers, body ->
      case increment(attempts) do
        1 -> {:error, %Finch.TransportError{reason: :closed}}
        _ -> propfind_resp(body)
      end
    end)

    assert {:ok, [%{"name" => "Personal"}]} = Caldav.list_todo_calendars()
    assert :counters.get(attempts, 1) == 3
  end

  test "retries replay-safe REPORT and GET requests once after the socket closes" do
    configure()
    report_attempts = :counters.new(1, [])

    stub(fn
      "PROPFIND", _url, _headers, body ->
        propfind_resp(body)

      "REPORT", _url, _headers, _body ->
        case increment(report_attempts) do
          1 -> closed()
          _ -> resp(207, report_xml(single_ical()))
        end
    end)

    assert {:ok, %{complete?: true, events: [_event]}} =
             Caldav.get_events_detailed(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })

    assert :counters.get(report_attempts, 1) == 2

    get_attempts = :counters.new(1, [])
    href = @base <> "personal/abc.ics"

    stub(fn :get, _url, _headers, _body ->
      case increment(get_attempts) do
        1 -> closed()
        _ -> resp(200, single_ical(), [{"etag", "\"etag-1\""}])
      end
    end)

    assert {:ok, %{"etag" => "\"etag-1\"", "ical" => ical}} =
             Caldav.fetch_todo_resource(href)

    assert ical =~ "BEGIN:VCALENDAR"
    assert :counters.get(get_attempts, 1) == 2
  end

  test "does not retry other transport failures or any DAV write" do
    configure()
    attempts = :counters.new(1, [])

    stub(fn "PROPFIND", _url, _headers, _body ->
      :counters.add(attempts, 1, 1)
      {:error, %Mint.TransportError{reason: :timeout}}
    end)

    assert {:error, error} = Caldav.list_todo_calendars()
    assert error =~ "timeout"
    assert :counters.get(attempts, 1) == 1

    closed_attempts = :counters.new(1, [])

    stub(fn "PROPFIND", _url, _headers, _body ->
      :counters.add(closed_attempts, 1, 1)
      closed()
    end)

    assert {:error, closed_error} = Caldav.list_todo_calendars()
    assert closed_error =~ "socket closed"
    assert :counters.get(closed_attempts, 1) == 2

    href = @base <> "personal/abc.ics"

    for {method, operation} <- [
          {:put, fn -> Caldav.put_update(href, "ICAL", "etag-1") end},
          {:delete, fn -> Caldav.delete_event(href, "etag-1") end}
        ] do
      write_attempts = :counters.new(1, [])

      stub(fn ^method, _url, _headers, _body ->
        :counters.add(write_attempts, 1, 1)
        closed()
      end)

      assert {:error, write_error} = operation.()
      assert write_error =~ "socket closed"
      assert :counters.get(write_attempts, 1) == 1
    end
  end

  test "list_todo_calendars includes VTODO-capable calendars" do
    configure()
    stub_calendar_listing(calendars_xml(["VEVENT", "VTODO"]))

    assert {:ok, [cal]} = Caldav.list_todo_calendars()
    assert cal["name"] == "Personal"
    assert cal["url"] == "https://dav.example.test/SOGo/dav/user/Calendar/personal/"
  end

  test "list_todo_calendars excludes explicitly VEVENT-only calendars" do
    configure()
    stub_calendar_listing(calendars_xml(["VEVENT"]))

    assert {:ok, []} = Caldav.list_todo_calendars()
  end

  test "list_todo_calendars includes calendars whose component set is omitted" do
    configure()
    stub_calendar_listing(calendars_xml(:omitted))

    assert {:ok, [cal]} = Caldav.list_todo_calendars()
    assert cal["name"] == "Personal"
  end

  test "list_todo_calendars matches provider component casing" do
    configure()
    stub_calendar_listing(calendars_xml(["vevent", "vToDo"]))

    assert {:ok, [cal]} = Caldav.list_todo_calendars()
    assert cal["name"] == "Personal"
  end

  test "list_todo_calendars rejects malformed and non-multistatus discovery documents" do
    configure()

    for {xml, expected} <- [
          {"<d:multistatus xmlns:d=\"DAV:\"><d:response>", "multistatus XML is invalid"},
          {"<html><body>not DAV</body></html>", "root is not DAV multistatus"}
        ] do
      stub_calendar_listing(xml)

      assert {:error, error} = Caldav.list_todo_calendars()
      assert error =~ expected
    end
  end

  test "get_events parses REPORT href/etag/calendar-data into a shaped event" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body)
      "REPORT", _u, _h, _b -> resp(207, report_xml(single_ical()))
    end)

    assert {:ok, [ev]} =
             Caldav.get_events(%{start: ~U[2026-06-15 00:00:00Z], end: ~U[2026-06-16 00:00:00Z]})

    assert ev["uid"] == "abc"
    assert ev["summary"] == "Standup"
    assert ev["start"] == "2026-06-15T08:00:00Z"
    assert ev["end"] == "2026-06-15T09:00:00Z"
    assert ev["etag"] == "etag-123"
    assert ev["calendar"] == "Personal"
    assert ev["href"] == "https://dav.example.test/SOGo/dav/user/Calendar/personal/abc.ics"
  end

  test "get_events expands a recurring event across the window" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body)
      "REPORT", _u, _h, _b -> resp(207, report_xml(daily_ical()))
    end)

    assert {:ok, events} =
             Caldav.get_events(%{start: ~U[2026-06-15 00:00:00Z], end: ~U[2026-06-18 00:00:00Z]})

    assert length(events) == 3

    assert Enum.map(events, & &1["start"]) == [
             "2026-06-15T08:00:00Z",
             "2026-06-16T08:00:00Z",
             "2026-06-17T08:00:00Z"
           ]

    assert Enum.all?(events, &(&1["recurring"] == true))
  end

  test "get_events_detailed reports a failed calendar alongside successful events" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, two_calendars_xml())

      "REPORT", url, _h, _b ->
        if String.ends_with?(url, "/personal/"),
          do: resp(207, report_xml(single_ical())),
          else: resp(503, "calendar temporarily unavailable")
    end)

    assert {:ok, detailed} =
             Caldav.get_events_detailed(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })

    assert detailed.complete? == false
    assert [%{"uid" => "abc"}] = detailed.events

    assert [personal, broken] = detailed.calendar_results
    assert personal.status == :ok
    assert personal.calendar["name"] == "Personal"
    assert personal.event_count == 1
    assert broken.status == :error
    assert broken.calendar["name"] == "Broken"
    assert broken.error =~ "HTTP 503"

    # The public MCP-facing read intentionally preserves its prior best-effort
    # contract: it returns the successful calendar's events without diagnostics.
    assert {:ok, [%{"uid" => "abc"}]} =
             Caldav.get_events(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })
  end

  for limit_response <- [:http_507, :multistatus, :forbidden] do
    @tag limit_response: limit_response
    test "timeline splits only the limited collection for #{limit_response} and returns the latest spanning event once",
         %{limit_response: limit_response} do
      configure()
      owner = self()
      overnight = String.replace(single_ical("Overnight"), "20260615T090000Z", "20260616T090000Z")

      stub(fn
        "PROPFIND", _url, _headers, body ->
          send(owner, :discovery)

          if body =~ "calendar-home-set",
            do: resp(207, home_xml()),
            else: resp(207, two_calendars_xml())

        "REPORT", url, _headers, body ->
          send(owner, {:report, url})

          cond do
            String.ends_with?(url, "/personal/") ->
              resp(207, report_xml(single_ical()))

            body =~ "20260615T000000Z" and body =~ "20260617T000000Z" ->
              limited_report(limit_response, overnight)

            body =~ "20260615T000000Z" ->
              resp(207, report_xml(String.replace(overnight, "Overnight", "Before edit")))

            true ->
              resp(207, report_xml(overnight))
          end
      end)

      assert {:ok, reports} =
               Caldav.get_events_for_days([
                 {~U[2026-06-15 00:00:00Z], ~U[2026-06-16 00:00:00Z]},
                 {~U[2026-06-16 00:00:00Z], ~U[2026-06-17 00:00:00Z]}
               ])

      assert Enum.map(reports, fn report ->
               {report.complete?, Enum.map(report.events, & &1["summary"])}
             end) ==
               [{true, ["Standup"]}, {true, ["Overnight"]}, {true, ["Overnight"]}]

      assert_received :discovery
      assert_received :discovery
      refute_received :discovery

      personal = @base <> "personal/"
      large = @base <> "broken/"
      assert_received {:report, ^personal}
      assert_received {:report, ^large}
      assert_received {:report, ^large}
      assert_received {:report, ^large}
      refute_received {:report, _}
    end
  end

  defp limited_report(:http_507, _overnight), do: resp(507, "")

  defp limited_report(:forbidden, _overnight),
    do: resp(403, ~s(<error xmlns="DAV:"><number-of-matches-within-limits/></error>))

  defp limited_report(:multistatus, overnight) do
    limit = """
    <d:response><d:href>/events/</d:href><d:status>HTTP/1.1 507 Insufficient Storage</d:status>
      <d:error><d:number-of-matches-within-limits/></d:error>
    </d:response>
    """

    partial = report_xml(String.replace(overnight, "Overnight", "Initial partial"))
    resp(207, String.replace(partial, "</d:multistatus>", limit <> "</d:multistatus>"))
  end

  test "a 403 without the DAV match-limit condition does not subdivide" do
    configure()
    owner = self()

    for error_body <- [
          ~s(<d:error xmlns:d="DAV:"><d:need-privileges/></d:error>),
          ~s(<error xmlns="DAV:"><number-of-matches-within-limits xmlns="urn:foreign"/></error>),
          ~s(<error xmlns="urn:foreign"><number-of-matches-within-limits xmlns="DAV:"/></error>),
          ~s(<error xmlns="DAV:"><description><![CDATA[<number-of-matches-within-limits/>]]></description></error>)
        ] do
      stub(fn
        "PROPFIND", _url, _headers, body ->
          propfind_resp(body)

        "REPORT", _url, _headers, _body ->
          send(owner, :report)
          resp(403, error_body)
      end)

      assert {:ok, [%{complete?: false, events: []}]} =
               Caldav.get_events_for_days([
                 {~U[2026-06-15 00:00:00Z], ~U[2026-06-16 00:00:00Z]},
                 {~U[2026-06-16 00:00:00Z], ~U[2026-06-17 00:00:00Z]}
               ])

      assert_received :report
      refute_received :report
    end
  end

  test "get_events_detailed treats zero discovered calendars as incomplete" do
    configure()

    empty_multistatus =
      ~s|<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"/>|

    stub(fn "PROPFIND", _url, _headers, body ->
      if body =~ "calendar-home-set",
        do: resp(207, home_xml()),
        else: resp(207, empty_multistatus)
    end)

    assert {:ok, %{events: [], calendar_results: [], complete?: false}} =
             Caldav.get_events_detailed(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })

    # Best-effort calendar reads remain list-shaped and empty.
    assert {:ok, []} =
             Caldav.get_events(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })
  end

  test "get_events_detailed marks malformed calendar-data incomplete but keeps valid siblings" do
    configure()

    malformed = """
    BEGIN:VCALENDAR
    BEGIN:VEVENT
    UID:abc
    SUMMARY:Standup
    DTSTART:20260615T080000Z
    DTEND:20260615T090000Z
    END:VEVENT
    BEGIN:VEVENT
    UID:broken-trip
    SUMMARY:Berlin to Vienna
    DTSTART:not-a-date
    END:VEVENT
    END:VCALENDAR
    """

    stub(fn
      "PROPFIND", _url, _headers, body -> propfind_resp(body)
      "REPORT", _url, _headers, _body -> resp(207, report_xml(malformed))
    end)

    assert {:ok, detailed} =
             Caldav.get_events_detailed(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })

    assert detailed.complete? == false
    assert [%{"uid" => "abc"}] = detailed.events
    assert [%{status: :error, error: error}] = detailed.calendar_results
    assert error =~ "invalid DTSTART"

    assert {:ok, [%{"uid" => "abc"}]} =
             Caldav.get_events(%{
               start: ~U[2026-06-15 00:00:00Z],
               end: ~U[2026-06-16 00:00:00Z]
             })
  end

  test "get_events_detailed rejects failed resource entries and unsafe REPORT documents" do
    configure()

    missing_data =
      ~s|<d:multistatus xmlns:d="DAV:"><d:response><d:href>/personal/broken.ics</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response></d:multistatus>|

    unsafe =
      ~s|<!DOCTYPE d:multistatus [<!ENTITY x "bad">]><d:multistatus xmlns:d="DAV:"/>|

    for {xml, expected} <- [
          {missing_data, "omitted the requested calendar-data"},
          {unsafe, "forbidden DTD or entity"},
          {"<html><body>not DAV</body></html>", "root is not DAV multistatus"}
        ] do
      stub(fn
        "PROPFIND", _url, _headers, body -> propfind_resp(body)
        "REPORT", _url, _headers, _body -> resp(207, xml)
      end)

      assert {:ok, detailed} =
               Caldav.get_events_detailed(%{
                 start: ~U[2026-06-15 00:00:00Z],
                 end: ~U[2026-06-16 00:00:00Z]
               })

      assert detailed.complete? == false
      assert detailed.events == []
      assert [%{status: :error, error: error}] = detailed.calendar_results
      assert error =~ expected
    end
  end

  test "get_upcoming returns the next events, sorted and capped at count" do
    configure()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body)
      "REPORT", _u, _h, _b -> resp(207, report_xml(upcoming_ical(now)))
    end)

    assert {:ok, two} = Caldav.get_upcoming(2, nil)
    assert length(two) == 2

    assert {:ok, all} = Caldav.get_upcoming(10, nil)
    assert Enum.map(all, & &1["summary"]) == ["e1", "e2", "e3"]
  end

  test "create_event PUTs with If-None-Match and returns uid/href/etag on 201" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body ->
        propfind_resp(body)

      :put, url, headers, _b ->
        send(self(), {:put, url, headers})
        resp(201, "", [{"etag", "\"new-etag\""}])
    end)

    assert {:ok, res} =
             Caldav.create_event(%{
               calendar: "Personal",
               summary: "Lunch",
               start_dt: ~U[2026-07-01 12:00:00Z]
             })

    assert res["calendar"] == "Personal"
    assert res["etag"] == "\"new-etag\""
    assert res["uid"] =~ "@mcp-umbrella"

    assert String.starts_with?(
             res["href"],
             "https://dav.example.test/SOGo/dav/user/Calendar/personal/"
           )

    assert String.ends_with?(res["href"], ".ics")

    assert_received {:put, url, headers}
    assert url == res["href"]
    assert {"if-none-match", "*"} in headers
  end

  test "prepare_update fetches + merges, put_update PUTs with If-Match and returns the new etag" do
    configure()
    href = @base <> "personal/abc.ics"

    stub(fn :get, _u, _h, _b -> resp(200, single_ical("Old title"), [{"etag", "\"cur\""}]) end)

    assert {:ok, eff} = Caldav.prepare_update(href, %{summary: "New title"})
    assert eff["href"] == href
    assert eff["etag"] == "\"cur\""
    assert eff["summary"] == "New title"
    assert eff["ical"] =~ "SUMMARY:New title"
    assert eff["ical"] =~ "DTSTART:20260615T080000Z"

    stub(fn :put, _u, headers, _b ->
      send(self(), {:put_headers, headers})
      resp(200, "", [{"etag", "\"next\""}])
    end)

    assert {:ok, %{"updated" => true, "href" => ^href, "etag" => "\"next\""}} =
             Caldav.put_update(href, eff["ical"], eff["etag"])

    assert_received {:put_headers, headers}
    assert {"if-match", "\"cur\""} in headers
  end

  test "put_update sends If-Match and reports drift on 412 then 404" do
    configure()
    href = @base <> "personal/abc.ics"

    stub(fn :put, _u, headers, _b ->
      send(self(), {:put_headers, headers})
      resp(412, "")
    end)

    assert {:error, :drift} = Caldav.put_update(href, "ICAL", "rev-1")
    assert_received {:put_headers, headers}
    assert {"if-match", "\"rev-1\""} in headers

    stub(fn :put, _u, _h, _b -> resp(404, "") end)
    assert {:error, :drift} = Caldav.put_update(href, "ICAL", "rev-1")
  end

  test "delete_event sends If-Match and reports drift on 412 then 404" do
    configure()
    href = @base <> "personal/abc.ics"

    stub(fn :delete, _u, headers, _b ->
      send(self(), {:del_headers, headers})
      resp(412, "")
    end)

    assert {:error, :drift} = Caldav.delete_event(href, "rev-1")
    assert_received {:del_headers, headers}
    assert {"if-match", "\"rev-1\""} in headers

    stub(fn :delete, _u, _h, _b -> resp(404, "") end)
    assert {:error, :drift} = Caldav.delete_event(href, "rev-1")
  end

  test "fails closed (no request made) when CalDAV is not configured" do
    refute Application.get_env(:mcp, :caldav_base_url)
    stub(fn _m, _u, _h, _b -> flunk("no HTTP request may be made when unconfigured") end)

    assert {:error, m1} = Caldav.list_calendars()
    assert m1 =~ "not configured"

    assert {:error, m2} =
             Caldav.create_event(%{
               calendar: "Personal",
               summary: "x",
               start_dt: ~U[2026-07-01 10:00:00Z]
             })

    assert m2 =~ "not configured"

    assert {:error, m3} = Caldav.put_update("https://x/y.ics", "ICAL", "e")
    assert m3 =~ "not configured"

    assert {:error, m4} = Caldav.delete_event("https://x/y.ics", "e")
    assert m4 =~ "not configured"
  end

  test "foreign-origin and http-downgrade calendar hrefs are re-anchored to the base origin" do
    configure()

    stub(fn "PROPFIND", _u, _h, body ->
      if body =~ "calendar-home-set",
        do: resp(207, home_xml()),
        else: resp(207, foreign_calendars_xml())
    end)

    assert {:ok, cals} = Caldav.list_calendars()
    urls = Enum.map(cals, & &1["url"])

    assert Enum.all?(urls, &String.starts_with?(&1, "https://dav.example.test/"))
    refute Enum.any?(urls, &(&1 =~ "evil.test"))
    refute Enum.any?(urls, &String.starts_with?(&1, "http://"))
  end

  # ── fixtures ────────────────────────────────────────────────────────────────────

  defp home_xml do
    """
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
  end

  defp calendars_xml, do: calendars_xml(["VEVENT", "VTODO"])

  defp calendars_xml(components) do
    component_set =
      case components do
        :omitted ->
          ""

        components ->
          entries =
            Enum.map_join(components, "", fn component ->
              ~s(<c:comp name="#{component}"/>)
            end)

          "<c:supported-calendar-component-set>#{entries}</c:supported-calendar-component-set>"
      end

    """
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
          #{component_set}
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp two_calendars_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>/SOGo/dav/user/Calendar/personal/</d:href>
        <d:propstat><d:prop>
          <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
          <d:displayname>Personal</d:displayname>
          <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
        </d:prop></d:propstat>
      </d:response>
      <d:response>
        <d:href>/SOGo/dav/user/Calendar/broken/</d:href>
        <d:propstat><d:prop>
          <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
          <d:displayname>Broken</d:displayname>
          <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
        </d:prop></d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp foreign_calendars_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>https://evil.test/cal/x/</d:href>
        <d:propstat><d:prop>
          <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
          <d:displayname>Foreign</d:displayname>
          <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      </d:response>
      <d:response>
        <d:href>http://dav.example.test/cal/down/</d:href>
        <d:propstat><d:prop>
          <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
          <d:displayname>Downgrade</d:displayname>
          <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp report_xml(ical) do
    ~s(<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:response>) <>
      ~s(<d:href>/SOGo/dav/user/Calendar/personal/abc.ics</d:href><d:propstat><d:prop>) <>
      ~s(<d:getetag>"etag-123"</d:getetag><c:calendar-data>) <>
      ical <>
      ~s(</c:calendar-data></d:prop></d:propstat></d:response></d:multistatus>)
  end

  defp single_ical(summary \\ "Standup") do
    """
    BEGIN:VCALENDAR
    BEGIN:VEVENT
    UID:abc
    SUMMARY:#{summary}
    DTSTART:20260615T080000Z
    DTEND:20260615T090000Z
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp daily_ical do
    """
    BEGIN:VCALENDAR
    BEGIN:VEVENT
    UID:daily
    SUMMARY:Daily standup
    DTSTART:20260615T080000Z
    DTEND:20260615T083000Z
    RRULE:FREQ=DAILY
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp upcoming_ical(now) do
    events =
      for {label, hrs} <- [{"e1", 1}, {"e2", 2}, {"e3", 3}] do
        s = DateTime.add(now, hrs * 3600, :second)
        e = DateTime.add(s, 1800, :second)

        "BEGIN:VEVENT\nUID:#{label}\nSUMMARY:#{label}\nDTSTART:#{caldav_stamp(s)}\nDTEND:#{caldav_stamp(e)}\nEND:VEVENT"
      end

    "BEGIN:VCALENDAR\n" <> Enum.join(events, "\n") <> "\nEND:VCALENDAR\n"
  end
end
