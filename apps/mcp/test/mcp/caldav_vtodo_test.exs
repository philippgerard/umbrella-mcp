defmodule Mcp.CaldavVtodoTest do
  use ExUnit.Case, async: false

  alias Mcp.Caldav
  alias Mcp.Caldav.ICal

  @base "https://dav.example.test/SOGo/dav/user/Calendar/"

  setup do
    Application.put_env(:mcp, :caldav_base_url, @base)
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")

    on_exit(fn ->
      Application.delete_env(:mcp, :caldav_base_url)
      Application.delete_env(:mcp, :caldav_username)
      Application.delete_env(:mcp, :caldav_password)
      Application.delete_env(:mcp, :caldav_request)
    end)

    :ok
  end

  test "ICal parses and builds VTODO without requiring VEVENT fields" do
    ical = """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VTODO
    UID:todo-1
    SUMMARY:Call bank
    DESCRIPTION:line1\\nline2
    STATUS:IN-PROCESS
    PRIORITY:3
    DTSTART:20260718T080000Z
    DUE:20260720T100000Z
    COMPLETED:20260721T090000Z
    CATEGORIES:money,admin
    X-MCP-PROJECT:Finance
    RELATED-TO:parent-1
    RRULE:FREQ=WEEKLY;COUNT=2
    SEQUENCE:4
    END:VTODO
    END:VCALENDAR
    """

    assert [todo] = ICal.parse_todos(ical)
    assert todo["uid"] == "todo-1"
    assert todo["title"] == "Call bank"
    assert todo["description"] == "line1\nline2"
    assert todo["status"] == "IN-PROCESS"
    assert todo["priority"] == 3
    assert todo["due_at"] == "2026-07-20T10:00:00Z"
    assert todo["tags"] == ["money", "admin"]
    assert todo["project"] == "Finance"
    assert todo["parent_id"] == "parent-1"
    assert todo["recurrence"] == "FREQ=WEEKLY;COUNT=2"
    assert todo["sequence"] == 4

    {_uid, built} =
      ICal.build_vtodo(%{
        uid: "todo-2",
        title: "Write, safely",
        status: "completed",
        due_at: ~U[2026-07-20 10:00:00Z],
        completed_at: ~U[2026-07-20 09:00:00Z],
        tags: ["writing", "admin"]
      })

    assert built =~ "BEGIN:VTODO"
    assert built =~ "SUMMARY:Write\\, safely"
    assert built =~ "STATUS:COMPLETED"
    assert built =~ "DUE:20260720T100000Z"
    assert built =~ "CATEGORIES:writing,admin"
    assert ICal.parse_events(built) == []
  end

  test "strict VTODO parsing rejects malformed integer properties and invalid statuses" do
    assert {:error, "VTODO has an invalid PRIORITY"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:bad-priority
             SUMMARY:Bad priority
             PRIORITY:3junk
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid SEQUENCE"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:bad-sequence
             SUMMARY:Bad sequence
             SEQUENCE:4junk
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid PRIORITY"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:zero-priority
             SUMMARY:Priority zero is undefined and not mirrored locally
             PRIORITY:0
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid PRIORITY"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:high-priority
             SUMMARY:Priority too large
             PRIORITY:10
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid SEQUENCE"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:negative-sequence
             SUMMARY:Negative sequence
             SEQUENCE:-1
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid STATUS"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:bad-status
             SUMMARY:Bad status
             STATUS:STARTED
             END:VTODO
             END:VCALENDAR
             """)

    assert {:ok, [%{"uid" => "absent-status"}]} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:absent-status
             SUMMARY:No status remains allowed
             END:VTODO
             END:VCALENDAR
             """)
  end

  test "strict VTODO parsing accepts exact UTC date and valid TZID date-times" do
    assert {:ok, [utc]} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:valid-utc
             SUMMARY:UTC due
             PRIORITY:1
             SEQUENCE:0
             DUE:20260720T100000Z
             END:VTODO
             END:VCALENDAR
             """)

    assert utc["due_at"] == "2026-07-20T10:00:00Z"
    assert utc["priority"] == 1
    assert utc["sequence"] == 0

    assert {:ok, [date]} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:valid-date
             SUMMARY:Date due
             DUE;VALUE=DATE:20260720
             END:VTODO
             END:VCALENDAR
             """)

    assert date["due_at"] == "2026-07-20T00:00:00Z"

    assert {:ok, [tzid]} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:valid-tzid
             SUMMARY:TZID due
             DTSTART;TZID=Europe/Berlin:20260720T100000
             DUE;TZID=Europe/Berlin:20260720T110000
             COMPLETED;TZID=Europe/Berlin:20260720T120000
             PRIORITY:9
             SEQUENCE:5
             END:VTODO
             END:VCALENDAR
             """)

    assert tzid["defer_at"] == "2026-07-20T08:00:00Z"
    assert tzid["due_at"] == "2026-07-20T09:00:00Z"
    assert tzid["completed_at"] == "2026-07-20T10:00:00Z"
    assert tzid["priority"] == 9
    assert tzid["sequence"] == 5
  end

  test "strict VTODO parsing rejects trailing bytes invalid TZID and malformed dates" do
    assert {:error, "VTODO has an invalid date property"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:trailing-due
             SUMMARY:Trailing due
             DUE:20260720T100000ZJUNKZ
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid date property"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:bad-tzid
             SUMMARY:Invalid timezone
             DUE;TZID=Invalid/Zone:20260720T100000
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid date property"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:bad-dtstart
             SUMMARY:Malformed dtstart
             DTSTART:20260720T1000Z
             END:VTODO
             END:VCALENDAR
             """)

    assert {:error, "VTODO has an invalid date property"} =
             ICal.parse_todos_strict("""
             BEGIN:VCALENDAR
             BEGIN:VTODO
             UID:bad-completed
             SUMMARY:Malformed completed
             COMPLETED:20260732T100000Z
             END:VTODO
             END:VCALENDAR
             """)
  end

  test "get_todos_detailed reports complete VTODO reads with href and etag" do
    owner = self()

    stub(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      "REPORT", _url, _headers, body ->
        send(owner, {:report_body, body})
        resp(207, report_xml(vtodo_ical()))
    end)

    assert {:ok, result} = Caldav.get_todos_detailed(%{})
    assert result.complete? == true
    assert [%{"uid" => "todo-1", "title" => "Remote todo"} = todo] = result.todos
    assert todo["href"] == @base <> "personal/todo-1.ics"
    assert todo["etag"] == "etag-1"
    assert todo["calendar"] == "Personal"
    assert todo["calendar_url"] == @base <> "personal/"
    assert_received {:report_body, body}
    assert body =~ ~s(<c:comp-filter name="VTODO"/>)
  end

  test "create update and delete VTODO use CalDAV precondition headers" do
    owner = self()

    stub(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())

      :put, url, headers, body ->
        send(owner, {:put, url, headers, body})
        resp(201, "", [{"etag", "\"created\""}])
    end)

    assert {:ok, created} =
             Caldav.create_todo(%{calendar: "Personal", uid: "todo-2", title: "Create remote"})

    assert_received {:put, href, headers, body}
    assert href == created["href"]
    assert String.ends_with?(href, "/todo-2.ics")
    assert created["calendar"] == "Personal"
    assert created["calendar_url"] == @base <> "personal/"
    assert {"if-none-match", "*"} in headers
    assert body =~ "BEGIN:VTODO"

    stub(fn :put, _url, headers, body ->
      send(owner, {:update, headers, body})
      resp(200, "", [{"etag", "\"updated\""}])
    end)

    assert {:ok, updated} =
             Caldav.update_todo(
               created["href"],
               %{
                 uid: "todo-2",
                 title: "Updated",
                 sequence: 1,
                 calendar_url: created["calendar_url"]
               },
               "created"
             )

    assert updated["sequence"] == 2
    assert updated["calendar_url"] == created["calendar_url"]
    assert_received {:update, update_headers, update_body}
    assert {"if-match", "\"created\""} in update_headers
    assert update_body =~ "SEQUENCE:2"

    stub(fn :delete, _url, headers, _body ->
      send(owner, {:delete, headers})
      resp(404, "")
    end)

    assert {:ok, %{"idempotent" => true}} = Caldav.delete_todo(created["href"], "updated")
    assert_received {:delete, delete_headers}
    assert {"if-match", "\"updated\""} in delete_headers
  end

  test "VTODO creates use the stable UID as one safely encoded resource segment" do
    stub(fn
      "PROPFIND", _url, _headers, body ->
        if body =~ "calendar-home-set",
          do: resp(207, home_xml()),
          else: resp(207, calendars_xml())
    end)

    assert {:ok, action} =
             Caldav.prepare_create_todo(%{
               calendar: "Personal",
               uid: "stable/id+token",
               title: "Stable resource"
             })

    assert action["href"] == @base <> "personal/stable%2Fid%2Btoken.ics"
    assert action["ical"] =~ "UID:stable/id+token"
  end

  test "a safe PUT Location becomes the canonical VTODO href while unsafe locations are ignored" do
    requested = @base <> "personal/requested.ics"
    calendar_url = @base <> "personal/"

    action = %{
      "operation" => "create",
      "href" => requested,
      "calendar_url" => calendar_url,
      "ical" =>
        "BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:todo-location\r\nEND:VTODO\r\nEND:VCALENDAR\r\n"
    }

    stub(fn :put, ^requested, _headers, _body ->
      resp(201, "", [{"Location", "canonical.ics"}, {"ETag", "\"created\""}])
    end)

    assert {:ok, %{"href" => canonical, "etag" => "\"created\""}} =
             Caldav.execute_todo_action(action)

    assert canonical == @base <> "personal/canonical.ics"

    stub(fn :put, ^requested, _headers, _body ->
      resp(201, "", [{"location", "https://attacker.example/other.ics"}])
    end)

    assert {:ok, %{"href" => ^requested, "etag" => nil}} =
             Caldav.execute_todo_action(action)
  end

  test "an asynchronous PUT response is not treated as a completed VTODO write" do
    requested = @base <> "personal/requested.ics"

    stub(fn :put, ^requested, _headers, _body -> resp(202, "") end)

    assert {:error, message} =
             Caldav.execute_todo_action(%{
               "operation" => "create",
               "href" => requested,
               "calendar_url" => @base <> "personal/",
               "ical" => "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"
             })

    assert message =~ "did not complete synchronously"
  end

  test "UID lookup accepts exactly one direct child with an ETag and fails closed otherwise" do
    calendar_url = @base <> "personal/"
    todo = vtodo_ical()

    stub(fn "REPORT", ^calendar_url, _headers, _body ->
      resp(
        207,
        report_xml_entries([{todo, "/SOGo/dav/user/Calendar/personal/canonical.ics", "etag-1"}])
      )
    end)

    assert {:ok, found} = Caldav.find_todo_resource(calendar_url, "todo-1")
    assert found["href"] == calendar_url <> "canonical.ics"
    assert found["etag"] == "etag-1"

    stub(fn "REPORT", ^calendar_url, _headers, _body ->
      resp(
        207,
        report_xml_entries([
          {todo, "/SOGo/dav/user/Calendar/personal/first.ics", "etag-1"},
          {todo, "/SOGo/dav/user/Calendar/personal/second.ics", "etag-2"}
        ])
      )
    end)

    assert {:error, :ambiguous} = Caldav.find_todo_resource(calendar_url, "todo-1")

    stub(fn "REPORT", ^calendar_url, _headers, _body ->
      resp(
        207,
        report_xml_entries([{todo, "/SOGo/dav/user/Calendar/personal/no-etag.ics", nil}])
      )
    end)

    assert {:error, :missing_etag} = Caldav.find_todo_resource(calendar_url, "todo-1")

    stub(fn "REPORT", ^calendar_url, _headers, _body ->
      resp(
        207,
        report_xml_entries([{todo, "/SOGo/dav/user/Calendar/other/outside.ics", "etag-3"}])
      )
    end)

    assert {:error, :unsafe_href} = Caldav.find_todo_resource(calendar_url, "todo-1")
  end

  test "update and delete fail closed when no ETag is available" do
    owner = self()

    stub(fn method, _url, _headers, _body ->
      send(owner, {:unsafe_request, method})
      resp(500, "must not happen")
    end)

    href = @base <> "personal/todo-1.ics"

    assert {:error, :missing_etag} =
             Caldav.update_todo(href, %{uid: "todo-1", title: "Unsafe"}, nil)

    assert {:error, :missing_etag} = Caldav.delete_todo(href, "")
    refute_received {:unsafe_request, _}
  end

  test "update and delete reject off-origin hrefs before attaching CalDAV credentials" do
    owner = self()

    stub(fn method, url, headers, _body ->
      send(owner, {:unsafe_request, method, url, headers})
      resp(200, "must not happen")
    end)

    evil_href = "https://evil.example/todo.ics"

    assert {:error, update_error} =
             Caldav.update_todo(
               evil_href,
               %{uid: "todo-1", title: "Do not leak"},
               "etag-1"
             )

    assert update_error =~ "not on the configured server"

    assert {:error, delete_error} = Caldav.delete_todo(evil_href, "etag-1")
    assert delete_error =~ "not on the configured server"
    refute_received {:unsafe_request, _, _, _}
  end

  defp stub(fun), do: Application.put_env(:mcp, :caldav_request, fun)

  defp resp(status, body, headers \\ []),
    do: {:ok, %Finch.Response{status: status, body: body, headers: headers}}

  defp home_xml do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>/SOGo/dav/user/</d:href><d:propstat><d:prop>
        <d:current-user-principal><d:href>/SOGo/dav/user/</d:href></d:current-user-principal>
        <c:calendar-home-set><d:href>/SOGo/dav/user/Calendar/</d:href></c:calendar-home-set>
      </d:prop></d:propstat></d:response>
    </d:multistatus>
    """
  end

  defp calendars_xml do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>/SOGo/dav/user/Calendar/personal/</d:href><d:propstat><d:prop>
        <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
        <d:displayname>Personal</d:displayname>
        <c:supported-calendar-component-set><c:comp name="VEVENT"/><c:comp name="VTODO"/></c:supported-calendar-component-set>
      </d:prop></d:propstat></d:response>
    </d:multistatus>
    """
  end

  defp report_xml(ical) when is_binary(ical) do
    ~s(<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:response>) <>
      ~s(<d:href>/SOGo/dav/user/Calendar/personal/todo-1.ics</d:href><d:propstat><d:prop>) <>
      ~s(<d:getetag>"etag-1"</d:getetag><c:calendar-data>) <>
      ical <>
      ~s(</c:calendar-data></d:prop></d:propstat></d:response></d:multistatus>)
  end

  defp report_xml_entries(items) do
    responses =
      Enum.map_join(items, "\n", fn {ical, href, etag} ->
        etag_xml = if etag, do: ~s(<d:getetag>"#{etag}"</d:getetag>), else: ""

        """
        <d:response><d:href>#{href}</d:href><d:propstat><d:prop>
          #{etag_xml}<c:calendar-data>#{ical}</c:calendar-data>
        </d:prop></d:propstat></d:response>
        """
      end)

    """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      #{responses}
    </d:multistatus>
    """
  end

  defp vtodo_ical do
    """
    BEGIN:VCALENDAR
    BEGIN:VTODO
    UID:todo-1
    SUMMARY:Remote todo
    STATUS:NEEDS-ACTION
    DUE:20260720T100000Z
    END:VTODO
    END:VCALENDAR
    """
  end
end
