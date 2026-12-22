defmodule Mcp.KnowledgeTest do
  @moduledoc """
  Federated knowledge search: one query across zettel notes + docs, logbook, and
  crm (internal, always on), with web (Kagi) opt-in and unavailable-not-errored
  when unconfigured. Results are grouped per source with provenance; no
  cross-source rank.
  """
  use ExUnit.Case, async: false

  alias Mcp.Knowledge
  alias Mcp.Repos.Zettel, as: ZettelRepo
  alias Mcp.Repos.Logbook, as: LogbookRepo

  setup do
    z = Ecto.Adapters.SQL.Sandbox.start_owner!(ZettelRepo, shared: true)
    l = Ecto.Adapters.SQL.Sandbox.start_owner!(LogbookRepo, shared: true)
    c = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Crm, shared: true)
    prev_kagi = Application.get_env(:mcp, :kagi_api_key)
    Application.delete_env(:mcp, :kagi_api_key)

    on_exit(fn ->
      if prev_kagi, do: Application.put_env(:mcp, :kagi_api_key, prev_kagi)
      Ecto.Adapters.SQL.Sandbox.stop_owner(z)
      Ecto.Adapters.SQL.Sandbox.stop_owner(l)
      Ecto.Adapters.SQL.Sandbox.stop_owner(c)
    end)

    Mcp.Zettel.post_note("a", "b", "pomodoro technique notes")
    Mcp.Zettel.doc_set("productivity", "the pomodoro method explained", "me", "init")
    Mcp.Logbook.write("agent1", "tried pomodoro today and it worked")

    {:ok, _} =
      Mcp.Crm.add_note(%{
        contact_uid: "u-k",
        contact_name: "Kay Knowledge",
        body: "pomodoro fan since 2020"
      })

    {:ok, _} =
      Mcp.Crm.log_interaction(%{
        contact_uid: "u-k",
        kind: "call",
        summary: "discussed pomodoro timers"
      })

    :ok
  end

  test "default scopes federate the four internal corpora, each found" do
    %{"scopes" => scopes, "results" => res, "note" => note} = Knowledge.search("pomodoro")

    assert Enum.sort(scopes) == ~w(crm docs logbook notes)
    refute Map.has_key?(res, "web")

    for corpus <- ~w(notes docs logbook crm) do
      assert res[corpus].status == "ok"
      assert res[corpus].count >= 1
    end

    # crm: both the note and the interaction match; title + ref carry the type
    assert res["crm"].count == 2
    crm_item = hd(res["crm"].items)
    assert crm_item["source"] == "crm"
    assert crm_item["title"] =~ "Kay Knowledge"
    assert crm_item["ref"] =~ ~r/^(note|interaction):\d+$/

    note_item = hd(res["notes"].items)
    assert note_item["source"] == "notes"
    assert note_item["snippet"] =~ "pomodoro"
    assert Map.has_key?(note_item, "ref")

    assert hd(res["docs"].items)["title"] == "productivity"
    assert note =~ "no"
  end

  test "web is unavailable (not errored) when Kagi is unconfigured" do
    %{"results" => res} = Knowledge.search("pomodoro", %{"scopes" => ["web"]})
    assert res["web"].status == "unavailable"
  end

  test "scopes filter restricts the corpora searched" do
    %{"results" => res, "scopes" => scopes} =
      Knowledge.search("pomodoro", %{"scopes" => ["notes"]})

    assert scopes == ["notes"]
    assert Map.keys(res) == ["notes"]
  end

  test "logbook corpus honors the agent filter" do
    %{"results" => mine} =
      Knowledge.search("pomodoro", %{"scopes" => ["logbook"], "agent" => "agent1"})

    assert mine["logbook"].count == 1

    %{"results" => other} =
      Knowledge.search("pomodoro", %{"scopes" => ["logbook"], "agent" => "nobody"})

    assert other["logbook"].count == 0
  end

  test "logbook hits keep their agent and carry the correction flag" do
    %{"id" => stale} = Mcp.Logbook.write("agent1", "kettlebell kettlebell kettlebell plan A")

    %{"id" => current} =
      Mcp.Logbook.write("agent1", "kettlebell plan B replaces it", corrects: [%{entry_id: stale}])

    %{"id" => partly} = Mcp.Logbook.write("agent2", "kettlebell weight is 16 kg")

    %{"id" => fix} =
      Mcp.Logbook.write("agent2", "weight is 20 kg",
        corrects: [%{entry_id: partly, quote: "16 kg"}]
      )

    # A resolves link is not a correction: it adds no flag to a Knowledge hit.
    Mcp.Logbook.write("agent1", "open point answered", resolves: [current])

    for opts <- [%{"scopes" => ["logbook"]}, %{"scopes" => ["logbook"], "agent" => "agent1"}] do
      %{"results" => %{"logbook" => logbook}} = Knowledge.search("kettlebell", opts)
      by_ref = Map.new(logbook.items, &{&1["ref"], &1})

      assert %{"agent" => "agent1", "corrected" => "full", "corrected_by" => [^current]} =
               by_ref[stale]

      assert by_ref[stale]["source"] == "logbook"
      assert by_ref[stale]["snippet"] =~ "plan A"

      assert %{"agent" => "agent1"} = by_ref[current]
      refute Map.has_key?(by_ref[current], "corrected")
      refute Map.has_key?(by_ref[current], "corrected_by")
      refute Map.has_key?(by_ref[current], "resolved_by")

      # Fully corrected hits are demoted, not dropped.
      assert List.last(logbook.items)["ref"] == stale

      # The demotion applies before the limit, so a short page leads with a
      # standing hit instead of the fully corrected one.
      %{"results" => %{"logbook" => short}} =
        Knowledge.search("kettlebell", Map.put(opts, "limit", 1))

      assert [%{"ref" => top}] = short.items
      assert top != stale
    end

    %{"results" => %{"logbook" => all}} =
      Knowledge.search("kettlebell", %{"scopes" => ["logbook"]})

    assert %{"agent" => "agent2", "corrected" => "partial", "corrected_by" => [^fix]} =
             Enum.find(all.items, &(&1["ref"] == partly))

    assert all.count == 3
  end

  test "a list of only-unknown scopes searches nothing (no silent widening)" do
    %{"scopes" => scopes, "results" => res} =
      Knowledge.search("pomodoro", %{"scopes" => ["bogus"]})

    assert scopes == []
    assert res == %{}
  end

  test "nil / empty scopes still default to the internal corpora" do
    assert Enum.sort(Knowledge.search("pomodoro", %{"scopes" => nil})["scopes"]) ==
             ~w(crm docs logbook notes)

    assert Enum.sort(Knowledge.search("pomodoro", %{"scopes" => []})["scopes"]) ==
             ~w(crm docs logbook notes)
  end
end
