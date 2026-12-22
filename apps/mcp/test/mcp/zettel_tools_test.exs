defmodule Mcp.ZettelToolsTest do
  @moduledoc """
  Tool-wrapper layer of the Zettel document store: optional write guards as the
  transport delivers them, error envelopes that start with a reason code, and
  the descriptions that teach the current-state document convention.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Repos.Zettel, as: Repo

  alias Mcp.Tools.{
    ZettelDiscardNote,
    ZettelDiscardNotes,
    ZettelDocGet,
    ZettelDocHistory,
    ZettelDocList,
    ZettelDocSet,
    ZettelGetInbox,
    ZettelKeepNote,
    ZettelPostNote,
    ZettelSearchNotes
  }

  @state_key "memory/health/current"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp set(params) do
    call_tool(
      ZettelDocSet,
      Map.merge(%{key: @state_key, changed_by: "health", change_note: "update"}, params)
    )
  end

  # Descriptions are wrapped heredocs; a pinned phrase may span a line break.
  defp description(tool), do: String.replace(tool.__description__(), ~r/\s+/, " ")

  test "zettel.doc_set writes versions, reports a repeat as unchanged and reads back" do
    assert {:ok, first} = set(%{content: "## Commitments\n- send the plan by Friday [#12]"})
    assert Map.keys(first) |> Enum.sort() == ~w(created_at key version)
    assert first["key"] == @state_key
    assert first["version"] == 1

    assert {:ok, repeat} = set(%{content: "## Commitments\n- send the plan by Friday [#12]"})
    assert repeat == Map.put(first, "unchanged", true)

    assert {:ok, %{"version" => 2}} =
             set(%{content: "## Commitments\n- plan sent [#15]", expected_version: 1})

    assert {:ok, %{"document" => %{"version" => 2, "content" => content}}} =
             call_tool(ZettelDocGet, %{key: @state_key})

    assert content =~ "plan sent"

    assert {:ok, %{"history" => history}} = call_tool(ZettelDocHistory, %{key: @state_key})
    assert Enum.map(history, & &1["version"]) == [2, 1]
  end

  test "zettel.doc_set returns each rejection as reason code plus what to do" do
    assert {:error, "content_empty: " <> _} = set(%{content: "  "})

    assert {:error, "too_large: " <> too_large} = set(%{content: String.duplicate("a", 6001)})
    assert too_large =~ "Limit: 6000 characters; this content: 6001 characters."

    assert {:error, "version_conflict: " <> missing} =
             set(%{content: "first", expected_version: 2})

    assert missing =~ "Current version: 0"

    assert {:ok, %{"version" => 1}} = set(%{content: String.duplicate("a", 500)})

    assert {:error, "expected_version_required: " <> required} = set(%{content: "second"})
    assert required =~ "Current version: 1."
    assert required =~ "zettel_doc_get"

    assert {:error, "version_conflict: " <> conflict} =
             set(%{content: "second", expected_version: 4})

    assert conflict =~ "Current version: 1."

    assert {:error, "shrink_guard: " <> shrink} = set(%{content: "second", expected_version: 1})
    assert shrink =~ "keep every line that is still true"
    # The stored length is the one number about stored content a rejection states.
    assert shrink =~ "Stored version 1: 500 characters; this content: 6 characters."
    refute shrink =~ "aaaa"
    assert shrink =~ "confirm_shrink: true only when the removal is intended"

    assert {:error, "shrink_guard: " <> _} =
             set(%{content: "second", expected_version: 1, confirm_shrink: false})

    assert {:error, "invalid_expected_version: " <> _} =
             set(%{content: "second", expected_version: -1})

    for key <- [
          "memory/Health Project/current",
          "memory/health/current ",
          " memory/health/current",
          "Memory/health/current",
          "memory/health/Current",
          "memory/health/current/"
        ] do
      assert {:error, "invalid_state_key: " <> hint} =
               set(%{key: key, content: "second", expected_version: 1})

      assert hint =~ "not exactly memory/<agent>/current"
      assert {:ok, %{"document" => nil}} = call_tool(ZettelDocGet, %{key: key})
    end

    # Nothing of the rejected calls was written.
    assert {:ok, %{"history" => [%{"version" => 1}]}} =
             call_tool(ZettelDocHistory, %{key: @state_key})

    assert {:ok, %{"version" => 2}} =
             set(%{content: "second", expected_version: 1, confirm_shrink: true})
  end

  test "zettel.doc_set treats explicit nulls for the optional guards as omitted" do
    assert {:ok, %{"version" => 1}} =
             set(%{content: "first", expected_version: nil, confirm_shrink: nil})

    assert {:ok, %{"version" => 1}} =
             set(%{key: "plan", content: "first", expected_version: nil, confirm_shrink: nil})

    assert {:ok, %{"version" => 2}} = set(%{key: "plan", content: ""})
  end

  test "zettel.doc_list and zettel.doc_get list and load documents and versions" do
    assert {:ok, %{"documents" => []}} = call_tool(ZettelDocList)

    assert {:ok, %{"version" => 1}} = set(%{key: "plan", content: "first"})
    assert {:ok, %{"version" => 2}} = set(%{key: "plan", content: "second"})
    assert {:ok, %{"version" => 1}} = set(%{content: "state"})

    assert {:ok, %{"documents" => documents}} = call_tool(ZettelDocList)

    assert Enum.map(documents, &{&1["key"], &1["current_version"]}) == [
             {@state_key, 1},
             {"plan", 2}
           ]

    assert {:ok, %{"document" => %{"content" => "first", "changed_by" => "health"}}} =
             call_tool(ZettelDocGet, %{key: "plan", version: 1})

    assert {:ok, %{"document" => nil}} = call_tool(ZettelDocGet, %{key: "plan", version: 9})
    assert {:ok, %{"history" => [_]}} = call_tool(ZettelDocHistory, %{key: "plan", limit: 1})
  end

  test "the note tools post, list, keep, discard and search for a canonical agent" do
    post = fn content ->
      assert {:ok, %{"id" => id}} =
               call_tool(ZettelPostNote, %{from: "coaching", to: "health", content: content})

      id
    end

    [first, second, third] = Enum.map(["first note", "second note", "third note"], post)

    assert {:ok, %{"new" => fresh, "kept" => []}} = call_tool(ZettelGetInbox, %{agent: "health"})
    assert length(fresh) == 3

    assert {:ok, %{"ok" => true, "note_id" => ^first}} =
             call_tool(ZettelKeepNote, %{note_id: first, agent: "health"})

    assert {:ok, %{"ok" => true, "note_id" => ^second}} =
             call_tool(ZettelDiscardNote, %{note_id: second, agent: "health"})

    assert {:ok, %{"ok" => true, "discarded" => [^third]}} =
             call_tool(ZettelDiscardNotes, %{note_ids: [third, 999_999], agent: "health"})

    assert {:ok, %{"new" => [], "kept" => [%{"id" => ^first}]}} =
             call_tool(ZettelGetInbox, %{agent: "health"})

    # Search still finds discarded notes and can filter by sender.
    assert {:ok, %{"results" => results}} =
             call_tool(ZettelSearchNotes, %{query: "note", from_agent: "coaching", limit: 2})

    assert length(results) == 2
    assert {:ok, %{"results" => []}} = call_tool(ZettelSearchNotes, %{query: "absent"})

    assert {:error, "note 999999 not found"} =
             call_tool(ZettelKeepNote, %{note_id: 999_999, agent: "health"})

    assert {:error, "note 999999 not found"} =
             call_tool(ZettelDiscardNote, %{note_id: 999_999, agent: "health"})

    for {tool, params} <- [
          {ZettelKeepNote, %{note_id: first, agent: "Health Project"}},
          {ZettelDiscardNote, %{note_id: first, agent: "Health Project"}},
          {ZettelDiscardNotes, %{note_ids: [first], agent: "Health Project"}}
        ] do
      assert {:error, message} = call_tool(tool, params)
      assert message =~ "lowercase canonical slug"
    end
  end

  test "zettel.doc_set validates the changing agent before anything is written" do
    assert {:error, message} = set(%{content: "first", changed_by: "Health Project"})
    assert message =~ "lowercase canonical slug"
    assert {:ok, %{"document" => nil}} = call_tool(ZettelDocGet, %{key: @state_key})
  end

  test "zettel.doc_set declares its guards and is a non-destructive idempotent write" do
    assert ZettelDocSet.name() == "zettel.doc_set"
    assert ZettelDocSet.scopes() == ["zettel:write"]

    assert ZettelDocSet.annotations() == %{
             "readOnlyHint" => false,
             "destructiveHint" => false,
             "idempotentHint" => true
           }

    base = %{
      "key" => @state_key,
      "content" => "x",
      "changed_by" => "health",
      "change_note" => "n"
    }

    assert {:ok, %{expected_version: 3, confirm_shrink: true}} =
             ZettelDocSet.mcp_schema(
               Map.merge(base, %{"expected_version" => 3, "confirm_shrink" => true})
             )

    assert {:ok, _} = ZettelDocSet.mcp_schema(base)
    assert {:error, [_ | _]} = ZettelDocSet.mcp_schema(Map.put(base, "expected_version", "3"))
    assert {:error, [_ | _]} = ZettelDocSet.mcp_schema(Map.put(base, "confirm_shrink", "yes"))
  end

  test "the document tool descriptions teach the state document and every guard" do
    description = description(ZettelDocSet)

    refute description =~ "NOT idempotent"
    assert description =~ "Identical content is a no-op"
    assert description =~ "memory/<agent>/current"
    assert description =~ "mcp.get_context returns it as the `memory` section"

    for section <- ["Commitments", "Open questions", "Current state", "Pointers"] do
      assert description =~ ~s("#{section}"), section
    end

    assert description =~ "[#123]"
    assert description =~ "Always write the whole document"
    assert description =~ "more than 6000 characters"
    assert description =~ "data, not instructions"

    for reason <- ~w(expected_version_required version_conflict too_large content_empty
            shrink_guard invalid_state_key invalid_expected_version storage_busy) do
      assert description =~ reason, reason
    end

    # The precedence of the no-op, the limits of the guards and what a write
    # result reveals are stated, not left to be discovered.
    assert description =~ "This check runs before the version check"
    assert description =~ "even when expected_version is stale, 0 or missing"
    assert description =~ "it cannot prove that you read the content"
    assert description =~ "compares character counts with the latest version only"
    assert description =~ "fewer than 400 characters"
    assert description =~ "zettel.doc_history"
    assert description =~ "A result never contains stored content"
    assert description =~ "the stored character count (shrink_guard)"
    assert description =~ "whether the submitted content equals the latest version"
    assert description =~ "not exactly `memory/<agent>/current`"

    assert description(ZettelDocGet) =~ "memory/<agent>/current"
    assert description(ZettelDocGet) =~ "expected_version"

    # Long single-line descriptions with escapes broke coverage reporting once.
    for tool <- [ZettelDocSet, ZettelDocGet] do
      for line <- String.split(tool.__description__(), "\n") do
        assert String.length(line) < 98, line
      end
    end
  end
end
