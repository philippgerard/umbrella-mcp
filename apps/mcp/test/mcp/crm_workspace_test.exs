defmodule Mcp.Crm.WorkspaceTestContacts do
  @moduledoc false

  def list_contacts_complete(opts) do
    if pid = Application.get_env(:mcp, :crm_workspace_test_pid) do
      send(pid, {:workspace_contacts_called, opts})
    end

    case Application.fetch_env!(:mcp, :crm_workspace_test_contacts_result) do
      {:raise, message} -> raise message
      {:fun, fun} when is_function(fun, 1) -> fun.(opts)
      result -> result
    end
  end
end

defmodule Mcp.CrmWorkspaceTest do
  use ExUnit.Case, async: false

  alias Mcp.Crm
  alias Mcp.Crm.DirectorySnapshot
  alias Mcp.Crm.Workspace
  alias Mcp.Contacts
  alias Mcp.Repos.Crm, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)

    previous_module = Application.get_env(:mcp, :crm_workspace_contacts_module)
    previous_result = Application.get_env(:mcp, :crm_workspace_test_contacts_result)
    previous_pid = Application.get_env(:mcp, :crm_workspace_test_pid)
    previous_ttl = Application.get_env(:mcp, :crm_directory_snapshot_ttl_ms)

    previous_fetch_timeout =
      Application.get_env(:mcp, :crm_directory_snapshot_fetch_timeout_ms)

    previous_carddav =
      Map.new(
        [:carddav_base_url, :carddav_username, :carddav_password, :carddav_request],
        fn key ->
          {key, Application.get_env(:mcp, key)}
        end
      )

    Application.put_env(:mcp, :crm_workspace_contacts_module, Mcp.Crm.WorkspaceTestContacts)
    Application.put_env(:mcp, :crm_workspace_test_contacts_result, {:ok, []})
    Application.put_env(:mcp, :crm_workspace_test_pid, self())
    Application.put_env(:mcp, :crm_directory_snapshot_ttl_ms, 30_000)
    Application.put_env(:mcp, :crm_directory_snapshot_fetch_timeout_ms, 30_000)
    DirectorySnapshot.invalidate()

    on_exit(fn ->
      DirectorySnapshot.invalidate()
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      restore_env(:crm_workspace_contacts_module, previous_module)
      restore_env(:crm_workspace_test_contacts_result, previous_result)
      restore_env(:crm_workspace_test_pid, previous_pid)
      restore_env(:crm_directory_snapshot_ttl_ms, previous_ttl)
      restore_env(:crm_directory_snapshot_fetch_timeout_ms, previous_fetch_timeout)
      Enum.each(previous_carddav, fn {key, value} -> restore_env(key, value) end)
    end)

    :ok
  end

  test "list_contacts returns exact local totals with default and maximum bounds" do
    Enum.each(1..105, fn index ->
      track_contact!(
        "uid-#{index}",
        "Contact #{String.pad_leading(Integer.to_string(index), 3, "0")}"
      )
    end)

    assert {:ok, default_page} = Workspace.list_contacts()
    assert length(default_page.contacts) == 50
    assert default_page.total == 105
    assert default_page.truncated

    assert {:ok, maximum_page} = Workspace.list_contacts(%{limit: 10_000})
    assert length(maximum_page.contacts) == 100
    assert maximum_page.total == 105
    assert maximum_page.truncated

    assert {:ok, filtered} = Workspace.list_contacts(%{q: "Contact 105"})
    assert filtered.total == 1
    assert [%{"contact_uid" => "uid-105"}] = filtered.contacts
    refute filtered.truncated
  end

  test "list_contacts rejects invalid or longer than 256-character queries" do
    assert {:ok, _page} = Workspace.list_contacts(%{q: String.duplicate("ä", 256)})
    assert {:error, "invalid_query"} = Workspace.list_contacts(%{q: String.duplicate("ä", 257)})
    assert {:error, "invalid_query"} = Workspace.list_contacts(%{q: <<255>>})
  end

  test "get_contact bounds every history list and reports exact totals" do
    Enum.each(1..3, fn index ->
      assert {:ok, _interaction} =
               Crm.log_interaction(%{
                 contact_uid: "uid-anna",
                 contact_name: "Anna Local",
                 kind: "met",
                 summary: "interaction #{index}",
                 occurred_on: "2026-02-0#{index}"
               })
    end)

    Enum.each(["first", "second"], fn body ->
      assert {:ok, _note} = Crm.add_note(%{contact_uid: "uid-anna", body: body})
    end)

    Repo.query!(
      "INSERT INTO crm_notes (contact_uid, body, pinned) VALUES ('uid-anna', ?, 0)",
      [String.duplicate("n", 8_100)]
    )

    assert {:ok, _cadence} =
             Crm.set_cadence(%{contact_uid: "uid-anna", interval_days: 30})

    identity_id = confirmed_identity!("uid-anna")

    Enum.each(1..3, fn index ->
      day = "2026-03-0#{index}"
      chat_day!(identity_id, day, index)
    end)

    assert {:ok, contact} =
             Workspace.get_contact("uid-anna", %{
               interaction_limit: 2,
               note_limit: 2,
               chat_limit: 2
             })

    assert contact["name"] == "Anna Local"
    assert contact["interaction_count"] == 3
    assert length(contact["interactions"]) == 2
    assert contact["interactions_truncated"]

    assert contact["interactions"]
           |> hd()
           |> Map.keys()
           |> Enum.sort() ==
             ~w(id kind occurred_on summary summary_truncated)

    assert contact["note_count"] == 3
    assert length(contact["notes"]) == 2
    assert contact["notes_truncated"]
    assert Enum.any?(contact["notes"], & &1["body_truncated"])

    assert contact["notes"]
           |> hd()
           |> Map.keys()
           |> Enum.sort() ==
             ~w(body body_truncated created_at id pinned updated_at)

    assert contact["chat_activity_day_count"] == 3
    assert length(contact["chat_activity"]) == 2
    assert contact["chat_activity_truncated"]

    assert contact["chat_activity"]
           |> hd()
           |> Map.keys()
           |> Enum.sort() ==
             ~w(inbound_count local_date network outbound_count)

    assert contact["last_contacted_on"] == "2026-03-03"
    assert contact["cadence"] == %{"interval_days" => 30, "snoozed_until" => nil}

    assert {:error, "contact_not_found"} = Workspace.get_contact("missing")
  end

  test "contact_points exposes only bounded allowlisted CardDAV fields" do
    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{
           "uid" => "card-anna",
           "name" => "Anna CardDAV",
           "given_name" => "Anna",
           "family_name" => "Example",
           "org" => "Example Org",
           "birthday" => "--0101",
           "emails" => Enum.map(1..25, &"anna#{&1}@example.test"),
           "phones" => ["+1 202 555 0100"],
           "impps" => [
             %{
               "service" => "Signal",
               "username" => "anna.42",
               "uri" => "signal:anna.42",
               "user_id" => "must-not-leak"
             }
           ],
           "social_profiles" => [%{"service" => "Mastodon", "username" => "anna"}],
           "addressbook" => "Personal",
           "note" => "private vCard note",
           "href" => "https://carddav.example.test/private/card.vcf",
           "etag" => "private-etag",
           "unknown" => "private-unknown"
         }
       ]}
    )

    assert {:ok, contact} = Workspace.contact_points("card-anna")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    snapshot_contact = DirectorySnapshot |> :sys.get_state() |> Map.fetch!(:contacts) |> hd()

    assert snapshot_contact |> Map.keys() |> Enum.sort() ==
             ~w(addressbook birthday emails emails_incomplete family_name given_name impps impps_incomplete name org phones phones_incomplete social_profiles social_profiles_incomplete uid)

    snapshot_inspection = inspect(:sys.get_state(DirectorySnapshot))
    refute snapshot_inspection =~ "private vCard note"
    refute snapshot_inspection =~ "private-etag"
    refute snapshot_inspection =~ "private-unknown"

    assert {:ok, "https://carddav.example.test/private/card.vcf"} =
             DirectorySnapshot.resolve_contact_href("card-anna")

    assert Map.keys(contact) |> Enum.sort() ==
             ~w(addressbook birthday contact_points_incomplete contact_points_truncated contact_uid emails emails_count emails_incomplete emails_truncated family_name given_name impps impps_count impps_incomplete impps_truncated name org phones phones_count phones_incomplete phones_truncated social_profiles social_profiles_count social_profiles_incomplete social_profiles_truncated)

    assert length(contact["emails"]) == 20
    assert contact["emails_count"] == 25
    assert contact["emails_truncated"]
    assert contact["contact_points_truncated"]

    assert contact["impps"] == [
             %{"service" => "Signal", "uri" => "signal:anna.42", "username" => "anna.42"}
           ]

    refute Map.has_key?(contact, "note")
    refute Map.has_key?(contact, "href")
    refute Map.has_key?(contact, "etag")

    Application.put_env(:mcp, :crm_workspace_test_contacts_result, {:ok, []})
    DirectorySnapshot.invalidate()
    assert {:error, "contact_not_found"} = Workspace.contact_points("card-anna")

    Application.put_env(:mcp, :crm_workspace_test_contacts_result, {:raise, "provider detail"})
    DirectorySnapshot.invalidate()
    assert {:error, "contact_directory_unavailable"} = Workspace.contact_points("card-anna")
  end

  test "the supervised directory snapshot is reused, invalidated, and never caches failures" do
    assert DirectorySnapshot in Mcp.Application.children()

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "snapshot-a", "name" => "Snapshot A"}]}
    )

    assert {:ok, %{"name" => "Snapshot A"}} = Workspace.contact_points("snapshot-a")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    assert {:ok, _page} = Workspace.list_directory(%{q: "Snapshot A"})
    refute_received {:workspace_contacts_called, _opts}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "snapshot-b", "name" => "Snapshot B"}]}
    )

    assert {:ok, cached_page} = Workspace.list_directory(%{q: "Snapshot A"})
    assert [%{"contact_uid" => "snapshot-a"}] = cached_page.contacts
    refute_received {:workspace_contacts_called, _opts}

    assert {:ok, refreshed_page} = Workspace.list_directory(%{q: "Snapshot B", fresh: true})
    assert [%{"contact_uid" => "snapshot-b"}] = refreshed_page.contacts
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "snapshot-c", "name" => "Snapshot C"}]}
    )

    Application.put_env(:mcp, :carddav_base_url, "https://changed.example.test/dav/")
    assert {:ok, %{"name" => "Snapshot C"}} = Workspace.contact_points("snapshot-c")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "snapshot-d", "name" => "Snapshot D"}]}
    )

    DirectorySnapshot.invalidate()
    assert {:ok, %{"name" => "Snapshot D"}} = Workspace.contact_points("snapshot-d")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:error, "private provider failure"}
    )

    DirectorySnapshot.invalidate()
    assert {:error, "contact_directory_unavailable"} = Workspace.contact_points("missing")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    assert {:error, "contact_directory_unavailable"} = Workspace.contact_points("missing")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
  end

  test "directory snapshot target resolution is private, unique, uncapped, and invalidated" do
    href = "https://dav.example.test/contacts/target.vcf"

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "target", "name" => "Target", "href" => href}]}
    )

    assert {:ok, [public_contact], false} = DirectorySnapshot.fetch()
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    refute Map.has_key?(public_contact, "href")
    assert {:ok, ^href} = DirectorySnapshot.resolve_contact_href("target")
    refute_received {:workspace_contacts_called, _opts}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "next", "name" => "Next", "href" => href <> ".next"}]}
    )

    Application.put_env(:mcp, :carddav_base_url, "https://changed.example.test/dav/")

    assert {:error, "contact_target_unavailable"} =
             DirectorySnapshot.resolve_contact_href("target")

    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{"uid" => "duplicate", "href" => href},
         %{"uid" => "duplicate", "href" => href <> ".other"}
       ]}
    )

    DirectorySnapshot.invalidate()

    assert {:error, "contact_target_unavailable"} =
             DirectorySnapshot.resolve_contact_href("duplicate")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{"uid" => "partially-targeted", "href" => href},
         %{"uid" => "partially-targeted"}
       ]}
    )

    DirectorySnapshot.invalidate()

    assert {:error, "contact_target_unavailable"} =
             DirectorySnapshot.resolve_contact_href("partially-targeted")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "unsafe", "href" => "https://dav.example.test/a\nb.vcf"}]}
    )

    DirectorySnapshot.invalidate()

    assert {:error, "contact_target_unavailable"} =
             DirectorySnapshot.resolve_contact_href("unsafe")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "relative", "href" => "relative.vcf"}]}
    )

    DirectorySnapshot.invalidate()

    assert {:error, "contact_target_unavailable"} =
             DirectorySnapshot.resolve_contact_href("relative")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       for index <- 1..5_001 do
         %{"uid" => "capped-#{index}", "href" => href <> ".#{index}"}
       end}
    )

    DirectorySnapshot.invalidate()

    assert {:error, "contact_directory_bounded"} =
             DirectorySnapshot.resolve_contact_href("capped-1")
  end

  test "forced target resolution bypasses a warm successful snapshot" do
    first_href = "https://dav.example.test/contacts/first.vcf"
    second_href = "https://dav.example.test/contacts/second.vcf"

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "target", "href" => first_href}]}
    )

    assert {:ok, ^first_href} = DirectorySnapshot.resolve_contact_href("target")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "target", "href" => second_href}]}
    )

    assert {:ok, ^first_href} = DirectorySnapshot.resolve_contact_href("target")
    refute_received {:workspace_contacts_called, _opts}

    assert {:ok, ^second_href} = DirectorySnapshot.resolve_contact_href("target", force: true)
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
  end

  test "a successful CardDAV write invalidates the directory snapshot" do
    base = "https://dav.example.test/contacts/"
    Application.put_env(:mcp, :carddav_base_url, base)
    Application.put_env(:mcp, :carddav_username, "user")
    Application.put_env(:mcp, :carddav_password, "password")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "before-write", "name" => "Before Write"}]}
    )

    assert {:ok, _contact} = Workspace.contact_points("before-write")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "after-write", "name" => "After Write"}]}
    )

    Application.put_env(:mcp, :carddav_request, fn :put, _url, _headers, _body ->
      {:ok, %Finch.Response{status: 204, headers: [{"etag", ~s("v2")}], body: ""}}
    end)

    vcard = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:before-write\r\nFN:Before Write\r\nEND:VCARD\r\n"

    assert {:ok, %{"updated" => true}} =
             Contacts.put_contact(base <> "before-write.vcf", ~s("v1"), vcard)

    assert {:ok, %{"name" => "After Write"}} = Workspace.contact_points("after-write")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
  end

  test "parallel directory snapshot misses perform one strict provider fetch" do
    parent = self()
    release_ref = make_ref()

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:fun,
       fn opts ->
         send(parent, {:snapshot_loader_started, self(), opts})

         receive do
           {:release_snapshot, ^release_ref} ->
             {:ok, [%{"uid" => "single-flight", "name" => "Single Flight"}]}
         end
       end}
    )

    DirectorySnapshot.invalidate()
    first = Task.async(fn -> Workspace.contact_points("single-flight") end)
    assert_receive {:snapshot_loader_started, loader, %{limit: 5_001}}

    second =
      Task.async(fn ->
        send(parent, :second_snapshot_call_started)
        Workspace.contact_points("single-flight")
      end)

    assert_receive :second_snapshot_call_started
    send(loader, {:release_snapshot, release_ref})

    assert {:ok, %{"contact_uid" => "single-flight"}} = Task.await(first)
    assert {:ok, %{"contact_uid" => "single-flight"}} = Task.await(second)
    refute_receive {:snapshot_loader_started, _loader, _opts}
  end

  test "directory snapshot deadline fails all waiters, ignores late results, and permits retry" do
    parent = self()
    release_ref = make_ref()
    Application.put_env(:mcp, :crm_directory_snapshot_fetch_timeout_ms, 500)

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:fun,
       fn opts ->
         send(parent, {:deadline_loader_started, self(), opts})

         receive do
           {:release_deadline_loader, ^release_ref} ->
             {:ok, [%{"uid" => "too-late", "name" => "Too Late"}]}
         end
       end}
    )

    DirectorySnapshot.invalidate()
    first = Task.async(fn -> Workspace.contact_points("too-late") end)
    assert_receive {:deadline_loader_started, loader, %{limit: 5_001}}
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    loader_monitor = Process.monitor(loader)

    snapshot_pid = Process.whereis(DirectorySnapshot)
    on_exit(fn -> :erlang.trace(snapshot_pid, false, [:receive]) end)
    assert 1 = :erlang.trace(snapshot_pid, true, [:receive])

    second = Task.async(fn -> Workspace.contact_points("too-late") end)

    assert_receive {:trace, ^snapshot_pid, :receive,
                    {:"$gen_call", {_caller, _tag}, {:fetch, false}}}

    assert 1 = :erlang.trace(snapshot_pid, false, [:receive])
    inflight_ref = :sys.get_state(DirectorySnapshot).inflight.ref

    assert {:error, "contact_directory_unavailable"} = Task.await(first, 1_000)
    assert {:error, "contact_directory_unavailable"} = Task.await(second, 1_000)
    assert_receive {:DOWN, ^loader_monitor, :process, ^loader, :killed}

    send(
      DirectorySnapshot,
      {inflight_ref, {:ok, [%{"uid" => "late-result", "name" => "Late Result"}], false}}
    )

    assert %{contacts: nil, inflight: nil} = :sys.get_state(DirectorySnapshot)

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "retry", "name" => "Retry"}]}
    )

    assert {:ok, %{"contact_uid" => "retry"}} = Workspace.contact_points("retry")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
  end

  test "a normal read joins an in-flight forced refresh instead of returning the old cache" do
    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "cached", "name" => "Cached Contact"}]}
    )

    assert {:ok, cached_page} = Workspace.list_directory(%{q: "Cached Contact"})
    assert [%{"contact_uid" => "cached"}] = cached_page.contacts
    assert_received {:workspace_contacts_called, %{limit: 5_001}}

    parent = self()
    release_ref = make_ref()

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:fun,
       fn opts ->
         send(parent, {:forced_refresh_started, self(), opts})

         receive do
           {:release_forced_refresh, ^release_ref} ->
             {:ok, [%{"uid" => "refreshed", "name" => "Refreshed Contact"}]}
         end
       end}
    )

    forced =
      Task.async(fn ->
        Workspace.list_directory(%{q: "Refreshed Contact", fresh: true})
      end)

    assert_receive {:forced_refresh_started, loader, %{limit: 5_001}}

    snapshot_pid = Process.whereis(DirectorySnapshot)
    on_exit(fn -> :erlang.trace(snapshot_pid, false, [:receive]) end)
    assert 1 = :erlang.trace(snapshot_pid, true, [:receive])

    normal = Task.async(fn -> Workspace.list_directory(%{q: "Refreshed Contact"}) end)

    assert_receive {:trace, ^snapshot_pid, :receive,
                    {:"$gen_call", {normal_pid, _tag}, {:fetch, false}}}

    assert normal_pid == normal.pid
    assert 1 = :erlang.trace(snapshot_pid, false, [:receive])
    send(loader, {:release_forced_refresh, release_ref})

    assert {:ok, forced_page} = Task.await(forced)
    assert [%{"contact_uid" => "refreshed"}] = forced_page.contacts

    assert {:ok, normal_page} = Task.await(normal)
    assert [%{"contact_uid" => "refreshed"}] = normal_page.contacts
    refute_received {:forced_refresh_started, _loader, _opts}
  end

  test "directory invalidation stays responsive during provider IO and rejects the stale generation" do
    parent = self()

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:fun,
       fn opts ->
         send(parent, {:blocked_snapshot_loader, self(), opts})

         receive do
           :never_release -> {:ok, []}
         end
       end}
    )

    DirectorySnapshot.invalidate()
    caller = Task.async(fn -> Workspace.contact_points("stale") end)
    assert_receive {:blocked_snapshot_loader, loader, %{limit: 5_001}}
    loader_monitor = Process.monitor(loader)

    assert :ok = DirectorySnapshot.invalidate()
    assert {:error, "contact_directory_unavailable"} = Task.await(caller)
    assert_receive {:DOWN, ^loader_monitor, :process, ^loader, _reason}

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "fresh", "name" => "Fresh"}]}
    )

    assert {:ok, %{"name" => "Fresh"}} = Workspace.contact_points("fresh")
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
  end

  test "a contact outside the strict snapshot capacity is unknown rather than absent" do
    contacts =
      Enum.map(1..5_002, fn index ->
        %{"uid" => "capacity-#{index}", "name" => "Capacity #{index}"}
      end)

    Application.put_env(:mcp, :crm_workspace_test_contacts_result, {:ok, contacts})

    assert {:error, "contact_directory_bounded"} =
             Workspace.contact_points("capacity-5002")

    assert :sys.get_state(DirectorySnapshot).source_truncated?
    assert length(:sys.get_state(DirectorySnapshot).contacts) == 5_001
  end

  test "oversized contact-point locators are omitted with separate incomplete truth" do
    oversized = String.duplicate("x", 513)

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{
           "uid" => "unsafe-locator",
           "name" => "Safe Display Name",
           "emails" => ["safe@example.test", oversized],
           "phones" => ["+12025550100", "unsafe\u200Bphone"]
         }
       ]}
    )

    assert {:ok, contact} = Workspace.contact_points("unsafe-locator")
    assert contact["emails"] == ["safe@example.test"]
    assert contact["emails_count"] == 1
    refute contact["emails_truncated"]
    assert contact["emails_incomplete"]
    assert contact["phones"] == ["+12025550100"]
    assert contact["phones_count"] == 1
    refute contact["phones_truncated"]
    assert contact["phones_incomplete"]
    refute contact["contact_points_truncated"]
    assert contact["contact_points_incomplete"]
    refute inspect(:sys.get_state(DirectorySnapshot)) =~ oversized
  end

  test "list_directory merges CardDAV rows with local summaries and sorts the bounded result" do
    assert {:ok, _} =
             Crm.log_interaction(%{
               contact_uid: "card-alpha",
               contact_name: "Alpha Local",
               kind: "call",
               summary: "catch up"
             })

    assert {:ok, _} =
             Crm.add_note(%{
               contact_uid: "local-charlie",
               contact_name: "Charlie Local",
               body: "local relationship note"
             })

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{"uid" => "card-beta", "name" => "Beta Remote", "emails" => ["b@example.test"]},
         %{"uid" => "card-alpha", "name" => "Alpha Remote", "phones" => ["+49 30 1"]}
       ]}
    )

    assert {:ok, page} = Workspace.list_directory(%{limit: 10})
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    assert page.carddav == :available
    assert page.error == nil
    assert page.total == 3
    assert page.total_lower_bound == 3
    assert page.offset == 0
    assert page.limit == 10
    refute page.truncated
    refute page.bounded_truncated

    assert Enum.map(page.contacts, & &1["name"]) == [
             "Alpha Remote",
             "Beta Remote",
             "Charlie Local"
           ]

    alpha = Enum.find(page.contacts, &(&1["contact_uid"] == "card-alpha"))
    beta = Enum.find(page.contacts, &(&1["contact_uid"] == "card-beta"))
    charlie = Enum.find(page.contacts, &(&1["contact_uid"] == "local-charlie"))

    assert alpha["tracked"]
    assert alpha["interaction_count"] == 1
    refute alpha["carddav_fields_loaded"]
    refute beta["tracked"]
    refute beta["carddav_fields_loaded"]
    assert charlie["tracked"]
    refute charlie["carddav_fields_loaded"]

    assert beta |> Map.keys() |> Enum.sort() ==
             ~w(addressbook birthday cadence carddav_fields_loaded chat_activity_day_count contact_uid family_name given_name interaction_count last_contacted_on name note_count org tag_count tags tags_truncated tracked)

    assert {:ok, detail} = Workspace.contact_points("card-beta")
    assert detail["emails"] == ["b@example.test"]
    refute_received {:workspace_contacts_called, _opts}
  end

  test "list_directory filters CRM and CardDAV sources before search and pagination" do
    track_contact!("shared-person", "Shared Local Person")
    track_contact!("local-person", "Local Person")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{"uid" => "shared-person", "name" => "Shared Remote Person"},
         %{"uid" => "remote-person", "name" => "Remote Person"}
       ]}
    )

    assert {:ok, crm_page} =
             Workspace.list_directory(%{source: "crm", q: "person", offset: 1, limit: 1})

    assert crm_page.source == :crm
    assert crm_page.carddav == :not_requested
    assert crm_page.error == nil
    assert crm_page.total == 2
    assert crm_page.total_lower_bound == 2
    refute crm_page.truncated
    refute crm_page.bounded_truncated

    assert [%{"contact_uid" => "shared-person", "name" => "Shared Local Person"}] =
             crm_page.contacts

    refute_received {:workspace_contacts_called, _opts}

    assert {:ok, carddav_page} =
             Workspace.list_directory(%{source: :carddav, q: "person", limit: 1})

    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    assert carddav_page.source == :carddav
    assert carddav_page.carddav == :available
    assert carddav_page.total == 2
    assert carddav_page.total_lower_bound == 2
    assert carddav_page.truncated
    refute carddav_page.bounded_truncated
    assert [%{"contact_uid" => "remote-person", "tracked" => false}] = carddav_page.contacts

    assert {:ok, carddav_shared_page} =
             Workspace.list_directory(%{source: :carddav, q: "person", offset: 1, limit: 1})

    assert carddav_shared_page.total == 2

    assert [%{"contact_uid" => "shared-person", "name" => "Shared Remote Person"}] =
             carddav_shared_page.contacts

    refute_received {:workspace_contacts_called, _opts}

    assert {:ok, all_page} =
             Workspace.list_directory(%{source: "all", q: "person", offset: 2, limit: 1})

    assert all_page.source == :all
    assert all_page.carddav == :available
    assert all_page.total == 3
    assert all_page.total_lower_bound == 3
    refute all_page.truncated
    refute all_page.bounded_truncated

    assert [%{"contact_uid" => "shared-person", "name" => "Shared Remote Person"}] =
             all_page.contacts

    refute_received {:workspace_contacts_called, _opts}
  end

  test "list_directory keeps source truth when CardDAV is unavailable" do
    track_contact!("local-only", "Local Only")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:error, "private provider failure"}
    )

    assert {:ok, crm_page} = Workspace.list_directory(%{source: :crm})
    assert crm_page.source == :crm
    assert crm_page.carddav == :not_requested
    assert crm_page.error == nil
    assert crm_page.total == 1
    refute crm_page.bounded_truncated
    assert [%{"contact_uid" => "local-only"}] = crm_page.contacts
    refute_received {:workspace_contacts_called, _opts}

    assert {:ok, carddav_page} = Workspace.list_directory(%{source: :carddav})
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    assert carddav_page.source == :carddav
    assert carddav_page.carddav == :unavailable
    assert carddav_page.error == "contact_directory_unavailable"
    assert carddav_page.contacts == []
    assert carddav_page.total == nil
    assert carddav_page.total_lower_bound == 0
    refute carddav_page.truncated
    assert carddav_page.bounded_truncated
    refute inspect(carddav_page) =~ "private provider failure"

    assert {:ok, all_page} = Workspace.list_directory(%{source: :all})
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    assert all_page.source == :all
    assert all_page.carddav == :unavailable
    assert all_page.error == "contact_directory_unavailable"
    assert all_page.total == nil
    assert all_page.total_lower_bound == 1
    assert all_page.bounded_truncated
    assert [%{"contact_uid" => "local-only"}] = all_page.contacts
  end

  test "list_directory rejects unknown sources" do
    for source <- ["provider", :provider, 1, false] do
      assert {:error, "invalid_source"} = Workspace.list_directory(%{source: source})
    end

    refute_received {:workspace_contacts_called, _opts}
  end

  test "list_directory marks CardDAV failures and returns only the bounded local fallback" do
    track_contact!("local-only", "Local Only")

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:error, "private provider failure"}
    )

    assert {:ok, page} = Workspace.list_directory()
    assert page.carddav == :unavailable
    assert page.error == "contact_directory_unavailable"
    assert page.total == nil
    assert page.total_lower_bound == 1
    assert page.bounded_truncated
    assert [%{"contact_uid" => "local-only", "carddav_fields_loaded" => false}] = page.contacts
    refute inspect(page) =~ "private provider failure"
  end

  test "list_directory pages and searches beyond the first 100 rows without losing tracked state" do
    Enum.each(1..150, fn index ->
      track_contact!(
        "card-#{index}",
        "Local #{String.pad_leading(Integer.to_string(index), 3, "0")}"
      )
    end)

    remote_contacts =
      Enum.map(1..150, fn index ->
        %{
          "uid" => "card-#{index}",
          "name" => "Remote #{String.pad_leading(Integer.to_string(index), 3, "0")}"
        }
      end)

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, remote_contacts}
    )

    assert {:ok, page} = Workspace.list_directory(%{offset: 120, limit: 10})
    assert_received {:workspace_contacts_called, %{limit: 5_001}}
    assert page.total == 150
    assert page.total_lower_bound == 150
    assert page.offset == 120
    assert page.limit == 10
    assert page.truncated
    refute page.bounded_truncated

    assert Enum.map(page.contacts, & &1["name"]) ==
             Enum.map(121..130, fn index ->
               "Remote #{String.pad_leading(Integer.to_string(index), 3, "0")}"
             end)

    assert Enum.all?(page.contacts, & &1["tracked"])

    assert {:ok, search} = Workspace.list_directory(%{q: "Remote 150", limit: 5})
    assert search.total == 1
    assert search.total_lower_bound == 1
    assert [%{"contact_uid" => "card-150", "tracked" => true}] = search.contacts
  end

  test "list_directory exposes the source bound instead of claiming a false total" do
    remote_contacts =
      Enum.map(1..5_001, fn index ->
        %{
          "uid" => "remote-#{index}",
          "name" => "Remote #{String.pad_leading(Integer.to_string(index), 4, "0")}"
        }
      end)

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, remote_contacts}
    )

    assert {:ok, page} = Workspace.list_directory(%{offset: 4_990, limit: 100})
    assert page.total == nil
    assert page.total_lower_bound == 5_000
    assert page.bounded_truncated
    refute page.truncated
    assert length(page.contacts) == 10
  end

  test "a remote row beyond the bounded local membership set has unknown relationship state" do
    Enum.each(1..5_001, fn index ->
      track_contact!(
        "local-bound-#{index}",
        "Local #{String.pad_leading(Integer.to_string(index), 4, "0")}"
      )
    end)

    assert {:ok, %{total: 5_001, contacts: [_]}} = Workspace.list_contacts(%{limit: 1})

    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok, [%{"uid" => "remote-unknown", "name" => "000 Remote Unknown"}]}
    )

    assert {:ok, page} = Workspace.list_directory(%{q: "Remote Unknown", limit: 1})
    assert page.bounded_truncated

    assert [remote] = page.contacts
    assert remote["contact_uid"] == "remote-unknown"
    assert remote["tracked"] == nil
    assert remote["interaction_count"] == nil
    assert remote["note_count"] == nil
    assert remote["chat_activity_day_count"] == nil
    assert remote["tag_count"] == nil
    assert remote["tags"] == nil
    assert remote["tags_truncated"] == nil

    assert {:ok, carddav_page} = Workspace.list_directory(%{source: :carddav, limit: 1})
    assert carddav_page.source == :carddav
    assert carddav_page.total == 1
    assert carddav_page.total_lower_bound == 1
    refute carddav_page.bounded_truncated

    assert [%{"contact_uid" => "remote-unknown", "tracked" => nil}] =
             carddav_page.contacts
  end

  test "directory search scans contact points before their display bound" do
    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{
           "uid" => "deep-contact-points",
           "name" => "Unrelated Remote",
           "emails" => Enum.map(1..21, &"person#{&1}@example.test"),
           "phones" =>
             Enum.map(
               1..21,
               &("phone-" <> String.pad_leading(to_string(&1), 4, "0") <> ".example.invalid")
             )
         }
       ]}
    )

    assert {:ok, email_page} =
             Workspace.list_directory(%{q: "person21@example.test", limit: 1})

    assert [%{"contact_uid" => "deep-contact-points"} = email_row] = email_page.contacts
    refute Map.has_key?(email_row, "emails")
    refute Map.has_key?(email_row, "phones")

    assert {:ok, phone_page} =
             Workspace.list_directory(%{q: "phone-0021.example.invalid", limit: 1})

    assert [%{"contact_uid" => "deep-contact-points"}] = phone_page.contacts
  end

  test "directory search reports an unknown result when the match is beyond the locator bound" do
    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{
           "uid" => "bounded-locators",
           "name" => "Unrelated Remote",
           "emails" => Enum.map(1..33, &"person#{&1}@example.test")
         }
       ]}
    )

    assert {:ok, page} =
             Workspace.list_directory(%{q: "person33@example.test", limit: 1})

    assert page.contacts == []
    assert page.total == nil
    assert page.total_lower_bound == 0
    assert page.bounded_truncated
  end

  test "nameless CardDAV contacts remain neutral instead of displaying the UID as a name" do
    Application.put_env(
      :mcp,
      :crm_workspace_test_contacts_result,
      {:ok,
       [
         %{"uid" => "opaque-carddav-uid", "emails" => ["neutral@example.test"]},
         %{"uid" => "same-remote-name", "name" => "same-remote-name"}
       ]}
    )

    assert {:ok, page} = Workspace.list_directory()
    assert Enum.all?(page.contacts, &is_nil(&1["name"]))

    assert {:ok, contact} = Workspace.contact_points("opaque-carddav-uid")
    assert contact["name"] == nil

    assert {:ok, same_name} = Workspace.contact_points("same-remote-name")
    assert same_name["name"] == nil
  end

  test "legacy local names are bounded and unsafe placeholders stay neutral" do
    track_contact!("same-as-name", "same-as-name")
    track_contact!("control-name", "Unsafe\u200BName")
    track_contact!("long-name", String.duplicate("ä", 513))

    Repo.query!(
      "INSERT INTO crm_contacts (uid, display_name) VALUES ('invalid-name', CAST(X'FF' AS TEXT))"
    )

    assert {:ok, page} = Workspace.list_contacts(%{limit: 10})
    rows = Map.new(page.contacts, &{&1["contact_uid"], &1})

    assert rows["same-as-name"]["name"] == nil
    assert rows["control-name"]["name"] == nil
    assert rows["invalid-name"]["name"] == nil
    assert String.length(rows["long-name"]["name"]) == 512

    assert {:ok, %{"name" => nil}} = Workspace.get_contact("invalid-name")
  end

  test "legacy invalid local UIDs never enter workspace rows" do
    control_uid = "legacy\u200Buid"
    oversized_uid = String.duplicate("u", 513)
    track_contact!(control_uid, "Control UID")
    track_contact!(oversized_uid, "Oversized UID")

    Repo.query!(
      "INSERT INTO crm_contacts (uid, display_name) VALUES (CAST(X'FF' AS TEXT), 'Invalid UID')"
    )

    assert {:error, "workspace_unavailable"} = Workspace.list_contacts()

    assert {:ok, directory} = Workspace.list_directory()
    assert directory.contacts == []
    assert directory.total == nil
    assert directory.total_lower_bound == 0
    assert directory.bounded_truncated
    refute inspect(directory) =~ control_uid
    refute inspect(directory) =~ oversized_uid
  end

  test "local contact projections bound tags and expose their exact count" do
    track_contact!("many-tags", "Many Tags")

    Enum.each(1..75, fn index ->
      tag = "tag-#{String.pad_leading(Integer.to_string(index), 3, "0")}"
      Repo.query!("INSERT INTO crm_tags (contact_uid, tag) VALUES ('many-tags', ?)", [tag])
    end)

    assert {:ok, page} = Workspace.list_contacts(%{q: "Many Tags"})
    assert [summary] = page.contacts
    assert length(summary["tags"]) == 50
    assert summary["tag_count"] == 75
    assert summary["tags_truncated"]

    assert {:ok, contact} = Workspace.get_contact("many-tags")
    assert length(contact["tags"]) == 50
    assert contact["tag_count"] == 75
    assert contact["tags_truncated"]

    assert {:ok, directory} = Workspace.list_directory(%{q: "tag-075"})
    assert [%{"contact_uid" => "many-tags"} = directory_row] = directory.contacts
    assert length(directory_row["tags"]) == 50
    refute "tag-075" in directory_row["tags"]
    assert directory_row["tag_count"] == 75
    assert directory_row["tags_truncated"]
  end

  test "list_directory search matches a bounded local tag even when the name does not match" do
    track_contact!("tag-search-contact", "Unrelated Name")

    Repo.query!(
      "INSERT INTO crm_tags (contact_uid, tag) VALUES ('tag-search-contact', 'project-needle')"
    )

    assert {:ok, page} = Workspace.list_directory(%{q: "project-needle"})
    assert page.total == 1

    assert [%{"contact_uid" => "tag-search-contact", "tags" => ["project-needle"]}] =
             page.contacts
  end

  test "stats keeps overdue count exact beyond the legacy 200-row cap" do
    Enum.each(1..201, fn index ->
      uid = "overdue-#{index}"
      track_contact!(uid, "Overdue #{index}")

      Repo.query!(
        "INSERT INTO crm_cadences (contact_uid, interval_days) VALUES (?, 30)",
        [uid]
      )
    end)

    Repo.query!(
      """
      INSERT INTO crm_external_identities
        (account_hash, network, peer_hash, status, first_seen_at, last_seen_at)
      VALUES (?, 'signal', ?, 'candidate', ?, ?)
      """,
      [
        String.duplicate("a", 64),
        String.duplicate("b", 64),
        "2026-08-11T10:00:00Z",
        "2026-08-11T10:00:00Z"
      ]
    )

    assert %{
             "tracked_contacts" => 201,
             "overdue_keep_in_touch" => 201,
             "overdue_keep_in_touch_truncated" => false,
             "identity_candidates" => 1,
             "identity_candidates_available" => true
           } = Workspace.stats()
  end

  defp track_contact!(uid, name) do
    Repo.query!("INSERT INTO crm_contacts (uid, display_name) VALUES (?, ?)", [uid, name])
  end

  defp confirmed_identity!(contact_uid) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO crm_external_identities
          (account_hash, network, peer_hash, status, contact_uid,
           first_seen_at, last_seen_at, confirmed_at)
        VALUES (?, 'signal', ?, 'confirmed', ?, ?, ?, ?)
        RETURNING id
        """,
        [
          String.duplicate("c", 64),
          String.duplicate("d", 64),
          contact_uid,
          "2026-03-01T10:00:00Z",
          "2026-03-03T10:00:00Z",
          "2026-03-03T10:00:00Z"
        ]
      )

    id
  end

  defp chat_day!(identity_id, day, accepted_order) do
    Repo.query!(
      """
      INSERT INTO crm_chat_activity_days
        (identity_id, local_date, bucket_timezone, first_at_utc, last_at_utc,
         inbound_count, outbound_count, deleted, accepted_order)
      VALUES (?, ?, 'Europe/Berlin', ?, ?, 2, 1, 0, ?)
      """,
      [identity_id, day, "#{day}T08:00:00Z", "#{day}T10:00:00Z", accepted_order]
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
