defmodule Mcp.PersonaTest do
  use ExUnit.Case, async: false

  alias Mcp.Persona.{
    Catalog,
    DailyComposition,
    DailyState,
    EpisodeChapter,
    Generator,
    Profile,
    Ritual,
    Signal
  }

  alias Mcp.Repos.Persona, as: Repo

  @timezone "Europe/Berlin"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "catalog exposes the stable built-in logical agents" do
    assert Catalog.built_in_agent_ids() == ~w(coaching finance health shopping)
  end

  test "lists and materializes built-in and persisted custom agents from one clock snapshot" do
    now = ~U[2026-07-28 08:00:00Z]

    assert {:ok, _previous} =
             Mcp.Persona.get_today("research",
               now: ~U[2026-07-27 08:00:00Z],
               timezone: @timezone
             )

    assert {:ok, listing} =
             Mcp.Persona.list_current_agents(now: now, timezone: @timezone)

    assert listing["as_of"] == "2026-07-28T08:00:00Z"
    assert listing["date"] == "2026-07-28"
    assert listing["timezone"] == @timezone
    assert listing["returned"] == 5
    assert listing["total"] == 5
    assert listing["limit"] == 100
    refute listing["truncated"]
    assert listing["omitted"] == 0

    assert Enum.map(listing["agents"], & &1["agent"]) ==
             ~w(coaching finance health shopping research)

    assert Enum.all?(listing["agents"], &(&1["status"] == "ready"))

    assert Enum.map(Enum.take(listing["agents"], 4), & &1["catalog_profile"]) ==
             [true, true, true, true]

    refute List.last(listing["agents"])["catalog_profile"]

    assert Enum.all?(listing["agents"], fn entry ->
             entry["persona"]["date"] == listing["date"] and
               entry["persona"]["timezone"] == listing["timezone"]
           end)

    state_ids = Enum.map(listing["agents"], & &1["persona"]["state_id"])

    assert {:ok, repeated} =
             Mcp.Persona.list_current_agents(now: now, timezone: @timezone)

    assert Enum.map(repeated["agents"], & &1["persona"]["state_id"]) == state_ids
    assert Repo.aggregate(Profile, :count, :agent_id) == 5
    assert Repo.aggregate(DailyState, :count, :id) == 6
    assert Repo.aggregate(DailyComposition, :count, :daily_state_id) == 6
  end

  test "isolates a corrupt persisted agent as unavailable" do
    now = ~U[2026-07-28 08:00:00Z]
    insert_v1_day!("broken", ~D[2026-07-28], @timezone)

    Repo.get!(Profile, "broken")
    |> Profile.changeset(%{baseline_json: "{"})
    |> Repo.update!()

    assert {:ok, listing} =
             Mcp.Persona.list_current_agents(now: now, timezone: @timezone)

    broken = Enum.find(listing["agents"], &(&1["agent"] == "broken"))
    coaching = Enum.find(listing["agents"], &(&1["agent"] == "coaching"))

    assert broken == %{
             "agent" => "broken",
             "catalog_profile" => false,
             "reason" => "persona state unavailable",
             "status" => "unavailable"
           }

    assert coaching["status"] == "ready"
    assert coaching["persona"]["agent"] == "coaching"
  end

  test "caps current-agent materialization while retaining truncation metadata" do
    now = ~U[2026-07-28 08:00:00Z]
    unix = DateTime.to_unix(now)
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

    assert {101, nil} = Repo.insert_all(Profile, rows)

    assert {:ok, listing} =
             Mcp.Persona.list_current_agents(now: now, timezone: @timezone)

    assert listing["returned"] == 100
    assert listing["total"] == 105
    assert listing["limit"] == 100
    assert listing["truncated"]
    assert listing["omitted"] == 5

    assert listing["agents"] |> Enum.take(4) |> Enum.map(& &1["agent"]) ==
             Catalog.built_in_agent_ids()

    assert listing["agents"]
           |> Enum.drop(4)
           |> Enum.all?(&(&1["status"] == "ready"))
  end

  test "ignores non-canonical profile ids adopted from an existing store" do
    now = ~U[2026-07-28 08:00:00Z]
    unix = DateTime.to_unix(now)

    invalid_attrs = %{
      agent_id: " Legacy Agent ",
      display_name: "Legacy Agent",
      role_code: "general",
      profile_version: "profiles-v1",
      baseline_json: "{}",
      expression_json: "{}",
      inserted_at: unix,
      updated_at: unix
    }

    refute %Profile{}
           |> Profile.changeset(invalid_attrs)
           |> Map.fetch!(:valid?)

    assert {1, nil} = Repo.insert_all(Profile, [invalid_attrs])

    assert {:ok, listing} =
             Mcp.Persona.list_current_agents(now: now, timezone: @timezone)

    assert listing["total"] == 4
    assert listing["returned"] == 4
    refute Enum.any?(listing["agents"], &(&1["agent"] == invalid_attrs.agent_id))
  end

  test "materializes one stable day while projecting the current stored phase" do
    morning = ~U[2026-07-28 06:15:00Z]
    afternoon = ~U[2026-07-28 12:15:00Z]

    assert {:ok, first} = Mcp.Persona.get_today("coaching", now: morning, timezone: @timezone)
    assert {:ok, later} = Mcp.Persona.get_today("coaching", now: afternoon, timezone: @timezone)

    assert first["agent"] == "coaching"
    assert first["schema_version"] == 2
    assert first["date"] == "2026-07-28"
    assert first["timezone"] == @timezone
    assert first["simulated"]
    assert first["status"] == "ready"
    assert length(first["phases"]) == 4

    assert Enum.map(first["facets"], & &1["category"]) ==
             ~w(mood tempo thinking social quirk)

    assert Enum.all?(first["facets"], &is_binary(&1["headline"]))
    assert Enum.all?(first["facets"], &is_binary(&1["text_variant_id"]))
    assert Enum.all?(first["facets"], &is_binary(&1["instruction_variant_id"]))
    assert first["daily"]["headline"] =~ List.first(first["facets"])["headline"]
    assert is_map(first["episode"])
    assert is_map(first["realization"])
    assert first["current_phase"]["code"] == "morning_boot"
    assert later["current_phase"]["code"] == "afternoon_dip"

    assert first["session_style"]["voice"]["tone"] == first["behavior"]["tone"]

    assert first["session_style"]["moves"] == %{
             "opening_style" => first["behavior"]["opening_style"],
             "answer_structure" => first["behavior"]["structure"],
             "signature_move" => first["behavior"]["signature_move"]
           }

    assert first["state_id"] == later["state_id"]
    assert first["daily"] == later["daily"]
    assert first["phases"] == later["phases"]
    assert first["generator"] == later["generator"]
    refute first["effective_axes"] == later["effective_axes"]

    assert Repo.aggregate(Profile, :count, :agent_id) == 1
    assert Repo.aggregate(DailyState, :count, :id) == 1
    assert Repo.aggregate(DailyComposition, :count, :daily_state_id) == 1
    assert Repo.aggregate(EpisodeChapter, :count, :id) == 1
  end

  test "project agents are independent even behind the same OAuth principal" do
    now = ~U[2026-07-02 08:00:00Z]

    assert {:ok, health} = Mcp.Persona.get_today("health", now: now, timezone: @timezone)
    assert {:ok, coaching} = Mcp.Persona.get_today("coaching", now: now, timezone: @timezone)
    assert {:ok, finance} = Mcp.Persona.get_today("finance", now: now, timezone: @timezone)
    assert {:ok, shopping} = Mcp.Persona.get_today("shopping", now: now, timezone: @timezone)

    assert Enum.map([health, coaching, finance, shopping], & &1["agent"]) ==
             ~w(health coaching finance shopping)

    assert health["profile"]["role"] == "health"
    assert coaching["profile"]["role"] == "coaching"
    assert finance["profile"]["role"] == "finance"
    assert shopping["profile"]["role"] == "shopping"

    personas = [health, coaching, finance, shopping]

    assert Enum.all?(personas, fn persona ->
             length(persona["session_style"]["response_habits"]) == 4
           end)

    register_habits =
      Map.new(personas, fn persona ->
        {persona["agent"], Enum.at(persona["session_style"]["response_habits"], 1)}
      end)

    assert register_habits["health"] =~ "Use measured, warm, and careful language;"
    assert register_habits["coaching"] =~ "Use encouraging, candid, and supportive language;"
    assert register_habits["finance"] =~ "Use clear, prudent, and unsensational language;"
    assert register_habits["shopping"] =~ "Use upbeat, practical, and pressure-free language;"
    assert register_habits |> Map.values() |> Enum.uniq() |> length() == 4

    assert health["session_style"]["expression"] == %{
             "cap" => 0.3,
             "strength" => "noticeable"
           }

    assert finance["session_style"]["expression"] == %{
             "cap" => 0.2,
             "strength" => "restrained"
           }

    assert health["effective_axes"]["mischief"] <= 0.12
    assert finance["effective_axes"]["mischief"] <= 0.08
    assert Repo.aggregate(Profile, :count, :agent_id) == 4
    assert Repo.aggregate(DailyState, :count, :id) == 4
  end

  test "profile expression caps attenuate phase and ritual modifiers" do
    axes = Map.new(Generator.axes(), &{&1, 0.5})
    modifiers = Map.new(Generator.axes(), &{&1, 0.5})

    result =
      Generator.apply_modifiers(axes, modifiers, %{
        "expression_cap" => 0.2,
        "mischief_cap" => 1.0
      })

    for axis <- Generator.axes(), do: assert_in_delta(result[axis], 0.6, 0.0001)
  end

  test "zero-humor profiles suppress playful V2 expression" do
    assert {:ok, health} =
             Mcp.Persona.get_today("health",
               now: ~U[2026-01-03 11:00:00Z],
               timezone: @timezone
             )

    assert health["schema_version"] == 2
    assert health["daily"]["archetype"] == "factorized_v2"
    assert health["behavior"]["humor_beats_max"] == 0
    assert health["behavior"]["humor_style"] == "none"
    assert health["session_style"]["humor"] == %{"style" => "none", "max_beats" => 0}

    refute Enum.any?(
             health["behavior"]["instructions"],
             &String.contains?(&1, "Use at most one dry aside")
           )
  end

  test "a catalog profile version refresh applies safety bounds to existing agents" do
    now = ~U[2026-07-28 08:00:00Z]
    assert {:ok, original} = Mcp.Persona.get_today("finance", now: now, timezone: @timezone)

    profile = Repo.get!(Profile, "finance")

    profile
    |> Profile.changeset(%{
      profile_version: "stale-profile",
      expression_json:
        Jason.encode!(%{
          "expression_cap" => 1.0,
          "mischief_cap" => 1.0,
          "humor_beats_max" => 9,
          "tone" => ["unsafe"],
          "role_contract" => "stale"
        })
    })
    |> Repo.update!()

    assert {:ok, refreshed} =
             Mcp.Persona.get_today("finance", now: now, timezone: @timezone)

    assert refreshed["state_id"] == original["state_id"]
    assert refreshed["profile"]["version"] == Catalog.profile("finance")["profile_version"]
    assert refreshed["behavior"]["expression_cap"] == 0.2
    assert refreshed["behavior"]["humor_beats_max"] == 0
    assert Repo.get!(Profile, "finance").inserted_at == profile.inserted_at
  end

  test "phase boundaries are half-open in local time and never rewrite the day" do
    cases = [
      {~U[2026-07-28 02:59:59Z], "evening_wind_down"},
      {~U[2026-07-28 03:00:00Z], "morning_boot"},
      {~U[2026-07-28 08:00:00Z], "core_hours"},
      {~U[2026-07-28 12:00:00Z], "afternoon_dip"},
      {~U[2026-07-28 16:00:00Z], "evening_wind_down"}
    ]

    state_ids =
      Enum.map(cases, fn {now, expected_phase} ->
        assert {:ok, persona} =
                 Mcp.Persona.get_today("shopping", now: now, timezone: @timezone)

        assert persona["current_phase"]["code"] == expected_phase
        persona["state_id"]
      end)

    assert Enum.uniq(state_ids) == ["shopping:2026-07-28"]
    assert Repo.aggregate(DailyState, :count, :id) == 1
  end

  test "local midnight creates a new immutable day with continuity" do
    before_midnight = ~U[2026-07-28 21:59:59Z]
    at_midnight = ~U[2026-07-28 22:00:00Z]

    assert {:ok, first} =
             Mcp.Persona.get_today("health", now: before_midnight, timezone: @timezone)

    assert {:ok, next} = Mcp.Persona.get_today("health", now: at_midnight, timezone: @timezone)

    assert first["date"] == "2026-07-28"
    assert next["date"] == "2026-07-29"
    assert first["state_id"] != next["state_id"]
    assert map_size(next["continuity"]["carryover"]) == 6
    assert Repo.aggregate(DailyState, :count, :id) == 2
  end

  test "concurrent first reads converge on one persisted daily state" do
    results =
      1..8
      |> Task.async_stream(
        fn _ ->
          Mcp.Persona.get_today("coaching",
            now: ~U[2026-07-28 08:00:00Z],
            timezone: @timezone
          )
        end,
        max_concurrency: 8,
        ordered: false,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, {:ok, persona}} -> persona end)

    assert results |> Enum.map(& &1["state_id"]) |> Enum.uniq() ==
             ["coaching:2026-07-28"]

    assert Repo.aggregate(Profile, :count, :agent_id) == 1
    assert Repo.aggregate(DailyState, :count, :id) == 1
  end

  test "the repeated DST hour does not create another local day" do
    first_occurrence = ~U[2026-10-25 00:30:00Z]
    second_occurrence = ~U[2026-10-25 01:30:00Z]

    assert {:ok, first} =
             Mcp.Persona.get_today("health", now: first_occurrence, timezone: @timezone)

    assert {:ok, second} =
             Mcp.Persona.get_today("health", now: second_occurrence, timezone: @timezone)

    assert first["date"] == "2026-10-25"
    assert second["date"] == first["date"]
    assert second["state_id"] == first["state_id"]
    assert second["current_phase"]["code"] == first["current_phase"]["code"]
    assert Repo.aggregate(DailyState, :count, :id) == 1
  end

  test "timezone drift is explicit while the current projection uses the requested timezone" do
    now = ~U[2026-07-28 04:30:00Z]

    assert {:ok, berlin} =
             Mcp.Persona.get_today("shopping", now: now, timezone: "Europe/Berlin")

    assert {:ok, utc} = Mcp.Persona.get_today("shopping", now: now, timezone: "Etc/UTC")

    assert berlin["state_id"] == utc["state_id"]
    assert berlin["current_phase"]["code"] == "morning_boot"
    assert utc["current_phase"]["code"] == "evening_wind_down"
    assert utc["timezone"] == "Etc/UTC"
    assert utc["generated_in_timezone"] == "Europe/Berlin"
  end

  test "an existing V1 day remains V1 while the following day materializes V2" do
    insert_v1_day!("coaching", ~D[2026-07-28], @timezone)

    assert {:ok, existing} =
             Mcp.Persona.get_today("coaching",
               now: ~U[2026-07-28 10:00:00Z],
               timezone: @timezone
             )

    assert existing["schema_version"] == 1
    assert existing["generator"]["version"] == "persona-v1"
    assert existing["daily"]["archetype"] != "factorized_v2"
    refute Map.has_key?(existing, "facets")
    assert existing["session_style"]["moves"]["opening_style"] == "plain_opening"
    assert existing["session_style"]["moves"]["signature_move"] == "no_signature_move"

    assert existing["session_style"]["moves"]["answer_structure"] ==
             existing["behavior"]["structure"]

    assert Repo.aggregate(DailyComposition, :count, :daily_state_id) == 0

    assert {:ok, following} =
             Mcp.Persona.get_today("coaching",
               now: ~U[2026-07-29 10:00:00Z],
               timezone: @timezone
             )

    assert following["schema_version"] == 2
    assert following["generator"]["version"] == "persona-v2"
    assert following["daily"]["archetype"] == "factorized_v2"
    assert Repo.aggregate(DailyState, :count, :id) == 2
    assert Repo.aggregate(DailyComposition, :count, :daily_state_id) == 1
  end

  test "typed rituals are time-bounded, idempotent, and do not stack themselves" do
    now = ~U[2026-07-28 06:00:00Z]
    caller = %{"source" => "mcp:shared-oauth"}

    assert {:ok, first} =
             Mcp.Persona.perform_ritual(
               "coaching",
               "coffee_break",
               caller,
               "coffee-1",
               now: now,
               timezone: @timezone
             )

    assert first["operation"] == "inserted"
    assert first["ritual"]["code"] == "coffee_break"
    assert [%{"code" => "coffee_break"}] = first["persona"]["active_rituals"]

    assert {:ok, retry} =
             Mcp.Persona.perform_ritual(
               "coaching",
               "coffee_break",
               caller,
               "coffee-1",
               now: DateTime.add(now, 60, :second),
               timezone: @timezone
             )

    assert retry["operation"] == "existing"
    assert Repo.aggregate(Ritual, :count, :id) == 1

    assert {:ok, duplicate_while_active} =
             Mcp.Persona.perform_ritual(
               "coaching",
               "coffee_break",
               caller,
               "coffee-2",
               now: DateTime.add(now, 600, :second),
               timezone: @timezone
             )

    assert duplicate_while_active["operation"] == "already_active"
    assert length(duplicate_while_active["persona"]["active_rituals"]) == 1
    assert duplicate_while_active["ritual"]["expires_at"] == first["ritual"]["expires_at"]
    assert Repo.aggregate(Ritual, :count, :id) == 2

    at_expiry = DateTime.add(now, 120 * 60, :second)

    assert {:ok, expired} =
             Mcp.Persona.get_today("coaching", now: at_expiry, timezone: @timezone)

    assert expired["active_rituals"] == []
  end

  test "one request id cannot be rebound to another ritual or agent" do
    now = ~U[2026-07-28 06:00:00Z]
    caller = %{"source" => "mcp:shared-oauth"}

    assert {:ok, _} =
             Mcp.Persona.perform_ritual(
               "health",
               "quiet_reset",
               caller,
               "bound-id",
               now: now,
               timezone: @timezone
             )

    assert {:error, message} =
             Mcp.Persona.perform_ritual(
               "coaching",
               "kind_word",
               caller,
               "bound-id",
               now: now,
               timezone: @timezone
             )

    assert message =~ "already used"
  end

  test "typed signals replace their family projection, expire, and remain bounded" do
    now = ~U[2026-07-28 06:00:00Z]
    caller = %{"source" => "mcp:shared-oauth"}

    assert {:ok, high} =
             Mcp.Persona.record_signal(
               "coaching",
               "todo_pressure",
               "high",
               caller,
               "todo-high",
               now: now,
               timezone: @timezone
             )

    assert high["operation"] == "inserted"
    assert [%{"code" => "todo_pressure:high"}] = high["persona"]["active_signals"]

    assert {:ok, light} =
             Mcp.Persona.record_signal(
               "coaching",
               "todo_pressure",
               "light",
               caller,
               "todo-light",
               now: DateTime.add(now, 60, :second),
               timezone: @timezone
             )

    assert light["operation"] == "replaced"
    assert [%{"code" => "todo_pressure:light"}] = light["persona"]["active_signals"]
    assert Repo.aggregate(Signal, :count, :id) == 2

    assert {:ok, expired} =
             Mcp.Persona.get_today("coaching",
               now: DateTime.add(now, 22_000, :second),
               timezone: @timezone
             )

    assert expired["active_signals"] == []

    assert {:ok, expired_retry} =
             Mcp.Persona.record_signal(
               "coaching",
               "todo_pressure",
               "high",
               caller,
               "todo-high",
               now: DateTime.add(now, 22_000, :second),
               timezone: @timezone
             )

    assert expired_retry["operation"] == "existing"
    assert expired_retry["signal"]["freshness"] == "expired"
    assert expired_retry["persona"]["active_signals"] == []
  end

  test "explicit cranky mode produces visible behavior while preserving hard invariants" do
    now = ~U[2026-07-28 06:00:00Z]
    caller = %{"source" => "mcp:shared-oauth"}

    assert {:ok, result} =
             Mcp.Persona.record_signal(
               "coaching",
               "owner_tone_marker",
               "cranky_mode",
               caller,
               "cranky-1",
               now: now,
               timezone: @timezone
             )

    persona = result["persona"]

    assert result["operation"] == "inserted"
    assert [%{"code" => "owner_tone_marker:cranky_mode"}] = persona["active_signals"]
    assert persona["behavior"]["tone"] == ["terse", "dry", "workmanlike"]
    assert persona["behavior"]["verbosity"] == "brief"
    assert persona["behavior"]["directness"] == "high"
    assert persona["behavior"]["social_posture"] == "workmanlike"
    assert persona["behavior"]["signature_move"] == "one_deadpan_aside"
    assert persona["session_style"]["voice"]["tone"] == ["terse", "dry", "workmanlike"]
    assert persona["session_style"]["voice"]["directness"] == "high"
    assert persona["session_style"]["moves"]["signature_move"] == "one_deadpan_aside"

    assert Enum.any?(
             persona["behavior"]["instructions"],
             &String.contains?(&1, "never about the user")
           )

    assert "task_completion" in persona["hard_invariants"]
    assert "respect" in persona["hard_invariants"]
  end

  test "ritual catalog is fixed and prompt-free" do
    assert %{"rituals" => rituals, "fictional" => true} = Mcp.Persona.list_rituals()

    assert Enum.map(rituals, & &1["code"]) ==
             ~w(coffee_break focus_sprint kind_word quiet_reset)

    assert Enum.all?(rituals, &is_map(&1["effect"]))
  end

  test "agent ids must be explicit canonical slugs" do
    for invalid <- [
          nil,
          "",
          "Health",
          " health",
          "health care",
          "ägent",
          String.duplicate("a", 65)
        ] do
      assert {:error, _} = Mcp.Persona.get_today(invalid)
    end

    assert {:ok, nil} = Mcp.Persona.resolve_agent(nil, "shared-oauth-subject")
    assert {:ok, "lethe"} = Mcp.Persona.resolve_agent(nil, "service:lethe")
    assert {:ok, nil} = Mcp.Persona.resolve_agent(nil, "service:Legacy Name")
    assert {:ok, "health"} = Mcp.Persona.resolve_agent("health", "shared-oauth-subject")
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
      |> Repo.insert!()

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
    |> Repo.insert!()
  end
end
