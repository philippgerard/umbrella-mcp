defmodule Mcp.LogbookToolsTest do
  @moduledoc """
  Tool-wrapper layer of the Logbook: link parameters as the transport delivers
  them, caller provenance from the frame, error envelopes, and the flags every
  read tool returns for corrected and resolved entries.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Repos.Logbook, as: Repo
  alias Mcp.Tools.{LogbookGet, LogbookLink, LogbookRead, LogbookSearch, LogbookWrite}

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp write!(params, frame \\ nil) do
    assert {:ok, result} = call_tool(LogbookWrite, Map.put_new(params, :agent, "health"), frame)
    result
  end

  # Descriptions are wrapped heredocs; a pinned phrase may span a line break.
  defp description(tool), do: String.replace(tool.__description__(), ~r/\s+/, " ")

  # Neutral text of exactly `chars` characters.
  defp filler(chars) do
    "the garden notes list each bed and its plants. "
    |> String.duplicate(div(chars, 40) + 1)
    |> String.slice(0, chars)
  end

  defp read_entries(params \\ %{}) do
    assert {:ok, %{"days" => days} = result} =
             call_tool(LogbookRead, Map.put_new(params, :agent, "health"))

    {Enum.flat_map(days, & &1["entries"]), result}
  end

  test "logbook.write records links, reports rejected ones and stores provenance" do
    dose = write!(%{content: "mockium dose is 40 mg every day"})
    question = write!(%{content: "open question: take mockium with coffee?"})
    assert Map.keys(dose) |> Enum.sort() == ~w(created_at id log_date)

    result =
      write!(
        %{
          content: "mockium dose is 20 mg; never with coffee",
          # JSON objects arrive string-keyed inside the list.
          corrects: [
            %{"entry_id" => dose["id"], "quote" => "40 mg"},
            %{"entry_id" => 999_999, "quote" => "40 mg"}
          ],
          resolves: [question["id"]]
        },
        frame(["logbook:write"], "conn-7")
      )

    assert result["links"] == [
             %{"relation" => "corrects", "entry_id" => dose["id"], "quote" => "40 mg"},
             %{"relation" => "resolves", "entry_id" => question["id"]}
           ]

    assert result["rejected_links"] == [
             %{"relation" => "corrects", "entry_id" => 999_999, "reason" => "target_not_found"}
           ]

    assert %{rows: [[entry_id, "conn-7", "conn-7"]]} =
             Repo.query!("SELECT entry_id, connection_id, subject FROM log_entry_provenance")

    assert entry_id == result["id"]

    assert %{rows: [["conn-7"], ["conn-7"]]} =
             Repo.query!("SELECT recorded_by FROM log_entry_links ORDER BY id")
  end

  test "logbook.write accepts link ids as digit strings and never loses the entry to a bad id" do
    question = write!(%{content: "open question: is the standing desk worth it"})
    id_text = Integer.to_string(question["id"])

    # The declared types admit integers and strings for resolves ids.
    assert {:ok, %{resolves: [^id_text, 7]}} =
             LogbookWrite.mcp_schema(%{
               "agent" => "health",
               "content" => "x",
               "resolves" => [id_text, 7]
             })

    result =
      write!(%{
        content: "the standing desk is worth it",
        corrects: [%{"entry_id" => "99999999999999999999"}],
        resolves: [id_text, "not-a-number", 9_223_372_036_854_775_808]
      })

    assert result["links"] == [%{"relation" => "resolves", "entry_id" => question["id"]}]

    assert result["rejected_links"] == [
             %{"relation" => "corrects", "reason" => "invalid_link"},
             %{"relation" => "resolves", "reason" => "invalid_link"},
             %{"relation" => "resolves", "reason" => "invalid_link"}
           ]

    {entries, _} = read_entries()
    assert result["id"] in Enum.map(entries, & &1["id"])
  end

  test "logbook.write arguments of the wrong type are rejected before the tool runs" do
    base = %{"agent" => "health", "content" => "x"}

    for bad <- [
          %{"corrects" => [41]},
          %{"corrects" => %{"entry_id" => 41}},
          %{"resolves" => [41.5]},
          %{"resolves" => 41}
        ] do
      assert {:error, [_ | _]} = LogbookWrite.mcp_schema(Map.merge(base, bad))
    end

    # The description says so instead of promising the entry unconditionally.
    description = description(LogbookWrite)
    assert description =~ "rejected as a whole and nothing is written"
    assert description =~ "already_linked"
  end

  test "logbook.write returns nudge snippets only to a connection that may read the logbook" do
    earlier = write!(%{content: "Koffein Grenze ist 14 Uhr, Notiz mit privatem Detail"})

    write_only =
      write!(
        %{content: "Korrektur: Koffein Grenze ist 12 Uhr"},
        frame(["logbook:write"], "conn-w")
      )

    assert %{"hint" => hint, "candidates" => [candidate]} = write_only["possible_correction"]
    assert is_binary(hint)
    assert candidate == %{"id" => earlier["id"], "log_date" => earlier["log_date"]}
    refute inspect(write_only) =~ "privatem Detail"

    reader =
      write!(
        %{content: "Korrektur: Koffein Grenze ist 13 Uhr"},
        frame(["logbook:write", "logbook:read"], "conn-rw")
      )

    assert %{"candidates" => candidates} = reader["possible_correction"]
    assert %{"snippet" => snippet} = Enum.find(candidates, &(&1["id"] == earlier["id"]))
    assert snippet =~ "Koffein"

    for description <- [description(LogbookWrite), description(LogbookLink)] do
      assert description =~ "reveal whether an earlier entry exists" or
               description =~ "reveal whether an entry id exists"
    end
  end

  test "logbook.write returns the correction nudge and logbook.link acts on it" do
    earlier = write!(%{content: "Schlafenszeit Zielwert ist 23 Uhr"})
    later = write!(%{content: "Korrektur: Schlafenszeit Zielwert ist 22 Uhr"})

    assert %{"hint" => hint, "candidates" => [candidate]} = later["possible_correction"]
    assert is_binary(hint)
    assert hint =~ "quote = the exact earlier wording that is affected"
    assert candidate["id"] == earlier["id"]

    assert {:ok, link} =
             call_tool(
               LogbookLink,
               %{
                 agent: "health",
                 from_entry_id: later["id"],
                 to_entry_id: candidate["id"],
                 relation: "corrects",
                 quote: "23 Uhr"
               },
               frame(["logbook:write"], "conn-7")
             )

    assert link == %{
             "from_entry_id" => later["id"],
             "to_entry_id" => earlier["id"],
             "relation" => "corrects",
             "quote" => "23 Uhr"
           }

    # The caller's connection is recorded on a link made after the fact.
    assert %{rows: [["conn-7"]]} = Repo.query!("SELECT recorded_by FROM log_entry_links")

    # Idempotent: the same call again returns the same stored link.
    assert {:ok, ^link} =
             call_tool(LogbookLink, %{
               agent: "health",
               from_entry_id: later["id"],
               to_entry_id: earlier["id"],
               relation: "corrects",
               quote: "23 Uhr"
             })

    # A recorded link is never changed: widening it to the whole entry is
    # reported, not applied and not silently dropped.
    assert {:error, "already_linked: " <> _} =
             call_tool(LogbookLink, %{
               agent: "health",
               from_entry_id: later["id"],
               to_entry_id: earlier["id"],
               relation: "corrects"
             })

    assert %{rows: [[1, "23 Uhr"]]} =
             Repo.query!("SELECT COUNT(*), MAX(quote) FROM log_entry_links")
  end

  test "logbook.link rejects with a reason code and explanation, and validates the agent" do
    earlier = write!(%{content: "first note"})
    later = write!(%{content: "second note"})

    link = fn params ->
      call_tool(LogbookLink, Map.merge(%{agent: "health", relation: "corrects"}, params))
    end

    assert {:error, "target_not_earlier: " <> _} =
             link.(%{from_entry_id: earlier["id"], to_entry_id: later["id"]})

    assert {:error, "self_link: " <> _} =
             link.(%{from_entry_id: later["id"], to_entry_id: later["id"]})

    assert {:error, "source_not_found: " <> _} =
             link.(%{from_entry_id: 999_999, to_entry_id: earlier["id"]})

    assert {:error, "invalid_relation: " <> _} =
             link.(%{from_entry_id: later["id"], to_entry_id: earlier["id"], relation: "edits"})

    assert {:error, "quote_not_found: " <> _} =
             link.(%{from_entry_id: later["id"], to_entry_id: earlier["id"], quote: "absent"})

    assert {:error, "different_agent: " <> _} =
             link.(%{agent: "coaching", from_entry_id: later["id"], to_entry_id: earlier["id"]})

    # An id beyond the SQLite integer range is a reason code, not a crash.
    assert {:error, "invalid_link: " <> _} =
             link.(%{from_entry_id: 9_223_372_036_854_775_808, to_entry_id: earlier["id"]})

    assert {:error, "invalid_link: " <> _} =
             link.(%{from_entry_id: later["id"], to_entry_id: 2 ** 70})

    assert {:error, message} =
             link.(%{agent: "Health Project", from_entry_id: later["id"], to_entry_id: 1})

    assert message =~ "lowercase canonical slug"
    assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM log_entry_links")
  end

  test "logbook.link is a non-destructive, idempotent write under logbook:write" do
    assert LogbookLink.name() == "logbook.link"
    assert LogbookLink.scopes() == ["logbook:write"]
    assert LogbookLink.title() == "Logbook: Link"

    assert LogbookLink.annotations() == %{
             "readOnlyHint" => false,
             "destructiveHint" => false,
             "idempotentHint" => true
           }

    assert LogbookLink in Mcp.Registry.tools()
  end

  test "logbook.read returns flags and signals a cut made by limit" do
    first = write!(%{content: "note one"})
    second = write!(%{content: "note two"})
    third = write!(%{content: "note three", corrects: [%{entry_id: first["id"]}]})

    {all, uncut} = read_entries()
    assert Enum.map(all, & &1["id"]) == [third["id"], second["id"], first["id"]]
    assert Map.keys(uncut) == ["days"]

    assert %{"corrected" => "full", "corrected_by" => [%{"id" => corrector}]} = List.last(all)
    assert corrector == third["id"]
    assert hd(all)["corrects"] == [first["id"]]
    assert Map.keys(Enum.at(all, 1)) |> Enum.sort() == ~w(content created_at id)

    {capped, cut} = read_entries(%{limit: 2, days: 7})
    assert Enum.map(capped, & &1["id"]) == [third["id"], second["id"]]
    assert cut["truncated"] == true
    assert cut["oldest_returned_id"] == second["id"]

    {_, exact} = read_entries(%{limit: 3})
    refute Map.has_key?(exact, "truncated")

    # Only a higher limit brings back the entries a cut left out.
    description = description(LogbookRead)
    assert description =~ "older entries of the window were left out"
    assert description =~ "raise limit to see them"
    refute description =~ "lower days"

    assert {:error, message} = call_tool(LogbookRead, %{agent: "Health Project"})
    assert message =~ "lowercase canonical slug"
  end

  test "logbook.search flags corrected entries and moves fully corrected ones last" do
    stale = write!(%{content: "demoleum demoleum demoleum dose two capsules"})

    current =
      write!(%{content: "demoleum dose is one capsule now", corrects: [%{entry_id: stale["id"]}]})

    assert {:ok, %{"results" => results}} =
             call_tool(LogbookSearch, %{agent: "health", query: "demoleum"})

    assert Enum.map(results, & &1["id"]) == [current["id"], stale["id"]]

    assert %{"corrected" => "full", "corrected_by" => [%{"id" => corrector}]} =
             List.last(results)

    assert corrector == current["id"]
    assert hd(results)["corrects"] == [stale["id"]]

    # The demotion applies before the limit, and a larger limit reaches the entry.
    assert {:ok, %{"results" => [%{"id" => top}]}} =
             call_tool(LogbookSearch, %{agent: "health", query: "demoleum", limit: 1})

    assert top == current["id"]
    assert description(LogbookSearch) =~ "ranks behind every other match"
    assert description(LogbookSearch) =~ "raise limit to reach them"

    assert {:error, message} = call_tool(LogbookSearch, %{agent: "Health Project", query: "x"})
    assert message =~ "lowercase canonical slug"
  end

  test "logbook.search bounds the size of its result and names what it left out" do
    stored =
      for n <- 1..30, into: %{} do
        content = filler(15_000) <> " walnut bed #{n} " <> filler(15_000)
        {write!(%{content: content})["id"], content}
      end

    assert {:ok, result} =
             call_tool(LogbookSearch, %{agent: "health", query: "walnut", limit: 100})

    assert Map.keys(result) |> Enum.sort() == ~w(not_returned results)
    assert length(result["results"]) == 20
    assert length(result["not_returned"]) == 10

    assert Enum.sort(Enum.map(result["results"], & &1["id"]) ++ result["not_returned"]) ==
             Enum.sort(Map.keys(stored))

    # Thirty entries of 30,000 characters each, and the result stays small.
    assert byte_size(Jason.encode!(result)) < 30_000

    for hit <- result["results"] do
      content = stored[hit["id"]]
      assert hit["content_truncated"] == true
      assert hit["content_chars"] == String.length(content)
      assert hit["content_from_char"] == 14_701
      assert hit["content"] == String.slice(content, 14_701, 1200)
      assert String.slice(hit["content"], 300, 6) == "walnut"
    end

    # The default limit, also as an explicit null, never leaves a match out.
    for params <- [%{}, %{limit: nil}] do
      assert {:ok, page} =
               call_tool(LogbookSearch, Map.merge(%{agent: "health", query: "walnut"}, params))

      assert Map.keys(page) == ["results"]
      assert page["results"] == result["results"]
      assert byte_size(Jason.encode!(page)) < 30_000
    end

    # A limit above the maximum counts as the maximum.
    assert {:ok, ^result} =
             call_tool(LogbookSearch, %{agent: "health", query: "walnut", limit: 5000})

    # An excerpt and a left-out match are read whole with logbook.get.
    for id <- [hd(result["results"])["id"], hd(result["not_returned"])] do
      assert {:ok, %{"entries" => [first]}} = call_tool(LogbookGet, %{agent: "health", ids: [id]})
      assert first["content_truncated"] == true

      assert {:ok, %{"entries" => [second]}} =
               call_tool(LogbookGet, %{
                 agent: "health",
                 ids: [id],
                 from_char: first["next_from_char"]
               })

      assert first["content"] <> second["content"] == stored[id]
    end
  end

  test "logbook.search returns short matches whole and keeps the flags on excerpts" do
    note = write!(%{content: "walnut walnut tree planted near bed four"})
    long = write!(%{content: filler(15_000) <> " walnut count is twelve " <> filler(15_000)})

    fix =
      write!(%{
        content: "the walnut count is fourteen. " <> filler(30_000),
        corrects: [%{entry_id: long["id"], quote: "count is twelve"}]
      })

    assert {:ok, %{"results" => results} = result} =
             call_tool(LogbookSearch, %{agent: "health", query: "walnut"})

    refute Map.has_key?(result, "not_returned")
    assert length(results) == 3
    find = fn id -> Enum.find(results, &(&1["id"] == id)) end

    assert Map.keys(find.(note["id"])) |> Enum.sort() == ~w(content created_at id log_date)
    assert find.(note["id"])["content"] == "walnut walnut tree planted near bed four"

    assert %{
             "content_truncated" => true,
             "content_chars" => 30_024,
             "content_from_char" => 14_701,
             "corrected" => "partial",
             "corrected_by" => [%{"quote" => "count is twelve"}]
           } = find.(long["id"])

    assert %{"content_truncated" => true, "content_from_char" => 0, "corrects" => [corrected]} =
             find.(fix["id"])

    assert corrected == long["id"]
    assert String.length(find.(fix["id"])["content"]) == 1200
  end

  test "logbook.search takes AND, OR and NOT in a query as words" do
    note = write!(%{content: "the walnut and the pear tree stand by the pond"})
    write!(%{content: "walnut or pecan, the notes do not say which"})

    for query <- ["walnut AND tree", "AND", "walnut AND"] do
      assert {:ok, %{"results" => [%{"id" => id}]}} =
               call_tool(LogbookSearch, %{agent: "health", query: query})

      assert id == note["id"]
    end

    for query <- ["OR", "NOT", "walnut NOT pecan"] do
      assert {:ok, %{"results" => [_one]}} =
               call_tool(LogbookSearch, %{agent: "health", query: query})
    end

    assert description(LogbookSearch) =~ "An entry matches when it holds every term of the query"
    assert description(LogbookSearch) =~ "AND, OR and NOT are searched as words"
  end

  test "logbook.search describes its size limit and how to read a match whole" do
    description = description(LogbookSearch)
    budget = Mcp.Logbook.get_content_budget()
    bytes = budget * Mcp.Logbook.bytes_per_char()
    excerpt = Mcp.Logbook.excerpt_chars()

    assert {budget, bytes, excerpt} == {24_000, 96_000, 1200}

    assert description =~ "plus not_returned when matches were left out for size"
    assert description =~ "One call returns at most #{budget} characters of entry text in total"
    assert description =~ "A match is returned whole when its text fits within what is left"

    assert description =~
             "A match that does not fit comes as an excerpt: content holds up to #{excerpt} " <>
               "characters of the entry"

    assert description =~ "content_truncated: true, content_chars (the full length of the stored"
    assert description =~ "content_from_char (the 0-based character offset in the entry at which"
    assert description =~ "starts 300 characters before the first place where a query term"
    assert description =~ "moved so that it lies inside the entry: it starts at 0 when the term"
    assert description =~ "and earlier when the term is near the end of the entry"
    assert description =~ "it starts at the beginning of the entry (content_from_char: 0)"
    assert description =~ "A match without content_truncated holds the full entry"
    assert description =~ "read it whole with logbook.get and its id"
    assert description =~ "a very long entry comes in parts there, continued through from_char"
    assert description =~ "the ids of matches that were found but left out"
    assert description =~ "Fetch them with logbook.get, or search with more specific terms"
    assert description =~ "The key is absent when nothing was left out"
    assert description =~ "default 20, maximum 100; a higher value counts as 100"
    assert description =~ "Each of the first 20 matches always comes with at least an excerpt"
    assert description =~ "not_returned can appear only with a limit above 20"
    assert description =~ "one call also returns at most #{bytes} bytes of entry text"

    assert description =~
             "is treated like a long one: it comes as an excerpt when it does not fit"

    assert description =~ "on whole matches and on excerpts alike"

    # Long single-line descriptions with escapes broke coverage reporting once.
    for line <- String.split(LogbookSearch.__description__(), "\n") do
      assert String.length(line) < 98, line
    end

    assert %{"type" => "integer", "description" => limit} =
             LogbookSearch.input_schema()["properties"]["limit"]

    assert limit =~ "default 20, maximum 100; a higher value counts as 100"
    assert limit =~ "long matches come as excerpts"
    refute "limit" in LogbookSearch.input_schema()["required"]
  end

  test "logbook.get returns the named entries of the agent with their flags" do
    dose = write!(%{content: "examplium dose is 400 mg in the evening"})
    question = write!(%{content: "open question: split the examplium dose?"})

    later =
      write!(%{
        content: "examplium dose is 300 mg; no split needed",
        corrects: [%{entry_id: dose["id"], quote: "400 mg"}],
        resolves: [question["id"]]
      })

    foreign = write!(%{agent: "coaching", content: "entry of another agent"})

    # Digit strings, repeats and any order are accepted; the result is ascending.
    assert {:ok, %{"entries" => entries, "missing" => missing}} =
             call_tool(LogbookGet, %{
               agent: "health",
               ids: [
                 later["id"],
                 Integer.to_string(dose["id"]),
                 dose["id"],
                 question["id"],
                 foreign["id"],
                 999_999
               ]
             })

    assert Enum.map(entries, & &1["id"]) == [dose["id"], question["id"], later["id"]]
    assert missing == [foreign["id"], 999_999]
    refute inspect(entries) =~ "another agent"

    [first, second, third] = entries
    assert first["content"] == "examplium dose is 400 mg in the evening"
    assert first["log_date"] == dose["log_date"]
    assert first["created_at"] == dose["created_at"]
    assert first["corrected"] == "partial"
    assert [%{"id" => corrector, "quote" => "400 mg"}] = first["corrected_by"]
    assert corrector == later["id"]
    assert [%{"id" => resolver}] = second["resolved_by"]
    assert resolver == later["id"]
    assert third["corrects"] == [dose["id"]]
    assert third["resolves"] == [question["id"]]

    # An unlinked entry keeps the compact shape.
    plain = write!(%{content: "plain note"})

    assert {:ok, %{"entries" => [entry], "missing" => []}} =
             call_tool(LogbookGet, %{agent: "health", ids: [plain["id"]]})

    assert Map.keys(entry) |> Enum.sort() == ~w(content created_at id log_date)

    # Nothing found is a normal answer, not an error.
    assert {:ok, %{"entries" => [], "missing" => [424_242]}} =
             call_tool(LogbookGet, %{agent: "health", ids: ["424242"]})
  end

  test "logbook.get rejects unusable id lists with a reason code and validates the agent" do
    entry = write!(%{content: "single note"})

    for ids <- [[], nil, "7", [0], [-3], ["seven"], [entry["id"], 2 ** 70], [1.5]] do
      assert {:error, "invalid_ids: " <> hint} =
               call_tool(LogbookGet, %{agent: "health", ids: ids})

      assert hint =~ "positive integer"
    end

    assert {:error, "too_many_ids: " <> hint} =
             call_tool(LogbookGet, %{agent: "health", ids: Enum.to_list(1..21)})

    assert hint =~ "at most 20"

    # A repeat still counts as a list item.
    assert {:error, "too_many_ids: " <> _} =
             call_tool(LogbookGet, %{agent: "health", ids: Enum.to_list(1..20) ++ [1]})

    assert {:ok, %{"entries" => [_], "missing" => missing}} =
             call_tool(LogbookGet, %{agent: "health", ids: [entry["id"] | Enum.to_list(900..918)]})

    assert length(missing) == 19

    assert {:error, message} = call_tool(LogbookGet, %{agent: "Health Project", ids: [1]})
    assert message =~ "lowercase canonical slug"

    # The declared types admit integers and digit strings, nothing else.
    base = %{"agent" => "health"}
    assert {:ok, %{ids: [7, "8"]}} = LogbookGet.mcp_schema(Map.put(base, "ids", [7, "8"]))
    assert {:error, [_ | _]} = LogbookGet.mcp_schema(Map.put(base, "ids", 7))
    assert {:error, [_ | _]} = LogbookGet.mcp_schema(Map.put(base, "ids", [7.5]))
    assert {:error, [_ | _]} = LogbookGet.mcp_schema(base)
  end

  test "logbook.get bounds the returned text and lists what it left out" do
    [first, second, third] = for _ <- 1..3, do: write!(%{content: filler(10_000)})["id"]

    assert {:ok, result} = call_tool(LogbookGet, %{agent: "health", ids: [third, first, second]})

    assert Map.keys(result) |> Enum.sort() == ~w(entries missing not_returned)
    assert Enum.map(result["entries"], & &1["id"]) == [first, second]
    assert result["not_returned"] == [third]
    assert result["missing"] == []

    # The left-out ids are fetched with another call; an explicit null offset
    # reads as omitted.
    assert {:ok, %{"entries" => [%{"id" => ^third}]} = rest} =
             call_tool(LogbookGet, %{
               agent: "health",
               ids: result["not_returned"],
               from_char: nil
             })

    assert Map.keys(rest) |> Enum.sort() == ~w(entries missing)
    assert byte_size(Jason.encode!(result)) < 30_000
  end

  test "logbook.get hands out a very long entry in parts through from_char" do
    content =
      String.slice(String.duplicate("Gr\u00FC\u00DFe vom Beet \u{1F331}. ", 3000), 0, 50_000)

    entry = write!(%{content: content})["id"]

    assert {:ok, %{"entries" => [first], "missing" => []}} =
             call_tool(LogbookGet, %{agent: "health", ids: [entry]})

    assert first["content_truncated"] == true
    assert first["content_chars"] == 50_000
    assert first["next_from_char"] == 24_000
    refute Map.has_key?(first, "from_char")

    assert {:ok, %{"entries" => [second]}} =
             call_tool(LogbookGet, %{agent: "health", ids: [entry], from_char: 24_000})

    assert second["from_char"] == 24_000
    assert second["content_truncated"] == true
    assert second["next_from_char"] == 48_000

    assert {:ok, %{"entries" => [third]}} =
             call_tool(LogbookGet, %{
               agent: "health",
               ids: [Integer.to_string(entry)],
               from_char: second["next_from_char"]
             })

    refute Map.has_key?(third, "content_truncated")
    assert first["content"] <> second["content"] <> third["content"] == content

    # Past the end is an empty part, not an error.
    assert {:ok, %{"entries" => [%{"content" => "", "from_char" => 50_000}]}} =
             call_tool(LogbookGet, %{agent: "health", ids: [entry], from_char: 50_000})
  end

  test "logbook.get rejects an unusable from_char with its reason code" do
    first = write!(%{content: "first note"})["id"]
    second = write!(%{content: "second note"})["id"]

    for params <- [
          %{ids: [first, second], from_char: 1},
          %{ids: [first], from_char: -1},
          %{ids: [first, 424_242], from_char: 3}
        ] do
      assert {:error, message} = call_tool(LogbookGet, Map.put(params, :agent, "health"))

      assert message ==
               "invalid_from_char: #{Mcp.Logbook.get_rejection_hint("invalid_from_char")}"

      assert message =~ "exactly one id"
    end

    assert {:ok, %{"entries" => [_, _]}} =
             call_tool(LogbookGet, %{agent: "health", ids: [first, second], from_char: 0})

    # The declared type admits an integer or an explicit null, nothing else.
    base = %{"agent" => "health", "ids" => [first]}
    assert {:ok, %{from_char: 12}} = LogbookGet.mcp_schema(Map.put(base, "from_char", 12))
    assert {:ok, parsed} = LogbookGet.mcp_schema(Map.put(base, "from_char", nil))
    assert Map.get(parsed, :from_char) == nil
    assert {:ok, parsed} = LogbookGet.mcp_schema(base)
    assert Map.get(parsed, :from_char) == nil
    assert {:error, [_ | _]} = LogbookGet.mcp_schema(Map.put(base, "from_char", "12"))
    assert {:error, [_ | _]} = LogbookGet.mcp_schema(Map.put(base, "from_char", 1.5))

    assert %{"type" => "integer", "description" => description} =
             LogbookGet.input_schema()["properties"]["from_char"]

    assert description =~ "next_from_char"
    refute "from_char" in LogbookGet.input_schema()["required"]
  end

  test "logbook.get is a read-only tool under logbook:read and the siblings point to it" do
    assert LogbookGet.name() == "logbook.get"
    assert LogbookGet.scopes() == ["logbook:read"]
    assert LogbookGet.title() == "Logbook: Get"

    assert LogbookGet.annotations() == %{
             "readOnlyHint" => true,
             "destructiveHint" => false,
             "idempotentHint" => true
           }

    assert LogbookGet in Mcp.Registry.tools()

    description = description(LogbookGet)
    assert description =~ "a list of 1 to 20 items"
    assert description =~ "the limit counts list items, and a repeated id is returned once"
    assert description =~ "reported as missing and its content is never returned"
    assert description =~ "invalid_ids"
    assert description =~ "too_many_ids"

    for tool <- [LogbookRead, LogbookSearch, LogbookWrite, LogbookLink] do
      assert description(tool) =~ "logbook.get"
    end
  end

  test "logbook.get describes its size limit and how to read on" do
    description = description(LogbookGet)
    budget = Mcp.Logbook.get_content_budget()

    assert description =~ "Returns {entries, missing}, plus not_returned"
    assert description =~ "returns at most #{budget} characters of entry text"
    assert description =~ "at least one entry is returned when one was found"
    assert description =~ "found but left out: call again with exactly those ids"
    assert description =~ "The key is absent when nothing was left out"
    assert description =~ "A single entry longer than the limit comes in parts"
    assert description =~ "content_truncated: true, content_chars (the full length"
    assert description =~ "call again with that one id and from_char = next_from_char"

    assert description =~
             "While the returned entry carries content_truncated: true, call again with the " <>
               "next_from_char of that result"

    bytes = budget * Mcp.Logbook.bytes_per_char()
    assert description =~ "one call also returns at most #{bytes} bytes of entry text"
    assert description =~ "a part ends at a character boundary with fewer than #{budget}"
    assert description =~ "so always continue from next_from_char"

    assert description =~
             "omitted_bytes on an entry means that one character alone is over the byte limit"

    assert description =~ "that many of its bytes were left out and cannot be read"
    assert description =~ "are exactly the stored content"
    assert description =~ "its content holds #{budget} characters"
    assert description =~ "With an offset above 0 the entry carries from_char, and ids must name"
    assert description =~ "returns empty content, not an error"
    assert description =~ "invalid_from_char (from_char is negative, or above 0 with more"

    # Long single-line descriptions with escapes broke coverage reporting once.
    for line <- String.split(LogbookGet.__description__(), "\n") do
      assert String.length(line) < 98, line
    end
  end

  test "logbook.link describes which surfaces show which link" do
    description = description(LogbookLink)

    assert description =~
             "logbook.read, logbook.search and logbook.get flag the earlier entry " <>
               "(corrected_by or resolved_by)"

    assert description =~
             "knowledge.search and the timeline carry the corrected marker for corrects links only"

    refute description =~ "knowledge.search and the timeline flag the earlier entry"
  end

  test "the read descriptions state how to treat a corrected entry" do
    for tool <- [LogbookRead, LogbookSearch, LogbookGet, Mcp.Tools.KnowledgeSearch] do
      description = description(tool)
      assert description =~ "corrected_by"
      assert description =~ "has been corrected by a later entry"
      assert description =~ "prefer the later entry"
      assert description =~ "treat the earlier wording as history"
    end
  end
end
