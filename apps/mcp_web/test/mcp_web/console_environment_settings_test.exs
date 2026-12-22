defmodule McpWeb.Console.EnvironmentSettingsTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Mcp.Environment
  alias Mcp.Environment.Home

  @endpoint McpWeb.ConsoleEndpoint

  @app_env_keys [
    :caldav_base_url,
    :caldav_password,
    :caldav_request,
    :caldav_username,
    :environment_sync_enabled,
    :environment_travel_calendars,
    :environment_location_backfill_floor,
    :local_tz,
    :settings_calendar_loader,
    :settings_todo_calendar_loader,
    :settings_home_preview,
    :settings_home_setter,
    :todos_default_calendar
  ]

  @system_env_keys ~w(
    ENVIRONMENT_SYNC_ENABLED
    ENVIRONMENT_TRAVEL_CALENDARS
    ENVIRONMENT_LOCATION_BACKFILL_FLOOR
    LOCAL_TZ
  )

  setup do
    auth_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    approvals_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    secrets_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)

    environment_owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Environment, shared: true)

    previous_env = Map.new(@app_env_keys, &{&1, Application.fetch_env(:mcp, &1)})
    previous_system_env = Map.new(@system_env_keys, &{&1, System.get_env(&1)})

    Enum.each(@system_env_keys, &System.delete_env/1)
    Application.put_env(:mcp, :environment_sync_enabled, false)
    Application.put_env(:mcp, :environment_travel_calendars, [])
    Application.put_env(:mcp, :local_tz, "Etc/UTC")
    Application.delete_env(:mcp, :todos_default_calendar)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(auth_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(approvals_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(secrets_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(environment_owner)

      Enum.each(previous_env, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)

      Enum.each(previous_system_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "renders typed Environment controls and the domain-aware home control", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(view, "#environment-home-setting")
    assert has_element?(view, "#environment-home-preview-form")
    assert has_element?(view, "label[for='environment-home-query']")

    assert has_element?(
             view,
             "#environment-home-preview-form .tc-settings-home-control #environment-home-query.tc-input.tc-setting-value"
           )

    assert has_element?(
             view,
             "#environment-home-preview-form #resolve-environment-home.tc-settings-home-submit"
           )

    assert has_element?(view, "#environment-home-status", "unset")
    assert has_element?(view, "#set-environment-local_tz")
    assert has_element?(view, "#set-environment-sync_enabled")
    assert has_element?(view, "#set-environment-travel_calendars")

    assert has_element?(
             view,
             "#set-environment-sync_enabled select[name='value'] option[value='false'][selected]"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker[aria-describedby='environment-travel-calendars-help']"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-selection[role='status'][aria-live='polite']",
             "No calendars selected"
           )

    assert has_element?(view, "#environment-travel-calendar-empty")
    refute has_element?(view, "#set-environment-travel_calendars select[multiple]")

    assert has_element?(
             view,
             "#discover-environment-travel-calendars[aria-label='Load travel calendars from CalDAV']"
           )

    assert has_element?(
             view,
             "#set-environment-local_tz input[list='iana-timezone-hints']"
           )

    assert has_element?(view, "#iana-timezone-hints option[value='Europe/Berlin']")

    timezone_explanation =
      view
      |> element("#environment-timezone-explanation")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.downcase()

    assert timezone_explanation =~ "stable primary timezone"
    assert timezone_explanation =~ "home"
    assert timezone_explanation =~ "travel calendars"
    assert timezone_explanation =~ "live location"
    assert timezone_explanation =~ "do not change"

    sync_explanation =
      view
      |> element("#environment-sync-explanation")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.downcase()

    assert sync_explanation =~ "calendar"
    assert sync_explanation =~ "location"
    assert sync_explanation =~ "weather"
    assert sync_explanation =~ "does not delete"
  end

  test "save and rotate rows share the same control and action geometry", %{conn: conn} do
    assert :ok = Mcp.Secrets.put("caldav", "password", "test-secret", "test")

    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(
             view,
             "#set-email-from .tc-setting-control-row > .tc-setting-value"
           )

    assert has_element?(view, "#save-email-from.tc-setting-submit", "save")

    assert has_element?(
             view,
             "#set-caldav-password .tc-setting-control-row > .tc-setting-value"
           )

    assert has_element?(view, "#save-caldav-password.tc-setting-submit", "rotate")
  end

  test "sync toggle stores and applies native booleans, including explicit false", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    render_submit(element(view, "#set-environment-sync_enabled"), %{
      "context" => "environment",
      "key" => "sync_enabled",
      "value" => "true"
    })

    assert Application.get_env(:mcp, :environment_sync_enabled) === true
    assert Mcp.Secrets.get("environment", "sync_enabled") === true

    render_submit(element(view, "#set-environment-sync_enabled"), %{
      "context" => "environment",
      "key" => "sync_enabled",
      "value" => "false"
    })

    assert Application.get_env(:mcp, :environment_sync_enabled) === false
    assert Mcp.Secrets.get("environment", "sync_enabled") === false
    assert Mcp.Approvals.list_pending() == []
  end

  test "the backfill floor renders an input, saves a canonical date, and clears", %{conn: conn} do
    Application.put_env(:mcp, :environment_location_backfill_floor, nil)

    {:ok, view, html} = live(conn, "/settings")

    # The control allow-list is not a fallthrough: an unlisted type renders a
    # label and a save button with no field at all, which submits nothing.
    assert html =~ "set-environment-location_backfill_floor"

    assert has_element?(
             view,
             "#set-environment-location_backfill_floor input[name=\"value\"]"
           )

    render_submit(element(view, "#set-environment-location_backfill_floor"), %{
      "context" => "environment",
      "key" => "location_backfill_floor",
      "value" => " 2015-01-01 "
    })

    assert Application.get_env(:mcp, :environment_location_backfill_floor) == "2015-01-01"
    assert Mcp.Secrets.get("environment", "location_backfill_floor") == "2015-01-01"

    # Applied inline here only because no passkey is enrolled — the bootstrap
    # path. With one enrolled this stages instead, which is covered in
    # McpWeb.Console.SettingsStepUpTest.
    assert Mcp.Approvals.list_pending() == []

    # A malformed date is refused at save time rather than surfacing later as an
    # invalid floor on the Data Sources card.
    render_submit(element(view, "#set-environment-location_backfill_floor"), %{
      "context" => "environment",
      "key" => "location_backfill_floor",
      "value" => "2015-13-01"
    })

    assert Application.get_env(:mcp, :environment_location_backfill_floor) == "2015-01-01"

    # Clearing is how the backfill is turned off again; the button only exists
    # once a value is stored.
    view |> element("#clear-environment-location_backfill_floor") |> render_click()

    assert Application.get_env(:mcp, :environment_location_backfill_floor) == nil
    assert Mcp.Secrets.get("environment", "location_backfill_floor") == nil
  end

  test "calendar controls use the default CalDAV HTTP discovery path", %{conn: conn} do
    Application.delete_env(:mcp, :settings_calendar_loader)
    Application.delete_env(:mcp, :settings_todo_calendar_loader)
    Application.put_env(:mcp, :caldav_base_url, "https://dav.example.test/")
    Application.put_env(:mcp, :caldav_username, "user")
    Application.put_env(:mcp, :caldav_password, "pass")

    Application.put_env(:mcp, :caldav_request, fn "PROPFIND", _url, _headers, body ->
      xml =
        if body =~ "calendar-home-set" do
          """
          <?xml version="1.0"?>
          <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
            <d:response>
              <d:href>/</d:href>
              <d:propstat><d:prop>
                <c:calendar-home-set><d:href>/calendars/</d:href></c:calendar-home-set>
              </d:prop></d:propstat>
            </d:response>
          </d:multistatus>
          """
        else
          """
          <?xml version="1.0"?>
          <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
            <d:response>
              <d:href>/calendars/travel/</d:href>
              <d:propstat><d:prop>
                <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
                <d:displayname>Travel</d:displayname>
                <c:supported-calendar-component-set>
                  <c:comp name="vevent"/>
                </c:supported-calendar-component-set>
              </d:prop></d:propstat>
            </d:response>
            <d:response>
              <d:href>/calendars/tasks/</d:href>
              <d:propstat><d:prop>
                <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
                <d:displayname>Tasks</d:displayname>
                <c:supported-calendar-component-set>
                  <c:comp name="vToDo"/>
                </c:supported-calendar-component-set>
              </d:prop></d:propstat>
            </d:response>
          </d:multistatus>
          """
        end

      {:ok, %Finch.Response{status: 207, body: xml, headers: []}}
    end)

    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Travel']"
           )

    refute has_element?(view, "#environment-travel-calendar-picker input[value='Tasks']")

    assert has_element?(
             view,
             "#environment-travel-calendar-discovery-status[role='status']",
             "Loaded 1 CalDAV event calendar"
           )

    view |> element("#discover-todos-default-calendar") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='https://dav.example.test/calendars/tasks/']",
             "Tasks"
           )

    refute has_element?(
             view,
             "#set-todos-default_calendar option[value='https://dav.example.test/calendars/travel/']"
           )

    assert has_element?(
             view,
             "#todos-default-calendar-discovery-status[role='status']",
             "Loaded 1 CalDAV task calendar"
           )
  end

  test "calendar discovery reports compatible-empty results beside each control", %{conn: conn} do
    Application.put_env(:mcp, :settings_calendar_loader, fn -> {:ok, []} end)
    Application.put_env(:mcp, :settings_todo_calendar_loader, fn -> {:ok, []} end)

    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-discovery-status[role='status']",
             "no VEVENT-capable calendars"
           )

    view |> element("#discover-todos-default-calendar") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#todos-default-calendar-discovery-status[role='status']",
             "no VTODO-capable calendars"
           )
  end

  test "CalDAV discovery populates a bounded checkbox picker and saves a native list", %{
    conn: conn
  } do
    Application.put_env(:mcp, :settings_calendar_loader, fn ->
      {:ok,
       [
         %{"name" => "Travel"},
         %{"name" => "Work"},
         %{"name" => "Travel"},
         %{"name" => <<255>>},
         %{"name" => String.duplicate("x", 241)},
         %{"url" => "https://calendar.invalid/without-name"}
       ]}
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#discover-environment-travel-calendars[aria-label='Refresh travel calendars from CalDAV']",
             "refresh"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[type='checkbox'][name='value[]'][value='Travel']"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[type='checkbox'][name='value[]'][value='Work']"
           )

    refute has_element?(
             view,
             "#environment-travel-calendar-picker input[value='#{String.duplicate("x", 241)}']"
           )

    render_change(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => ["", "Work", "Travel", "Work"]
    })

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Work'][checked]"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Travel'][checked]"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-selection",
             "2 calendars selected"
           )

    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Work'][checked]"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Travel'][checked]"
           )

    render_submit(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => ["", "Work", "Travel", "Work"]
    })

    assert Mcp.Secrets.get("environment", "travel_calendars") == ["Work", "Travel"]
    assert Application.get_env(:mcp, :environment_travel_calendars) == ["Work", "Travel"]
  end

  test "calendar discovery failure preserves the stored selection", %{conn: conn} do
    assert :ok =
             Mcp.Secrets.put(
               "environment",
               "travel_calendars",
               ["Existing"],
               "console:owner"
             )

    Application.put_env(:mcp, :settings_calendar_loader, fn ->
      {:error, "PRIVATE_SENTINEL travel provider response"}
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-discovery-status[role='alert']",
             "Could not load CalDAV calendars"
           )

    refute has_element?(
             view,
             "#environment-travel-calendar-discovery-status",
             "PRIVATE_SENTINEL"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Existing'][checked]"
           )

    assert Mcp.Secrets.get("environment", "travel_calendars") == ["Existing"]
  end

  test "successful discovery keeps a stored calendar that the provider no longer returns", %{
    conn: conn
  } do
    assert :ok =
             Mcp.Secrets.put(
               "environment",
               "travel_calendars",
               ["Existing"],
               "console:owner"
             )

    Application.put_env(:mcp, :settings_calendar_loader, fn ->
      {:ok, [%{"name" => "Available"}]}
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Existing'][checked]"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker .tc-setting-calendar-stale",
             "saved · not returned"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Available']"
           )
  end

  test "unchecking every travel calendar saves an explicit empty list", %{conn: conn} do
    assert :ok =
             Mcp.Secrets.put(
               "environment",
               "travel_calendars",
               ["Existing"],
               "console:owner"
             )

    {:ok, view, _html} = live(conn, "/settings")

    render_change(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => [""]
    })

    assert has_element?(
             view,
             "#environment-travel-calendar-selection",
             "No calendars selected"
           )

    refute has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Existing'][checked]"
           )

    render_submit(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => [""]
    })

    assert Mcp.Secrets.get("environment", "travel_calendars") == []
    assert Application.get_env(:mcp, :environment_travel_calendars) == []
  end

  test "exactly one hundred discovered travel calendars save with the empty sentinel", %{
    conn: conn
  } do
    calendars =
      for index <- 1..100 do
        "Travel #{String.pad_leading(Integer.to_string(index), 3, "0")}"
      end

    Application.put_env(:mcp, :settings_calendar_loader, fn ->
      {:ok, Enum.map(calendars, &%{"name" => &1})}
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#set-environment-travel_calendars input[type='hidden'][name='value[]'][value='']"
           )

    checkbox_count =
      view
      |> element("#environment-travel-calendar-picker")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("input[type='checkbox'][name='value[]']")
      |> LazyHTML.to_tree()
      |> length()

    assert checkbox_count == 100

    submitted = [""] ++ calendars

    render_change(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => submitted
    })

    assert has_element?(
             view,
             "#environment-travel-calendar-selection",
             "100 calendars selected"
           )

    render_submit(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => submitted
    })

    assert Mcp.Secrets.get("environment", "travel_calendars") == calendars
    assert Application.get_env(:mcp, :environment_travel_calendars) == calendars
  end

  test "clear resets an unsaved travel-calendar draft to the effective fallback", %{conn: conn} do
    assert :ok =
             Mcp.Secrets.put(
               "environment",
               "travel_calendars",
               ["Stored"],
               "console:owner"
             )

    {:ok, view, _html} = live(conn, "/settings")

    render_change(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => ["", "Unsaved"]
    })

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Unsaved'][checked]"
           )

    view |> element("#clear-environment-travel_calendars") |> render_click()

    assert Mcp.Secrets.get("environment", "travel_calendars") == nil
    assert Application.get_env(:mcp, :environment_travel_calendars) == []
    assert has_element?(view, "#environment-travel-calendar-selection", "No calendars selected")
    refute has_element?(view, "#environment-travel-calendar-picker input[value='Unsaved']")
  end

  test "Environment import resets an unsaved travel-calendar draft to the imported value", %{
    conn: conn
  } do
    imported = ["Imported One", "Imported Two"]
    System.put_env("ENVIRONMENT_TRAVEL_CALENDARS", Enum.join(imported, ","))
    Application.put_env(:mcp, :environment_travel_calendars, imported)

    {:ok, view, _html} = live(conn, "/settings")

    render_change(element(view, "#set-environment-travel_calendars"), %{
      "context" => "environment",
      "key" => "travel_calendars",
      "value" => ["", "Unsaved"]
    })

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Unsaved'][checked]"
           )

    view |> element("#import-environment-env") |> render_click()

    assert Mcp.Secrets.get("environment", "travel_calendars") == imported
    assert Application.get_env(:mcp, :environment_travel_calendars) == imported

    assert has_element?(
             view,
             "#environment-travel-calendar-selection",
             "2 calendars selected"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Imported One'][checked]"
           )

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Imported Two'][checked]"
           )

    refute has_element?(view, "#environment-travel-calendar-picker input[value='Unsaved']")
  end

  test "malformed calendar discovery replies fail closed without killing Settings", %{conn: conn} do
    Application.put_env(:mcp, :settings_calendar_loader, fn -> {:ok, %{name: "not-a-list"}} end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-environment-travel-calendars") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-discovery-status[role='alert']",
             "invalid calendar list"
           )

    assert has_element?(view, "#environment-home-setting")
    assert Mcp.Secrets.get("environment", "travel_calendars") == nil
  end

  test "crafted duplicate calendar events cannot amplify an in-flight provider call", %{
    conn: conn
  } do
    parent = self()

    Application.put_env(:mcp, :settings_calendar_loader, fn ->
      send(parent, {:first_calendar_lookup, self()})

      receive do
        :release -> {:ok, [%{"name" => "Only"}]}
      end
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-environment-travel-calendars") |> render_click()
    assert_receive {:first_calendar_lookup, first_task}

    assert has_element?(
             view,
             "#environment-travel-calendar-discovery-status[role='status']",
             "Loading CalDAV event calendars"
           )

    assert has_element?(view, "#discover-environment-travel-calendars[disabled]", "loading")

    render_hook(view, "discover_travel_calendars", %{})
    render_hook(view, "discover_travel_calendars", %{})
    refute_receive {:first_calendar_lookup, _second_task}

    send(first_task, :release)
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#environment-travel-calendar-picker input[value='Only']"
           )
  end

  test "VTODO discovery offers a bounded single-select and saves the canonical URL", %{
    conn: conn
  } do
    calendars =
      for index <- 1..105 do
        %{
          "name" => "Tasks #{index}",
          "url" => "https://dav.example.test/calendars/tasks-#{index}/"
        }
      end

    [first | _] = calendars

    Application.put_env(:mcp, :settings_todo_calendar_loader, fn ->
      {:ok,
       [
         first,
         first,
         %{
           "name" => first["name"],
           "url" => "https://dav.example.test/calendars/same-name/"
         }
         | calendars
       ]}
    end)

    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(view, "#set-todos-default_calendar select[name='value']:not([multiple])")

    view |> element("#discover-todos-default-calendar") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='#{first["url"]}']",
             first["name"]
           )

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='https://dav.example.test/calendars/same-name/']",
             first["name"]
           )

    options =
      view
      |> element("#set-todos-default_calendar")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("option[value^='https://dav.example.test/']")
      |> LazyHTML.to_tree()

    assert length(options) <= 100

    duplicate_value_options =
      view
      |> element("#set-todos-default_calendar")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("option[value='#{first["url"]}']")
      |> LazyHTML.to_tree()

    assert length(duplicate_value_options) == 1

    selected_url = "https://dav.example.test/calendars/same-name/"

    render_submit(element(view, "#set-todos-default_calendar"), %{
      "context" => "todos",
      "key" => "default_calendar",
      "value" => selected_url
    })

    assert Mcp.Secrets.get("todos", "default_calendar") == selected_url
    assert Application.get_env(:mcp, :todos_default_calendar) == selected_url
  end

  test "VTODO discovery preserves a legacy current value across refreshes and failures", %{
    conn: conn
  } do
    legacy = "Legacy Tasks"

    assert :ok =
             Mcp.Secrets.put(
               "todos",
               "default_calendar",
               legacy,
               "console:owner"
             )

    Application.put_env(:mcp, :settings_todo_calendar_loader, fn ->
      {:ok,
       [
         %{
           "name" => "Current Tasks",
           "url" => "https://dav.example.test/calendars/current/"
         }
       ]}
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-todos-default-calendar") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='#{legacy}'][selected]",
             legacy
           )

    assert Mcp.Secrets.get("todos", "default_calendar") == legacy
    assert Application.get_env(:mcp, :todos_default_calendar) == legacy

    Application.put_env(:mcp, :settings_todo_calendar_loader, fn ->
      {:error, "PRIVATE_SENTINEL task provider response"}
    end)

    view |> element("#discover-todos-default-calendar") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#todos-default-calendar-discovery-status[role='alert']",
             "Could not load CalDAV task calendars"
           )

    refute has_element?(view, "#todos-default-calendar-discovery-status", "PRIVATE_SENTINEL")

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='#{legacy}'][selected]",
             legacy
           )

    assert Mcp.Secrets.get("todos", "default_calendar") == legacy
    assert Application.get_env(:mcp, :todos_default_calendar) == legacy

    Application.put_env(:mcp, :settings_todo_calendar_loader, fn ->
      {:ok, %{name: "not-a-list"}}
    end)

    view |> element("#discover-todos-default-calendar") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#todos-default-calendar-discovery-status[role='alert']",
             "invalid task-calendar list"
           )

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='#{legacy}'][selected]",
             legacy
           )

    assert Mcp.Secrets.get("todos", "default_calendar") == legacy
    assert Application.get_env(:mcp, :todos_default_calendar) == legacy
  end

  test "crafted duplicate VTODO discovery events cannot amplify an in-flight provider call", %{
    conn: conn
  } do
    parent = self()

    Application.put_env(:mcp, :settings_todo_calendar_loader, fn ->
      send(parent, {:first_todo_calendar_lookup, self()})

      receive do
        :release ->
          {:ok,
           [
             %{
               "name" => "Tasks",
               "url" => "https://dav.example.test/calendars/tasks/"
             }
           ]}
      end
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#discover-todos-default-calendar") |> render_click()
    assert_receive {:first_todo_calendar_lookup, first_task}

    assert has_element?(
             view,
             "#todos-default-calendar-discovery-status[role='status']",
             "Loading CalDAV task calendars"
           )

    assert has_element?(view, "#discover-todos-default-calendar[disabled]", "loading")

    render_hook(view, "discover_todo_calendars", %{})
    render_hook(view, "discover_todo_calendars", %{})
    refute_receive {:first_todo_calendar_lookup, _second_task}

    send(first_task, :release)
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#set-todos-default_calendar option[value='https://dav.example.test/calendars/tasks/']",
             "Tasks"
           )
  end

  test "home preview is non-mutating and only the selected server-side candidate is persisted", %{
    conn: conn
  } do
    Application.put_env(:mcp, :settings_home_preview, fn query ->
      Home.preview(query,
        geocode: fn "Sample City", "XB" ->
          {:ok,
           [
             candidate("Zeta, Example", "zeta", 48.2, 16.3),
             candidate("Alpha, Example", "alpha", 52.5, 13.4)
           ]}
        end
      )
    end)

    Application.put_env(:mcp, :settings_home_setter, fn selected, opts ->
      Home.set(selected,
        actor: Keyword.fetch!(opts, :actor),
        audit: fn _actor, _event, _target -> :ok end,
        enqueue: fn _kind, _args, _delay -> :ok end
      )
    end)

    {:ok, view, _html} = live(conn, "/settings")

    view
    |> form("#environment-home-preview-form", %{"home" => %{"query" => "Sample City, XB"}})
    |> render_submit()

    _html = render_async(view, 1_000)

    assert Environment.home_place() == nil

    assert has_element?(
             view,
             "#environment-home-candidates[role='list'][aria-labelledby='environment-home-candidates-title']"
           )

    assert has_element?(view, "#environment-home-candidates-title[role='status']", "2 found")
    assert has_element?(view, "#environment-home-candidate-0[role='listitem']", "Alpha, Example")
    assert has_element?(view, "#environment-home-candidate-1[role='listitem']", "Zeta, Example")

    assert has_element?(
             view,
             "#environment-home-candidate-0 button[aria-label='Use Alpha, Example as home']"
           )

    view
    |> element("#environment-home-candidate-0 button[phx-click='set_environment_home']")
    |> render_click()

    assert Environment.home_place().canonical_label == "Alpha, Example"
    assert has_element?(view, "#environment-home-status", "configured")
    assert has_element?(view, "#environment-home-current", "Alpha, Example")
    refute has_element?(view, "#environment-home-candidates")
  end

  test "invalid candidate index and failed resolution never replace the existing home", %{
    conn: conn
  } do
    assert {:ok, existing} =
             Environment.upsert_place(
               candidate("Existing Home", "existing", 47.0, 8.0)
               |> Map.put(:home, true)
             )

    Application.put_env(:mcp, :settings_home_preview, fn _query -> {:error, :not_found} end)

    {:ok, view, _html} = live(conn, "/settings")

    html =
      view
      |> form("#environment-home-preview-form", %{"home" => %{"query" => "Unknown"}})
      |> render_submit()

    assert html =~ "resolving"
    html = render_async(view, 1_000)
    assert html =~ "Could not resolve that home place"
    assert Environment.home_place().id == existing.id

    html = render_hook(view, "set_environment_home", %{"index" => "999"})

    assert html =~ "no longer available"
    assert Environment.home_place().id == existing.id

    html = render_hook(view, "set_environment_home", %{"index" => -1})
    assert html =~ "no longer available"
    assert Environment.home_place().id == existing.id
  end

  test "malformed and empty home previews fail closed without exposing selectable maps", %{
    conn: conn
  } do
    Application.put_env(:mcp, :settings_home_preview, fn "Malformed" ->
      {:ok, %{candidates: [%{canonical_label: "Untrusted"}]}}
    end)

    {:ok, view, _html} = live(conn, "/settings")

    view
    |> form("#environment-home-preview-form", %{"home" => %{"query" => "Malformed"}})
    |> render_submit()

    html = render_async(view, 1_000)
    assert html =~ "invalid response"
    refute has_element?(view, "#environment-home-candidates")
    assert Environment.home_place() == nil

    Application.put_env(:mcp, :settings_home_preview, fn "Empty" ->
      {:ok, %{candidates: []}}
    end)

    view
    |> form("#environment-home-preview-form", %{"home" => %{"query" => "Empty"}})
    |> render_submit()

    html = render_async(view, 1_000)
    assert html =~ "No matching home place"
    refute has_element?(view, "#environment-home-candidates")
    assert Environment.home_place() == nil
  end

  test "home preview rejects malformed text and duplicate events cannot amplify geocoding", %{
    conn: conn
  } do
    parent = self()

    Application.put_env(:mcp, :settings_home_preview, fn query ->
      send(parent, {:home_lookup, self(), query})

      receive do
        :release -> {:error, :not_found}
      end
    end)

    {:ok, view, _html} = live(conn, "/settings")

    html =
      render_hook(view, "preview_environment_home", %{
        "home" => %{"query" => <<255>>}
      })

    assert html =~ "valid city or place"
    refute_receive {:home_lookup, _task, _query}

    view
    |> form("#environment-home-preview-form", %{"home" => %{"query" => "First"}})
    |> render_submit()

    assert_receive {:home_lookup, task, "First"}

    render_hook(view, "preview_environment_home", %{
      "home" => %{"query" => "Duplicate"}
    })

    refute_receive {:home_lookup, _second_task, "Duplicate"}
    send(task, :release)
    html = render_async(view, 1_000)
    assert html =~ "Could not resolve that home place"
  end

  test "partial audit and queue failures are surfaced after the durable home update", %{
    conn: conn
  } do
    Application.put_env(:mcp, :environment_sync_enabled, true)

    Application.put_env(:mcp, :settings_home_preview, fn query ->
      Home.preview(query,
        geocode: fn "Durable", nil ->
          {:ok, [candidate("Durable Home", "durable", 48.2, 16.3)]}
        end
      )
    end)

    Application.put_env(:mcp, :settings_home_setter, fn selected, opts ->
      Home.set(selected,
        actor: Keyword.fetch!(opts, :actor),
        audit: fn _actor, _event, _target -> {:error, "audit unavailable"} end,
        enqueue: fn :weather, _args, _delay -> {:error, "queue unavailable"} end
      )
    end)

    {:ok, view, _html} = live(conn, "/settings")

    view
    |> form("#environment-home-preview-form", %{"home" => %{"query" => "Durable"}})
    |> render_submit()

    _html = render_async(view, 1_000)

    html =
      view
      |> element("#environment-home-candidate-0 button[phx-click='set_environment_home']")
      |> render_click()

    assert html =~ "audit record failed"
    assert html =~ "refresh jobs were not queued"
    assert Environment.home_place().canonical_label == "Durable Home"
    assert has_element?(view, "#environment-home-status", "configured")
  end

  defp candidate(label, provider_id, latitude, longitude) do
    %{
      canonical_label: label,
      country_code: "XB",
      latitude: latitude,
      longitude: longitude,
      timezone: "Etc/UTC",
      provider: "open_meteo",
      provider_id: provider_id
    }
  end
end
