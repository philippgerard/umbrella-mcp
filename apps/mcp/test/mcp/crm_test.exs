defmodule Mcp.CrmTest do
  @moduledoc """
  CRM domain logic: shadow-contact resolution, the interaction log, notes,
  tags, cadences + the overdue computation, FTS search, and the reconciliation
  surface (orphans / relink / forget). Pure local SQLite — the only remote
  dependency (CardDAV) enters via the :crm_live_contacts seam.
  """
  use ExUnit.Case, async: false

  alias Mcp.Crm
  alias Mcp.Repos.Crm, as: Repo

  @uid "uid-anna"
  @name "Anna Example"
  @ben_uid "uid-ben"
  @ben_name "Ben Sample"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Crm, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp log!(attrs) do
    {:ok, row} =
      Crm.log_interaction(
        Map.merge(
          %{contact_uid: @uid, contact_name: @name, kind: "met", summary: "coffee"},
          attrs
        )
      )

    row
  end

  # ── contact resolution ────────────────────────────────────────────────────────

  test "first reference of a uid requires contact_name; later calls resolve it" do
    assert {:error, msg} = Crm.log_interaction(%{contact_uid: @uid, kind: "met", summary: "x"})
    assert msg =~ "contact_name"

    assert %{"contact" => @name} = log!(%{})

    # subsequent write without a name resolves the stored one
    assert {:ok, %{"contact" => @name}} =
             Crm.log_interaction(%{contact_uid: @uid, kind: "call", summary: "y"})

    # a different explicit name renames the tracked contact
    assert {:ok, %{"contact" => "Anna Renamed"}} =
             Crm.log_interaction(%{
               contact_uid: @uid,
               contact_name: "Anna Renamed",
               kind: "call",
               summary: "z"
             })

    assert Crm.known_contact(@uid)["name"] == "Anna Renamed"
  end

  test "contact resolution bounds and validates UID and name before any write" do
    maximum_uid = String.duplicate("ü", 512)
    maximum_name = String.duplicate("ä", 512)

    assert {:ok, %{"contact_uid" => ^maximum_uid, "contact" => ^maximum_name}} =
             Crm.log_interaction(%{
               contact_uid: maximum_uid,
               contact_name: maximum_name,
               kind: "met",
               summary: "valid maximum identity"
             })

    %{rows: [[before_count]]} = Repo.query!("SELECT COUNT(*) FROM crm_contacts")

    invalid_inputs = [
      {String.duplicate("u", 513), "Valid Name", "contact_uid must be at most 512 characters"},
      {<<255>>, "Valid Name", "contact_uid must be valid UTF-8"},
      {"uid\u0007control", "Valid Name", "contact_uid must not contain control characters"},
      {"uid-long-name", String.duplicate("n", 513),
       "contact_name must be at most 512 characters"},
      {"uid-invalid-name", <<255>>, "contact_name must be valid UTF-8"},
      {"uid-control-name", "Bad\u200BName", "contact_name must not contain control characters"}
    ]

    Enum.each(invalid_inputs, fn {uid, name, expected_error} ->
      assert {:error, ^expected_error} =
               Crm.log_interaction(%{
                 contact_uid: uid,
                 contact_name: name,
                 kind: "met",
                 summary: "must not persist"
               })
    end)

    %{rows: [[after_count]]} = Repo.query!("SELECT COUNT(*) FROM crm_contacts")
    assert after_count == before_count
  end

  # ── interactions ──────────────────────────────────────────────────────────────

  test "log_interaction validates kind and occurred_on, defaults occurred_on to today" do
    assert {:error, msg} =
             Crm.log_interaction(%{
               contact_uid: @uid,
               contact_name: @name,
               kind: "hug",
               summary: "x"
             })

    assert msg =~ "unknown kind"

    assert {:error, msg} =
             Crm.log_interaction(%{contact_uid: @uid, contact_name: @name, summary: "x"})

    assert msg =~ "kind is required"

    assert {:error, msg} =
             Crm.log_interaction(%{
               contact_uid: @uid,
               contact_name: @name,
               kind: "met",
               summary: "x",
               occurred_on: "not-a-date"
             })

    assert msg =~ "occurred_on"

    row = log!(%{})
    assert {:ok, _} = Date.from_iso8601(row["occurred_on"])
    assert row["source"] == "manual"

    dated = log!(%{occurred_on: "2026-01-05", source: "agent"})
    assert dated["occurred_on"] == "2026-01-05"
    assert dated["source"] == "agent"
  end

  test "interaction summaries accept 2,000 Unicode characters and reject 2,001 before writes" do
    maximum = String.duplicate("ä", 2_000)

    assert {:ok, %{"summary" => ^maximum}} =
             Crm.log_interaction(%{
               contact_uid: @uid,
               contact_name: @name,
               kind: "met",
               summary: maximum
             })

    oversized_uid = "uid-oversized-interaction"

    assert {:error, "summary must be at most 2000 characters"} =
             Crm.log_interaction(%{
               contact_uid: oversized_uid,
               contact_name: "Must Not Persist",
               kind: "met",
               summary: String.duplicate("ä", 2_001)
             })

    assert Crm.known_contact(oversized_uid) == nil
    assert {:ok, []} = Crm.list_interactions(%{contact_uid: oversized_uid})
  end

  test "list_interactions filters by contact, kind, and date window, newest first" do
    log!(%{occurred_on: "2026-01-10"})
    log!(%{kind: "call", occurred_on: "2026-02-10"})

    log!(%{
      contact_uid: @ben_uid,
      contact_name: @ben_name,
      kind: "email",
      occurred_on: "2026-02-11"
    })

    assert {:ok, all} = Crm.list_interactions(%{})
    assert length(all) == 3
    assert [%{"contact" => @ben_name, "occurred_on" => "2026-02-11"} | _] = all

    assert {:ok, anna} = Crm.list_interactions(%{contact_uid: @uid})
    assert length(anna) == 2

    assert {:ok, [%{"kind" => "call"}]} = Crm.list_interactions(%{kind: "call"})

    assert {:ok, feb} = Crm.list_interactions(%{from: "2026-02-01", to: "2026-02-28"})
    assert length(feb) == 2

    assert {:error, msg} = Crm.list_interactions(%{from: "02/01/2026"})
    assert msg =~ "from must be a YYYY-MM-DD date"
  end

  test "delete_interaction removes the row; a missing id errors" do
    %{"id" => id} = log!(%{})
    assert {:ok, %{"deleted" => true, "id" => ^id}} = Crm.delete_interaction(id)
    assert {:error, msg} = Crm.delete_interaction(id)
    assert msg =~ "not found"
    assert {:ok, []} = Crm.list_interactions(%{contact_uid: @uid})
  end

  test "interactions_on returns the rows dated that day (timeline source)" do
    log!(%{occurred_on: "2026-03-03", summary: "lunch"})
    log!(%{occurred_on: "2026-03-04", summary: "other day"})

    assert [%{"contact" => @name, "kind" => "met", "summary" => "lunch"}] =
             Crm.interactions_on("2026-03-03")

    assert Crm.interactions_on("2026-03-05") == []
  end

  # ── notes ─────────────────────────────────────────────────────────────────────

  test "notes: add / update / delete, pinned-first ordering" do
    assert {:error, msg} = Crm.add_note(%{contact_uid: @uid, contact_name: @name, body: "  "})
    assert msg =~ "body is required"

    assert {:ok, plain} =
             Crm.add_note(%{contact_uid: @uid, contact_name: @name, body: "likes tea"})

    assert {:ok, pinned} = Crm.add_note(%{contact_uid: @uid, body: "vegetarian", pinned: true})
    assert pinned["pinned"] == true

    assert [%{"body" => "vegetarian"}, %{"body" => "likes tea"}] = Crm.notes_for(@uid)

    assert {:error, msg} = Crm.update_note(plain["id"], %{})
    assert msg =~ "body and/or pinned"

    assert {:ok, updated} = Crm.update_note(plain["id"], %{body: "prefers coffee", pinned: true})
    assert updated["body"] == "prefers coffee"
    assert updated["pinned"] == true

    assert {:error, _} = Crm.update_note(999_999, %{body: "x"})

    assert {:ok, %{"deleted" => true}} = Crm.delete_note(plain["id"])
    assert {:error, msg} = Crm.delete_note(plain["id"])
    assert msg =~ "not found"
    assert [%{"body" => "vegetarian"}] = Crm.notes_for(@uid)
  end

  test "note bodies accept 8,000 Unicode characters and reject 8,001 before writes" do
    maximum = String.duplicate("ü", 8_000)

    assert {:ok, %{"id" => id, "body" => ^maximum}} =
             Crm.add_note(%{
               contact_uid: @uid,
               contact_name: @name,
               body: maximum
             })

    oversized_uid = "uid-oversized-note"

    assert {:error, "body must be at most 8000 characters"} =
             Crm.add_note(%{
               contact_uid: oversized_uid,
               contact_name: "Must Not Persist",
               body: String.duplicate("ü", 8_001)
             })

    assert Crm.known_contact(oversized_uid) == nil
    assert Crm.notes_for(oversized_uid) == []

    assert {:error, "body must be at most 8000 characters"} =
             Crm.update_note(id, %{body: String.duplicate("ü", 8_001), pinned: true})

    assert [%{"body" => ^maximum, "pinned" => false}] = Crm.notes_for(@uid)
  end

  # ── tags ──────────────────────────────────────────────────────────────────────

  test "tags normalize to trimmed lowercase, de-duplicate, and untag" do
    assert {:ok, first} =
             Crm.tag_contact(%{contact_uid: @uid, contact_name: @name, tag: "  Family "})

    assert first["tag"] == "family"
    assert first["added"] == true

    assert {:ok, dup} = Crm.tag_contact(%{contact_uid: @uid, tag: "FAMILY"})
    assert dup["added"] == false
    assert Crm.tags_for(@uid) == ["family"]

    assert {:error, msg} = Crm.tag_contact(%{contact_uid: @uid, tag: "a,b"})
    assert msg =~ "comma"

    long = String.duplicate("x", 51)
    assert {:error, msg} = Crm.tag_contact(%{contact_uid: @uid, tag: long})
    assert msg =~ "50"

    assert {:ok, %{"tags" => []}} = Crm.untag_contact(@uid, "Family")
    assert {:error, msg} = Crm.untag_contact(@uid, "family")
    assert msg =~ "no tag"
  end

  # ── cadence + overdue ─────────────────────────────────────────────────────────

  test "set_cadence validates the interval and upserts" do
    assert {:error, msg} =
             Crm.set_cadence(%{contact_uid: @uid, contact_name: @name, interval_days: 0})

    assert msg =~ "interval_days"

    assert {:error, _} =
             Crm.set_cadence(%{contact_uid: @uid, contact_name: @name, interval_days: 5000})

    assert {:ok, %{"interval_days" => 30}} =
             Crm.set_cadence(%{contact_uid: @uid, contact_name: @name, interval_days: 30})

    assert {:ok, %{"interval_days" => 60, "snoozed_until" => "2026-04-01"}} =
             Crm.set_cadence(%{contact_uid: @uid, interval_days: 60, snoozed_until: "2026-04-01"})
  end

  test "overdue: interval math, snooze, never-contacted-first ordering" do
    as_of = ~D[2026-03-01]

    # anna: last contacted 2026-01-01, every 30 days -> due 2026-01-31, 29 days over
    log!(%{occurred_on: "2026-01-01"})
    {:ok, _} = Crm.set_cadence(%{contact_uid: @uid, interval_days: 30})

    # ben: cadence but never contacted -> always due, sorts first
    {:ok, _} =
      Crm.set_cadence(%{contact_uid: @ben_uid, contact_name: @ben_name, interval_days: 30})

    # carla: recently contacted -> not due
    {:ok, _} =
      Crm.log_interaction(%{
        contact_uid: "uid-carla",
        contact_name: "Carla",
        kind: "call",
        summary: "x",
        occurred_on: "2026-02-25"
      })

    {:ok, _} = Crm.set_cadence(%{contact_uid: "uid-carla", interval_days: 30})

    assert {:ok, [ben, anna]} = Crm.overdue(%{as_of: as_of})
    assert ben["contact_uid"] == @ben_uid
    assert ben["never_contacted"] == true
    assert anna["contact_uid"] == @uid
    assert anna["days_overdue"] == 29
    assert anna["due_since"] == "2026-01-31"
    assert anna["last_contacted_on"] == "2026-01-01"

    # snoozing anna past as_of suppresses her nudge...
    {:ok, _} =
      Crm.set_cadence(%{contact_uid: @uid, interval_days: 30, snoozed_until: "2026-04-01"})

    assert {:ok, [^ben]} = Crm.overdue(%{as_of: as_of})

    # ...and it reappears once as_of reaches the snooze date
    assert {:ok, entries} = Crm.overdue(%{as_of: ~D[2026-04-01]})
    assert Enum.any?(entries, &(&1["contact_uid"] == @uid))
  end

  test "clear_cadence removes the nudge; clearing an unset cadence errors" do
    {:ok, _} =
      Crm.set_cadence(%{contact_uid: @ben_uid, contact_name: @ben_name, interval_days: 7})

    assert {:ok, [_]} = Crm.overdue(%{as_of: ~D[2026-03-01]})

    assert {:ok, %{"cleared" => true}} = Crm.clear_cadence(@ben_uid)
    assert {:ok, []} = Crm.overdue(%{as_of: ~D[2026-03-01]})

    assert {:error, msg} = Crm.clear_cadence(@ben_uid)
    assert msg =~ "no cadence"
  end

  # ── search ────────────────────────────────────────────────────────────────────

  test "FTS search spans note bodies and interaction summaries, prefix-matched" do
    {:ok, _} =
      Crm.add_note(%{contact_uid: @uid, contact_name: @name, body: "loves sourdough baking"})

    log!(%{summary: "talked about the kubernetes migration"})

    assert {:ok, [%{"type" => "note", "contact" => @name, "text" => t}]} = Crm.search("sourdough")
    assert t =~ "sourdough"

    assert {:ok, [%{"type" => "interaction"}]} = Crm.search("kubern")

    assert {:ok, []} = Crm.search("!!! @@@")
    assert {:error, msg} = Crm.search("   ")
    assert msg =~ "query is required"
  end

  # ── contacts index + profile ──────────────────────────────────────────────────

  test "list_contacts: alphabetical index with counts, q and tag filters" do
    log!(%{occurred_on: "2026-01-10"})
    log!(%{occurred_on: "2026-02-10"})
    {:ok, _} = Crm.add_note(%{contact_uid: @uid, body: "note"})
    {:ok, _} = Crm.tag_contact(%{contact_uid: @uid, tag: "friends"})

    {:ok, _} =
      Crm.log_interaction(%{
        contact_uid: @ben_uid,
        contact_name: @ben_name,
        kind: "email",
        summary: "x"
      })

    assert {:ok, [anna, ben]} = Crm.list_contacts(%{})
    assert anna["name"] == @name
    assert anna["interaction_count"] == 2
    assert anna["last_contacted_on"] == "2026-02-10"
    assert anna["note_count"] == 1
    assert anna["tags"] == ["friends"]
    assert ben["name"] == @ben_name

    assert {:ok, [%{"name" => @name}]} = Crm.list_contacts(%{q: "ANNA"})
    assert {:ok, [%{"name" => @name}]} = Crm.list_contacts(%{tag: "Friends"})
    assert {:ok, []} = Crm.list_contacts(%{q: "nobody"})
  end

  test "get_profile: full picture for one contact; unknown uid errors" do
    assert {:error, msg} = Crm.get_profile("uid-nobody")
    assert msg =~ "no CRM records"

    log!(%{occurred_on: "2026-01-10", summary: "first"})
    log!(%{occurred_on: "2026-02-10", summary: "second"})
    {:ok, _} = Crm.add_note(%{contact_uid: @uid, body: "vegetarian", pinned: true})
    {:ok, _} = Crm.tag_contact(%{contact_uid: @uid, tag: "friends"})
    {:ok, _} = Crm.set_cadence(%{contact_uid: @uid, interval_days: 30})

    assert {:ok, profile} = Crm.get_profile(@uid)
    assert profile["name"] == @name
    assert profile["tags"] == ["friends"]
    assert profile["cadence"]["interval_days"] == 30
    assert profile["last_contacted_on"] == "2026-02-10"
    assert profile["interaction_count"] == 2
    assert [%{"summary" => "second"}, %{"summary" => "first"}] = profile["interactions"]
    assert [%{"body" => "vegetarian", "pinned" => true}] = profile["notes"]
    refute Map.has_key?(profile, "contact")
    refute Map.has_key?(profile, "contact_skipped")

    assert {:ok, limited} = Crm.get_profile(@uid, %{interaction_limit: 1})
    assert [%{"summary" => "second"}] = limited["interactions"]
  end

  test "get_profile include_contact_details degrades to contact_skipped without CardDAV" do
    keys = [:carddav_base_url, :carddav_username, :carddav_password, :carddav_request]
    prev = Map.new(keys, &{&1, Application.get_env(:mcp, &1)})
    Enum.each(keys, &Application.delete_env(:mcp, &1))

    on_exit(fn ->
      Enum.each(keys, fn k ->
        case prev[k] do
          nil -> Application.delete_env(:mcp, k)
          v -> Application.put_env(:mcp, k, v)
        end
      end)
    end)

    log!(%{})
    assert {:ok, profile} = Crm.get_profile(@uid, %{include_contact_details: true})
    assert is_binary(profile["contact_skipped"])
    refute Map.has_key?(profile, "contact")
  end

  # ── reconciliation ────────────────────────────────────────────────────────────

  test "orphans: tracked uids missing from the live CardDAV set; errors when CardDAV fails" do
    log!(%{})

    {:ok, _} =
      Crm.log_interaction(%{
        contact_uid: @ben_uid,
        contact_name: @ben_name,
        kind: "met",
        summary: "x"
      })

    Application.put_env(:mcp, :crm_live_contacts, fn -> {:ok, [%{"uid" => @uid}]} end)
    on_exit(fn -> Application.delete_env(:mcp, :crm_live_contacts) end)

    assert {:ok, [orphan]} = Mcp.Crm.orphans()
    assert orphan["contact_uid"] == @ben_uid

    Application.put_env(:mcp, :crm_live_contacts, fn -> {:error, "CardDAV is not configured"} end)
    assert {:error, msg} = Mcp.Crm.orphans()
    assert msg =~ "cannot check against CardDAV"
  end

  test "relink moves everything, de-duplicates tags, keeps the target's cadence" do
    log!(%{occurred_on: "2026-01-10"})
    log!(%{occurred_on: "2026-02-10"})
    {:ok, _} = Crm.add_note(%{contact_uid: @uid, body: "note"})
    {:ok, _} = Crm.tag_contact(%{contact_uid: @uid, tag: "family"})
    {:ok, _} = Crm.tag_contact(%{contact_uid: @uid, tag: "work"})
    {:ok, _} = Crm.set_cadence(%{contact_uid: @uid, interval_days: 30})

    {:ok, _} = Crm.tag_contact(%{contact_uid: @ben_uid, contact_name: @ben_name, tag: "family"})
    {:ok, _} = Crm.set_cadence(%{contact_uid: @ben_uid, interval_days: 60})

    assert {:error, msg} = Crm.relink(@uid, @uid)
    assert msg =~ "the same"
    assert {:error, msg} = Crm.relink("uid-nobody", @ben_uid)
    assert msg =~ "no CRM records"

    assert {:ok, result} = Crm.relink(@uid, @ben_uid)
    assert result["interactions_moved"] == 2
    assert result["notes_moved"] == 1
    assert result["name"] == @name

    assert Crm.known_contact(@uid) == nil
    assert Crm.tags_for(@ben_uid) == ["family", "work"]

    assert {:ok, profile} = Crm.get_profile(@ben_uid)
    # target's own cadence survives the merge; the display name follows the move
    assert profile["cadence"]["interval_days"] == 60
    assert profile["name"] == @name
    assert profile["interaction_count"] == 2
    assert [%{"body" => "note"}] = profile["notes"]
  end

  test "relink to a fresh uid creates the target and honors new_name" do
    log!(%{})

    assert {:ok, result} = Crm.relink(@uid, "uid-anna-v2", "Anna V2")
    assert result["name"] == "Anna V2"
    assert Crm.known_contact("uid-anna-v2")["name"] == "Anna V2"

    assert {:ok, profile} = Crm.get_profile("uid-anna-v2")
    assert profile["interaction_count"] == 1
  end

  test "forget purges every record for the contact" do
    log!(%{})
    log!(%{kind: "call"})
    {:ok, _} = Crm.add_note(%{contact_uid: @uid, body: "note"})
    {:ok, _} = Crm.tag_contact(%{contact_uid: @uid, tag: "family"})
    {:ok, _} = Crm.set_cadence(%{contact_uid: @uid, interval_days: 30})

    assert {:error, _} = Crm.forget("uid-nobody")

    assert {:ok, result} = Crm.forget(@uid)
    assert result["name"] == @name
    assert result["interactions_deleted"] == 2
    assert result["notes_deleted"] == 1

    assert Crm.known_contact(@uid) == nil
    assert Crm.tags_for(@uid) == []
    assert {:ok, []} = Crm.list_contacts(%{})
    assert {:ok, []} = Crm.overdue(%{as_of: ~D[2026-03-01]})
  end

  # ── stats (mcp.get_context) ───────────────────────────────────────────────────

  test "stats counts tracked contacts and overdue cadences" do
    assert Mcp.Crm.stats() == %{"tracked_contacts" => 0, "overdue_keep_in_touch" => 0}

    log!(%{})
    # never-contacted cadence is overdue regardless of the current date
    {:ok, _} =
      Crm.set_cadence(%{contact_uid: @ben_uid, contact_name: @ben_name, interval_days: 7})

    assert Mcp.Crm.stats() == %{"tracked_contacts" => 2, "overdue_keep_in_touch" => 1}
  end
end
