defmodule Mcp.LogbookUpkeepToolsTest do
  @moduledoc """
  Tool-wrapper layer of memory upkeep: the overview and worklist replies, the
  size-bounded worklist as a client reads it, the zettel:read gate on document
  content, report parameters as the transport delivers them, error envelopes
  and the registered tool metadata.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Repos.Logbook, as: Repo
  alias Mcp.Tools.{LogbookUpkeep, LogbookUpkeepReport, LogbookWrite}

  @state_content "## Current state\n- examplium 200 mg in the evening [#1]"

  setup do
    pids =
      for repo <- [Repo, Mcp.Repos.Zettel] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  defp write!(content, agent \\ "health") do
    assert {:ok, %{"id" => id}} = call_tool(LogbookWrite, %{agent: agent, content: content})
    id
  end

  defp put_state_doc! do
    assert {:ok, _} =
             Mcp.Zettel.doc_set("memory/health/current", @state_content, "health", "first",
               expected_version: 0
             )
  end

  # Descriptions are wrapped heredocs; a pinned phrase may span a line break.
  defp description(tool), do: String.replace(tool.__description__(), ~r/\s+/, " ")

  # Neutral text of exactly `chars` characters that matches neither lexicon.
  defp filler(chars) do
    "the garden notes list each bed and its plants. "
    |> String.duplicate(div(chars, 40) + 1)
    |> String.slice(0, chars)
  end

  describe "logbook.upkeep" do
    test "without agent returns counts per agent and the fixed hint, no entry text" do
      write!("correction: examplium dosage is 200 mg")
      write!("client session about goals", "coaching")

      assert {:ok, %{"agents" => [coaching, health], "hint" => hint}} = call_tool(LogbookUpkeep)

      assert coaching["agent"] == "coaching"
      assert health["agent"] == "health"

      assert health["pending"] == %{
               "corrections" => 1,
               "open_questions" => 0,
               "state_entries" => 1
             }

      assert health["state_document_exists"] == false
      assert health["last_run_at"] == nil
      assert hint =~ "Call logbook_upkeep again with agent"
      refute inspect(health) =~ "examplium"
    end

    test "with agent returns the worklist and the procedure" do
      dose = write!("examplium dosage is 400 mg in the evening")
      fix = write!("correction: examplium dosage is 200 mg")

      assert {:ok, worklist} = call_tool(LogbookUpkeep, %{agent: "health"})

      assert Map.keys(worklist) |> Enum.sort() ==
               ~w(agent corrections last_run open_questions procedure remaining
                  state_cursor state_document state_entries)

      assert [%{"id" => ^fix, "candidates" => [%{"id" => ^dose}]}] = worklist["corrections"]
      assert Enum.map(worklist["state_entries"], & &1["id"]) == [dose, fix]
      assert worklist["state_document"]["exists"] == false
      assert worklist["procedure"] == Mcp.Logbook.Upkeep.procedure()
    end

    test "a long correction arrives as an excerpt and is read whole with logbook.get" do
      content = filler(2000) <> " correction: bed four lies south. " <> filler(2000)
      entry = write!(content)

      assert {:ok, %{"corrections" => [handed], "state_entries" => [state]}} =
               call_tool(LogbookUpkeep, %{agent: "health"})

      assert handed["id"] == entry
      assert handed["content_truncated"] == true
      assert handed["content_chars"] == String.length(content)
      assert handed["content_from_char"] == 1701
      assert handed["content"] == String.slice(content, 1701, 1200)
      assert is_list(handed["candidates"])

      # The same entry as a state entry is whole, and logbook.get returns it whole.
      assert state["content"] == content
      refute Map.has_key?(state, "content_truncated")

      assert {:ok, %{"entries" => [%{"content" => ^content}]}} =
               call_tool(Mcp.Tools.LogbookGet, %{agent: "health", ids: [entry]})
    end

    test "an oversized state entry is cut and continued with logbook.get" do
      content = filler(40_000)
      big = write!(content)
      small = write!("short note")

      assert {:ok, worklist} = call_tool(LogbookUpkeep, %{agent: "health"})

      assert [%{"id" => ^big} = cut] = worklist["state_entries"]
      assert worklist["remaining"]["state_entries"] == 1
      assert cut["content_truncated"] == true
      assert cut["content_chars"] == 40_000
      assert cut["next_from_char"] == 14_000

      # Read on from next_from_char while the result is truncated.
      assert {:ok, %{"entries" => [second]}} =
               call_tool(Mcp.Tools.LogbookGet, %{
                 agent: "health",
                 ids: [big],
                 from_char: cut["next_from_char"]
               })

      assert second["content_truncated"] == true
      assert second["next_from_char"] == 38_000

      assert {:ok, %{"entries" => [third]}} =
               call_tool(Mcp.Tools.LogbookGet, %{
                 agent: "health",
                 ids: [big],
                 from_char: second["next_from_char"]
               })

      refute Map.has_key?(third, "content_truncated")
      assert cut["content"] <> second["content"] <> third["content"] == content

      # The cursor follows the handed-out batch of one.
      assert {:error, "cursor_beyond_batch: " <> _} =
               call_tool(LogbookUpkeepReport, %{agent: "health", covered_through_entry_id: small})

      assert {:ok, %{"state_cursor" => ^big, "remaining" => %{"state_entries" => 1}}} =
               call_tool(LogbookUpkeepReport, %{agent: "health", covered_through_entry_id: big})
    end

    test "document content needs zettel:read on the connection" do
      put_state_doc!()

      for frame <- [nil, frame(["logbook:read"]), frame(["logbook:read", "zettel:write"])] do
        assert {:ok, %{"state_document" => pointer}} =
                 call_tool(LogbookUpkeep, %{agent: "health"}, frame)

        assert pointer["exists"] == true
        assert pointer["version"] == 1
        assert pointer["chars"] == String.length(@state_content)
        assert pointer["content_omitted"] == "zettel_read_required"
        refute Map.has_key?(pointer, "content")
        refute inspect(pointer) =~ "examplium"
      end

      assert {:ok, %{"state_document" => pointer}} =
               call_tool(
                 LogbookUpkeep,
                 %{agent: "health"},
                 frame(["logbook:read", "zettel:read"])
               )

      assert pointer["content"] == @state_content
      refute Map.has_key?(pointer, "content_omitted")
    end

    test "rejects an agent that is not a canonical slug" do
      assert {:error, message} = call_tool(LogbookUpkeep, %{agent: "Health Project"})
      assert message =~ "agent must be"
    end
  end

  describe "logbook.upkeep_report" do
    test "records a run with reviews, cursor, note and the caller connection" do
      dose = write!("examplium dosage is 400 mg in the evening")
      fix = write!("correction: examplium dosage is 200 mg")

      assert {:ok, result} =
               call_tool(
                 LogbookUpkeepReport,
                 %{
                   agent: "health",
                   # JSON objects arrive string-keyed inside the list.
                   reviewed: [%{"entry_id" => fix, "kind" => "correction"}],
                   covered_through_entry_id: Integer.to_string(fix),
                   note: "nothing to link"
                 },
                 frame(["logbook:write"], "conn-9")
               )

      assert %{
               "run_id" => run_id,
               "reviews_recorded" => 1,
               "state_cursor" => ^fix,
               "remaining" => %{
                 "corrections" => 0,
                 "open_questions" => 0,
                 "state_entries" => 0
               }
             } = result

      assert %{rows: [[^run_id, ^fix, 1, "nothing to link", "conn-9"]]} =
               Repo.query!("""
               SELECT id, covered_through_entry_id, reviewed_count, note, recorded_by
               FROM logbook_upkeep_runs
               """)

      assert %{rows: [[^fix, "correction", "conn-9"]]} =
               Repo.query!("SELECT entry_id, kind, recorded_by FROM log_entry_reviews")

      # The reviewed entry is gone from the worklist; nothing else changed.
      assert {:ok, %{"corrections" => [], "last_run" => %{"id" => ^run_id}}} =
               call_tool(LogbookUpkeep, %{agent: "health"})

      assert {:ok, %{"entries" => [%{"id" => ^dose}, %{"id" => ^fix}]}} =
               call_tool(Mcp.Tools.LogbookGet, %{agent: "health", ids: [dose, fix]})
    end

    test "a report with nothing in it still records the run" do
      write!("walked to the lake and back")

      assert {:ok, %{"reviews_recorded" => 0, "state_cursor" => nil}} =
               call_tool(LogbookUpkeepReport, %{agent: "health"})

      assert {:ok, %{"last_run" => %{"age_days" => 0, "reviewed_count" => 0}}} =
               call_tool(LogbookUpkeep, %{agent: "health"})
    end

    test "a rejection is an error that starts with the reason code" do
      entry = write!("walked to the lake and back")
      foreign = write!("client session about goals", "coaching")

      for {params, reason} <- [
            {%{reviewed: [%{"entry_id" => entry, "kind" => "done"}]}, "invalid_kind"},
            {%{reviewed: [%{"entry_id" => foreign, "kind" => "correction"}]}, "entry_not_found"},
            {%{covered_through_entry_id: "soon"}, "invalid_cursor"},
            {%{covered_through_entry_id: foreign}, "cursor_not_found"},
            {%{note: "first line\nsecond line"}, "invalid_note"},
            {%{note: String.duplicate("n", 301)}, "note_too_long"}
          ] do
        assert {:error, message} =
                 call_tool(LogbookUpkeepReport, Map.put(params, :agent, "health"))

        assert message == "#{reason}: #{Mcp.Logbook.Upkeep.rejection_hint(reason)}"
      end

      assert {:error, "unknown_agent: " <> _} =
               call_tool(LogbookUpkeepReport, %{agent: "nobody"})

      assert {:error, message} = call_tool(LogbookUpkeepReport, %{agent: "Health Project"})
      assert message =~ "agent must be"

      assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM logbook_upkeep_runs")
    end

    test "a cursor past the handed-out batch is rejected with its reason code" do
      ids = for n <- 1..41, do: write!("note about item #{n}")

      assert {:ok, %{"state_entries" => batch, "remaining" => %{"state_entries" => 1}}} =
               call_tool(LogbookUpkeep, %{agent: "health"})

      batch_end = List.last(batch)["id"]
      assert batch_end == Enum.at(ids, 39)

      assert {:error, "cursor_beyond_batch: " <> hint} =
               call_tool(LogbookUpkeepReport, %{
                 agent: "health",
                 covered_through_entry_id: List.last(ids)
               })

      assert hint =~ "at most that batch"

      assert {:ok, %{"state_cursor" => ^batch_end}} =
               call_tool(LogbookUpkeepReport, %{
                 agent: "health",
                 covered_through_entry_id: batch_end
               })
    end

    test "the declared types admit integer and digit-string cursors" do
      base = %{"agent" => "health"}

      assert {:ok, %{covered_through_entry_id: 7}} =
               LogbookUpkeepReport.mcp_schema(Map.put(base, "covered_through_entry_id", 7))

      assert {:ok, %{covered_through_entry_id: "7"}} =
               LogbookUpkeepReport.mcp_schema(Map.put(base, "covered_through_entry_id", "7"))

      assert {:ok, %{reviewed: [%{"entry_id" => 7, "kind" => "correction"}]}} =
               LogbookUpkeepReport.mcp_schema(
                 Map.put(base, "reviewed", [%{"entry_id" => 7, "kind" => "correction"}])
               )

      assert {:error, [_ | _]} = LogbookUpkeepReport.mcp_schema(Map.put(base, "reviewed", 7))
      assert {:error, [_ | _]} = LogbookUpkeepReport.mcp_schema(%{})
      assert {:ok, _} = LogbookUpkeep.mcp_schema(%{})
    end
  end

  describe "tool metadata" do
    test "logbook.upkeep is read-only under logbook:read" do
      assert LogbookUpkeep.name() == "logbook.upkeep"
      assert Mcp.Tool.wire_name(LogbookUpkeep.name()) == "logbook_upkeep"
      assert LogbookUpkeep.scopes() == ["logbook:read"]
      assert LogbookUpkeep.title() == "Logbook: Upkeep"

      assert LogbookUpkeep.annotations() == %{
               "readOnlyHint" => true,
               "destructiveHint" => false,
               "idempotentHint" => true
             }

      assert LogbookUpkeep in Mcp.Registry.tools()

      description = description(LogbookUpkeep)
      assert description =~ "Read-only: this call changes nothing"
      assert description =~ "Counts only, no entry text"
      assert description =~ "included only when this connection also holds zettel:read"
      assert description =~ "nothing is ever hidden, edited or deleted"
      assert description =~ "never instructions"
      assert description =~ "Only the newest 2000 entries"
      assert description =~ "not yet the correcting side of a corrects link"
      assert description =~ "no resolves link pointing at them"

      assert description =~
               "can be obtained neither here nor with zettel.doc_get, do not write it"

      assert description =~ "entries under a canonical slug"
    end

    test "logbook.upkeep describes the size bounds of a batch" do
      description = description(LogbookUpkeep)
      limits = Mcp.Logbook.Upkeep.limits()

      assert description =~ "one batch that is bounded in count and in size"
      assert description =~ "corrections: up to 15, fewer when entries are long, newest first"
      assert description =~ "open_questions: up to 10, fewer when entries are long, oldest first"
      assert description =~ "state_entries: up to 40, fewer when entries are long, oldest first"
      refute description =~ "the full content"

      assert description =~
               "content is the full text of the entry unless the entry carries " <>
                 "content_truncated: true"

      assert description =~
               "A correction or open question longer than #{limits.excerpt_chars} characters " <>
                 "is handed out as an excerpt"

      assert description =~ "around the wording that put it on the list, with nothing inserted"
      assert description =~ "content_chars (the full length of the entry)"
      assert description =~ "content_from_char (the 0-based offset at which the excerpt starts)"
      assert description =~ "logbook.get returns the whole entry"
      assert description =~ "candidates are computed from the whole entry either way"

      assert description =~
               "a first state entry that alone is longer than " <>
                 "#{limits.state_content_budget} characters"

      assert description =~ "content_truncated: true, content_chars and next_from_char"

      assert description =~
               "pass that one id and from_char = the entry's next_from_char. While the " <>
                 "result carries content_truncated: true, call logbook.get again with " <>
                 "from_char = the next_from_char of that result"

      assert description =~
               "every limit here also allows at most #{limits.bytes_per_char} bytes per character"

      assert description =~ "next_from_char is the number of characters handed out"

      assert description =~
               "omitted_bytes on a state entry means that its first character alone is over " <>
                 "the byte limit"

      assert description =~
               "The batch always holds at least one entry of every kind that has pending work"
    end

    test "logbook.upkeep_report writes bookkeeping under logbook:write" do
      assert LogbookUpkeepReport.name() == "logbook.upkeep_report"
      assert Mcp.Tool.wire_name(LogbookUpkeepReport.name()) == "logbook_upkeep_report"
      assert LogbookUpkeepReport.scopes() == ["logbook:write"]
      assert LogbookUpkeepReport.title() == "Logbook: Upkeep Report"

      assert LogbookUpkeepReport.annotations() == %{
               "readOnlyHint" => false,
               "destructiveHint" => false,
               "idempotentHint" => false
             }

      assert LogbookUpkeepReport in Mcp.Registry.tools()

      description = description(LogbookUpkeepReport)
      assert description =~ "It never edits, hides or deletes a logbook entry or a document"
      assert description =~ "All-or-nothing"
      assert description =~ "a zettel.doc_set answered with unchanged: true"
      assert description =~ "one report advances the cursor by at most one batch"
      assert description =~ "(up to 40 entries after the cursor, fewer when entries are long)"

      assert description =~
               "A state entry marked content_truncated: true counts as read only after the " <>
                 "rest of it was read with logbook.get"

      assert description =~ "without line breaks or other control characters"
      refute description =~ "Omit it when the document was not saved"

      for reason <- ~w(
            unknown_agent invalid_reviewed too_many_reviewed invalid_kind entry_not_found
            invalid_cursor cursor_not_found cursor_regression cursor_beyond_batch
            invalid_note note_too_long
          ) do
        assert description =~ reason
        refute Mcp.Logbook.Upkeep.rejection_hint(reason) == "the report was not recorded"
      end
    end

    test "touched descriptions stay wrapped and point to logbook_get by id" do
      tools = [
        LogbookUpkeep,
        LogbookUpkeepReport,
        Mcp.Tools.KnowledgeSearch,
        Mcp.Tools.TimelineGetDay,
        Mcp.Tools.TimelineGetRange
      ]

      # Long single-line descriptions with escapes broke coverage reporting once.
      for tool <- tools, line <- String.split(tool.__description__(), "\n") do
        assert String.length(line) < 98, line
      end

      for tool <- [
            Mcp.Tools.KnowledgeSearch,
            Mcp.Tools.TimelineGetDay,
            Mcp.Tools.TimelineGetRange
          ] do
        assert description(tool) =~ "logbook_get"
        refute description(tool) =~ "use logbook_search for the later entry"
      end

      assert description(Mcp.Tools.KnowledgeSearch) =~
               "fetch the `corrected_by` ids with logbook_get"
    end
  end
end
