defmodule Mcp.PersonaToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Persona.{Ritual, Signal}
  alias Mcp.Repos.Persona, as: Repo

  alias Mcp.Tools.{
    PersonaGetToday,
    PersonaListRituals,
    PersonaListSignals,
    PersonaPerformRitual,
    PersonaRecordSignal
  }

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "get_today requires an explicit logical agent and hides internal persistence fields" do
    assert {:ok, persona} =
             call_tool(PersonaGetToday, %{agent: "health"}, frame(["persona:read"], "shared"))

    assert persona["agent"] == "health"
    assert persona["simulated"]
    assert length(persona["phases"]) == 4
    assert is_map(persona["current_phase"])

    assert persona["session_style"]["mode"] ==
             "apply_unless_user_overrides_or_context_is_sensitive"

    refute Map.has_key?(persona, "seed")
    refute Map.has_key?(persona, "id")

    encoded = Jason.encode!(persona)
    assert byte_size(encoded) < 32_768
    refute encoded =~ "selection_attempt"
    refute encoded =~ "client_request_id"
    refute encoded =~ "shared-oauth"

    assert {:error, message} =
             call_tool(PersonaGetToday, %{agent: "Health"}, frame(["persona:read"], "shared"))

    assert message =~ "lowercase canonical slug"
  end

  test "tool annotations match materializing reads and optionally keyed writes" do
    assert PersonaGetToday.annotations() == %{
             "readOnlyHint" => false,
             "destructiveHint" => false,
             "idempotentHint" => true
           }

    assert Mcp.Tools.GetContext.annotations() == %{
             "readOnlyHint" => false,
             "destructiveHint" => false,
             "idempotentHint" => true
           }

    for tool <- [PersonaPerformRitual, PersonaRecordSignal] do
      assert tool.annotations() == %{
               "readOnlyHint" => false,
               "destructiveHint" => false,
               "idempotentHint" => false
             }

      refute "client_request_id" in tool.input_schema()["required"]
    end
  end

  test "writes without a retry key remain valid and create independent receipts" do
    write_frame = frame(["persona:write"], "shared")

    assert {:ok, %{"operation" => "inserted"}} =
             call_tool(
               PersonaPerformRitual,
               %{agent: "coaching", ritual: "coffee_break"},
               write_frame
             )

    assert {:ok, %{"operation" => "already_active"}} =
             call_tool(
               PersonaPerformRitual,
               %{agent: "coaching", ritual: "coffee_break"},
               write_frame
             )

    assert Repo.aggregate(Ritual, :count, :id) == 2

    signal_params = %{agent: "coaching", signal: "todo_pressure", bucket: "high"}

    assert {:ok, %{"operation" => "inserted"}} =
             call_tool(PersonaRecordSignal, signal_params, write_frame)

    assert {:ok, %{"operation" => "replaced"}} =
             call_tool(PersonaRecordSignal, signal_params, write_frame)

    assert Repo.aggregate(Signal, :count, :id) == 2
  end

  test "ritual tools expose the catalog and return an updated persona" do
    assert {:ok, %{"rituals" => rituals}} =
             call_tool(PersonaListRituals, %{}, frame(["persona:read"], "shared"))

    assert Enum.any?(rituals, &(&1["code"] == "focus_sprint"))

    assert {:ok, result} =
             call_tool(
               PersonaPerformRitual,
               %{agent: "finance", ritual: "focus_sprint", client_request_id: "focus-1"},
               frame(["persona:write"], "shared")
             )

    assert result["operation"] == "inserted"
    assert result["ritual"]["code"] == "focus_sprint"
    assert result["persona"]["agent"] == "finance"
    assert Enum.any?(result["persona"]["active_rituals"], &(&1["code"] == "focus_sprint"))

    assert {:ok, retry} =
             call_tool(
               PersonaPerformRitual,
               %{agent: "finance", ritual: "focus_sprint", client_request_id: "focus-1"},
               frame(["persona:write"], "shared")
             )

    assert retry["operation"] == "existing"
  end

  test "perform_ritual rejects unknown free-form rituals" do
    assert {:error, message} =
             call_tool(
               PersonaPerformRitual,
               %{agent: "shopping", ritual: "become_evil"},
               frame(["persona:write"], "shared")
             )

    assert message =~ "ritual must be one of"
  end

  test "signal tools expose only typed buckets and source-bound idempotent writes" do
    assert {:ok, catalog} =
             call_tool(PersonaListSignals, %{}, frame(["persona:read"], "shared"))

    assert catalog["source_contract"] =~ "never inferred"

    assert Enum.map(catalog["signals"], & &1["code"]) ==
             ~w(calendar_density owner_tone_marker todo_pressure weather_tone)

    owner_tone = Enum.find(catalog["signals"], &(&1["code"] == "owner_tone_marker"))

    assert "cranky_mode" in Enum.map(owner_tone["buckets"], & &1["code"])

    cranky = Enum.find(owner_tone["buckets"], &(&1["code"] == "cranky_mode"))

    assert Enum.all?(cranky["instructions"], fn instruction ->
             instruction =~ "never about the user" and instruction =~ "complet"
           end)

    assert {:ok, inserted} =
             call_tool(
               PersonaRecordSignal,
               %{
                 agent: "coaching",
                 signal: "todo_pressure",
                 bucket: "high",
                 client_request_id: "signal-1"
               },
               frame(["persona:write"], "shared")
             )

    assert inserted["operation"] == "inserted"
    assert inserted["signal"]["code"] == "todo_pressure:high"
    assert inserted["signal"]["source"] == "explicit_typed_input"
    assert inserted["persona"]["schema_version"] == 2
    assert [%{"code" => "todo_pressure:high"}] = inserted["persona"]["active_signals"]

    assert {:ok, retry} =
             call_tool(
               PersonaRecordSignal,
               %{
                 agent: "coaching",
                 signal: "todo_pressure",
                 bucket: "high",
                 client_request_id: "signal-1"
               },
               frame(["persona:write"], "shared")
             )

    assert retry["operation"] == "existing"
    assert Repo.aggregate(Signal, :count, :id) == 1
  end

  test "record_signal rejects arbitrary family, bucket, and text-like input" do
    assert {:error, message} =
             call_tool(
               PersonaRecordSignal,
               %{
                 agent: "shopping",
                 signal: "grudge",
                 bucket: "because_the_user_was_mean"
               },
               frame(["persona:write"], "shared")
             )

    assert message =~ "persona.list_signals"
  end
end
