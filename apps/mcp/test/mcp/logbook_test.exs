defmodule Mcp.LogbookTest do
  use ExUnit.Case, async: false

  alias Mcp.Logbook
  alias Mcp.Repos.Logbook, as: Repo

  @caller %{
    "source" => "mcp:conn-1",
    "recorded_by" => "owner-sub",
    "connection_id" => "conn-1"
  }

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp id(agent, content), do: Logbook.write(agent, content)["id"]

  defp entries(agent, days \\ 7),
    do: agent |> Logbook.read(days) |> Enum.flat_map(& &1["entries"])

  defp entry(agent, id), do: Enum.find(entries(agent), &(&1["id"] == id))

  defp count(table) do
    %{rows: [[n]]} = Repo.query!("SELECT COUNT(*) FROM #{table}")
    n
  end

  defp reasons(result), do: Enum.map(result["rejected_links"], & &1["reason"])

  # Neutral text of exactly `chars` characters.
  defp filler(chars) do
    "the garden notes list each bed and its plants. "
    |> String.duplicate(div(chars, 40) + 1)
    |> String.slice(0, chars)
  end

  # Reads one entry part by part, as a caller following next_from_char does.
  defp read_parts(agent, id, from_char \\ 0, parts \\ []) do
    assert {:ok, %{"entries" => [part], "missing" => []} = result} =
             Logbook.get_entries(agent, [id], from_char: from_char)

    refute Map.has_key?(result, "not_returned")
    parts = [part | parts]

    case part do
      %{"content_truncated" => true, "next_from_char" => next} when next > from_char ->
        read_parts(agent, id, next, parts)

      _ ->
        Enum.reverse(parts)
    end
  end

  test "write returns the row; read groups today's entries by date" do
    assert %{"id" => id, "log_date" => d, "created_at" => _} =
             Mcp.Logbook.write("health", "ran 5k this morning")

    assert is_integer(id)
    assert is_binary(d)

    Mcp.Logbook.write("health", "ate oatmeal for breakfast")
    Mcp.Logbook.write("coaching", "client session about goals")

    read = Mcp.Logbook.read("health", 7)
    entries = Enum.flat_map(read, & &1["entries"])
    assert length(entries) == 2
    assert Enum.all?(entries, &is_map/1)
  end

  test "FTS5 search is BM25-ranked, prefix-matched, and agent-scoped" do
    Mcp.Logbook.write("health", "ate oatmeal for breakfast")
    Mcp.Logbook.write("health", "ran 5k this morning")
    Mcp.Logbook.write("coaching", "client session about goals")

    # prefix match: "oat" -> "oat*" matches "oatmeal"
    assert [%{"content" => c}] = Mcp.Logbook.search("health", "oat")
    assert c =~ "oatmeal"

    # agent isolation: coaching's word not visible to health
    assert Mcp.Logbook.search("health", "goals") == []
    assert [%{"content" => g}] = Mcp.Logbook.search("coaching", "goals")
    assert g =~ "goals"

    # unusable query sanitizes to empty -> []
    assert Mcp.Logbook.search("health", "!!! @@@") == []
  end

  describe "links written with the entry" do
    test "an unlinked write and its reads keep the compact shape" do
      result = Logbook.write("health", "ran 5k this morning")
      assert Map.keys(result) |> Enum.sort() == ~w(created_at id log_date)

      assert [entry] = entries("health")
      assert Map.keys(entry) |> Enum.sort() == ~w(content created_at id)

      assert [hit] = Logbook.search("health", "morning")
      assert Map.keys(hit) |> Enum.sort() == ~w(content created_at id log_date)
      assert count("log_entry_links") == 0
      assert count("log_entry_provenance") == 0
    end

    test "valid corrects and resolves are recorded and annotate both ends" do
      dose = id("health", "examplium dose is 400 mg at night")
      question = id("health", "open question: does samplium interfere with sleep")

      result =
        Logbook.write("health", "examplium dose is 200 mg; samplium does not interfere",
          corrects: [%{entry_id: dose, quote: "  400 mg  "}],
          resolves: [question],
          caller: @caller
        )

      assert result["links"] == [
               %{"relation" => "corrects", "entry_id" => dose, "quote" => "400 mg"},
               %{"relation" => "resolves", "entry_id" => question}
             ]

      refute Map.has_key?(result, "rejected_links")
      later = result["id"]

      corrected = entry("health", dose)
      assert corrected["content"] == "examplium dose is 400 mg at night"
      assert corrected["corrected"] == "partial"

      assert corrected["corrected_by"] == [
               %{"id" => later, "created_at" => result["created_at"], "quote" => "400 mg"}
             ]

      refute Map.has_key?(corrected, "resolved_by")

      resolved = entry("health", question)
      assert resolved["resolved_by"] == [%{"id" => later, "created_at" => result["created_at"]}]
      refute Map.has_key?(resolved, "corrected")
      refute Map.has_key?(resolved, "corrected_by")

      linking = entry("health", later)
      assert linking["corrects"] == [dose]
      assert linking["resolves"] == [question]

      assert %{rows: [["conn-1"], ["conn-1"]]} =
               Repo.query!("SELECT recorded_by FROM log_entry_links ORDER BY id")
    end

    test "string-keyed link maps and digit-string ids are accepted" do
      earlier = id("health", "weight goal is 80 kg")

      result =
        Logbook.write("health", "weight goal is 78 kg",
          corrects: [%{"entry_id" => Integer.to_string(earlier), "quote" => "80 kg"}]
        )

      assert result["links"] == [
               %{"relation" => "corrects", "entry_id" => earlier, "quote" => "80 kg"}
             ]
    end

    test "a false quote is rejected for atom and string keys instead of marking the whole entry" do
      earlier = id("health", "sleep target is seven hours")

      result =
        Logbook.write("health", "sleep target is eight hours",
          corrects: [
            %{entry_id: earlier, quote: false},
            %{"entry_id" => earlier, "quote" => false}
          ]
        )

      assert reasons(result) == ~w(invalid_link invalid_link)
      refute Map.has_key?(result, "links")

      entry = Enum.find(Logbook.search("health", "seven hours"), &(&1["id"] == earlier))
      assert entry
      refute Map.has_key?(entry, "corrected")
    end

    test "every rejected link is reported with its reason and the entry is still written" do
      earlier = id("health", "sleep target is seven hours")
      foreign = id("coaching", "client prefers morning sessions")

      result =
        Logbook.write("health", "sleep target is eight hours",
          corrects: [
            %{entry_id: 999_999},
            %{entry_id: foreign},
            %{entry_id: earlier, quote: "   "},
            %{entry_id: earlier, quote: String.duplicate("a", 501)},
            %{entry_id: earlier, quote: "nine hours"},
            %{entry_id: earlier, quote: 42},
            %{quote: "seven hours"},
            %{entry_id: -3},
            "not a link"
          ],
          resolves: [%{entry_id: earlier, quote: "seven hours"}]
        )

      assert is_integer(result["id"])
      refute Map.has_key?(result, "links")

      assert reasons(result) == ~w(
               target_not_found different_agent quote_empty quote_too_long quote_not_found
               invalid_link invalid_link invalid_link invalid_link quote_not_supported
             )

      assert Enum.at(result["rejected_links"], 0) == %{
               "relation" => "corrects",
               "entry_id" => 999_999,
               "reason" => "target_not_found"
             }

      # Rejected free text is never echoed back.
      refute inspect(result["rejected_links"]) =~ "nine hours"
      refute Enum.any?(result["rejected_links"], &Map.has_key?(&1, "quote"))

      assert [written] = Logbook.search("health", "eight")
      assert written["id"] == result["id"]
      assert count("log_entry_links") == 0

      untouched = entry("health", earlier)
      refute Map.has_key?(untouched, "corrected_by")
    end

    test "an entry id beyond the SQLite integer range is rejected and the entry is still written" do
      earlier = id("health", "hydration target is two litres")
      too_big = 9_223_372_036_854_775_808

      result =
        Logbook.write("health", "hydration target is three litres",
          corrects: [
            %{entry_id: too_big},
            %{"entry_id" => "9" <> String.duplicate("9", 30)},
            %{entry_id: earlier, quote: "two litres"}
          ],
          resolves: [2 ** 70, Integer.to_string(too_big)]
        )

      assert is_integer(result["id"])
      assert [written] = Logbook.search("health", "three")
      assert written["id"] == result["id"]

      assert result["links"] == [
               %{"relation" => "corrects", "entry_id" => earlier, "quote" => "two litres"}
             ]

      assert reasons(result) == ~w(invalid_link invalid_link invalid_link invalid_link)
      refute Enum.any?(result["rejected_links"], &Map.has_key?(&1, "entry_id"))
      assert count("log_entry_links") == 1

      # The largest id SQLite can hold is a valid id that names no entry.
      assert reasons(
               Logbook.write("health", "edge of the range", resolves: [9_223_372_036_854_775_807])
             ) == ["target_not_found"]
    end

    test "a valid link is kept when a sibling link is rejected" do
      earlier = id("health", "protein target is 120 g")

      result =
        Logbook.write("health", "protein target is 140 g",
          corrects: [%{entry_id: earlier}, %{entry_id: 999_999}]
        )

      assert result["links"] == [%{"relation" => "corrects", "entry_id" => earlier}]
      assert reasons(result) == ["target_not_found"]
      assert entry("health", earlier)["corrected"] == "full"
    end

    test "the quote must be a verbatim substring of the earlier entry" do
      earlier = id("health", "Resting heart rate is 52 bpm")

      assert reasons(
               Logbook.write("health", "rhr update",
                 corrects: [%{entry_id: earlier, quote: "52 BPM"}]
               )
             ) == ["quote_not_found"]

      assert %{"links" => [%{"quote" => "heart rate is 52"}]} =
               Logbook.write("health", "rhr update two",
                 corrects: [%{entry_id: earlier, quote: "heart rate is 52"}]
               )

      exact = String.duplicate("b", 500)
      long = id("health", "prefix " <> exact <> " suffix")

      assert %{"links" => [%{"quote" => ^exact}]} =
               Logbook.write("health", "long quote", corrects: [%{entry_id: long, quote: exact}])
    end

    test "at most ten links are processed per call" do
      targets = for n <- 1..11, do: id("health", "earlier note number #{n}")

      result = Logbook.write("health", "sweeping update", resolves: targets)

      assert length(result["links"]) == 10

      assert result["rejected_links"] == [
               %{
                 "relation" => "resolves",
                 "entry_id" => List.last(targets),
                 "reason" => "too_many_links"
               }
             ]

      assert count("log_entry_links") == 10
    end

    test "a link repeated in one call is stored once and reported once" do
      earlier = id("health", "caffeine cutoff is 14:00")

      result =
        Logbook.write("health", "caffeine cutoff is 12:00",
          corrects: [
            %{entry_id: earlier, quote: "14:00"},
            %{entry_id: earlier, quote: " 14:00 "}
          ],
          resolves: [earlier, earlier]
        )

      assert result["links"] == [
               %{"relation" => "corrects", "entry_id" => earlier, "quote" => "14:00"},
               %{"relation" => "resolves", "entry_id" => earlier}
             ]

      refute Map.has_key?(result, "rejected_links")
      assert count("log_entry_links") == 2
    end

    test "a second correction of the same entry with another span is reported, not dropped" do
      earlier = id("health", "caffeine cutoff is 14:00")

      result =
        Logbook.write("health", "caffeine cutoff is 12:00",
          corrects: [
            %{entry_id: earlier, quote: "14:00"},
            %{entry_id: earlier, quote: "caffeine cutoff"},
            %{entry_id: earlier}
          ]
        )

      assert result["links"] == [
               %{"relation" => "corrects", "entry_id" => earlier, "quote" => "14:00"}
             ]

      assert result["rejected_links"] == [
               %{"relation" => "corrects", "entry_id" => earlier, "reason" => "already_linked"},
               %{"relation" => "corrects", "entry_id" => earlier, "reason" => "already_linked"}
             ]

      # The stored link is unchanged, so the entry stays partially corrected.
      assert %{rows: [["14:00"]]} = Repo.query!("SELECT quote FROM log_entry_links")
      assert entry("health", earlier)["corrected"] == "partial"
    end

    test "a whole-entry correction already covers a later quote for the same pair" do
      earlier = id("health", "caffeine cutoff is 14:00")

      result =
        Logbook.write("health", "no caffeine rule at all",
          corrects: [%{entry_id: earlier}, %{entry_id: earlier, quote: "14:00"}]
        )

      assert result["links"] == [%{"relation" => "corrects", "entry_id" => earlier}]
      refute Map.has_key?(result, "rejected_links")
      assert %{rows: [[nil]]} = Repo.query!("SELECT quote FROM log_entry_links")
      assert entry("health", earlier)["corrected"] == "full"
    end

    test "a provenance row is written only when the caller is known" do
      known = Logbook.write("health", "with caller", caller: @caller)
      Logbook.write("health", "without caller")

      Logbook.write("health", "anonymous frame",
        caller: %{"source" => "mcp:unknown", "recorded_by" => "unknown", "connection_id" => nil}
      )

      assert %{rows: [[entry_id, "conn-1", "owner-sub"]]} =
               Repo.query!("SELECT entry_id, connection_id, subject FROM log_entry_provenance")

      assert entry_id == known["id"]
    end
  end

  describe "link/5 between existing entries" do
    test "links after the fact and is idempotent" do
      earlier = id("health", "testamin d is 1000 IU daily")
      later = id("health", "testamin d is 2000 IU daily")

      assert {:ok, link} =
               Logbook.link("health", later, earlier, "corrects",
                 quote: "1000 IU",
                 caller: @caller
               )

      assert link == %{
               "from_entry_id" => later,
               "to_entry_id" => earlier,
               "relation" => "corrects",
               "quote" => "1000 IU"
             }

      assert %{rows: [["conn-1"]]} = Repo.query!("SELECT recorded_by FROM log_entry_links")

      # The same link again is a success and changes nothing.
      assert {:ok, ^link} = Logbook.link("health", later, earlier, "corrects", quote: "1000 IU")

      # Another span, or the whole entry, cannot be folded into the stored link
      # and is reported instead of being dropped.
      assert Logbook.link("health", later, earlier, "corrects") == {:error, "already_linked"}

      assert Logbook.link("health", later, earlier, "corrects", quote: "daily") ==
               {:error, "already_linked"}

      assert count("log_entry_links") == 1
      assert %{rows: [["1000 IU"]]} = Repo.query!("SELECT quote FROM log_entry_links")

      # A different relation between the same pair is its own link.
      assert {:ok, %{"relation" => "resolves"} = resolves} =
               Logbook.link("health", later, earlier, "resolves")

      refute Map.has_key?(resolves, "quote")
      assert count("log_entry_links") == 2

      assert entry("health", earlier)["corrected"] == "partial"
      assert entry("health", later)["corrects"] == [earlier]
      assert entry("health", later)["resolves"] == [earlier]
    end

    test "a whole-entry link stays as stored when a quote is sent later" do
      earlier = id("health", "samplium is 15 mg daily")
      later = id("health", "samplium is stopped")

      assert {:ok, link} = Logbook.link("health", later, earlier, "corrects")
      refute Map.has_key?(link, "quote")

      assert {:ok, ^link} = Logbook.link("health", later, earlier, "corrects", quote: "15 mg")
      assert count("log_entry_links") == 1
      assert entry("health", earlier)["corrected"] == "full"
    end

    test "rejects with a code-owned reason" do
      earlier = id("health", "first note")
      later = id("health", "second note")
      foreign = id("coaching", "third note")

      assert Logbook.link("health", later, earlier, "refutes") == {:error, "invalid_relation"}
      assert Logbook.link("health", "x", earlier, "corrects") == {:error, "invalid_link"}
      assert Logbook.link("health", later, nil, "corrects") == {:error, "invalid_link"}

      # Ids beyond the SQLite integer range are rejected, never bound.
      assert Logbook.link("health", 2 ** 63, earlier, "corrects") == {:error, "invalid_link"}
      assert Logbook.link("health", later, 2 ** 63, "corrects") == {:error, "invalid_link"}

      assert Logbook.link("health", later, "99999999999999999999", "resolves") ==
               {:error, "invalid_link"}

      assert Logbook.link("health", 999_999, earlier, "corrects") == {:error, "source_not_found"}
      assert Logbook.link("health", later, 999_999, "corrects") == {:error, "target_not_found"}
      assert Logbook.link("health", later, later, "corrects") == {:error, "self_link"}
      assert Logbook.link("health", earlier, later, "corrects") == {:error, "target_not_earlier"}
      assert Logbook.link("health", foreign, earlier, "corrects") == {:error, "different_agent"}
      assert Logbook.link("coaching", foreign, earlier, "corrects") == {:error, "different_agent"}

      assert Logbook.link("health", later, earlier, "corrects", quote: "absent") ==
               {:error, "quote_not_found"}

      assert Logbook.link("health", later, earlier, "resolves", quote: "first") ==
               {:error, "quote_not_supported"}

      assert count("log_entry_links") == 0

      for reason <-
            ~w(invalid_link invalid_relation self_link source_not_found target_not_found different_agent target_not_earlier quote_empty quote_too_long quote_not_found quote_not_supported already_linked too_many_links) do
        assert Logbook.rejection_hint(reason) != Logbook.rejection_hint("something else")
      end
    end
  end

  describe "read-side flags" do
    test "full when any correction covers the whole entry, partial otherwise" do
      earlier = id("health", "training plan is three runs and two lifts")
      partial = id("health", "make that four runs")
      full = id("health", "the whole training plan is void")

      assert {:ok, _} = Logbook.link("health", partial, earlier, "corrects", quote: "three runs")
      assert entry("health", earlier)["corrected"] == "partial"

      assert {:ok, _} = Logbook.link("health", full, earlier, "corrects")
      flagged = entry("health", earlier)
      assert flagged["corrected"] == "full"

      assert [%{"id" => ^partial, "quote" => "three runs"}, %{"id" => ^full} = whole] =
               flagged["corrected_by"]

      refute Map.has_key?(whole, "quote")
    end

    test "search, search_all and entries_between carry the same flags" do
      earlier = id("health", "ferritin target is 50")
      later = id("health", "ferritin target is 100")
      assert {:ok, _} = Logbook.link("health", later, earlier, "corrects", quote: "50")

      for hits <- [Logbook.search("health", "ferritin"), Logbook.search_all("ferritin")] do
        assert %{"corrected" => "partial", "corrected_by" => [%{"id" => ^later, "quote" => "50"}]} =
                 Enum.find(hits, &(&1["id"] == earlier))

        assert %{"corrects" => [^earlier]} = Enum.find(hits, &(&1["id"] == later))
      end

      today = Date.utc_today()

      between =
        Logbook.entries_between(
          Date.to_iso8601(Date.add(today, -1)),
          Date.to_iso8601(Date.add(today, 1))
        )

      assert %{"agent" => "health", "corrected" => "partial"} =
               Enum.find(between, &(&1["id"] == earlier))

      assert %{"corrects" => [^earlier]} = Enum.find(between, &(&1["id"] == later))
      assert Logbook.entries_between("junk", "junk") == []
    end

    test "search ranks a fully corrected entry behind every other match and keeps it reachable" do
      stale = id("health", "placebine placebine placebine dose five grams")
      current = id("health", "placebine dose is three grams, measured again")
      partly = id("health", "placebine placebine timing is post workout")
      fix = id("health", "timing detail changed")

      order = fn hits -> Enum.map(hits, & &1["id"]) end
      before = order.(Logbook.search("health", "placebine"))
      assert hd(before) == stale

      assert {:ok, _} = Logbook.link("health", current, stale, "corrects")
      assert {:ok, _} = Logbook.link("health", fix, partly, "corrects", quote: "post workout")

      after_link = order.(Logbook.search("health", "placebine"))
      assert List.last(after_link) == stale
      assert Enum.sort(after_link) == Enum.sort(before)
      assert after_link == (before -- [stale]) ++ [stale]

      all = order.(Logbook.search_all("placebine"))
      assert List.last(all) == stale
      assert Enum.sort(all) == Enum.sort(before)

      # The demotion applies before the limit: a short page holds the best
      # standing matches, and the fully corrected entry is the first left off.
      standing = before -- [stale]
      assert order.(Logbook.search("health", "placebine", 1)) == [hd(standing)]
      assert order.(Logbook.search_all("placebine", 1)) == [hd(standing)]
      assert order.(Logbook.search("health", "placebine", length(standing))) == standing

      # Nothing is filtered: a larger limit still returns it, flagged.
      assert %{"id" => ^stale, "corrected" => "full"} =
               List.last(Logbook.search("health", "placebine", length(before)))
    end

    test "search keeps BM25 order among several fully corrected entries" do
      strong = id("health", "fixturium fixturium fixturium dose")
      weak = id("health", "fixturium dose noted once among several other words")

      standing =
        id(
          "health",
          "a much longer note that mentions fixturium only in passing between many " <>
            "unrelated words about sleep, training, food and the weather that day"
        )

      current = id("health", "mineral plan replaced entirely")

      order = fn hits -> Enum.map(hits, & &1["id"]) end
      assert order.(Logbook.search("health", "fixturium")) == [strong, weak, standing]

      assert {:ok, _} = Logbook.link("health", current, weak, "corrects")
      assert {:ok, _} = Logbook.link("health", current, strong, "corrects")

      assert order.(Logbook.search("health", "fixturium")) == [standing, strong, weak]
      assert order.(Logbook.search_all("fixturium")) == [standing, strong, weak]
    end

    test "read_limited caps newest first and reports the cut" do
      [first, second, third] = for n <- 1..3, do: id("health", "note #{n}")

      ids = fn %{"days" => days} ->
        days |> Enum.flat_map(& &1["entries"]) |> Enum.map(& &1["id"])
      end

      assert ids.(Logbook.read_limited("health", 7, 3)) == [third, second, first]

      assert %{"truncated" => true} = cut = Logbook.read_limited("health", 7, 2)
      assert ids.(cut) == [third, second]
      assert cut["oldest_returned_id"] == second

      uncut = Logbook.read_limited("health", 7, 3)
      refute Map.has_key?(uncut, "truncated")
      refute Map.has_key?(uncut, "oldest_returned_id")

      for no_cap <- [nil, 0, -1, "2"] do
        assert Logbook.read_limited("health", 7, no_cap) == %{"days" => Logbook.read("health", 7)}
      end
    end
  end

  describe "get_entries/2" do
    test "returns the agent's entries in ascending id order with flags, and the rest as missing" do
      first = id("health", "sleep target is eight hours")
      second = Logbook.write("health", "sleep target is seven hours", corrects: [first])["id"]
      foreign = id("coaching", "entry of another agent")

      assert {:ok, %{"entries" => entries, "missing" => missing}} =
               Logbook.get_entries("health", [second, "#{first}", foreign, first, 777_777])

      assert Enum.map(entries, & &1["id"]) == [first, second]
      assert missing == [foreign, 777_777]

      assert [%{"corrected" => "full", "log_date" => _, "created_at" => _}, later] = entries
      assert later["corrects"] == [first]

      assert {:ok, %{"entries" => [], "missing" => [^first, ^second]}} =
               Logbook.get_entries("coaching", [second, first])
    end

    test "rejects an unusable id list with a code-owned reason" do
      for ids <- [[], nil, 5, [0], ["x"], [1, nil], [9_223_372_036_854_775_808]] do
        assert Logbook.get_entries("health", ids) == {:error, "invalid_ids"}
      end

      assert Logbook.get_entries("health", Enum.to_list(1..21)) == {:error, "too_many_ids"}

      # The limit counts list items: a repeat does not buy a 21st item, and
      # within the limit a repeated id is returned once.
      assert Logbook.get_entries("health", Enum.to_list(1..20) ++ [1]) ==
               {:error, "too_many_ids"}

      assert {:ok, %{"entries" => [], "missing" => [7, 9]}} =
               Logbook.get_entries("health", [9, 7, "9", 7])

      assert Logbook.get_rejection_hint("too_many_ids") =~ "repeats included"
      assert {:ok, %{"missing" => missing}} = Logbook.get_entries("health", Enum.to_list(1..20))
      assert length(missing) == 20

      assert Logbook.get_rejection_hint("invalid_ids") =~ "positive integer"
      assert Logbook.get_rejection_hint("too_many_ids") =~ "at most 20"
      assert Logbook.get_rejection_hint("other") == "no entries were returned"
    end
  end

  describe "get_entries/3 size bound" do
    test "a small request keeps the shape without any new key" do
      first = id("health", "sleep target is eight hours")
      second = id("health", "walked to the lake and back")

      assert Logbook.get_content_budget() == 24_000

      for result <- [
            Logbook.get_entries("health", [first, second, 777_777]),
            Logbook.get_entries("health", [first, second, 777_777], []),
            Logbook.get_entries("health", [first, second, 777_777], from_char: 0),
            Logbook.get_entries("health", [first, second, 777_777], from_char: nil)
          ] do
        assert {:ok, %{"entries" => [one, two], "missing" => [777_777]} = map} = result
        assert Map.keys(map) |> Enum.sort() == ~w(entries missing)
        assert Map.keys(one) |> Enum.sort() == ~w(content created_at id log_date)
        assert one["content"] == "sleep target is eight hours"
        assert two["content"] == "walked to the lake and back"
      end
    end

    test "entries past the budget are listed as not_returned and can be fetched next" do
      [first, second, third, fourth] = for _ <- 1..4, do: id("health", filler(10_000))

      assert {:ok, result} = Logbook.get_entries("health", [fourth, third, second, first, 9_999])

      # Two entries of 10,000 characters fit 24,000; the third does not.
      assert Enum.map(result["entries"], & &1["id"]) == [first, second]
      assert result["not_returned"] == [third, fourth]
      assert result["missing"] == [9_999]
      assert Enum.all?(result["entries"], &(String.length(&1["content"]) == 10_000))
      refute Enum.any?(result["entries"], &Map.has_key?(&1, "content_truncated"))

      assert {:ok, rest} = Logbook.get_entries("health", result["not_returned"])
      assert Enum.map(rest["entries"], & &1["id"]) == [third, fourth]
      assert rest["missing"] == []
      refute Map.has_key?(rest, "not_returned")
    end

    test "entries that fill the budget exactly are all returned" do
      first = id("health", filler(12_000))
      second = id("health", filler(12_000))
      third = id("health", "x")

      assert {:ok, %{"entries" => [_, _], "not_returned" => [^third]}} =
               Logbook.get_entries("health", [first, second, third])

      assert {:ok, %{"entries" => [_, _]} = result} =
               Logbook.get_entries("health", [first, second])

      refute Map.has_key?(result, "not_returned")
    end

    test "an oversized entry is read to the end in parts that join to the stored content" do
      # Umlauts, a combining diaeresis and a four-byte symbol: offsets are
      # characters, never bytes.
      content =
        "Gr\u00FC\u00DFe vom Gemu\u0308sebeet \u{1F331}, Beet #"
        |> String.duplicate(2600)
        |> String.slice(0, 55_555)

      assert String.length(content) == 55_555
      assert byte_size(content) > 60_000

      small = id("health", "short note")
      big = id("health", content)

      parts = read_parts("health", big)

      assert Enum.map_join(parts, & &1["content"]) == content
      assert Enum.map(parts, &String.length(&1["content"])) == [24_000, 24_000, 7_555]

      assert [first, second, last] = parts
      assert first["content_truncated"] == true
      assert first["content_chars"] == 55_555
      assert first["next_from_char"] == 24_000
      refute Map.has_key?(first, "from_char")

      assert second["from_char"] == 24_000
      assert second["content_truncated"] == true
      assert second["content_chars"] == 55_555
      assert second["next_from_char"] == 48_000

      assert last["from_char"] == 48_000
      refute Map.has_key?(last, "content_truncated")
      refute Map.has_key?(last, "content_chars")
      refute Map.has_key?(last, "next_from_char")
      assert last["id"] == big
      assert last["log_date"] == first["log_date"]

      # A cut entry is the only entry of its response.
      assert {:ok, %{"entries" => [%{"id" => ^small}], "not_returned" => [^big]}} =
               Logbook.get_entries("health", [small, big])

      later = id("health", "short note after the long one")

      assert {:ok, %{"entries" => [%{"id" => ^big, "content_truncated" => true}]} = result} =
               Logbook.get_entries("health", [later, big])

      assert result["not_returned"] == [later]
    end

    test "an entry of exactly the budget is returned whole" do
      exact = id("health", filler(24_000))
      over = id("health", filler(24_000) <> "!")

      assert {:ok, %{"entries" => [entry]}} = Logbook.get_entries("health", [exact])
      assert Map.keys(entry) |> Enum.sort() == ~w(content created_at id log_date)

      assert {:ok, %{"entries" => [cut]}} = Logbook.get_entries("health", [over])
      assert cut["content_truncated"] == true
      assert cut["content_chars"] == 24_001
      assert String.length(cut["content"]) == 24_000

      assert {:ok, %{"entries" => [%{"content" => "!", "from_char" => 24_000} = rest]}} =
               Logbook.get_entries("health", [over], from_char: 24_000)

      refute Map.has_key?(rest, "content_truncated")
    end

    test "from_char starts the content at a character offset of one entry" do
      entry = id("health", "Gr\u00FC\u00DFe \u{1F331} aus dem Garten")
      other = id("health", "short note")

      assert {:ok, %{"entries" => [part], "missing" => []}} =
               Logbook.get_entries("health", [entry], from_char: 8)

      assert part["content"] == "aus dem Garten"
      assert part["from_char"] == 8
      refute Map.has_key?(part, "content_truncated")

      # A repeated id is one distinct id.
      assert {:ok, %{"entries" => [%{"content" => "aus dem Garten"}]}} =
               Logbook.get_entries("health", [entry, "#{entry}"], from_char: 8)

      # At or past the end: empty content, not an error.
      for offset <- [22, 23, 5_000, 10 ** 30] do
        assert {:ok, %{"entries" => [%{"content" => "", "from_char" => ^offset} = empty]}} =
                 Logbook.get_entries("health", [entry], from_char: offset)

        refute Map.has_key?(empty, "content_truncated")
      end

      # An id that names no entry of the agent stays missing.
      assert {:ok, %{"entries" => [], "missing" => [777_777]}} =
               Logbook.get_entries("health", [777_777], from_char: 5)

      assert {:error, "invalid_from_char"} =
               Logbook.get_entries("health", [entry, other], from_char: 1)

      assert {:error, "invalid_from_char"} =
               Logbook.get_entries("health", [entry, 777_777], from_char: 1)

      for invalid <- [-1, "5", 1.0, true, [1]] do
        assert {:error, "invalid_from_char"} =
                 Logbook.get_entries("health", [entry], from_char: invalid)

        assert {:error, "invalid_from_char"} =
                 Logbook.get_entries("health", [entry, other], from_char: invalid)
      end

      # 0 is the default and is allowed with several ids.
      assert {:ok, %{"entries" => [_, _]}} =
               Logbook.get_entries("health", [entry, other], from_char: 0)

      # The id list is checked first.
      assert {:error, "invalid_ids"} = Logbook.get_entries("health", [], from_char: -1)

      assert {:error, "too_many_ids"} =
               Logbook.get_entries("health", Enum.to_list(1..21), from_char: -1)

      assert Logbook.get_rejection_hint("invalid_from_char") =~ "exactly one id"
      assert Logbook.get_rejection_hint("invalid_from_char") =~ "non-negative integer"
    end

    test "another agent's long entry stays missing and changes nothing else" do
      first = id("health", filler(11_000))
      foreign = id("coaching", "entry of another agent " <> filler(40_000))
      second = id("health", filler(11_000))

      assert {:ok, without} = Logbook.get_entries("health", [first, second])
      assert {:ok, with_foreign} = Logbook.get_entries("health", [first, foreign, second])

      assert with_foreign["missing"] == [foreign]
      refute Map.has_key?(with_foreign, "not_returned")
      assert Map.delete(with_foreign, "missing") == Map.delete(without, "missing")
      assert Enum.map(with_foreign["entries"], & &1["id"]) == [first, second]
      refute inspect(with_foreign) =~ "another agent"

      # Alone, and with an offset, it reads exactly like an id that does not exist.
      for opts <- [[], [from_char: 24_000]] do
        assert Logbook.get_entries("health", [foreign], opts) ==
                 {:ok, %{"entries" => [], "missing" => [foreign]}}

        assert Logbook.get_entries("health", [888_888], opts) ==
                 {:ok, %{"entries" => [], "missing" => [888_888]}}
      end
    end

    test "returned parts keep the link flags" do
      target = id("health", "examplium dosage is 400 mg. " <> filler(30_000))
      fix = Logbook.write("health", "examplium dosage is 200 mg", corrects: [target])["id"]

      assert [first, second] = read_parts("health", target)
      assert first["corrected"] == "full"
      assert [%{"id" => ^fix}] = second["corrected_by"]
    end
  end

  describe "get_entries/3 byte bound" do
    # One character of 25 bytes: four symbols joined by zero-width joiners.
    @joined "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}"

    test "an entry of many-byte characters is read in parts of at most 96,000 bytes" do
      # 14,000 characters are under the character budget; 350,000 bytes are not.
      content = String.duplicate(@joined, 14_000)
      big = id("health", content)

      parts = read_parts("health", big)

      assert Enum.map_join(parts, & &1["content"]) == content
      assert Enum.map(parts, &byte_size(&1["content"])) == [96_000, 96_000, 96_000, 62_000]
      assert Enum.all?(parts, &(byte_size(Jason.encode!(&1)) < 97_000))

      assert [first, second, _third, last] = parts
      assert first["content_truncated"] == true
      assert first["content_chars"] == 14_000
      assert first["next_from_char"] == 3840
      assert second["from_char"] == 3840
      assert second["next_from_char"] == 7680
      refute Map.has_key?(last, "content_truncated")
      refute Enum.any?(parts, &Map.has_key?(&1, "omitted_bytes"))
    end

    test "entries count with their bytes towards the budget" do
      # 1,900 characters and 47,500 bytes each: two fit 96,000 bytes.
      [first, second, third] =
        for _ <- 1..3, do: id("health", String.duplicate(@joined, 1900))

      assert {:ok, result} = Logbook.get_entries("health", [first, second, third])

      assert Enum.map(result["entries"], & &1["id"]) == [first, second]
      assert result["not_returned"] == [third]
      refute Enum.any?(result["entries"], &Map.has_key?(&1, "content_truncated"))
      assert byte_size(Jason.encode!(result)) < 97_000

      assert {:ok, %{"entries" => [%{"id" => ^third}]} = rest} =
               Logbook.get_entries("health", result["not_returned"])

      refute Map.has_key?(rest, "not_returned")
    end

    test "a character over the byte bound is shortened and the reader gets past it" do
      # One letter with 100,000 combining marks: one character of 200,001 bytes.
      giant = "a" <> String.duplicate("\u0301", 100_000)
      content = "Correction: " <> giant <> " end"
      assert String.length(content) == 17

      entry = id("health", content)

      assert [first, second, last] = read_parts("health", entry)

      # The part ends before the character that does not fit.
      assert first["content"] == "Correction: "
      assert first["content_truncated"] == true
      assert first["content_chars"] == 17
      assert first["next_from_char"] == 12
      refute Map.has_key?(first, "omitted_bytes")

      # 96,000 bytes hold the letter and 47,999 marks of two bytes each.
      assert second["content"] == "a" <> String.duplicate("\u0301", 47_999)
      assert second["omitted_bytes"] == 200_001 - 95_999
      assert second["from_char"] == 12
      assert second["content_truncated"] == true
      assert second["next_from_char"] == 13

      assert last["content"] == " end"
      assert last["from_char"] == 13
      refute Map.has_key?(last, "content_truncated")
      refute Map.has_key?(last, "omitted_bytes")

      # Nothing follows the shortened character: the loss is still stated.
      only = id("health", giant)
      assert {:ok, %{"entries" => [part]}} = Logbook.get_entries("health", [only])
      assert byte_size(part["content"]) == 95_999
      assert part["omitted_bytes"] == 200_001 - 95_999
      refute Map.has_key?(part, "content_truncated")
      refute Map.has_key?(part, "next_from_char")
    end
  end

  describe "search_bounded/3" do
    # One character of 25 bytes: four symbols joined by zero-width joiners.
    @joined "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}"

    @excerpt_keys ~w(content_chars content_from_char content_truncated)

    defp hit_ids(hits), do: Enum.map(hits, & &1["id"])

    defp cut?(hit), do: hit["content_truncated"] == true

    # Sixty words in exactly `chars` characters, `hits` of them the search
    # term. Entries of equal word count rank by the number of hits alone.
    defp ranked_text(hits, chars) do
      words = 60 - hits
      room = chars - 7 * hits - (words - 1)

      padding =
        for n <- 1..words do
          String.duplicate("o", div(room, words) + if(n == 1, do: rem(room, words), else: 0))
        end

      Enum.join(List.duplicate("walnut", hits) ++ padding, " ")
    end

    # The entry text of a result, as `{characters, bytes}`.
    defp returned_text(result) do
      contents = Enum.map(result["results"], & &1["content"])

      {contents |> Enum.map(&String.length/1) |> Enum.sum(),
       contents |> Enum.map(&byte_size/1) |> Enum.sum()}
    end

    test "a small search returns what search/3 returns, without any new key" do
      id("health", "walnut tree planted near bed four")
      id("health", "the walnut harvest was small this year")
      id("coaching", "walnut notes of another agent")

      result = Logbook.search_bounded("health", "walnut")

      assert Map.keys(result) == ["results"]
      assert length(result["results"]) == 2
      assert result["results"] == Logbook.search("health", "walnut")

      assert Logbook.search_bounded("health", "pear") == %{"results" => []}
      assert Logbook.search_bounded("health", "!!! @@@") == %{"results" => []}
      assert Logbook.search_bounded("health", "") == %{"results" => []}
    end

    test "several long hits come as excerpts around the query term" do
      # Each entry alone is over the budget of 24,000 characters.
      stored =
        for n <- 1..6, into: %{} do
          content = filler(12_000 + n * 7) <> " walnut " <> filler(18_000)
          {id("health", content), content}
        end

      result = Logbook.search_bounded("health", "walnut")

      refute Map.has_key?(result, "not_returned")
      assert hit_ids(result["results"]) == hit_ids(Logbook.search("health", "walnut"))
      assert Enum.sort(hit_ids(result["results"])) == Enum.sort(Map.keys(stored))

      for hit <- result["results"] do
        content = stored[hit["id"]]
        # Plain ASCII, so the byte offset is the character offset.
        {term_at, _length} = :binary.match(content, "walnut")

        assert hit["content_truncated"] == true
        assert hit["content_chars"] == String.length(content)
        assert hit["content_from_char"] == term_at - 300
        assert hit["content"] == String.slice(content, term_at - 300, 1200)
        assert String.slice(hit["content"], 300, 6) == "walnut"
        # Plain text of the entry: no ellipsis or other marker is inserted.
        refute hit["content"] =~ "..."

        assert Map.keys(hit) |> Enum.sort() ==
                 Enum.sort(@excerpt_keys ++ ~w(content created_at id log_date))
      end

      assert returned_text(result) == {7200, 7200}
    end

    test "long hits are whole while they fit and excerpts after that" do
      for _ <- 1..5, do: id("health", "walnut " <> filler(8993))

      result = Logbook.search_bounded("health", "walnut")

      refute Map.has_key?(result, "not_returned")
      assert hit_ids(result["results"]) == hit_ids(Logbook.search("health", "walnut"))

      # Room for an excerpt of every later hit is held back, so two of the
      # five entries of 9,000 characters fit whole.
      assert Enum.map(result["results"], &cut?/1) == [false, false, true, true, true]

      {whole, cut} = Enum.split(result["results"], 2)

      for hit <- whole do
        assert String.length(hit["content"]) == 9000
        refute Enum.any?(@excerpt_keys, &Map.has_key?(hit, &1))
      end

      for hit <- cut do
        assert String.length(hit["content"]) == 1200
        assert hit["content_chars"] == 9000
        assert hit["content_from_char"] == 0
        assert String.starts_with?(hit["content"], "walnut ")
      end

      assert returned_text(result) == {21_600, 21_600}
    end

    test "short hits are whole and unmarked, and a mix keeps the rank order" do
      short = for n <- 1..4, do: id("health", "walnut note #{n} about the orchard")
      long = for _ <- 1..3, do: id("health", filler(15_000) <> " walnut " <> filler(15_000))

      hits = Logbook.search("health", "walnut")
      result = Logbook.search_bounded("health", "walnut")

      refute Map.has_key?(result, "not_returned")
      assert hit_ids(result["results"]) == hit_ids(hits)
      assert Enum.sort(hit_ids(hits)) == Enum.sort(short ++ long)

      for {hit, full} <- Enum.zip(result["results"], hits) do
        if hit["id"] in short do
          assert hit == full
        else
          assert cut?(hit)
          assert String.length(hit["content"]) == 1200
          assert hit["content_chars"] == String.length(full["content"])
        end
      end
    end

    test "a hit of exactly the excerpt length is never cut, one character more can be" do
      # Nineteen long hits leave exactly one excerpt of room for the twentieth.
      for agent <- ["health", "coaching"], _ <- 1..19 do
        id(agent, "walnut " <> filler(4993))
      end

      exact = id("health", "walnut " <> filler(1193))
      over = id("coaching", "walnut " <> filler(1194))

      result = Logbook.search_bounded("health", "walnut")
      assert length(result["results"]) == 20
      whole = Enum.find(result["results"], &(&1["id"] == exact))
      assert String.length(whole["content"]) == 1200
      refute Enum.any?(@excerpt_keys, &Map.has_key?(whole, &1))
      assert Enum.count(result["results"], &cut?/1) == 19
      assert returned_text(result) == {24_000, 24_000}

      result = Logbook.search_bounded("coaching", "walnut")
      assert length(result["results"]) == 20
      cut = Enum.find(result["results"], &(&1["id"] == over))
      assert cut["content_truncated"] == true
      assert cut["content_chars"] == 1201
      assert cut["content_from_char"] == 0
      assert String.length(cut["content"]) == 1200
      assert Enum.all?(result["results"], &cut?/1)
    end

    test "a long hit that fits the budget exactly is whole, one character more is not" do
      exact = id("health", ranked_text(1, 24_000))

      assert %{"results" => [%{"id" => ^exact} = hit]} =
               Logbook.search_bounded("health", "walnut")

      refute Enum.any?(@excerpt_keys, &Map.has_key?(hit, &1))
      assert String.length(hit["content"]) == 24_000

      over = id("coaching", ranked_text(1, 24_001))

      assert %{"results" => [%{"id" => ^over} = hit]} =
               Logbook.search_bounded("coaching", "walnut")

      assert hit["content_truncated"] == true
      assert hit["content_chars"] == 24_001
      assert hit["content_from_char"] == 0
      assert String.length(hit["content"]) == 1200
    end

    test "room is held back for the first twenty hits only" do
      long = id("health", ranked_text(5, 9000))
      for _ <- 1..99, do: id("health", ranked_text(1, 250))

      ranked = hit_ids(Logbook.search("health", "walnut", 100))
      assert length(ranked) == 100
      assert hd(ranked) == long

      result = Logbook.search_bounded("health", "walnut", 100)

      # Nineteen later hits hold back 19 x 250 characters, not 99 x 250, so
      # the best match fits whole. Sixty short hits fill the rest.
      assert [%{"id" => ^long} = top | rest] = result["results"]
      refute Enum.any?(@excerpt_keys, &Map.has_key?(top, &1))
      assert String.length(top["content"]) == 9000
      refute Enum.any?(rest, &cut?/1)
      assert hit_ids(result["results"]) == Enum.take(ranked, 61)
      assert result["not_returned"] == Enum.drop(ranked, 61)
      assert returned_text(result) == {24_000, 24_000}
    end

    test "each of the first twenty hits comes with at least an excerpt" do
      for _ <- 1..20, do: id("health", filler(2500) <> " walnut " <> filler(2500))

      result = Logbook.search_bounded("health", "walnut")

      refute Map.has_key?(result, "not_returned")
      assert hit_ids(result["results"]) == hit_ids(Logbook.search("health", "walnut"))
      assert length(result["results"]) == 20

      for hit <- result["results"] do
        assert hit["content_truncated"] == true
        assert hit["content_chars"] == 5008
        assert hit["content_from_char"] == 2201
        assert String.slice(hit["content"], 300, 6) == "walnut"
      end

      # Twenty excerpts fill the budget exactly.
      assert returned_text(result) == {24_000, 24_000}
    end

    test "the guarantee holds for a mix of lengths, and nothing is lost or reordered" do
      lengths = [200, 1200, 1201, 3000, 9000, 26_000]

      stored =
        for n <- 1..27, into: %{} do
          content = "walnut " <> filler(Enum.at(lengths, rem(n, 6)) - 7)
          {id("health", content), content}
        end

      hits = Logbook.search("health", "walnut", 100)
      ranked = hit_ids(hits)
      assert length(ranked) == 27

      result = Logbook.search_bounded("health", "walnut", 100)
      returned = hit_ids(result["results"])
      left_out = Map.get(result, "not_returned", [])

      # Every hit is either returned or named, each list in rank order.
      assert Enum.sort(returned ++ left_out) == Enum.sort(ranked)
      assert returned == Enum.filter(ranked, &(&1 in returned))
      assert left_out == Enum.filter(ranked, &(&1 in left_out))

      # None of the first twenty is left out.
      assert Enum.take(ranked, 20) -- returned == []

      for hit <- result["results"] do
        content = stored[hit["id"]]

        if cut?(hit) do
          assert String.length(content) > 1200
          assert hit["content_chars"] == String.length(content)
          assert hit["content"] == String.slice(content, hit["content_from_char"], 1200)
        else
          assert hit["content"] == content
        end
      end

      # A hit that was left out is one whose excerpt no longer fit.
      assert left_out != []
      {chars, bytes} = returned_text(result)
      assert chars <= 24_000
      assert bytes <= 96_000

      for id <- left_out do
        assert min(String.length(stored[id]), 1200) > 24_000 - chars
      end
    end

    test "past the twentieth hit, what does not fit is listed under not_returned" do
      for _ <- 1..30, do: id("health", "walnut " <> filler(4993))

      ranked = hit_ids(Logbook.search("health", "walnut", 100))
      assert length(ranked) == 30

      result = Logbook.search_bounded("health", "walnut", 100)
      assert Map.keys(result) |> Enum.sort() == ~w(not_returned results)
      assert hit_ids(result["results"]) == Enum.take(ranked, 20)
      assert result["not_returned"] == Enum.drop(ranked, 20)
      assert Enum.all?(result["results"], &cut?/1)
      assert returned_text(result) == {24_000, 24_000}

      result = Logbook.search_bounded("health", "walnut", 25)
      assert hit_ids(result["results"]) == Enum.take(ranked, 20)
      assert result["not_returned"] == ranked |> Enum.drop(20) |> Enum.take(5)

      # The default limit never leaves a hit out.
      result = Logbook.search_bounded("health", "walnut")
      assert Map.keys(result) == ["results"]
      assert hit_ids(result["results"]) == Enum.take(ranked, 20)

      # The ids that were left out are read with get_entries/3.
      assert {:ok, %{"entries" => [%{"content" => content}]}} =
               Logbook.get_entries("health", [List.last(ranked)])

      assert String.length(content) == 5000
    end

    test "past the twentieth hit, a hit gets what is left of the budget" do
      for n <- 1..21, do: id("health", "walnut walnut note #{n}")
      medium = id("health", "walnut " <> filler(4993))
      long = id("health", filler(15_000) <> " walnut " <> filler(15_000))

      ranked = hit_ids(Logbook.search("health", "walnut", 100))
      assert length(ranked) == 23
      assert Enum.find_index(ranked, &(&1 == medium)) >= 20
      assert Enum.find_index(ranked, &(&1 == long)) >= 20

      result = Logbook.search_bounded("health", "walnut", 100)

      refute Map.has_key?(result, "not_returned")
      assert hit_ids(result["results"]) == ranked

      assert [%{"id" => ^long, "content_chars" => 30_008, "content_from_char" => 14_701}] =
               Enum.filter(result["results"], &cut?/1)

      whole = Enum.find(result["results"], &(&1["id"] == medium))
      assert String.length(whole["content"]) == 5000
    end

    test "a short hit behind one that was left out is still returned" do
      # Twenty hits rank first: nineteen excerpts and 700 characters leave 500.
      for _ <- 1..19, do: id("health", ranked_text(5, 5000))
      id("health", ranked_text(5, 700))

      long = id("health", ranked_text(3, 5000))
      short = id("health", ranked_text(2, 300))
      last = id("health", ranked_text(1, 400))

      ranked = hit_ids(Logbook.search("health", "walnut", 100))
      assert Enum.drop(ranked, 20) == [long, short, last]

      result = Logbook.search_bounded("health", "walnut", 100)

      # The long hit needs 1,200 characters for an excerpt and is left out.
      # The next one fits whole. The last one is short, so it is never cut:
      # with 200 characters left it is left out as well.
      assert hit_ids(result["results"]) == Enum.take(ranked, 20) ++ [short]
      assert result["not_returned"] == [long, last]
      assert Enum.count(result["results"], &cut?/1) == 19
      refute cut?(List.last(result["results"]))
      assert returned_text(result) == {23_800, 23_800}
    end

    test "the twenty-first hit gets only what is left, however short it is" do
      # Twenty hits rank first: nineteen excerpts and 700 characters leave 500.
      for _ <- 1..19, do: id("health", ranked_text(5, 5000))
      id("health", ranked_text(5, 700))
      late = id("health", ranked_text(3, 700))

      ranked = hit_ids(Logbook.search("health", "walnut", 100))
      assert List.last(ranked) == late

      result = Logbook.search_bounded("health", "walnut", 100)

      # 700 characters do not fit into 500, and a hit this short is never cut.
      assert hit_ids(result["results"]) == Enum.take(ranked, 20)
      assert result["not_returned"] == [late]
      assert returned_text(result) == {23_500, 23_500}
    end

    test "without a term in the text as written, the excerpt starts at 0" do
      # The index stems words, so "running" finds "runs".
      content = filler(15_000) <> " the dog runs daily " <> filler(15_000)
      stemmed = id("health", content)

      assert %{"results" => [%{"id" => ^stemmed} = hit]} =
               Logbook.search_bounded("health", "running")

      assert hit["content_truncated"] == true
      assert hit["content_from_char"] == 0
      assert hit["content_chars"] == String.length(content)
      assert hit["content"] == String.slice(content, 0, 1200)

      # The index also ignores diacritics, so "grunkohl" finds the umlaut.
      content = filler(15_000) <> " Gr\u00FCnkohl im Beet " <> filler(15_000)
      folded = id("health", content)

      assert %{"results" => [%{"id" => ^folded, "content_from_char" => 0}]} =
               Logbook.search_bounded("health", "grunkohl")

      # A term inside another word is not a place the search matched.
      content = filler(5000) <> " blackwalnut " <> filler(9000) <> " walnut " <> filler(15_000)
      inner = id("health", content)

      assert %{"results" => [%{"id" => ^inner} = hit]} =
               Logbook.search_bounded("health", "walnut")

      assert hit["content_from_char"] == 14_014 - 300
      assert String.slice(hit["content"], 300, 7) == "walnut "

      # A term too long for an expression finds nothing and does not raise.
      word = String.duplicate("a", 70_000)
      wordy = id("health", filler(2000) <> " " <> word)

      assert %{"results" => [%{"id" => ^wordy} = hit]} = Logbook.search_bounded("health", word)
      assert hit["content_truncated"] == true
      assert hit["content_from_char"] == 0
      assert hit["content_chars"] == 72_001
    end

    test "query terms are matched literally, by word start, in multi-byte text" do
      # Umlauts, a sharp s and a four-byte symbol before the match.
      prefix = String.duplicate("Gr\u00FC\u00DFe vom Gem\u00FCsebeet \u{1F331} ", 600)
      prefix_chars = String.length(prefix)
      assert prefix_chars == 13_800
      assert byte_size(prefix) > prefix_chars + 3000

      content = prefix <> "GR\u00DCNKOHL (walnut) steht im Beet. " <> filler(15_000)
      entry = id("health", content)

      # Brackets, a dot, a star and tokens of metacharacters only.
      for query <- ["gr\u00FCn* (wal.nut) [+ $^ \\", "(walnut|.*) gr\u00FCnkohl", "GR\u00DCN"] do
        assert %{"results" => [%{"id" => ^entry} = hit]} = Logbook.search_bounded("health", query)

        assert hit["content_truncated"] == true
        assert hit["content_chars"] == String.length(content)
        assert hit["content_from_char"] == prefix_chars - 300
        assert hit["content"] == String.slice(content, prefix_chars - 300, 1200)
        assert String.slice(hit["content"], 300, 17) == "GR\u00DCNKOHL (walnut)"
      end

      # The first place counts, whichever term it belongs to.
      assert %{"results" => [%{"content_from_char" => from}]} =
               Logbook.search_bounded("health", "walnut beet")

      assert from == prefix_chars - 300 + 10

      # A combining mark belongs to its word: "se" does not start one in
      # "Gemu" + diaeresis + "se".
      content = filler(15_000) <> " Gemu\u0308se und Sellerie " <> filler(15_000)
      marked = id("health", content)

      assert %{"results" => [%{"id" => ^marked} = hit]} = Logbook.search_bounded("health", "se")
      assert hit["content_from_char"] == 15_012 - 300
      assert String.slice(hit["content"], 300, 8) == "Sellerie"

      # An underscore in a term stands for the separators between two words.
      content = filler(15_000) <> " bed-four was dug over. " <> filler(15_000)
      dug = id("health", content)

      assert %{"results" => [%{"id" => ^dug} = hit]} =
               Logbook.search_bounded("health", "bed_four")

      assert hit["content_from_char"] == 15_001 - 300
      assert String.slice(hit["content"], 300, 8) == "bed-four"
    end

    test "a term of underscores only is ignored, by the search and by the excerpt" do
      entry = id("orchard", filler(15_000) <> " walnut " <> filler(15_000))

      for query <- ["walnut _", "__ walnut", "_ walnut ___"] do
        assert %{"results" => [%{"id" => ^entry} = hit]} =
                 Logbook.search_bounded("orchard", query)

        assert hit["content_from_char"] == 15_001 - 300
        assert String.slice(hit["content"], 300, 6) == "walnut"
      end

      assert Logbook.search_bounded("orchard", "_ __") == %{"results" => []}
    end

    test "only the first sixteen terms of a query are used" do
      sixteen = Enum.map_join(1..16, " ", fn _ -> "walnut" end)

      # The seventeenth term comes first in the text and does not place the excerpt.
      content = filler(5000) <> " pecan " <> filler(10_000) <> " walnut " <> filler(15_000)
      both = id("orchard", content)
      # Nor does the search require it.
      plain = id("orchard", "walnut harvest of the lower orchard")

      assert %{"results" => results} = Logbook.search_bounded("orchard", sixteen <> " pecan")
      assert Enum.sort(hit_ids(results)) == [both, plain]

      hit = Enum.find(results, &(&1["id"] == both))
      assert hit["content_from_char"] == 15_008 - 300
      assert String.slice(hit["content"], 300, 6) == "walnut"

      # As the sixteenth term it is required, and it places the excerpt.
      fifteen = Enum.map_join(1..15, " ", fn _ -> "walnut" end)

      assert %{"results" => [%{"id" => ^both, "content_from_char" => from}]} =
               Logbook.search_bounded("orchard", fifteen <> " pecan")

      assert from == 5001 - 300
    end

    test "an excerpt is placed by the first eight parts of an underscore term" do
      # The index ignores the accent and finds all ten words. As written, the
      # tenth word differs from the term, and the first eight are enough.
      content = filler(15_000) <> " a a a a a a a a a b\u00F3 " <> filler(15_000)
      entry = id("orchard", content)

      assert %{"results" => [%{"id" => ^entry} = hit]} =
               Logbook.search_bounded("orchard", "a_a_a_a_a_a_a_a_a_bo")

      assert hit["content_from_char"] == 15_001 - 300
      assert String.slice(hit["content"], 300, 15) == "a a a a a a a a"

      # A part that differs among the first eight still finds nothing.
      content = filler(15_000) <> " c c c c c c c d\u00F3 c c " <> filler(15_000)
      other = id("orchard", content)

      assert %{"results" => [%{"id" => ^other, "content_from_char" => 0}]} =
               Logbook.search_bounded("orchard", "c_c_c_c_c_c_c_do_c_c")
    end

    test "a term of thousands of parts still places an excerpt" do
      # Only the first eight parts go into the expression, so a term of
      # thousands of parts cannot make it slow on repetitive text. The search
      # matches through the ignored diacritic; the expression does not.
      term = String.duplicate("a_", 2000) <> "bo"
      content = String.duplicate("a ", 16_000) <> "b\u00F3 " <> filler(5000)
      entry = id("orchard", content)

      assert %{"results" => [%{"id" => ^entry} = hit]} = Logbook.search_bounded("orchard", term)
      assert hit["content_truncated"] == true
      assert hit["content_chars"] == String.length(content)
      assert hit["content_from_char"] == 0
      assert String.length(hit["content"]) == 1200
    end

    test "AND, OR and NOT in a query are words, not operators" do
      both = id("orchard", "the walnut and the pear tree stand by the pond")
      either = id("orchard", "walnut or pecan, the notes do not say which")
      id("orchard", "pecan harvest of the lower field")

      for search <- [
            &hit_ids(Logbook.search("orchard", &1)),
            &hit_ids(Logbook.search_bounded("orchard", &1)["results"]),
            &hit_ids(Logbook.search_all(&1))
          ] do
        assert search.("walnut AND tree") == [both]
        assert search.("AND") == [both]
        assert search.("walnut OR") == [either]
        assert search.("OR") == [either]
        assert search.("NOT") == [either]
        assert search.("walnut NOT pecan") == [either]
        assert Enum.sort(search.("walnut NEAR")) == []
        assert Enum.sort(search.("walnut")) == [both, either]
      end
    end

    test "many-byte text keeps the result within 96,000 bytes" do
      # 1,907 characters and 47,507 bytes each: two fit the byte bound whole.
      heavy = "walnut " <> String.duplicate(@joined, 1900)
      for _ <- 1..2, do: id("health", heavy)

      result = Logbook.search_bounded("health", "walnut")
      refute Enum.any?(result["results"], &cut?/1)
      assert returned_text(result) == {3814, 95_014}

      # A third one does not: the bytes count, not the 5,721 characters.
      for _ <- 1..3, do: id("coaching", heavy)

      result = Logbook.search_bounded("coaching", "walnut")
      assert Enum.map(result["results"], &cut?/1) == [false, true, true]
      {_chars, bytes} = returned_text(result)
      assert bytes == 47_507 + 2 * 4782

      # 4,800 bytes hold the 7 leading characters and 191 joined ones.
      for hit <- Enum.drop(result["results"], 1) do
        assert String.length(hit["content"]) == 198
        assert byte_size(hit["content"]) == 4782
        assert hit["content_chars"] == 1907
        assert hit["content_from_char"] == 0
      end

      # Twenty-two of them: twenty excerpts, and the rest is left out.
      for _ <- 1..22, do: id("garden", heavy)

      result = Logbook.search_bounded("garden", "walnut", 100)
      assert length(result["results"]) == 20
      assert length(result["not_returned"]) == 2
      assert Enum.all?(result["results"], &cut?/1)
      assert returned_text(result) == {20 * 198, 20 * 4782}
      assert byte_size(Jason.encode!(result)) < 100_000

      # 407 characters, but 10,007 bytes: cut by its bytes when room is short.
      for _ <- 1..20, do: id("kitchen", "walnut " <> String.duplicate(@joined, 400))

      result = Logbook.search_bounded("kitchen", "walnut")
      assert length(result["results"]) == 20

      for hit <- result["results"] do
        assert hit["content_truncated"] == true
        assert hit["content_chars"] == 407
        assert byte_size(hit["content"]) == 4782
      end

      {_chars, bytes} = returned_text(result)
      assert bytes <= 96_000
    end

    test "limit defaults to 20 and is capped at 100" do
      for n <- 1..105, do: id("health", "walnut count #{n}")

      count = fn limit -> length(Logbook.search_bounded("health", "walnut", limit)["results"]) end

      assert length(Logbook.search_bounded("health", "walnut")["results"]) == 20
      assert count.(3) == 3
      assert count.(100) == 100
      assert count.(101) == 100
      assert count.(5000) == 100

      for limit <- [0, -3, "7", 2.5, nil] do
        assert count.(limit) == 20
      end

      assert Logbook.search_max_limit() == 100
      # search/3 itself has no cap.
      assert length(Logbook.search("health", "walnut", 5000)) == 105
    end

    test "excerpts keep the link flags, and search/3 and search_all/2 keep full text" do
      earlier = id("health", filler(15_000) <> " walnut count is twelve " <> filler(15_000))
      question = id("health", "open question: prune the walnut in spring? " <> filler(30_000))
      later = id("health", "walnut count is fourteen, and no pruning. " <> filler(30_000))

      assert {:ok, _} =
               Logbook.link("health", later, earlier, "corrects", quote: "count is twelve")

      assert {:ok, _} = Logbook.link("health", later, question, "resolves")

      hits = Logbook.search("health", "walnut")
      result = Logbook.search_bounded("health", "walnut")

      assert hit_ids(result["results"]) == hit_ids(hits)
      assert Enum.all?(result["results"], &cut?/1)

      for {hit, full} <- Enum.zip(result["results"], hits) do
        assert Map.drop(hit, ["content" | @excerpt_keys]) == Map.delete(full, "content")
      end

      find = fn id -> Enum.find(result["results"], &(&1["id"] == id)) end

      assert %{
               "corrected" => "partial",
               "corrected_by" => [%{"id" => ^later, "quote" => "count is twelve"}]
             } = find.(earlier)

      assert %{"resolved_by" => [%{"id" => ^later}]} = find.(question)
      assert %{"corrects" => [^earlier], "resolves" => [^question]} = find.(later)

      # A fully corrected entry still ranks last.
      replaced = id("health", "the orchard plan was replaced entirely")
      assert {:ok, _} = Logbook.link("health", replaced, earlier, "corrects")
      result = Logbook.search_bounded("health", "walnut")
      assert %{"id" => ^earlier, "corrected" => "full"} = List.last(result["results"])
      assert hit_ids(result["results"]) == hit_ids(Logbook.search("health", "walnut"))

      # The unbounded searches still return every entry whole.
      for hits <- [Logbook.search("health", "walnut"), Logbook.search_all("walnut")] do
        assert length(hits) == 3
        assert Enum.all?(hits, &(String.length(&1["content"]) > 30_000))
        refute Enum.any?(hits, &Map.has_key?(&1, "content_truncated"))
      end
    end

    test "the guarantee and the budget are stated by the same numbers" do
      assert Logbook.excerpt_chars() == 1200
      assert Logbook.excerpt_lead() == 300
      assert Logbook.search_assured_hits() == 20

      assert Logbook.search_assured_hits() * Logbook.excerpt_chars() <=
               Logbook.get_content_budget()
    end
  end

  describe "helpers shared with upkeep" do
    test "text_size/1 is the length in characters or a quarter of the bytes" do
      assert Logbook.text_size("") == {0, 0}
      assert Logbook.text_size("beet") == {4, 4}
      # Two, three and four bytes per character still count as characters.
      assert Logbook.text_size("Gr\u00FC\u00DFe") == {5, 5}
      assert Logbook.text_size("e\u0301") == {1, 1}
      assert Logbook.text_size("\u{1F331}") == {1, 1}
      # Five bytes in one character round up to two.
      assert Logbook.text_size("e\u0301\u0301") == {1, 2}
      assert Logbook.text_size(String.duplicate("\u{1F468}\u200D\u{1F469}", 8)) == {8, 22}
    end

    test "text_part/3 cuts at a character boundary within both bounds" do
      assert Logbook.text_part("garden notes", 0, 6) == {"garden", 6, 0}
      assert Logbook.text_part("garden notes", 7, 20) == {"notes", 5, 0}
      assert Logbook.text_part("garden notes", 12, 5) == {"", 0, 0}
      assert Logbook.text_part("garden notes", 99, 5) == {"", 0, 0}

      # Each character has five bytes: four characters may hold sixteen.
      heavy = String.duplicate("e\u0301\u0301", 4)
      assert Logbook.text_part(heavy, 0, 4) == {String.duplicate("e\u0301\u0301", 3), 3, 0}
      assert Logbook.text_part(heavy, 3, 4) == {"e\u0301\u0301", 1, 0}

      # A light character after the heavy ones is not pulled forward.
      assert Logbook.text_part("ab" <> heavy <> "c", 0, 2) == {"ab", 2, 0}

      # One character over the bound of eight bytes: its leading code points.
      giant = "e" <> String.duplicate("\u0301", 10)
      assert Logbook.text_part(giant <> "x", 0, 2) == {"e\u0301\u0301\u0301", 1, 14}
      assert Logbook.text_part("x" <> giant, 0, 2) == {"x", 1, 0}
      assert Logbook.text_part("x" <> giant, 1, 2) == {"e\u0301\u0301\u0301", 1, 14}
    end

    test "cut_content/4 adds the continuation keys only while text follows" do
      entry = %{"id" => 1, "content" => "garden notes"}

      assert Logbook.cut_content(entry, 12, 0, 6) == %{
               "id" => 1,
               "content" => "garden",
               "content_truncated" => true,
               "content_chars" => 12,
               "next_from_char" => 6
             }

      assert Logbook.cut_content(entry, 12, 6, 6) == %{"id" => 1, "content" => " notes"}
      assert Logbook.cut_content(entry, 12, 12, 6) == %{"id" => 1, "content" => ""}
    end

    test "excerpt/2 leaves a short entry whole and cuts a window around the match" do
      short = %{"id" => 1, "content" => "garden notes"}
      never = fn _content -> flunk("a short entry is not searched") end
      assert Logbook.excerpt({short, Logbook.text_size("garden notes")}, never) == short

      content = filler(2000) <> " walnut " <> filler(2000)
      measured = {%{"id" => 2, "content" => content}, Logbook.text_size(content)}

      assert Logbook.excerpt(measured, fn _content -> 2001 end) == %{
               "id" => 2,
               "content" => String.slice(content, 1701, 1200),
               "content_truncated" => true,
               "content_chars" => 4008,
               "content_from_char" => 1701
             }

      # Without a match the window is the beginning of the entry.
      assert %{"content_from_char" => 0} = Logbook.excerpt(measured, fn _content -> nil end)
      # A match near the end: the window is moved back inside the entry.
      assert %{"content_from_char" => 2808} = Logbook.excerpt(measured, fn _content -> 4000 end)
    end

    test "correction_match_char/1 reports a character offset, not a byte offset" do
      assert Logbook.correction_match_char("correction: bed four") == 0
      assert Logbook.correction_match_char("the plan was corrected") == 13
      assert Logbook.correction_match_char("walked to the lake and back") == nil

      # Two-byte umlauts and a four-byte symbol before the match.
      text = "Gr\u00FC\u00DFe \u{1F331} korrigiert"
      assert {byte_start, _} = :binary.match(text, "korrigiert")
      assert byte_start == 13
      assert Logbook.correction_match_char(text) == 8
      assert String.slice(text, 8, 10) == "korrigiert"

      # Characters are String.length units: a combining mark and a joined
      # symbol sequence each count once, as String.slice counts them.
      joined = "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}"
      text = "Gemu\u0308se " <> joined <> " corrected"
      assert Logbook.correction_match_char(text) == 9
      assert String.slice(text, 9, 9) == "corrected"

      # The first match counts.
      assert Logbook.correction_match_char("\u00E4 revised, then corrected") == 2
    end

    test "first_match_char/2 works for any expression" do
      assert Logbook.first_match_char(~r/beet/iu, "S\u00FCdbeet und Nordbeet") == 3
      assert Logbook.first_match_char(~r/beet/iu, "kein Treffer") == nil
    end

    test "take_within_budget/3 takes a leading run and always the first item" do
      size = & &1

      assert Logbook.take_within_budget([], 10, size) == []
      assert Logbook.take_within_budget([4, 3, 3, 1], 10, size) == [4, 3, 3]
      assert Logbook.take_within_budget([4, 3, 4, 1], 10, size) == [4, 3]
      # It stops at the first item that does not fit and never skips one.
      assert Logbook.take_within_budget([4, 30, 1], 10, size) == [4]
      assert Logbook.take_within_budget([30, 1], 10, size) == [30]
      assert Logbook.take_within_budget([0, 0, 11], 10, size) == [0, 0]

      # Lazy: an item past the budget is not measured.
      measured =
        [6, 6, :never]
        |> Stream.map(fn
          :never -> flunk("measured an item past the budget")
          item -> item
        end)
        |> Logbook.take_within_budget(10, size)

      assert measured == [6]
    end
  end

  describe "correction nudge" do
    test "fires for German and English correction wording and names older same-agent entries" do
      dose = id("health", "Exampliumglycinat Dosierung abends 400 mg festgelegt")
      id("coaching", "Exampliumglycinat Dosierung fuer Klienten besprochen")
      id("health", "Spaziergang im Regen")

      german =
        Logbook.write("health", "Korrektur: Exampliumglycinat Dosierung ist 200 mg, nicht 400 mg")

      assert %{"hint" => hint, "candidates" => [%{"id" => ^dose} = candidate]} =
               german["possible_correction"]

      assert hint =~ "logbook_link"
      # The hint asks for the affected wording first; a link without a quote
      # marks the whole earlier entry and cannot be narrowed afterwards.
      assert hint =~ "quote = the exact earlier wording that is affected"
      assert hint =~ "omit quote only when the whole earlier entry is superseded"
      assert hint =~ "do not link a candidate you have not checked"
      assert Map.keys(candidate) |> Enum.sort() == ~w(id log_date snippet)
      assert candidate["snippet"] =~ "Exampliumglycinat"

      without_text =
        Logbook.write("health", "Korrektur: Exampliumglycinat Dosierung ist 300 mg",
          nudge_snippets: false
        )

      assert %{"hint" => ^hint, "candidates" => [bare | _]} = without_text["possible_correction"]
      assert Map.keys(bare) |> Enum.sort() == ~w(id log_date)

      english =
        Logbook.write("health", "This supersedes the Exampliumglycinat schedule from before")

      assert %{"candidates" => candidates} = english["possible_correction"]
      assert dose in Enum.map(candidates, & &1["id"])
      refute english["id"] in Enum.map(candidates, & &1["id"])
    end

    test "covers the lexicon in both languages" do
      id("health", "Ruhepuls Messung zeigte dauerhaft erhöhte Werte")

      for wording <- [
            "korrigiert",
            "Korrektur",
            "präzisiert",
            "praezisiert",
            "klargestellt",
            "stellt klar",
            "richtiggestellt",
            "zurückgenommen",
            "nimmt die Aussage zurück",
            "widerrufen",
            "revidiert",
            "stimmt nicht",
            "doch nicht",
            "gilt nicht mehr",
            "hinfällig",
            "überholt",
            "streicht",
            "gestrichen",
            "corrects",
            "corrected",
            "correction",
            "clarifies",
            "withdraws",
            "withdrawn",
            "retracts",
            "supersedes",
            "no longer",
            "revises",
            "takes back",
            "was wrong"
          ] do
        result = Logbook.write("health", "Ruhepuls Messung: #{wording}")
        assert Map.has_key?(result, "possible_correction"), "expected a nudge for #{wording}"
      end
    end

    test "stays silent for neutral wording, when corrects is given, and without candidates" do
      earlier = id("health", "Placebin Einnahme morgens geplant")

      neutral = Logbook.write("health", "Placebin Einnahme heute morgens erledigt, alles korrekt")
      refute Map.has_key?(neutral, "possible_correction")

      linked =
        Logbook.write("health", "Korrektur: Placebin Einnahme abends",
          corrects: [%{entry_id: earlier}]
        )

      refute Map.has_key?(linked, "possible_correction")

      rejected =
        Logbook.write("health", "Korrektur: Placebin Einnahme mittags",
          corrects: [%{entry_id: 999_999}]
        )

      refute Map.has_key?(rejected, "possible_correction")
      assert reasons(rejected) == ["target_not_found"]

      assert Logbook.write("solo", "Korrektur: Wasserhaushalt Messung")["possible_correction"] ==
               nil

      # Only resolves given: the nudge may still point at a correction target.
      resolving = Logbook.write("health", "Korrektur: Placebin Einnahme", resolves: [earlier])
      assert %{"candidates" => [_ | _]} = resolving["possible_correction"]
    end

    test "returns at most three candidates with snippets of at most 160 characters" do
      filler = String.duplicate("weitere Einzelheiten zur Auswertung ", 20)
      for n <- 1..5, do: id("health", "Blutdruckmessung Protokoll #{n} #{filler}")

      result = Logbook.write("health", "Korrektur der Blutdruckmessung im Protokoll")

      assert %{"candidates" => candidates} = result["possible_correction"]
      assert length(candidates) == 3
      assert Enum.all?(candidates, &(String.length(&1["snippet"]) <= 160))
      assert Enum.all?(candidates, &(&1["id"] < result["id"]))
    end

    test "never raises on odd input" do
      id("health", "Blutzucker Messwert nüchtern notiert")

      for odd <- [
            ~s(korrigiert " OR NEAR\( * ^ : -- \) AND NOT "Blutzucker),
            "corrected",
            "korrigiert !!! ??? ...",
            "korrigiert " <> String.duplicate("Blutzucker ", 5_000),
            "korrigiert AND OR NOT NEAR blutzucker*",
            "korrigiert " <> <<0xFF, 0xFE>> <> " Blutzucker",
            "korrigiert \u0000 Blutzucker",
            ""
          ] do
        assert %{"id" => id} = Logbook.write("health", odd)
        assert is_integer(id)
      end
    end
  end
end
