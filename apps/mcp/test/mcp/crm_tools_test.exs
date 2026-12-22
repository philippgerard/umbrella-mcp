defmodule Mcp.CrmToolsTest do
  @moduledoc """
  The crm.* tool wrappers: envelopes ({interactions|contacts|results|orphans,
  count}), the err/1 error envelope, the set_cadence clear branch, and the
  derived MCP annotations (read-only vs destructive).
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Tools

  @uid "uid-tool-anna"
  @name "Anna Toolside"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Crm, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp log!(attrs \\ %{}) do
    {:ok, row} =
      call_tool(
        Tools.CrmLogInteraction,
        Map.merge(
          %{contact_uid: @uid, contact_name: @name, kind: "met", summary: "coffee"},
          attrs
        )
      )

    row
  end

  test "log_interaction: happy path + the unknown-uid error envelope" do
    assert {:error, msg} =
             call_tool(Tools.CrmLogInteraction, %{contact_uid: "uid-x", kind: "met", summary: "s"})

    assert msg =~ "contact_name"

    row = log!()
    assert is_integer(row["id"])
    assert row["contact"] == @name
    assert row["kind"] == "met"
  end

  test "list_interactions wraps rows in {interactions, count}" do
    log!()
    log!(%{kind: "call"})

    assert {:ok, %{"interactions" => rows, "count" => 2}} =
             call_tool(Tools.CrmListInteractions, %{contact_uid: @uid})

    assert length(rows) == 2

    assert {:error, msg} = call_tool(Tools.CrmListInteractions, %{from: "nope"})
    assert msg =~ "YYYY-MM-DD"
  end

  test "delete_interaction round-trips; a missing id is an error envelope" do
    %{"id" => id} = log!()

    assert {:ok, %{"deleted" => true, "id" => ^id}} =
             call_tool(Tools.CrmDeleteInteraction, %{id: id})

    assert {:error, msg} = call_tool(Tools.CrmDeleteInteraction, %{id: id})
    assert msg =~ "not found"
  end

  test "notes: add, update, delete via the tools" do
    assert {:ok, note} =
             call_tool(Tools.CrmAddNote, %{
               contact_uid: @uid,
               contact_name: @name,
               body: "vegetarian",
               pinned: true
             })

    assert note["pinned"] == true

    assert {:ok, updated} =
             call_tool(Tools.CrmUpdateNote, %{id: note["id"], body: "vegan", pinned: false})

    assert updated["body"] == "vegan"
    assert updated["pinned"] == false

    assert {:error, msg} = call_tool(Tools.CrmUpdateNote, %{id: note["id"]})
    assert msg =~ "body and/or pinned"

    assert {:ok, %{"deleted" => true}} = call_tool(Tools.CrmDeleteNote, %{id: note["id"]})
    assert {:error, _} = call_tool(Tools.CrmDeleteNote, %{id: note["id"]})
  end

  test "get_profile: the full picture; contact details degrade without CardDAV" do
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

    assert {:error, msg} = call_tool(Tools.CrmGetProfile, %{contact_uid: "uid-nobody"})
    assert msg =~ "no CRM records"

    log!()
    {:ok, _} = call_tool(Tools.CrmAddNote, %{contact_uid: @uid, body: "note"})

    assert {:ok, profile} = call_tool(Tools.CrmGetProfile, %{contact_uid: @uid})
    assert profile["name"] == @name
    assert profile["interaction_count"] == 1
    assert [%{"body" => "note"}] = profile["notes"]
    refute Map.has_key?(profile, "contact_skipped")

    assert {:ok, enriched} =
             call_tool(Tools.CrmGetProfile, %{contact_uid: @uid, include_contact_details: true})

    assert is_binary(enriched["contact_skipped"])
  end

  test "list_contacts wraps the index and honors q" do
    log!()
    log!(%{contact_uid: "uid-tool-ben", contact_name: "Ben Toolside", kind: "email"})

    assert {:ok, %{"contacts" => [_, _], "count" => 2}} = call_tool(Tools.CrmListContacts, %{})

    assert {:ok, %{"contacts" => [%{"name" => @name}], "count" => 1}} =
             call_tool(Tools.CrmListContacts, %{q: "anna"})
  end

  test "search wraps FTS hits in {results, count}" do
    log!(%{summary: "talked about sourdough starters"})

    assert {:ok, %{"results" => [hit], "count" => 1}} =
             call_tool(Tools.CrmSearch, %{query: "sourdough"})

    assert hit["type"] == "interaction"
    assert hit["contact"] == @name

    assert {:error, msg} = call_tool(Tools.CrmSearch, %{query: "   "})
    assert msg =~ "query is required"
  end

  test "set_cadence sets, clear:true clears, get_overdue reports" do
    assert {:ok, %{"interval_days" => 30}} =
             call_tool(Tools.CrmSetCadence, %{
               contact_uid: @uid,
               contact_name: @name,
               interval_days: 30
             })

    # never contacted -> immediately overdue
    assert {:ok, %{"overdue" => [nudge], "count" => 1}} = call_tool(Tools.CrmGetOverdue, %{})
    assert nudge["contact_uid"] == @uid
    assert nudge["never_contacted"] == true

    assert {:ok, %{"cleared" => true}} =
             call_tool(Tools.CrmSetCadence, %{contact_uid: @uid, clear: true})

    assert {:ok, %{"overdue" => [], "count" => 0}} = call_tool(Tools.CrmGetOverdue, %{})

    assert {:error, msg} = call_tool(Tools.CrmSetCadence, %{contact_uid: @uid, clear: true})
    assert msg =~ "no cadence"

    assert {:error, msg} = call_tool(Tools.CrmSetCadence, %{contact_uid: @uid})
    assert msg =~ "interval_days"
  end

  test "tag_contact / untag_contact round-trip with normalization" do
    assert {:ok, tagged} =
             call_tool(Tools.CrmTagContact, %{
               contact_uid: @uid,
               contact_name: @name,
               tag: " Family "
             })

    assert tagged["tag"] == "family"
    assert tagged["added"] == true
    assert tagged["tags"] == ["family"]

    assert {:ok, %{"tags" => []}} =
             call_tool(Tools.CrmUntagContact, %{contact_uid: @uid, tag: "FAMILY"})

    assert {:error, msg} = call_tool(Tools.CrmUntagContact, %{contact_uid: @uid, tag: "family"})
    assert msg =~ "no tag"
  end

  test "list_orphans uses the live-contacts seam; CardDAV failure is an error envelope" do
    log!()

    Application.put_env(:mcp, :crm_live_contacts, fn -> {:ok, []} end)
    on_exit(fn -> Application.delete_env(:mcp, :crm_live_contacts) end)

    assert {:ok, %{"orphans" => [orphan], "count" => 1}} = call_tool(Tools.CrmListOrphans, %{})
    assert orphan["contact_uid"] == @uid

    Application.put_env(:mcp, :crm_live_contacts, fn -> {:error, "boom"} end)
    assert {:error, msg} = call_tool(Tools.CrmListOrphans, %{})
    assert msg =~ "cannot check against CardDAV"
  end

  test "relink_contact and forget_contact" do
    log!()

    assert {:ok, relinked} =
             call_tool(Tools.CrmRelinkContact, %{
               old_uid: @uid,
               new_uid: "uid-tool-anna-v2",
               new_name: "Anna V2"
             })

    assert relinked["interactions_moved"] == 1
    assert relinked["name"] == "Anna V2"

    assert {:ok, forgotten} =
             call_tool(Tools.CrmForgetContact, %{contact_uid: "uid-tool-anna-v2"})

    assert forgotten["interactions_deleted"] == 1
    assert {:ok, %{"count" => 0}} = call_tool(Tools.CrmListContacts, %{})
  end

  test "list_chat_activity returns only confirmed metadata aggregates" do
    Mcp.Repos.Crm.query!("INSERT INTO crm_contacts (uid, display_name) VALUES (?, ?)", [
      @uid,
      @name
    ])

    %{rows: [[identity_id]]} =
      Mcp.Repos.Crm.query!(
        """
        INSERT INTO crm_external_identities (
          account_hash, network, peer_hash, status, contact_uid,
          first_seen_at, last_seen_at, confirmed_at
        ) VALUES (?, 'telegram', ?, 'confirmed', ?, ?, ?, ?) RETURNING id
        """,
        [
          String.duplicate("b", 64),
          String.duplicate("c", 64),
          @uid,
          "2026-08-08T08:00:00Z",
          "2026-08-08T09:00:00Z",
          "2026-08-08T10:00:00Z"
        ]
      )

    Mcp.Repos.Crm.query!(
      """
      INSERT INTO crm_chat_activity_days (
        identity_id, local_date, bucket_timezone, first_at_utc, last_at_utc,
        inbound_count, outbound_count, accepted_order
      ) VALUES (?, '2026-08-08', 'Europe/Berlin', '2026-08-08T08:00:00Z', '2026-08-08T09:00:00Z', 2, 1, 1)
      """,
      [identity_id]
    )

    assert {:ok, %{"activity" => [row], "count" => 1, "truncated" => false}} =
             call_tool(Tools.CrmListChatActivity, %{network: "telegram"})

    assert row["contact_uid"] == @uid
    assert row["inbound_count"] == 2
    refute Map.has_key?(row, "peer_id")
    refute Map.has_key?(row, "summary")

    Mcp.Repos.Crm.query!(
      """
      WITH RECURSIVE seq(n) AS (
        VALUES(1)
        UNION ALL
        SELECT n + 1 FROM seq WHERE n < 500
      )
      INSERT INTO crm_chat_activity_days (
        identity_id, local_date, bucket_timezone, first_at_utc, last_at_utc,
        inbound_count, outbound_count, accepted_order
      )
      SELECT ?,
             date('2024-01-01', '+' || n || ' days'),
             'Europe/Berlin',
             strftime('%Y-%m-%dT08:00:00.000000Z', '2024-01-01', '+' || n || ' days'),
             strftime('%Y-%m-%dT09:00:00.000000Z', '2024-01-01', '+' || n || ' days'),
             1, 1, n + 1
      FROM seq
      """,
      [identity_id]
    )

    assert {:ok, %{"activity" => rows, "count" => 500, "truncated" => true}} =
             call_tool(Tools.CrmListChatActivity, %{network: "telegram"})

    assert length(rows) == 500
  end

  test "derived annotations: reads are read-only, deletes + forget are destructive" do
    assert Tools.CrmGetProfile.annotations()["readOnlyHint"] == true
    assert Tools.CrmGetOverdue.annotations()["readOnlyHint"] == true
    assert Tools.CrmListChatActivity.annotations()["readOnlyHint"] == true
    assert Tools.CrmDeleteNote.annotations()["destructiveHint"] == true
    assert Tools.CrmForgetContact.annotations()["destructiveHint"] == true
    assert Tools.CrmLogInteraction.annotations()["readOnlyHint"] == false
  end
end
