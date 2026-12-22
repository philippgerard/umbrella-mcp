defmodule Mcp.CaldavToolsTest do
  @moduledoc """
  The CalDAV tool wrappers (read tools, direct create, approval-gated
  update/delete) plus the residual `Mcp.Caldav` / `Mcp.Caldav.ICal` branches the
  HTTP test misses. The network seam (`:caldav_request`) is stubbed with canned
  Finch responses; the staged update/delete are driven through
  `Mcp.Approvals.Executor.run/2` against the same stub.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Caldav
  alias Mcp.Caldav.ICal
  alias Mcp.Approvals
  alias Mcp.Approvals.Executor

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

  defp propfind_resp(body) do
    if body =~ "calendar-home-set",
      do: resp(207, home_xml()),
      else: resp(207, calendars_xml())
  end

  defp start_approvals do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end

  # ── read tools ──────────────────────────────────────────────────────────────────

  describe "read tool wrappers" do
    test "cal.list_calendars returns the shaped calendars" do
      configure()
      stub(fn "PROPFIND", _u, _h, body -> propfind_resp(body) end)

      assert {:ok, %{"calendars" => [cal]}} = call_tool(Mcp.Tools.CaldavListCalendars, %{})
      assert cal["name"] == "Personal"
    end

    test "cal.list_calendars surfaces the not-configured error envelope" do
      assert {:error, msg} = call_tool(Mcp.Tools.CaldavListCalendars, %{})
      assert msg =~ "not configured"
    end

    test "cal.get_events wraps events for an explicit window" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        "REPORT", _u, _h, _b -> resp(207, report_xml(single_ical()))
      end)

      assert {:ok, %{"events" => [ev]}} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{start: "2026-06-15", end: "2026-06-15"})

      assert ev["summary"] == "Standup"

      assert {:ok, compact} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{
                 start: "2026-06-15",
                 end: "2026-06-15",
                 detailed: false
               })

      assert Map.keys(compact) == ["events"]
    end

    test "cal.get_events detailed mode returns a complete per-calendar envelope" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        "REPORT", _u, _h, _b -> resp(207, report_xml(single_ical()))
      end)

      assert {:ok,
              %{
                "events" => [%{"summary" => "Standup"}],
                "complete" => true,
                "calendar_results" => [
                  %{
                    "calendar" => %{"name" => "Personal"},
                    "status" => "ok",
                    "event_count" => 1
                  }
                ]
              }} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{
                 start: "2026-06-15",
                 end: "2026-06-15",
                 detailed: true
               })
    end

    test "cal.get_events detailed mode exposes one oversized calendar response" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body ->
          if body =~ "calendar-home-set",
            do: resp(207, home_xml()),
            else: resp(207, two_calendars_xml())

        "REPORT", url, _h, _b ->
          if String.ends_with?(url, "/personal/"),
            do: resp(207, report_xml(single_ical())),
            else: {:error, %Mcp.Dav.ResponseTooLargeError{max_bytes: 1024}}
      end)

      assert {:ok, detailed} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{
                 start: "2026-06-15",
                 end: "2026-06-15",
                 detailed: true
               })

      assert detailed["complete"] == false
      assert [%{"summary" => "Standup"}] = detailed["events"]
      assert [personal, broken] = detailed["calendar_results"]
      assert personal["status"] == "ok"
      assert personal["calendar"]["name"] == "Personal"
      assert broken["status"] == "error"
      assert broken["calendar"]["name"] == "Broken"
      assert broken["error"] =~ "DAV response exceeds the configured 1024-byte limit"
    end

    test "cal.get_events detailed mode reports zero discovered calendars as incomplete" do
      configure()

      empty_multistatus =
        ~s|<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"/>|

      stub(fn "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, empty_multistatus)
      end)

      assert {:ok,
              %{
                "events" => [],
                "complete" => false,
                "calendar_results" => []
              }} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{
                 start: "2026-06-15",
                 end: "2026-06-15",
                 detailed: true
               })
    end

    test "cal.get_events detailed mode narrows collection and results by calendar" do
      configure()
      test_pid = self()

      stub(fn
        "PROPFIND", _u, _h, body ->
          if body =~ "calendar-home-set",
            do: resp(207, home_xml()),
            else: resp(207, two_calendars_xml())

        "REPORT", url, _h, _b ->
          send(test_pid, {:reported_calendar, url})
          resp(207, report_xml(single_ical("Focused")))
      end)

      assert {:ok, detailed} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{
                 start: "2026-06-15",
                 end: "2026-06-15",
                 calendar: "Broken",
                 detailed: true
               })

      assert detailed["complete"] == true
      assert [%{"summary" => "Focused", "calendar" => "Broken"}] = detailed["events"]

      assert [%{"calendar" => %{"name" => "Broken"}, "status" => "ok"}] =
               detailed["calendar_results"]

      assert_receive {:reported_calendar, url}
      assert String.ends_with?(url, "/broken/")
      refute_receive {:reported_calendar, _url}
    end

    test "cal.get_events advertises its optional detailed boolean" do
      schema = Mcp.Tools.CaldavGetEvents.input_schema()
      detailed = schema["properties"]["detailed"]

      assert detailed["type"] == "boolean"
      assert detailed["description"] =~ "authoritative reads"
      refute "detailed" in Map.get(schema, "required", [])
    end

    test "cal.get_events rejects an unparseable bound" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("no request on a parse failure") end)

      assert {:error, msg} = call_tool(Mcp.Tools.CaldavGetEvents, %{start: "13/07/2026"})
      assert msg =~ "Invalid datetime"
    end

    test "cal.get_events defaults a blank start and rejects an unparseable end" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("no request on a parse failure") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.CaldavGetEvents, %{start: "", end: "31/13/2026"})

      assert msg =~ "Invalid datetime"
    end

    test "cal.get_events surfaces the not-configured error" do
      assert {:error, msg} = call_tool(Mcp.Tools.CaldavGetEvents, %{})
      assert msg =~ "not configured"
    end

    test "cal.get_upcoming returns the next events" do
      configure()
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        "REPORT", _u, _h, _b -> resp(207, report_xml(upcoming_ical(now)))
      end)

      assert {:ok, %{"events" => events}} =
               call_tool(Mcp.Tools.CaldavGetUpcoming, %{count: 2})

      assert length(events) == 2
    end

    test "cal.get_upcoming surfaces the not-configured error" do
      assert {:error, msg} = call_tool(Mcp.Tools.CaldavGetUpcoming, %{})
      assert msg =~ "not configured"
    end
  end

  # ── create tool (direct cal:write) ────────────────────────────────────────────

  describe "cal.create_event tool" do
    test "creates an event and returns href/etag" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        :put, _u, _h, _b -> resp(201, "", [{"etag", "\"new\""}])
      end)

      assert {:ok, res} =
               call_tool(Mcp.Tools.CaldavCreateEvent, %{
                 calendar: "Personal",
                 summary: "Lunch",
                 start: "2026-07-01T12:00:00Z"
               })

      assert res["etag"] == "\"new\""
      assert res["calendar"] == "Personal"
    end

    test "rejects an unparseable start" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("no request on a parse failure") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.CaldavCreateEvent, %{
                 calendar: "Personal",
                 summary: "x",
                 start: "nope"
               })

      assert msg =~ "Invalid datetime"
    end

    test "fails closed when unconfigured" do
      assert {:error, msg} =
               call_tool(Mcp.Tools.CaldavCreateEvent, %{
                 calendar: "Personal",
                 summary: "x",
                 start: "2026-07-01T12:00:00Z"
               })

      assert msg =~ "not configured"
    end
  end

  # ── approval-gated tools (update / delete / status) ───────────────────────────

  describe "cal.delete_event tool (staged)" do
    setup do
      start_approvals()
      :ok
    end

    test "stages a pending_approval envelope and executes via the executor" do
      configure()

      href = @base <> "personal/abc.ics"

      assert {:ok, pending} =
               call_tool(Mcp.Tools.CaldavDeleteEvent, %{
                 href: href,
                 etag: "\"cur\"",
                 summary: "Standup"
               })

      assert pending["status"] == "pending_approval"
      assert is_binary(pending["request_id"])

      payload = Approvals.resolved_payload(Approvals.get(pending["request_id"]))
      assert payload["href"] == href

      stub(fn :delete, ^href, headers, _b ->
        assert {"if-match", "\"cur\""} in headers
        resp(204, "")
      end)

      assert {:ok, %{"deleted" => true, "href" => ^href}} =
               Executor.run("cal.delete_event", payload)
    end

    test "cal.check_approval_status reflects the staged row, then errors on a bad id" do
      configure()
      conn_frame = frame([], "cal-status")

      {:ok, pending} =
        call_tool(
          Mcp.Tools.CaldavDeleteEvent,
          %{href: @base <> "x.ics", etag: "e"},
          conn_frame
        )

      id = pending["request_id"]

      assert {:ok, status} =
               call_tool(Mcp.Tools.CaldavCheckApprovalStatus, %{request_id: id}, conn_frame)

      assert status["status"] == "pending"
      assert status["tool"] == "cal.delete_event"

      assert {:error, msg} =
               call_tool(
                 Mcp.Tools.CaldavCheckApprovalStatus,
                 %{request_id: "no-such-id"},
                 conn_frame
               )

      assert msg =~ "No such request_id"
    end
  end

  describe "cal.update_event tool (staged)" do
    setup do
      start_approvals()
      :ok
    end

    test "merges, stages a pending envelope, then executes via the executor" do
      configure()
      href = @base <> "personal/abc.ics"

      stub(fn :get, ^href, _h, _b ->
        resp(200, single_ical("Old title"), [{"etag", "\"cur\""}])
      end)

      assert {:ok, pending} =
               call_tool(Mcp.Tools.CaldavUpdateEvent, %{href: href, summary: "New title"})

      assert pending["status"] == "pending_approval"

      payload = Approvals.resolved_payload(Approvals.get(pending["request_id"]))
      assert payload["href"] == href
      assert payload["ical"] =~ "SUMMARY:New title"

      stub(fn :put, ^href, headers, _b ->
        assert {"if-match", "\"cur\""} in headers
        resp(200, "", [{"etag", "\"next\""}])
      end)

      assert {:ok, %{"updated" => true, "etag" => "\"next\""}} =
               Executor.run("cal.update_event", payload)
    end

    test "rejects an unparseable datetime before staging" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("no request on a parse failure") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.CaldavUpdateEvent, %{href: @base <> "x.ics", start: "nope"})

      assert msg =~ "Invalid datetime"
    end

    test "surfaces a prepare_update error (event gone) as an error envelope" do
      configure()
      stub(fn :get, _u, _h, _b -> resp(404, "") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.CaldavUpdateEvent, %{href: @base <> "gone.ics", summary: "x"})

      assert msg =~ "event not found"
    end
  end

  # ── Caldav domain residual branches ───────────────────────────────────────────

  describe "Caldav.get_events" do
    test "filters to a single named calendar" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        "REPORT", _u, _h, _b -> resp(207, report_xml(single_ical()))
      end)

      assert {:ok, [ev]} =
               Caldav.get_events(%{
                 start: ~U[2026-06-15 00:00:00Z],
                 end: ~U[2026-06-16 00:00:00Z],
                 calendar: "Personal"
               })

      assert ev["calendar"] == "Personal"
    end

    test "an unknown calendar filter yields no events (and no REPORT)" do
      configure()
      stub(fn "PROPFIND", _u, _h, body -> propfind_resp(body) end)

      assert {:ok, []} =
               Caldav.get_events(%{
                 start: ~U[2026-06-15 00:00:00Z],
                 end: ~U[2026-06-16 00:00:00Z],
                 calendar: "Nonexistent"
               })
    end

    test "a per-calendar REPORT error is swallowed (empty, not a crash)" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        "REPORT", _u, _h, _b -> resp(500, "boom")
      end)

      assert {:ok, []} =
               Caldav.get_events(%{
                 start: ~U[2026-06-15 00:00:00Z],
                 end: ~U[2026-06-16 00:00:00Z]
               })
    end

    test "an event without an ETag drops the etag key" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        "REPORT", _u, _h, _b -> resp(207, report_xml_no_etag(single_ical()))
      end)

      assert {:ok, [ev]} =
               Caldav.get_events(%{
                 start: ~U[2026-06-15 00:00:00Z],
                 end: ~U[2026-06-16 00:00:00Z]
               })

      refute Map.has_key?(ev, "etag")
    end
  end

  describe "Caldav.list_calendars discovery + transport branches" do
    test "follows current-user-principal when calendar-home-set is absent" do
      configure()

      stub(fn "PROPFIND", url, _h, body ->
        cond do
          url =~ "user/me/" -> resp(207, home_xml())
          body =~ "calendar-home-set" -> resp(207, principal_only_xml())
          true -> resp(207, calendars_xml())
        end
      end)

      assert {:ok, [cal]} = Caldav.list_calendars()
      assert cal["name"] == "Personal"
    end

    test "falls back to the configured base when discovery yields no home/principal" do
      configure()

      stub(fn "PROPFIND", _u, _h, body ->
        if body =~ "calendar-home-set",
          do: resp(207, no_home_xml()),
          else: resp(207, calendars_xml())
      end)

      assert {:ok, [cal]} = Caldav.list_calendars()
      assert cal["name"] == "Personal"
    end

    test "reports an HTTP error status from discovery" do
      configure()
      stub(fn "PROPFIND", _u, _h, _b -> resp(500, "nope") end)

      assert {:error, msg} = Caldav.list_calendars()
      assert msg =~ "HTTP 500"
    end

    test "reports a transport failure from discovery" do
      configure()
      stub(fn "PROPFIND", _u, _h, _b -> {:error, %Mint.TransportError{reason: :closed}} end)

      assert {:error, msg} = Caldav.list_calendars()
      assert msg =~ "failed"
    end
  end

  describe "Caldav.create_event error branches" do
    test "calendar is required" do
      assert {:error, msg} =
               Caldav.create_event(%{summary: "x", start_dt: ~U[2026-07-01 10:00:00Z]})

      assert msg =~ "calendar is required"
    end

    test "calendar not found" do
      configure()
      stub(fn "PROPFIND", _u, _h, body -> propfind_resp(body) end)

      assert {:error, msg} =
               Caldav.create_event(%{
                 calendar: "Nope",
                 summary: "x",
                 start_dt: ~U[2026-07-01 10:00:00Z]
               })

      assert msg =~ "calendar not found"
    end

    test "a missing start is rejected" do
      configure()
      stub(fn "PROPFIND", _u, _h, body -> propfind_resp(body) end)

      assert {:error, msg} = Caldav.create_event(%{calendar: "Personal", summary: "x"})
      assert msg =~ "start datetime is required"
    end

    test "a PUT precondition failure is reported" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        :put, _u, _h, _b -> resp(412, "")
      end)

      assert {:error, msg} =
               Caldav.create_event(%{
                 calendar: "Personal",
                 summary: "x",
                 start_dt: ~U[2026-07-01 10:00:00Z]
               })

      assert msg =~ "precondition failed"
    end

    test "a PUT server error is surfaced" do
      configure()

      stub(fn
        "PROPFIND", _u, _h, body -> propfind_resp(body)
        :put, _u, _h, _b -> resp(500, "boom")
      end)

      assert {:error, msg} =
               Caldav.create_event(%{
                 calendar: "Personal",
                 summary: "x",
                 start_dt: ~U[2026-07-01 10:00:00Z]
               })

      assert msg =~ "HTTP 500"
    end
  end

  describe "Caldav.prepare_update / put_update / delete_event error branches" do
    @href @base <> "personal/abc.ics"

    test "no VEVENT at the href" do
      configure()

      stub(fn :get, _u, _h, _b ->
        resp(200, "BEGIN:VCALENDAR\nEND:VCALENDAR\n", [{"etag", "\"c\""}])
      end)

      assert {:error, msg} = Caldav.prepare_update(@href, %{summary: "x"})
      assert msg =~ "no VEVENT found"
    end

    test "fetch_event surfaces a non-404 HTTP error" do
      configure()
      stub(fn :get, _u, _h, _b -> resp(500, "boom") end)

      assert {:error, msg} = Caldav.prepare_update(@href, %{summary: "x"})
      assert msg =~ "HTTP 500"
    end

    test "fetch_event surfaces a transport failure" do
      configure()
      stub(fn :get, _u, _h, _b -> {:error, %Mint.TransportError{reason: :timeout}} end)

      assert {:error, msg} = Caldav.prepare_update(@href, %{summary: "x"})
      assert msg =~ "failed"
    end

    test "put_update surfaces a non-precondition HTTP error" do
      configure()
      stub(fn :put, _u, _h, _b -> resp(500, "boom") end)

      assert {:error, msg} = Caldav.put_update(@href, "ICAL", "e")
      assert msg =~ "HTTP 500"
      refute msg == "drift"
    end

    test "put_update surfaces a transport failure" do
      configure()
      stub(fn :put, _u, _h, _b -> {:error, %Mint.TransportError{reason: :closed}} end)

      assert {:error, msg} = Caldav.put_update(@href, "ICAL", "e")
      assert msg =~ "failed"
    end

    test "delete_event succeeds on a 2xx" do
      configure()
      stub(fn :delete, _u, _h, _b -> resp(204, "") end)

      assert {:ok, %{"deleted" => true, "status" => 204}} = Caldav.delete_event(@href, "e")
    end

    test "delete_event surfaces a server error" do
      configure()
      stub(fn :delete, _u, _h, _b -> resp(500, "boom") end)

      assert {:error, msg} = Caldav.delete_event(@href, "e")
      assert msg =~ "HTTP 500"
    end

    test "delete_event surfaces a transport failure" do
      configure()
      stub(fn :delete, _u, _h, _b -> {:error, %Mint.TransportError{reason: :closed}} end)

      assert {:error, msg} = Caldav.delete_event(@href, "e")
      assert msg =~ "failed"
    end

    # The write path dials the href WITH the CalDAV Basic-auth credentials, so an
    # off-origin href would leak them / SSRF an internal host. All three write
    # entrypoints must refuse it BEFORE any request goes out.
    test "prepare_update refuses an off-origin href without dialing it (no credential leak)" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      for evil <- ["https://attacker.example/collect", "http://169.254.169.254/latest/meta-data/"] do
        assert {:error, msg} = Caldav.prepare_update(evil, %{summary: "x"})
        assert msg =~ "not on the configured server"
      end
    end

    test "delete_event refuses an off-origin href without dialing it" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      assert {:error, msg} = Caldav.delete_event("https://attacker.example/x.ics", "e")
      assert msg =~ "not on the configured server"
    end

    test "put_update refuses an off-origin href without dialing it" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      assert {:error, msg} = Caldav.put_update("https://attacker.example/x.ics", "ICAL", "e")
      assert msg =~ "not on the configured server"
    end

    test "cal.update_event tool surfaces the off-origin refusal as an error envelope" do
      start_approvals()
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.CaldavUpdateEvent, %{
                 href: "https://attacker.example/collect",
                 summary: "x"
               })

      assert msg =~ "not on the configured server"
    end
  end

  describe "Caldav.merge_event_fields / resolve ports" do
    test "tolerates a missing or unparseable current start/end" do
      merged =
        Caldav.merge_event_fields(
          %{"uid" => "u", "summary" => "s", "start" => "garbage", "end" => nil},
          %{}
        )

      assert merged.start_dt == nil
      assert merged.end_dt == nil
    end

    test "resolves http origins and same-origin http hrefs" do
      base = "http://cal.test/dav/"
      assert Caldav.resolve(base, "/p/x.ics") == "http://cal.test/p/x.ics"
      assert Caldav.resolve(base, "http://cal.test/dav/y.ics") == "http://cal.test/dav/y.ics"
    end
  end

  describe "Caldav.Xml XXE hardening" do
    test "a multistatus declaring a DOCTYPE/entity is refused (parsed as empty), not fed to xmerl" do
      xxe =
        ~s(<?xml version="1.0"?><!DOCTYPE r [<!ENTITY x SYSTEM "file:///etc/passwd">]>) <>
          ~s(<d:multistatus xmlns:d="DAV:"><d:response><d:href>/c/&x;</d:href></d:response></d:multistatus>)

      assert Mcp.Caldav.Xml.parse_multistatus(xxe) == []
    end

    test "a normal multistatus (no DTD) still parses" do
      ok =
        ~s(<d:multistatus xmlns:d="DAV:"><d:response><d:href>/c/x.ics</d:href></d:response></d:multistatus>)

      assert [%{href: "/c/x.ics"}] = Mcp.Caldav.Xml.parse_multistatus(ok)
    end
  end

  # ── ICal residual branches ────────────────────────────────────────────────────

  describe "ICal.parse_events residual branches" do
    test "non-binary input is empty" do
      assert ICal.parse_events(nil) == []
      assert ICal.parse_events(123) == []
    end

    test "a structural line without a colon is ignored" do
      ical = """
      BEGIN:VEVENT
      UID:nc
      NOCOLONLINE
      SUMMARY:Has junk
      DTSTART:20260101T000000Z
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["summary"] == "Has junk"
    end

    test "a quoted colon in a param value does not split the property early" do
      ical = """
      BEGIN:VEVENT
      UID:q
      DTSTART;X-NS="urn:x:y":20260101T000000Z
      SUMMARY:Quoted
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["start"] == "2026-01-01T00:00:00Z"
      assert e["summary"] == "Quoted"
    end

    test "a valueless param and an empty RRULE are tolerated" do
      ical = """
      BEGIN:VEVENT
      UID:p
      DTSTART;FLOATING:20260101T120000
      RRULE:
      SUMMARY:Floating
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["start"] == "2026-01-01T12:00:00Z"
    end

    test "EXDATE values are collected" do
      ical = """
      BEGIN:VCALENDAR
      BEGIN:VEVENT
      UID:rx
      SUMMARY:Daily
      DTSTART:20260101T090000Z
      DTEND:20260101T093000Z
      RRULE:FREQ=DAILY
      EXDATE:20260102T090000Z,20260103T090000Z
      END:VEVENT
      END:VCALENDAR
      """

      starts =
        ical
        |> ICal.parse_events({~U[2026-01-01 00:00:00Z], ~U[2026-01-05 00:00:00Z]})
        |> Enum.map(& &1["start"])

      assert starts == ["2026-01-01T09:00:00Z", "2026-01-04T09:00:00Z"]
    end

    test "a malformed all-day date yields no usable start" do
      short = """
      BEGIN:VEVENT
      UID:bad
      SUMMARY:Bad date
      DTSTART;VALUE=DATE:2026
      END:VEVENT
      """

      [e1] = ICal.parse_events(short)
      assert e1["start"] == nil

      # well-formed length, invalid calendar date (month 13)
      out_of_range = """
      BEGIN:VEVENT
      UID:bad2
      SUMMARY:Out of range
      DTSTART;VALUE=DATE:20261352
      END:VEVENT
      """

      [e2] = ICal.parse_events(out_of_range)
      assert e2["start"] == nil
    end

    test "a malformed UTC datetime yields no usable start" do
      ical = """
      BEGIN:VEVENT
      UID:badz
      SUMMARY:Bad Z
      DTSTART:not-a-dateZ
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["start"] == nil
    end

    test "an unknown TZID falls back to a floating-as-UTC read" do
      ical = """
      BEGIN:VEVENT
      UID:tz
      SUMMARY:Bad zone
      DTSTART;TZID=Invalid/Zone:20260101T120000
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["start"] == "2026-01-01T12:00:00Z"
    end

    test "an ambiguous (fall-back DST) local time resolves" do
      ical = """
      BEGIN:VEVENT
      UID:amb
      SUMMARY:Ambiguous
      DTSTART;TZID=Europe/Berlin:20261025T023000
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["start"] =~ "2026-10-25T"
    end

    test "a gap (spring-forward DST) local time resolves" do
      ical = """
      BEGIN:VEVENT
      UID:gap
      SUMMARY:Gap
      DTSTART;TZID=Europe/Berlin:20260329T023000
      END:VEVENT
      """

      [e] = ICal.parse_events(ical)
      assert e["start"] =~ "2026-03-29T"
    end
  end

  describe "ICal.build_vevent residual branches" do
    test "an empty-string property is omitted" do
      {_uid, ical} =
        ICal.build_vevent(%{
          summary: "Has summary",
          location: "",
          description: "",
          start_dt: ~U[2026-07-01 10:00:00Z],
          end_dt: ~U[2026-07-01 11:00:00Z]
        })

      assert ical =~ "SUMMARY:Has summary"
      refute ical =~ "LOCATION:"
      refute ical =~ "DESCRIPTION:"
    end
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

  defp principal_only_xml do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>/SOGo/dav/user/</d:href>
        <d:propstat><d:prop>
          <d:current-user-principal><d:href>/SOGo/dav/user/me/</d:href></d:current-user-principal>
        </d:prop></d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp no_home_xml do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>/SOGo/dav/user/</d:href>
        <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp calendars_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:cs="http://apple.com/ns/ical/">
      <d:response>
        <d:href>/SOGo/dav/user/Calendar/personal/</d:href>
        <d:propstat><d:prop>
          <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
          <d:displayname>Personal</d:displayname>
          <cs:calendar-color>#FF0000</cs:calendar-color>
          <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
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

  defp report_xml(ical) do
    ~s(<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:response>) <>
      ~s(<d:href>/SOGo/dav/user/Calendar/personal/abc.ics</d:href><d:propstat><d:prop>) <>
      ~s(<d:getetag>"etag-123"</d:getetag><c:calendar-data>) <>
      ical <>
      ~s(</c:calendar-data></d:prop></d:propstat></d:response></d:multistatus>)
  end

  defp report_xml_no_etag(ical) do
    ~s(<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:response>) <>
      ~s(<d:href>/SOGo/dav/user/Calendar/personal/abc.ics</d:href><d:propstat><d:prop>) <>
      ~s(<c:calendar-data>) <>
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

  defp caldav_stamp(dt),
    do: dt |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y%m%dT%H%M%SZ")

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
