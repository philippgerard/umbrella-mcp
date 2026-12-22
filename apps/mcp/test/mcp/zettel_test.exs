defmodule Mcp.ZettelTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Zettel, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "bridge: post, inbox (to + '*', excludes self), keep, discard, search" do
    %{"id" => direct} = Mcp.Zettel.post_note("health", "coaching", "direct hello")
    %{"id" => bcast} = Mcp.Zettel.post_note("health", "*", "broadcast note")
    Mcp.Zettel.post_note("coaching", "coaching", "self note ignored")

    inbox = Mcp.Zettel.get_inbox("coaching")
    contents = Enum.map(inbox["new"], & &1["content"]) |> Enum.sort()
    assert contents == ["broadcast note", "direct hello"]
    assert inbox["kept"] == []

    # keep the direct note -> moves to kept; discard the broadcast -> hidden
    Mcp.Zettel.keep_note(direct, "coaching")
    Mcp.Zettel.discard_note(bcast, "coaching")

    inbox2 = Mcp.Zettel.get_inbox("coaching")
    assert Enum.map(inbox2["kept"], & &1["content"]) == ["direct hello"]
    assert inbox2["new"] == []

    # search includes discarded; agent filter
    assert [_, _] = Mcp.Zettel.search_notes("note")
    assert [%{"content" => "broadcast note"}] = Mcp.Zettel.search_notes("broadcast", "health")
    assert Mcp.Zettel.search_notes("broadcast", "coaching") == []

    assert {:error, :not_found} = Mcp.Zettel.keep_note(99_999, "x")
  end

  test "search treats LIKE metacharacters literally and rejects blank queries" do
    Mcp.Zettel.post_note("a", "*", "discount is 50% off today")
    Mcp.Zettel.post_note("a", "*", "plain note with no percent")
    Mcp.Zettel.doc_set("deal", "the 50% coupon doc", "a", "init")

    # "50%" must match literally (the % is escaped), not as a wildcard that also
    # matches the "no percent" note.
    notes = Mcp.Zettel.search_notes("50%")
    assert Enum.map(notes, & &1["content"]) == ["discount is 50% off today"]
    assert [%{"key" => "deal"}] = Mcp.Zettel.search_docs("50%")

    # a bare "%" is escaped → matches only notes that LITERALLY contain "%",
    # not every note (which is what an unescaped wildcard would do)
    assert Enum.map(Mcp.Zettel.search_notes("%"), & &1["content"]) == [
             "discount is 50% off today"
           ]

    # blank / non-binary queries never dump the whole corpus
    assert Mcp.Zettel.search_notes("") == []
    assert Mcp.Zettel.search_notes("   ") == []
    assert Mcp.Zettel.search_docs("") == []
  end

  test "documents: versioning, get latest/specific, history, list" do
    assert {:ok, %{"version" => 1}} = Mcp.Zettel.doc_set("plan", "v1 body", "health", "init")
    assert {:ok, %{"version" => 2}} = Mcp.Zettel.doc_set("plan", "v2 body", "coaching", "revise")
    assert {:ok, %{"version" => 1}} = Mcp.Zettel.doc_set("diet", "only", "health", "init")

    assert %{"version" => 2, "content" => "v2 body"} = Mcp.Zettel.doc_get("plan")
    assert %{"version" => 1, "content" => "v1 body"} = Mcp.Zettel.doc_get("plan", 1)
    assert Mcp.Zettel.doc_get("missing") == nil

    hist = Mcp.Zettel.doc_history("plan")
    assert Enum.map(hist, & &1["version"]) == [2, 1]

    list = Mcp.Zettel.doc_list()
    assert Enum.map(list, &{&1["key"], &1["current_version"]}) == [{"diet", 1}, {"plan", 2}]
  end

  # ── guarded document writes ─────────────────────────────────────────────────

  @state_key "memory/health/current"

  defp set(key, content, opts \\ []),
    do: Mcp.Zettel.doc_set(key, content, "health", "test", opts)

  defp versions(key), do: key |> Mcp.Zettel.doc_history(100) |> Enum.map(& &1["version"])

  # A state document body of exactly `chars` characters.
  defp body(chars, fill \\ "a"), do: String.duplicate(fill, chars)

  describe "state document keys" do
    test "state_doc_key/1 builds the key and state_doc_agent/1 parses only canonical keys" do
      assert Mcp.Zettel.state_doc_key("health") == "memory/health/current"
      assert Mcp.Zettel.state_doc_agent("memory/health/current") == {:ok, "health"}
      assert Mcp.Zettel.state_doc_agent("memory/trip-2_plan/current") == {:ok, "trip-2_plan"}
      assert Mcp.Zettel.state_doc?("memory/health/current")

      for key <- [
            "memory/Health/current",
            "memory//current",
            "memory/health project/current",
            "memory/health/current/",
            "memory/health/current ",
            "memory/health/notes",
            "memory/health",
            "Memory/health/current",
            "notes/memory/health/current",
            "plan",
            nil,
            42
          ] do
        assert Mcp.Zettel.state_doc_agent(key) == :error, inspect(key)
        refute Mcp.Zettel.state_doc?(key)
      end

      assert Mcp.Zettel.state_doc_max_chars() == 6000
    end

    # Spellings that read like a state key but are not exactly one: a
    # non-canonical agent, wrong case, stray whitespace, extra slashes.
    @near_miss_keys [
      "memory/Health/current",
      "memory//current",
      "memory/health project/current",
      "memory/he.alth/current",
      "memory/2026/current",
      "memory/health /current",
      "memory/health/current ",
      " memory/health/current",
      "memory/health/current\n",
      "memory/health/current/",
      "/memory/health/current",
      "Memory/health/current",
      "memory/health/Current",
      "MEMORY/HEALTH/CURRENT"
    ]

    test "a near miss of the state key is not created as an unguarded document" do
      for key <- @near_miss_keys, opts <- [[], [expected_version: 0]] do
        assert {:error, rejection} = set(key, "body", opts)
        assert rejection == %{"reason" => "invalid_state_key"}, inspect(key)

        hint = Mcp.Zettel.doc_rejection_hint(rejection)
        assert hint =~ "memory/<agent>/current"
        assert hint =~ "Nothing was written"
        assert Mcp.Zettel.doc_get(key) == nil
      end

      assert Mcp.Zettel.doc_list() == []

      # Keys outside that shape stay ordinary documents.
      for key <- ["memory/health/notes", "memory/health", "notes/memory/health/current"] do
        assert {:ok, %{"version" => 1}} = set(key, "body")
      end
    end

    test "an ordinary document that already exists under a near-miss key stays writable" do
      for key <- @near_miss_keys do
        # Stands in for a document stored before state documents existed.
        Repo.query!(
          "INSERT INTO documents (key, version, content, changed_by, change_note) VALUES (?, 1, ?, ?, ?)",
          [key, body(500), "health", "earlier"]
        )

        # It keeps the ordinary rules: no version needed, no shrink guard, no
        # cap, blank content allowed, identical content is a no-op.
        assert {:ok, %{"version" => 2}} = set(key, "short"), inspect(key)
        assert {:ok, %{"version" => 2, "unchanged" => true}} = set(key, "short")
        assert {:ok, %{"version" => 3}} = set(key, body(6001))
        assert {:ok, %{"version" => 4}} = set(key, "", expected_version: 3)

        assert {:error, %{"reason" => "version_conflict", "current_version" => 4}} =
                 set(key, "late", expected_version: 3)

        refute Mcp.Zettel.state_doc?(key)
      end

      # None of it touched the real state document.
      assert Mcp.Zettel.doc_get(@state_key) == nil
    end
  end

  describe "doc_set/5 for every key" do
    test "identical content is a no-op that returns the stored version" do
      for key <- ["plan", @state_key] do
        assert {:ok, %{"version" => 1, "created_at" => at} = first} = set(key, "same body")
        refute Map.has_key?(first, "unchanged")

        assert {:ok, repeat} = set(key, "same body")
        assert repeat == %{"key" => key, "version" => 1, "created_at" => at, "unchanged" => true}

        # The check is byte for byte: a trailing newline is a change.
        assert {:ok, %{"version" => 2} = changed} =
                 set(key, "same body\n", expected_version: 1)

        refute Map.has_key?(changed, "unchanged")
        assert versions(key) == [2, 1]
      end
    end

    test "a repeat of a write that already succeeded stays a no-op despite its old version" do
      assert {:ok, %{"version" => 1}} = set(@state_key, "first")
      assert {:ok, %{"version" => 2}} = set(@state_key, "second", expected_version: 1)

      assert {:ok, %{"version" => 2, "unchanged" => true}} =
               set(@state_key, "second", expected_version: 1)

      assert {:ok, %{"version" => 2, "unchanged" => true}} = set(@state_key, "second")
      assert versions(@state_key) == [2, 1]
    end

    test "the identical-content check runs before every version check" do
      for key <- ["plan", @state_key] do
        assert {:ok, %{"version" => 1}} = set(key, "same")

        # 0 claims the key is new and 7 names a version that never existed;
        # neither is reported while the content already is the latest version.
        for expected <- [0, 7] do
          assert {:ok, %{"version" => 1, "unchanged" => true}} =
                   set(key, "same", expected_version: expected)
        end

        # The same versions are conflicts as soon as the content differs.
        for expected <- [0, 7] do
          assert {:error, %{"reason" => "version_conflict", "current_version" => 1}} =
                   set(key, "different", expected_version: expected)
        end

        assert versions(key) == [1]
      end
    end

    test "expected_version must equal the latest version, and 0 means the key is new" do
      for key <- ["plan", @state_key] do
        assert {:error, conflict} = set(key, "v1", expected_version: 3)

        assert conflict == %{
                 "reason" => "version_conflict",
                 "current_version" => 0,
                 "expected_version" => 3
               }

        assert Mcp.Zettel.doc_rejection_hint(conflict) =~ "Current version: 0"
        assert Mcp.Zettel.doc_get(key) == nil

        assert {:ok, %{"version" => 1}} = set(key, "v1", expected_version: 0)

        assert {:error, %{"reason" => "version_conflict", "current_version" => 1}} =
                 set(key, "v2", expected_version: 0)

        assert {:ok, %{"version" => 2}} = set(key, "v2", expected_version: 1)

        assert {:error, stale} = set(key, "v3", expected_version: 1)

        assert stale == %{
                 "reason" => "version_conflict",
                 "current_version" => 2,
                 "expected_version" => 1
               }

        hint = Mcp.Zettel.doc_rejection_hint(stale)
        assert hint =~ "Current version: 2."
        assert hint =~ "zettel_doc_get"
        assert hint =~ "Nothing was written"

        assert versions(key) == [2, 1]
        assert %{"content" => "v2"} = Mcp.Zettel.doc_get(key)
      end
    end

    test "expected_version that is not a whole number of 0 or more is rejected" do
      for bad <- [-1, "1", 1.0, true] do
        assert {:error, %{"reason" => "invalid_expected_version"} = rejection} =
                 set("plan", "body", expected_version: bad)

        assert Mcp.Zettel.doc_rejection_hint(rejection) =~ "whole number of 0 or more"
      end

      assert Mcp.Zettel.doc_get("plan") == nil
    end

    test "ordinary keys keep their behaviour: no version needed, no cap, no shrink guard" do
      long = body(9000)
      assert {:ok, %{"version" => 1}} = set("plan", long)
      assert {:ok, %{"version" => 2}} = set("plan", "short")
      assert {:ok, %{"version" => 3}} = set("plan", "")
      assert {:ok, %{"version" => 4}} = set("plan", "   ", confirm_shrink: false)
      assert versions("plan") == [4, 3, 2, 1]
    end

    test "a lost race for a version number is a version_conflict, never an exception" do
      assert {:ok, %{"version" => 1}} = set("plan", "v1")

      # Stands in for a writer that takes the next version between this
      # write's read and its insert: the competing row makes the real unique
      # index on (key, version) refuse the insert.
      Repo.query!("""
      CREATE TRIGGER doc_race BEFORE INSERT ON documents
      WHEN NEW.change_note = 'test'
      BEGIN
        INSERT INTO documents (key, version, content, changed_by, change_note)
        VALUES (NEW.key, NEW.version, 'other writer', 'coaching', 'concurrent');
      END
      """)

      assert {:error, rejection} = set("plan", "v2")
      assert rejection == %{"reason" => "version_conflict", "current_version" => 1}

      assert {:error, %{"reason" => "version_conflict", "expected_version" => 1}} =
               set("plan", "v2", expected_version: 1)

      assert {:error, %{"reason" => "version_conflict", "current_version" => 0}} =
               set("fresh", "v1", expected_version: 0)

      Repo.query!("DROP TRIGGER doc_race")

      # Nothing of the refused writes was kept, and the store still works.
      assert versions("plan") == [1]
      assert Mcp.Zettel.doc_get("fresh") == nil
      assert {:ok, %{"version" => 2}} = set("plan", "v2", expected_version: 1)
    end

    test "a storage error that is not a lost race is not disguised as one" do
      Repo.query!("""
      CREATE TRIGGER doc_refuse BEFORE INSERT ON documents
      BEGIN
        SELECT RAISE(ABORT, 'refused by test');
      END
      """)

      assert_raise Exqlite.Error, ~r/refused by test/, fn -> set("plan", "v1") end
      Repo.query!("DROP TRIGGER doc_refuse")
      assert Mcp.Zettel.doc_get("plan") == nil
    end

    test "concurrent writers never share a version and exactly one wins a guarded create" do
      results =
        1..8
        |> Task.async_stream(
          fn n -> set(@state_key, "writer #{n}", expected_version: 0) end,
          max_concurrency: 8,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert [{:ok, %{"version" => 1}}] = Enum.filter(results, &match?({:ok, _}, &1))

      assert Enum.count(
               results,
               &match?({:error, %{"reason" => "version_conflict", "current_version" => 1}}, &1)
             ) == 7

      assert versions(@state_key) == [1]

      unguarded =
        1..8
        |> Task.async_stream(fn n -> set("plan", "writer #{n}") end,
          max_concurrency: 8,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, {:ok, %{"version" => version}}} -> version end)

      assert Enum.sort(unguarded) == Enum.to_list(1..8)
    end
  end

  describe "doc_set/5 for a state document" do
    test "the first version needs no expected_version; every later write does" do
      assert {:ok, %{"key" => @state_key, "version" => 1}} = set(@state_key, "first")

      assert {:error, rejection} = set(@state_key, "second")
      assert rejection == %{"reason" => "expected_version_required", "current_version" => 1}

      hint = Mcp.Zettel.doc_rejection_hint(rejection)
      assert hint =~ "Current version: 1."
      assert hint =~ "zettel_doc_get"

      assert %{"version" => 1, "content" => "first"} = Mcp.Zettel.doc_get(@state_key)
      assert {:ok, %{"version" => 2}} = set(@state_key, "second", expected_version: 1)

      # expected_version 0 also creates the first version of another agent.
      assert {:ok, %{"version" => 1}} =
               set("memory/coaching/current", "first", expected_version: 0)
    end

    test "content over the cap is rejected whole, never truncated" do
      assert {:ok, %{"version" => 1}} = set(@state_key, body(6000))

      assert {:error, rejection} = set(@state_key, body(6001), expected_version: 1)
      assert rejection == %{"reason" => "too_large", "limit" => 6000, "length" => 6001}

      hint = Mcp.Zettel.doc_rejection_hint(rejection)
      assert hint =~ "Limit: 6000 characters; this content: 6001 characters."
      assert hint =~ "nothing is truncated"

      # The cap counts characters, not bytes.
      assert {:ok, %{"version" => 2}} = set(@state_key, body(6000, "ä"), expected_version: 1)
      assert {:error, %{"reason" => "too_large"}} = set("memory/coaching/current", body(6001))
      assert versions(@state_key) == [2, 1]
      assert Mcp.Zettel.doc_get("memory/coaching/current") == nil
    end

    test "blank content is rejected" do
      for blank <- ["", "   ", "\n\t \n"] do
        assert {:error, %{"reason" => "content_empty"} = rejection} = set(@state_key, blank)
        assert Mcp.Zettel.doc_rejection_hint(rejection) =~ "must not be blank"
      end

      assert {:ok, %{"version" => 1}} = set(@state_key, "first")

      assert {:error, %{"reason" => "content_empty"}} =
               set(@state_key, " ", expected_version: 1, confirm_shrink: true)

      assert versions(@state_key) == [1]
    end

    test "a write that loses more than a quarter of a sizeable document needs confirm_shrink" do
      assert {:ok, %{"version" => 1}} = set(@state_key, body(400))

      # 299 of 400 characters is below three quarters; 300 is not.
      assert {:error, rejection} = set(@state_key, body(299), expected_version: 1)

      assert rejection == %{
               "reason" => "shrink_guard",
               "current_version" => 1,
               "previous_length" => 400,
               "length" => 299
             }

      hint = Mcp.Zettel.doc_rejection_hint(rejection)
      assert hint =~ "Re-read the document, keep every line that is still true"
      assert hint =~ "confirm_shrink: true only when the removal is intended"
      assert hint =~ "Stored version 1: 400 characters; this content: 299 characters."

      # Only a real `true` confirms.
      assert {:error, %{"reason" => "shrink_guard"}} =
               set(@state_key, body(299), expected_version: 1, confirm_shrink: "true")

      assert versions(@state_key) == [1]

      assert {:ok, %{"version" => 2}} = set(@state_key, body(300), expected_version: 1)

      assert {:ok, %{"version" => 3}} =
               set(@state_key, body(10), expected_version: 2, confirm_shrink: true)

      # History is the undo: the long version is still there.
      assert %{"content" => long} = Mcp.Zettel.doc_get(@state_key, 1)
      assert String.length(long) == 400
    end

    # The documented limits of the guards: these writes are accepted, and
    # version history is the recovery.
    test "the guards do not detect gradual shrinkage, replaced lines or an unread resend" do
      assert {:ok, %{"version" => 1}} = set(@state_key, body(2000))

      # Each step keeps exactly three quarters of the version before it.
      final =
        Enum.reduce([1500, 1125, 844, 633, 475, 357], 1, fn chars, version ->
          assert {:ok, %{"version" => next}} =
                   set(@state_key, body(chars), expected_version: version)

          next
        end)

      # Under 400 stored characters the guard is off.
      assert {:ok, %{"version" => next}} = set(@state_key, "x", expected_version: final)

      # Different text of the same length is not a shrink.
      assert {:ok, %{"version" => long}} = set(@state_key, body(2000), expected_version: next)

      assert {:ok, %{"version" => replaced}} =
               set(@state_key, body(2000, "b"), expected_version: long)

      # The rejection states the version, so a resend that only copies that
      # number is accepted without the content ever having been read.
      assert {:error, %{"reason" => "expected_version_required", "current_version" => ^replaced}} =
               set(@state_key, body(1900, "c"))

      assert {:ok, %{"version" => last}} =
               set(@state_key, body(1900, "c"), expected_version: replaced)

      # Every earlier version is still there to recover from.
      assert versions(@state_key) == Enum.to_list(last..1//-1)
      assert %{"content" => original} = Mcp.Zettel.doc_get(@state_key, 1)
      assert original == body(2000)
    end

    test "a short document may shrink freely, and a stale version is reported first" do
      assert {:ok, %{"version" => 1}} = set(@state_key, body(399))
      assert {:ok, %{"version" => 2}} = set(@state_key, "x", expected_version: 1)
      assert {:ok, %{"version" => 3}} = set(@state_key, body(4000), expected_version: 2)

      assert {:error, %{"reason" => "version_conflict", "current_version" => 3}} =
               set(@state_key, "y", expected_version: 2)

      assert {:error, %{"reason" => "expected_version_required"}} = set(@state_key, "y")
    end
  end

  test "doc_rejection_hint/1 explains every reason code and survives an unknown one" do
    for reason <- ~w(invalid_expected_version invalid_state_key content_empty too_large
            version_conflict expected_version_required shrink_guard storage_busy) do
      hint = Mcp.Zettel.doc_rejection_hint(reason)
      assert hint =~ ~r/[Nn]othing was written/, reason
      assert Mcp.Zettel.doc_rejection_hint(%{"reason" => reason}) == hint
    end

    assert Mcp.Zettel.doc_rejection_hint("something_else") == "the document was not written"
  end
end
