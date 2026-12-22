defmodule McpWeb.Console.PersonasLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Mcp.Persona.{Catalog, DailyComposition, DailyState, Generator, Profile}
  alias Mcp.Repos.Persona, as: PersonaRepo
  alias Mcp.RequestLog
  alias Mcp.RequestLog.Entry, as: RequestEntry
  alias Mcp.Repos.Audit, as: AuditRepo

  @endpoint McpWeb.ConsoleEndpoint
  @built_in_agents ~w(coaching finance health shopping)

  setup do
    owners =
      for repo <- [Mcp.Repos.Persona, Mcp.Repos.Approvals, Mcp.Repos.Audit] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(owners, &stop_owner/1) end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn, audit_owner: List.last(owners)}
  end

  test "renders every built-in agent as a streamed current-state card", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(view, ".tc-nav.is-active[aria-current='page']", "personas")
    assert has_element?(view, "#personas-stats", "KNOWN_AGENTS")
    assert has_element?(view, "#personas-refresh")
    assert has_element?(view, "#personas-list[phx-update='stream'][role='list']")
    assert has_element?(view, "#personas-as-of")
    assert has_element?(view, "#personas-response-boundary", "does not prove transport receipt")

    for agent <- @built_in_agents do
      card = "#persona-card-#{agent}"
      assert {:ok, persona} = Mcp.Persona.get_today(agent)
      style = persona["session_style"]
      habits = style["response_habits"]

      assert has_element?(
               view,
               "#{card}[role='listitem'][data-agent='#{agent}'][data-status='ready'][data-schema-version='2']"
             )

      assert has_element?(view, "#{card} #persona-headline-#{agent}")
      assert has_element?(view, "#{card} #persona-facets-#{agent} [data-category='mood']")
      assert has_element?(view, "#{card} #persona-facets-#{agent} [data-category='tempo']")
      assert has_element?(view, "#{card} #persona-facets-#{agent} [data-category='thinking']")
      assert has_element?(view, "#{card} #persona-facets-#{agent} [data-category='social']")
      assert has_element?(view, "#{card} #persona-facets-#{agent} [data-category='quirk']")
      assert has_element?(view, "#{card} #persona-facets-#{agent} dd > p")
      assert has_element?(view, "#{card} #persona-phase-#{agent}")
      assert has_element?(view, "#{card} #persona-episode-#{agent}")
      assert has_element?(view, "#{card} #persona-rituals-#{agent}")
      assert has_element?(view, "#{card} #persona-signals-#{agent}")
      assert has_element?(view, "#{card} #persona-behavior-#{agent}")

      assert has_element?(
               view,
               "#{card} #persona-session-style-#{agent}[data-schema-version='2'][data-expression-strength='#{style["expression"]["strength"]}'][data-expression-cap]",
               "intended session style"
             )

      assert has_element?(
               view,
               "#{card} #persona-session-style-#{agent}",
               "all four habits apply unless user or safety context overrides · cap scales intensity and flourish"
             )

      assert has_element?(
               view,
               "#{card} #persona-session-style-#{agent} .tc-persona-expression",
               "#{String.capitalize(style["expression"]["strength"])} expression · cap #{round(style["expression"]["cap"] * 100)}%"
             )

      assert length(habits) == 4

      for {habit, index} <- Enum.with_index(habits, 1) do
        assert has_element?(
                 view,
                 "#{card} #persona-response-habits-#{agent} > li[data-habit-index='#{index}']",
                 habit
               )
      end

      refute has_element?(
               view,
               "#{card} #persona-response-habits-#{agent} > li[data-habit-index='5']"
             )

      assert has_element?(
               view,
               "#{card} #persona-response-#{agent}[data-status='not-retained']",
               "no Persona-bearing context response"
             )

      for axis <- ~w(valence energy focus patience warmth mischief) do
        assert has_element?(
                 view,
                 "#{card} #persona-axes-#{agent} [data-axis='#{axis}'] [role='meter'][aria-valuenow]"
               )

        assert has_element?(
                 view,
                 "#{card} #persona-axes-#{agent} [data-axis='#{axis}'] dd > [role='meter']"
               )
      end

      assert has_element?(
               view,
               "#{card} [data-axis='valence'] [role='meter'][aria-valuemin='-1'][aria-valuemax='1']"
             )
    end

    assert PersonaRepo.aggregate(Profile, :count, :agent_id) == 4
    assert PersonaRepo.aggregate(DailyState, :count, :id) == 4
    assert PersonaRepo.aggregate(DailyComposition, :count, :daily_state_id) == 4
  end

  test "refreshes an honest context receipt without claiming session timing or client use", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(
             view,
             "#persona-response-coaching[data-status='not-retained']"
           )

    assert {:ok, persona} = Mcp.Persona.get_today("coaching")

    receipt =
      AuditRepo.insert!(%RequestEntry{
        at: System.system_time(:second),
        client_id: "test-client",
        tool: "mcp.get_context",
        status: "ok",
        result_json:
          RequestLog.encode(%{
            "content" => [
              %{
                "type" => "text",
                "text" => Jason.encode!(%{"persona" => persona})
              }
            ],
            "isError" => false
          })
      })

    AuditRepo.insert!(%RequestEntry{
      at: System.system_time(:second),
      client_id: "ghost-client",
      tool: "persona.get_today",
      status: "ok",
      result_json: tool_result(%{"agent" => "ghost", "simulated" => true, "status" => "ready"})
    })

    AuditRepo.insert!(%RequestEntry{
      at: receipt.at + 1,
      client_id: "later-persona-client",
      tool: "persona.get_today",
      status: "ok",
      result_json: tool_result(persona)
    })

    view
    |> element("#personas-refresh")
    |> render_click()

    assert has_element?(
             view,
             "#persona-response-coaching[data-status='retained'][data-tool='mcp.get_context'][data-at='#{receipt.at}']",
             "retained context response"
           )

    datetime = DateTime.from_unix!(receipt.at)
    visible_time = Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")

    assert has_element?(
             view,
             "#persona-response-coaching time[datetime='#{DateTime.to_iso8601(datetime)}']",
             visible_time
           )

    assert has_element?(view, "#persona-response-coaching", "mcp.get_context")
    refute has_element?(view, "#persona-response-coaching", "test-client")
    assert has_element?(view, "#personas-response-boundary", "does not prove transport receipt")

    assert has_element?(
             view,
             "#personas-response-boundary",
             "does not establish conversation bootstrap"
           )

    refute has_element?(view, "#persona-card-ghost")
  end

  test "keeps Persona cards visible when request history is unavailable", %{
    audit_owner: audit_owner,
    conn: conn
  } do
    Ecto.Adapters.SQL.Sandbox.stop_owner(audit_owner)

    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(view, "#persona-card-coaching[data-status='ready']")

    assert has_element?(
             view,
             "#persona-response-coaching[data-status='history-unavailable']",
             "request history unavailable"
           )

    assert has_element?(view, "#persona-response-coaching", "current state is still shown")
    refute has_element?(view, "#personas-error")
  end

  test "includes persisted custom agents and refreshes without duplicating the day", %{conn: conn} do
    assert {:ok, _persona} = Mcp.Persona.get_today("research")

    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(
             view,
             "#persona-card-research[data-agent='research'][data-status='ready']"
           )

    state_count = PersonaRepo.aggregate(DailyState, :count, :id)
    composition_count = PersonaRepo.aggregate(DailyComposition, :count, :daily_state_id)

    view
    |> element("#personas-refresh")
    |> render_click()

    assert has_element?(view, "#persona-card-research")
    assert PersonaRepo.aggregate(DailyState, :count, :id) == state_count
    assert PersonaRepo.aggregate(DailyComposition, :count, :daily_state_id) == composition_count
  end

  test "keeps an unavailable agent visible without rendering invented state", %{conn: conn} do
    assert {:ok, _persona} = Mcp.Persona.get_today("broken")

    PersonaRepo.get!(Profile, "broken")
    |> Profile.changeset(%{baseline_json: "{"})
    |> PersonaRepo.update!()

    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(
             view,
             "#persona-card-broken[data-agent='broken'][data-status='unavailable'] .tc-pill-err",
             "unavailable"
           )

    assert has_element?(view, "#persona-card-broken .tc-persona-unavailable")
    refute has_element?(view, "#persona-card-broken #persona-session-style-broken")
    refute has_element?(view, "#persona-card-broken #persona-behavior-broken")
    refute has_element?(view, "#persona-card-broken #persona-axes-broken")
    assert has_element?(view, "#personas-stats", "unavailable")
  end

  test "renders an existing V1 day through the explicit legacy branch", %{conn: conn} do
    date = DateTime.now!("Europe/Berlin") |> DateTime.to_date()
    insert_v1_day!("legacy", date, "Europe/Berlin")

    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(
             view,
             "#persona-card-legacy[data-agent='legacy'][data-status='ready'][data-schema-version='1']"
           )

    assert has_element?(
             view,
             "#persona-card-legacy #persona-facets-legacy.tc-persona-legacy",
             "V1 state"
           )

    refute has_element?(view, "#persona-card-legacy [data-category='mood']")
    assert {:ok, persona} = Mcp.Persona.get_today("legacy")

    assert has_element?(
             view,
             "#persona-card-legacy #persona-session-style-legacy[data-schema-version='2']"
           )

    for {habit, index} <- Enum.with_index(persona["session_style"]["response_habits"], 1) do
      assert has_element?(
               view,
               "#persona-card-legacy #persona-response-habits-legacy > li[data-habit-index='#{index}']",
               habit
             )
    end

    assert has_element?(view, "#personas-stats", "1 V1")
  end

  test "renders active ritual and signal overlays", %{conn: conn} do
    caller = %{"source" => "console-personas-live-test"}

    assert {:ok, _result} =
             Mcp.Persona.perform_ritual(
               "coaching",
               "coffee_break",
               caller,
               "console-coffee"
             )

    assert {:ok, result} =
             Mcp.Persona.record_signal(
               "coaching",
               "todo_pressure",
               "high",
               caller,
               "console-todo"
             )

    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(
             view,
             "#persona-card-coaching #persona-rituals-coaching li strong",
             "Coffee Break"
           )

    assert has_element?(
             view,
             "#persona-card-coaching #persona-signals-coaching li strong",
             "Todo Pressure: High"
           )

    for {habit, index} <-
          Enum.with_index(result["persona"]["session_style"]["response_habits"], 1) do
      assert has_element?(
               view,
               "#persona-card-coaching #persona-response-habits-coaching > li[data-habit-index='#{index}']",
               habit
             )
    end
  end

  test "reports shown and omitted counts when the agent list is truncated", %{conn: conn} do
    unix = System.system_time(:second)
    overflow_profile = Catalog.profile("overflow")

    rows =
      Enum.map(0..100, fn index ->
        suffix = index |> Integer.to_string() |> String.pad_leading(3, "0")

        %{
          agent_id: "overflow-#{suffix}",
          display_name: "Overflow #{suffix}",
          role_code: "general",
          profile_version: "profiles-v1",
          baseline_json: Jason.encode!(overflow_profile["baseline"]),
          expression_json: Jason.encode!(overflow_profile["expression"]),
          inserted_at: unix,
          updated_at: unix
        }
      end)

    assert {101, nil} = PersonaRepo.insert_all(Profile, rows)

    {:ok, view, _html} = live(conn, "/personas")

    assert has_element?(view, "#personas-stats", "105")
    assert has_element?(view, "#personas-stats", "100 shown · 5 omitted")
    assert has_element?(view, "#personas-stats", "100 ready · 0 unavailable")
    assert has_element?(view, "#personas-list article", "Supportive Coach")
    refute has_element?(view, "#persona-card-overflow-100")
  end

  defp insert_v1_day!(agent_id, date, timezone) do
    now = DateTime.from_naive!(NaiveDateTime.new!(date, ~T[08:00:00]), "Etc/UTC")
    unix = DateTime.to_unix(now)
    catalog_profile = Catalog.profile(agent_id)

    profile =
      %Profile{}
      |> Profile.changeset(%{
        agent_id: agent_id,
        display_name: catalog_profile["display_name"],
        role_code: catalog_profile["role_code"],
        profile_version: catalog_profile["profile_version"],
        baseline_json: Jason.encode!(catalog_profile["baseline"]),
        expression_json: Jason.encode!(catalog_profile["expression"]),
        inserted_at: unix,
        updated_at: unix
      })
      |> PersonaRepo.insert!()

    public_profile = %{
      "agent_id" => profile.agent_id,
      "display_name" => profile.display_name,
      "role_code" => profile.role_code,
      "profile_version" => profile.profile_version,
      "baseline" => Jason.decode!(profile.baseline_json),
      "expression" => Jason.decode!(profile.expression_json)
    }

    generated = Generator.generate(agent_id, date, public_profile)
    archetype = generated["archetype"]

    %DailyState{}
    |> DailyState.changeset(%{
      agent_id: agent_id,
      local_date: Date.to_iso8601(date),
      timezone: timezone,
      seed: generated["seed"],
      generator_version: generated["generator_version"],
      archetype_code: archetype["code"],
      headline: archetype["label"],
      self_report: archetype["text"],
      archetype_json: Jason.encode!(archetype),
      axes_json: Jason.encode!(generated["axes"]),
      phases_json: Jason.encode!(generated["phases"]),
      carryover_json: Jason.encode!(generated["carryover"]),
      generated_at: unix,
      inserted_at: unix,
      updated_at: unix
    })
    |> PersonaRepo.insert!()
  end

  defp tool_result(payload) do
    RequestLog.encode(%{
      "content" => [%{"type" => "text", "text" => Jason.encode!(payload)}],
      "isError" => false
    })
  end

  defp stop_owner(owner) do
    Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
  catch
    :exit, _reason -> :ok
  end
end
