defmodule Mcp.CrmChatActivityTestDirectory do
  @moduledoc false

  def list_contacts_complete(opts) do
    if pid = Application.get_env(:mcp, :crm_identity_test_pid) do
      send(pid, {:identity_directory_called, opts})
    end

    Application.fetch_env!(:mcp, :crm_identity_test_directory_result)
  end
end

defmodule Mcp.CrmChatActivityTest do
  use ExUnit.Case, async: false

  alias Mcp.Crm
  alias Mcp.Crm.{ChatActivity, DirectorySnapshot, IdentityMatcher}
  alias Mcp.DataSources.Events
  alias Mcp.Repos.Crm, as: Repo

  @installation "bridge-installation-alpha"
  @writer_grant String.duplicate("writer_grant_a", 3)
  @other_writer_grant String.duplicate("writer_grant_b", 3)

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous_contacts = Application.get_env(:mcp, :crm_identity_contacts)
    previous_directory = Application.get_env(:mcp, :crm_identity_directory_module)
    previous_workspace_contacts = Application.get_env(:mcp, :crm_workspace_contacts_module)
    previous_test_result = Application.get_env(:mcp, :crm_identity_test_directory_result)
    previous_test_pid = Application.get_env(:mcp, :crm_identity_test_pid)
    previous_storage_limits = Application.get_env(:mcp, :crm_chat_storage_limits)

    DirectorySnapshot.invalidate()

    on_exit(fn ->
      DirectorySnapshot.invalidate()
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      restore_env(:crm_chat_storage_limits, previous_storage_limits)
      restore_env(:crm_identity_directory_module, previous_directory)
      restore_env(:crm_workspace_contacts_module, previous_workspace_contacts)
      restore_env(:crm_identity_test_directory_result, previous_test_result)
      restore_env(:crm_identity_test_pid, previous_test_pid)

      if previous_contacts do
        Application.put_env(:mcp, :crm_identity_contacts, previous_contacts)
      else
        Application.delete_env(:mcp, :crm_identity_contacts)
      end
    end)

    :ok
  end

  defp payload(overrides \\ %{}) do
    base = %{
      "schema_version" => 1,
      "source" => "beeper",
      "account_id" => "account-signal-primary",
      "batch_id" => "batch-1",
      "sequence" => 1,
      "timezone" => "Europe/Berlin",
      "coverage" => %{
        "from_utc" => "2026-08-08T08:00:00Z",
        "to_utc" => "2026-08-08T12:00:00Z",
        "complete" => false
      },
      "identities" => [
        %{
          "network" => "signal",
          "peer_id" => "signal-peer-42",
          "display_name" => "Alice Example",
          "phone_e164" => "+12025550100",
          "username" => "alice.42"
        }
      ],
      "activity_days" => [
        %{
          "network" => "signal",
          "peer_id" => "signal-peer-42",
          "chat_type" => "direct",
          "local_date" => "2026-08-08",
          "first_at_utc" => "2026-08-08T08:15:00Z",
          "last_at_utc" => "2026-08-08T11:45:00Z",
          "inbound_count" => 3,
          "outbound_count" => 2
        }
      ]
    }

    deep_merge(base, overrides)
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn _key, a, b ->
      if is_map(a) and is_map(b), do: deep_merge(a, b), else: b
    end)
  end

  defp contact(uid \\ "card-alice", name \\ "Alice CardDAV") do
    %{
      "uid" => uid,
      "name" => name,
      "phones" => ["+1 202 555 0100"],
      "emails" => ["alice@example.test"],
      "impps" => [%{"service" => "Signal", "username" => "alice.42"}],
      "social_profiles" => []
    }
  end

  defp stub_contacts(result) do
    Application.put_env(:mcp, :crm_identity_contacts, fn -> result end)
  end

  defp lease_request(operation, grant_id, epoch \\ nil) do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "operation" => operation,
      "grant_id" => grant_id
    }
    |> then(fn request -> if epoch, do: Map.put(request, "epoch", epoch), else: request end)
  end

  defp writer_fence(epoch, grant_id), do: %{epoch: epoch, grant_id: grant_id}

  defp race(functions) do
    parent = self()

    tasks =
      Enum.map(functions, fn function ->
        Task.async(fn ->
          send(parent, {:race_ready, self()})

          receive do
            :race_start -> function.()
          end
        end)
      end)

    Enum.each(tasks, fn _task -> assert_receive {:race_ready, _pid}, 1_000 end)
    Enum.each(tasks, &send(&1.pid, :race_start))
    Enum.map(tasks, &Task.await(&1, :infinity))
  end

  defp canonical_json(value) when is_map(value) do
    body =
      value
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, item} ->
        Jason.encode!(key) <> ":" <> canonical_json(item)
      end)

    "{" <> body <> "}"
  end

  defp canonical_json(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical_json/1) <> "]"

  defp canonical_json(value), do: Jason.encode!(value)

  test "accepts only daily metadata, stores HMAC references, and hides candidates from CRM reads" do
    assert {:ok, receipt} = ChatActivity.ingest(@installation, payload())
    assert receipt["operation"] == "accepted"
    assert receipt["identity_count"] == 1
    assert receipt["activity_day_count"] == 1
    assert is_binary(receipt["receipt_id"])

    status = ChatActivity.source_status()
    assert status.available
    assert status.instances == 1
    assert status.last_success_at =~ ~r/\A\d{4}-\d{2}-\d{2}T.*Z\z/
    refute Map.has_key?(status, :candidates)
    assert is_integer(Mcp.Crm.Provider.source().last_success_at)

    assert {:ok, %{identities: [candidate], total: 1}} =
             ChatActivity.list_identities(%{status: "candidate"})

    assert candidate["display_name"] == "Alice Example"
    assert candidate["network"] == "signal"
    refute Map.has_key?(candidate, "peer_id")
    refute Map.has_key?(candidate, "account_id")
    assert {:ok, []} = ChatActivity.list_activity()
    assert Crm.list_contacts() == {:ok, []}

    stored =
      [
        Repo.query!("SELECT * FROM crm_chat_source_instances").rows,
        Repo.query!("SELECT * FROM crm_external_identities").rows,
        Repo.query!("SELECT * FROM crm_chat_ingest_batches").rows,
        Repo.query!("SELECT * FROM crm_chat_activity_days").rows
      ]
      |> inspect()

    refute stored =~ @installation
    refute stored =~ "account-signal-primary"
    refute stored =~ "batch-1"
    refute stored =~ "signal-peer-42"
  end

  test "closed schema rejects content-shaped and arbitrary fields without a receipt" do
    for forbidden <-
          ~w(text body html summary subject preview attachments reactions quotes contact_uid) do
      bad = Map.put(payload(), forbidden, "CANARY-SECRET-MESSAGE")
      assert {:error, "unknown_field"} = ChatActivity.ingest(@installation, bad)
    end

    nested =
      update_in(payload(), ["activity_days", Access.at(0)], fn day ->
        Map.put(day, "message", "CANARY-SECRET-MESSAGE")
      end)

    assert {:error, "unknown_field"} = ChatActivity.ingest(@installation, nested)
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[0]]
  end

  test "email hints reject Unicode controls before Console persistence" do
    bad = put_in(payload(), ["identities", Access.at(0), "email"], "alice\u202E@example.test")

    assert {:error, "invalid_email"} = ChatActivity.ingest(@installation, bad)
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[0]]
  end

  test "the persisted idempotency digest is keyed rather than a plain private-payload hash" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    assert %{rows: [[stored_digest]]} =
             Repo.query!("SELECT payload_hash FROM crm_chat_ingest_batches")

    normalized =
      payload()
      |> put_in(["coverage", "from_utc"], "2026-08-08T08:00:00.000000Z")
      |> put_in(["coverage", "to_utc"], "2026-08-08T12:00:00.000000Z")
      |> put_in(
        ["activity_days", Access.at(0), "first_at_utc"],
        "2026-08-08T08:15:00.000000Z"
      )
      |> put_in(
        ["activity_days", Access.at(0), "last_at_utc"],
        "2026-08-08T11:45:00.000000Z"
      )

    plain_digest =
      normalized
      |> canonical_json()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    refute stored_digest == plain_digest
  end

  test "rejects implausible future coverage before it can distort cadence" do
    future = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    bad =
      payload(%{
        "coverage" => %{
          "from_utc" => DateTime.to_iso8601(future),
          "to_utc" => future |> DateTime.add(60, :second) |> DateTime.to_iso8601(),
          "complete" => false
        }
      })

    assert {:error, "invalid_coverage"} = ChatActivity.ingest(@installation, bad)
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
  end

  test "normalizes timestamp precision so persisted UTC ranges remain sortable" do
    fractional =
      payload(%{
        "activity_days" => [
          payload()["activity_days"]
          |> hd()
          |> Map.put("first_at_utc", "2026-08-08T08:15:00.100Z")
          |> Map.put("last_at_utc", "2026-08-08T08:15:00.200000Z")
        ]
      })

    assert {:ok, _receipt} = ChatActivity.ingest(@installation, fractional)

    assert Repo.query!("SELECT first_at_utc, last_at_utc FROM crm_chat_activity_days").rows == [
             ["2026-08-08T08:15:00.100000Z", "2026-08-08T08:15:00.200000Z"]
           ]
  end

  test "batch replay is idempotent, conflicts fail closed, and later snapshots replace a day" do
    assert {:ok, first} = ChatActivity.ingest(@installation, payload())
    assert {:ok, duplicate} = ChatActivity.ingest(@installation, payload())
    assert duplicate["operation"] == "duplicate"
    assert duplicate["receipt_id"] == first["receipt_id"]

    conflict = put_in(payload(), ["activity_days", Access.at(0), "outbound_count"], 9)
    assert {:error, "idempotency_conflict"} = ChatActivity.ingest(@installation, conflict)

    gap = payload(%{"batch_id" => "batch-gap", "sequence" => 3})

    assert {:error, %{"code" => "sequence_conflict", "expected_sequence" => 2}} =
             ChatActivity.ingest(@installation, gap)

    replacement =
      payload(%{
        "batch_id" => "batch-2",
        "sequence" => 2,
        "activity_days" => [
          payload()["activity_days"]
          |> hd()
          |> Map.put("inbound_count", 7)
          |> Map.put("outbound_count", 4)
        ]
      })

    assert {:ok, %{"operation" => "accepted"}} =
             ChatActivity.ingest(@installation, replacement)

    assert Repo.query!(
             "SELECT inbound_count, outbound_count, accepted_order FROM crm_chat_activity_days"
           ).rows == [[7, 4, 2]]
  end

  test "a sequence failure rolls back the newly discovered source lane" do
    out_of_order = payload(%{"batch_id" => "batch-2", "sequence" => 2})

    assert {:error, %{"code" => "sequence_conflict", "expected_sequence" => 1}} =
             ChatActivity.ingest(@installation, out_of_order)

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[0]]
    assert {:ok, %{"operation" => "accepted"}} = ChatActivity.ingest(@installation, payload())
  end

  test "a newer installation can replace the same durable account and peer day" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    replacement =
      put_in(payload(), ["activity_days", Access.at(0), "inbound_count"], 11)

    assert {:ok, _} = ChatActivity.ingest("bridge-installation-beta", replacement)
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[1]]

    assert Repo.query!("SELECT inbound_count, accepted_order FROM crm_chat_activity_days").rows ==
             [[11, 2]]
  end

  test "legacy mode accepts only headerless new writes while exact duplicates bypass fences" do
    assert {:error, "writer_superseded"} =
             ChatActivity.ingest(
               @installation,
               payload(),
               writer_fence(1, @writer_grant)
             )

    assert {:error, "invalid_writer_fence"} =
             ChatActivity.ingest(@installation, payload(), :invalid)

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]

    assert {:ok, accepted} = ChatActivity.ingest(@installation, payload())

    assert {:ok, valid_fence_duplicate} =
             ChatActivity.ingest(
               @installation,
               payload(),
               writer_fence(1, @writer_grant)
             )

    assert valid_fence_duplicate["operation"] == "duplicate"
    assert valid_fence_duplicate["receipt_id"] == accepted["receipt_id"]

    assert {:ok, invalid_fence_duplicate} =
             ChatActivity.ingest(@installation, payload(), :invalid)

    assert invalid_fence_duplicate["operation"] == "duplicate"
    assert invalid_fence_duplicate["receipt_id"] == accepted["receipt_id"]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
  end

  test "first writer acquisition globally fences legacy writes but preserves exact receipts" do
    legacy_installation = "bridge-installation-legacy-a"
    assert {:ok, legacy_receipt} = ChatActivity.ingest(legacy_installation, payload())

    assert {:ok, legacy_status} = ChatActivity.writer_lease_status()
    assert legacy_status["protocol_mode"] == "legacy"
    refute legacy_status["fencing_active"]

    assert {:ok, lease} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    assert lease["status"] == "active"
    assert lease["epoch"] == 1
    assert lease["renew_after_seconds"] == 75
    refute inspect(lease) =~ @installation
    refute inspect(lease) =~ @writer_grant

    assert {:ok, duplicate} = ChatActivity.ingest(legacy_installation, payload())
    assert duplicate["operation"] == "duplicate"
    assert duplicate["receipt_id"] == legacy_receipt["receipt_id"]

    stale = payload(%{"batch_id" => "legacy-batch-2", "sequence" => 2})
    assert {:error, "writer_fence_required"} = ChatActivity.ingest(legacy_installation, stale)

    never_seen = payload(%{"batch_id" => "legacy-never-seen", "sequence" => 1})

    assert {:error, "writer_fence_required"} =
             ChatActivity.ingest("bridge-installation-dormant", never_seen)

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[1]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[1]]

    fenced =
      payload(%{"batch_id" => "writer-batch-1", "sequence" => 1})
      |> put_in(["activity_days", Access.at(0), "outbound_count"], 8)

    assert {:ok, %{"operation" => "accepted"}} =
             ChatActivity.ingest(
               @installation,
               fenced,
               writer_fence(lease["epoch"], @writer_grant)
             )

    assert Repo.query!("SELECT outbound_count, writer_epoch FROM crm_chat_activity_days").rows ==
             [[8, 1]]

    assert Repo.query!("SELECT sequence, writer_epoch FROM crm_chat_ingest_batches ORDER BY id").rows ==
             [[1, 0], [1, 1]]
  end

  test "lease standby, renewal, release, and takeover fence delayed old epochs" do
    assert {:ok, first} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    assert first["status"] == "active"
    assert first["epoch"] == 1

    assert {:ok, accepted} =
             ChatActivity.ingest(
               @installation,
               payload(),
               writer_fence(first["epoch"], @writer_grant)
             )

    assert {:ok, standby} =
             ChatActivity.writer_lease(
               "bridge-installation-beta",
               lease_request("acquire", @other_writer_grant)
             )

    assert standby["status"] == "standby"
    assert standby["epoch"] == 1

    assert {:ok, held_status} = ChatActivity.writer_lease_status()
    assert held_status["protocol_mode"] == "fenced"
    assert held_status["status"] == "held"
    assert held_status["epoch"] == 1
    assert held_status["revision"] == 1
    refute Map.has_key?(held_status, "owner_ref")
    refute inspect(held_status) =~ @installation
    refute inspect(held_status) =~ @writer_grant

    Repo.query!("UPDATE crm_chat_writer_lease SET lease_expires_at = 0")

    assert {:ok, expired_status} = ChatActivity.writer_lease_status()
    assert expired_status["status"] == "expired"

    assert {:ok, renewed} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("renew", @writer_grant, 1)
             )

    assert renewed["status"] == "active"
    assert renewed["epoch"] == 1
    assert {:ok, same_revision_status} = ChatActivity.writer_lease_status()
    assert same_revision_status["revision"] == 1

    assert {:ok, released} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("release", @writer_grant, 1)
             )

    assert released["status"] == "released"

    assert {:ok, takeover} =
             ChatActivity.writer_lease(
               "bridge-installation-beta",
               lease_request("acquire", @other_writer_grant)
             )

    assert takeover["status"] == "active"
    assert takeover["epoch"] == 2

    delayed = payload(%{"batch_id" => "delayed-old-epoch", "sequence" => 2})

    assert {:error, "writer_superseded"} =
             ChatActivity.ingest(
               @installation,
               delayed,
               writer_fence(1, @writer_grant)
             )

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]

    assert {:ok, duplicate} =
             ChatActivity.ingest(
               @installation,
               payload(),
               writer_fence(1, @writer_grant)
             )

    assert duplicate["operation"] == "duplicate"
    assert duplicate["receipt_id"] == accepted["receipt_id"]

    replacement =
      payload(%{"batch_id" => "beta-batch-1", "sequence" => 1})
      |> put_in(["activity_days", Access.at(0), "inbound_count"], 12)

    assert {:ok, _receipt} =
             ChatActivity.ingest(
               "bridge-installation-beta",
               replacement,
               writer_fence(2, @other_writer_grant)
             )

    assert Repo.query!("SELECT inbound_count, writer_epoch FROM crm_chat_activity_days").rows == [
             [12, 2]
           ]
  end

  test "a different installation atomically takes over an expired lease at a new epoch" do
    assert {:ok, %{"status" => "active", "epoch" => 1}} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    Repo.query!("UPDATE crm_chat_writer_lease SET lease_expires_at = 0")

    assert {:ok, %{"status" => "active", "epoch" => 2}} =
             ChatActivity.writer_lease(
               "bridge-installation-beta",
               lease_request("acquire", @other_writer_grant)
             )

    assert {:error, "writer_superseded"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("renew", @writer_grant, 1)
             )
  end

  test "two installations racing for an expired lease elect exactly one epoch successor" do
    assert {:ok, %{"status" => "active", "epoch" => 1}} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    Repo.query!("UPDATE crm_chat_writer_lease SET lease_expires_at = 0")
    third_grant = String.duplicate("writer_grant_c", 3)

    results =
      race([
        fn ->
          ChatActivity.writer_lease(
            "bridge-installation-beta",
            lease_request("acquire", @other_writer_grant)
          )
        end,
        fn ->
          ChatActivity.writer_lease(
            "bridge-installation-gamma",
            lease_request("acquire", third_grant)
          )
        end
      ])

    assert Enum.count(results, &match?({:ok, %{"status" => "active", "epoch" => 2}}, &1)) ==
             1

    assert Enum.count(results, &match?({:ok, %{"status" => "standby", "epoch" => 2}}, &1)) ==
             1

    assert Repo.query!("SELECT writer_epoch, revision, released_at FROM crm_chat_writer_lease").rows ==
             [[2, 2, nil]]
  end

  test "an old-epoch ingest racing takeover cannot commit after the successor is elected" do
    assert {:ok, %{"epoch" => 1}} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    assert {:ok, _receipt} =
             ChatActivity.ingest(
               @installation,
               payload(),
               writer_fence(1, @writer_grant)
             )

    Repo.query!("UPDATE crm_chat_writer_lease SET lease_expires_at = 0")
    stale = payload(%{"batch_id" => "stale-race-2", "sequence" => 2})

    results =
      race([
        fn ->
          {:stale_ingest,
           ChatActivity.ingest(
             @installation,
             stale,
             writer_fence(1, @writer_grant)
           )}
        end,
        fn ->
          {:takeover,
           ChatActivity.writer_lease(
             "bridge-installation-beta",
             lease_request("acquire", @other_writer_grant)
           )}
        end
      ])

    assert {:stale_ingest, {:error, "writer_superseded"}} in results

    assert Enum.any?(
             results,
             &match?({:takeover, {:ok, %{"status" => "active", "epoch" => 2}}}, &1)
           )

    assert Repo.query!("SELECT COUNT(*), MAX(sequence) FROM crm_chat_ingest_batches").rows == [
             [1, 1]
           ]

    assert Repo.query!("SELECT last_sequence FROM crm_chat_source_instances").rows == [[1]]
    assert Repo.query!("SELECT writer_epoch FROM crm_chat_activity_days").rows == [[1]]

    assert Repo.query!("SELECT writer_epoch, revision FROM crm_chat_writer_lease").rows == [
             [2, 2]
           ]
  end

  test "wrong epoch and grant cannot release the current writer" do
    assert {:ok, %{"epoch" => 1}} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    assert {:error, "writer_superseded"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("release", @writer_grant, 2)
             )

    assert {:error, "writer_superseded"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("release", @other_writer_grant, 1)
             )

    assert {:ok, status} = ChatActivity.writer_lease_status()
    assert status["status"] == "held"
    assert status["epoch"] == 1
    assert status["revision"] == 1
  end

  test "revision-bound forced release fails closed and never exposes grant state" do
    assert {:error, "writer_lease_not_configured"} = ChatActivity.expire_writer_lease(1)

    assert {:ok, _lease} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    assert {:error, "writer_lease_conflict"} = ChatActivity.expire_writer_lease(2)

    Repo.query!("UPDATE crm_chat_writer_lease SET lease_expires_at = 0")
    assert {:error, "writer_lease_conflict"} = ChatActivity.expire_writer_lease(1)

    assert {:ok, _renewed} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("renew", @writer_grant, 1)
             )

    assert {:ok, released} = ChatActivity.expire_writer_lease(1)
    assert released["status"] == "released"
    assert released["revision"] == 2
    refute inspect(released) =~ @writer_grant
    assert {:error, "writer_lease_conflict"} = ChatActivity.expire_writer_lease(1)
  end

  test "writer lease body is closed and grant identifiers are bounded" do
    assert {:error, "unknown_field"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant) |> Map.put("account_id", "private")
             )

    assert {:error, "unknown_field"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant, 1)
             )

    assert {:error, "missing_field"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("renew", @writer_grant)
             )

    assert {:error, "invalid_writer_lease"} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", "too-short")
             )
  end

  test "writer lease lifecycle broadcasts only the stable Data Sources identity" do
    Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())

    assert {:ok, _lease} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    assert_receive {:data_source_updated, "crm", "chat-activity"}
    refute_receive {:data_source_updated, _mcp, _source_id}

    assert {:ok, _released} = ChatActivity.expire_writer_lease(1)
    assert_receive {:data_source_updated, "crm", "chat-activity"}
  end

  test "identity review does not broadcast Data Sources lifecycle updates" do
    Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())

    assert {:ok, _receipt} = ChatActivity.ingest(@installation, payload())
    assert_receive {:data_source_updated, "crm", "chat-activity"}

    assert {:ok, %{identities: [identity]}} =
             ChatActivity.list_identities(%{status: "candidate"})

    stub_contacts({:ok, [contact()]})

    assert {:ok, confirmed} =
             ChatActivity.confirm_identity(
               identity["id"],
               identity["revision"],
               "card-alice"
             )

    refute_receive {:data_source_updated, _mcp, _source_id}

    assert {:ok, candidate} =
             ChatActivity.reconsider_identity(confirmed["id"], confirmed["revision"])

    refute_receive {:data_source_updated, _mcp, _source_id}

    assert {:ok, _ignored} =
             ChatActivity.ignore_identity(candidate["id"], candidate["revision"])

    refute_receive {:data_source_updated, _mcp, _source_id}
  end

  test "matching is exact and conservative across phone, service username, and email" do
    alice = contact()
    duplicate = %{contact("card-other", "Other") | "phones" => ["+12025550100"]}

    identity = %{
      "network" => "signal",
      "phone_e164" => "+12025550100",
      "username" => "alice.42",
      "email" => "alice@example.test",
      "display_name" => "Not evidence"
    }

    assert {:unique, ^alice, basis} = IdentityMatcher.suggest(identity, [alice])
    assert Enum.sort(basis) == ["email", "messaging username", "phone"]
    assert :ambiguous = IdentityMatcher.suggest(identity, [alice, duplicate])

    name_only = %{"network" => "signal", "display_name" => "Alice CardDAV"}
    assert :none = IdentityMatcher.suggest(name_only, [alice])

    local_phone = %{identity | "phone_e164" => "0170 1234567", "username" => nil, "email" => nil}
    assert :none = IdentityMatcher.suggest(local_phone, [alice])
  end

  test "phone-backed service endpoints remain exact phone evidence after enrichment" do
    endpoint_contact = %{
      contact()
      | "phones" => [],
        "emails" => [],
        "impps" => [%{"service" => "Signal", "username" => "+1 202 555 0100"}]
    }

    phone_identity = %{
      "network" => "signal",
      "phone_e164" => "+12025550100",
      "username" => nil,
      "email" => nil
    }

    assert {:unique, ^endpoint_contact, ["phone"]} =
             IdentityMatcher.suggest(phone_identity, [endpoint_contact])

    assert :none =
             IdentityMatcher.suggest(
               %{phone_identity | "phone_e164" => "+12025550101"},
               [endpoint_contact]
             )

    assert {:unique, ^endpoint_contact, ["phone"]} =
             IdentityMatcher.suggest(
               %{phone_identity | "phone_e164" => nil, "username" => "+1 202 555 0100"},
               [endpoint_contact]
             )

    assert :incomplete =
             IdentityMatcher.suggest(
               %{phone_identity | "username" => "+12025550101"},
               [endpoint_contact]
             )

    national_endpoint =
      put_in(endpoint_contact, ["impps"], [%{"service" => "Signal", "username" => "2025550100"}])

    assert :none = IdentityMatcher.suggest(phone_identity, [national_endpoint])

    for unsafe_phone <- ["+1\n2025550100", "+1\t2025550100"] do
      assert :none =
               IdentityMatcher.suggest(
                 %{phone_identity | "phone_e164" => unsafe_phone},
                 [endpoint_contact]
               )
    end
  end

  test "bulk review fails closed only for relevant incomplete evidence categories" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    unrelated_incomplete =
      contact("card-unrelated", "Unrelated")
      |> Map.merge(%{
        "phones" => [],
        "emails" => [],
        "impps" => [],
        "emails_incomplete" => true
      })

    stub_contacts({:ok, [contact(), unrelated_incomplete]})

    assert {:ok,
            %{
              identities: [%{"match_state" => "unique"}],
              incomplete_suggestion_count: 0
            }} = ChatActivity.load_review()

    relevant_incomplete = Map.put(unrelated_incomplete, "phones_incomplete", true)
    stub_contacts({:ok, [contact(), relevant_incomplete]})

    assert {:ok,
            %{
              identities: [%{"match_state" => "incomplete"} = identity],
              incomplete_suggestion_count: 1
            }} = ChatActivity.load_review()

    refute Map.has_key?(identity, "suggested_contact")
  end

  test "review matching sees duplicate evidence beyond the bounded display projection" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    duplicate = %{
      contact("card-other", "Other")
      | "phones" => ["+12025550101", "+12025550102", "+12025550103", "+12025550100"],
        "impps" => [],
        "emails" => []
    }

    stub_contacts({:ok, [contact(), duplicate]})

    assert {:ok, %{identities: [%{"match_state" => "ambiguous"} = identity]}} =
             ChatActivity.load_review()

    refute Map.has_key?(identity, "suggested_contact")
  end

  test "manual contact search considers identifiers beyond the display projection" do
    fourth_email = "fourth@example.test"

    searchable = %{
      contact()
      | "emails" => [
          "first@example.test",
          "second@example.test",
          "third@example.test",
          fourth_email
        ]
    }

    stub_contacts({:ok, [searchable]})

    assert {:ok,
            %{
              contacts: [%{"uid" => "card-alice", "emails" => displayed}],
              source_truncated?: false,
              contact_points_incomplete?: false
            }} =
             ChatActivity.search_contacts(fourth_email)

    assert length(displayed) == 3
    refute fourth_email in displayed
  end

  test "warm strict snapshot is reused across review, manual search, and confirmation" do
    Application.delete_env(:mcp, :crm_identity_contacts)
    Application.put_env(:mcp, :crm_identity_directory_module, DirectorySnapshot)

    Application.put_env(
      :mcp,
      :crm_workspace_contacts_module,
      Mcp.CrmChatActivityTestDirectory
    )

    Application.put_env(:mcp, :crm_identity_test_directory_result, {:ok, [contact()]})
    Application.put_env(:mcp, :crm_identity_test_pid, self())
    DirectorySnapshot.invalidate()

    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()

    assert {:ok, %{identities: [%{"match_state" => "unique"}]}} =
             ChatActivity.load_review()

    assert_received {:identity_directory_called, %{limit: 5_001}}

    assert {:ok,
            %{
              contacts: [%{"uid" => "card-alice"}],
              source_truncated?: false,
              contact_points_incomplete?: false
            }} = ChatActivity.search_contacts("Alice")

    refute_receive {:identity_directory_called, _opts}

    assert {:ok, %{"status" => "confirmed", "contact_uid" => "card-alice"}} =
             ChatActivity.confirm_identity(
               candidate["id"],
               candidate["revision"],
               "card-alice"
             )

    refute_receive {:identity_directory_called, _opts}
  end

  test "fresh review bypasses a warm strict snapshot" do
    Application.delete_env(:mcp, :crm_identity_contacts)
    Application.put_env(:mcp, :crm_identity_directory_module, DirectorySnapshot)
    Application.put_env(:mcp, :crm_workspace_contacts_module, Mcp.CrmChatActivityTestDirectory)
    Application.put_env(:mcp, :crm_identity_test_directory_result, {:ok, [contact()]})
    Application.put_env(:mcp, :crm_identity_test_pid, self())
    DirectorySnapshot.invalidate()

    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    assert {:ok, %{identities: [%{"match_state" => "unique"}]}} =
             ChatActivity.load_review()

    assert_received {:identity_directory_called, %{limit: 5_001}}

    replacement = %{
      contact("card-other", "Other")
      | "phones" => ["+12025550101"],
        "emails" => [],
        "impps" => []
    }

    Application.put_env(:mcp, :crm_identity_test_directory_result, {:ok, [replacement]})

    assert {:ok, %{identities: [%{"match_state" => "unique"}]}} =
             ChatActivity.load_review()

    refute_receive {:identity_directory_called, _opts}

    assert {:ok, %{identities: [%{"match_state" => "none"}]}} =
             ChatActivity.load_review("candidate", 100, fresh: true)

    assert_received {:identity_directory_called, %{limit: 5_001}}
  end

  test "truncated strict snapshots fail automatic matching closed but allow known manual UIDs" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    stub_contacts({:ok, [contact()], true})

    assert {:error, "contact_directory_bounded"} = ChatActivity.load_review()

    assert {:ok,
            %{
              contacts: [%{"uid" => "card-alice"}],
              source_truncated?: true
            }} = ChatActivity.search_contacts("Alice")

    assert {:error, "contact_directory_bounded"} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "missing")

    assert Repo.query!("SELECT COUNT(*) FROM crm_contacts").rows == [[0]]

    assert Repo.query!("SELECT status, revision FROM crm_external_identities").rows == [
             ["candidate", candidate["revision"]]
           ]

    assert {:ok, %{"status" => "confirmed", "contact_uid" => "card-alice"}} =
             ChatActivity.confirm_identity(
               candidate["id"],
               candidate["revision"],
               "card-alice"
             )
  end

  test "confirmation gives a known nameless contact a neutral local display name" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    stub_contacts({:ok, [contact("card-nameless", nil)]})

    assert {:ok,
            %{
              "status" => "confirmed",
              "contact_uid" => "card-nameless",
              "contact" => "Unnamed contact"
            }} =
             ChatActivity.confirm_identity(
               candidate["id"],
               candidate["revision"],
               "card-nameless"
             )

    assert Repo.query!("SELECT uid, display_name FROM crm_contacts").rows == [
             ["card-nameless", "Unnamed contact"]
           ]
  end

  test "confirmation gives a known nameless contact in a truncated snapshot a neutral name" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    stub_contacts({:ok, [contact("card-nameless-bounded", "")], true})

    assert {:ok,
            %{
              "status" => "confirmed",
              "contact_uid" => "card-nameless-bounded",
              "contact" => "Unnamed contact"
            }} =
             ChatActivity.confirm_identity(
               candidate["id"],
               candidate["revision"],
               "card-nameless-bounded"
             )

    assert Repo.query!("SELECT uid, display_name FROM crm_contacts").rows == [
             ["card-nameless-bounded", "Unnamed contact"]
           ]
  end

  test "bulk confirmation uses one exact index and commits all current candidates atomically" do
    Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())
    {batch, contacts} = two_identity_review_fixture()
    assert {:ok, _} = ChatActivity.ingest(@installation, batch)
    assert_receive {:data_source_updated, "crm", "chat-activity"}
    assert {:ok, %{identities: candidates}} = ChatActivity.list_identities()
    stub_contacts({:ok, contacts})

    selections = Enum.map(candidates, &{&1["id"], &1["revision"]})

    assert {:ok,
            %{
              "count" => 2,
              "identities" => confirmed
            }} = ChatActivity.confirm_suggested_identities(selections)

    assert Enum.sort(confirmed) ==
             selections
             |> Enum.map(fn {id, _revision} -> %{"id" => id, "status" => "confirmed"} end)
             |> Enum.sort()

    refute_receive {:data_source_updated, _mcp, _source_id}
    refute inspect(confirmed) =~ "card-alice"
    refute inspect(confirmed) =~ "card-bob"

    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities WHERE status = 'confirmed'").rows ==
             [[2]]
  end

  test "bulk confirmation fails all rows on stale revision or name-only coincidence" do
    {batch, contacts} = two_identity_review_fixture()
    assert {:ok, _} = ChatActivity.ingest(@installation, batch)
    assert {:ok, %{identities: candidates}} = ChatActivity.list_identities()
    stub_contacts({:ok, contacts})

    [stale | _] = candidates

    Repo.query!("UPDATE crm_external_identities SET revision = revision + 1 WHERE id = ?", [
      stale["id"]
    ])

    assert {:error, "review_conflict"} =
             ChatActivity.confirm_suggested_identities(
               Enum.map(candidates, &{&1["id"], &1["revision"]})
             )

    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities WHERE status = 'confirmed'").rows ==
             [[0]]

    Repo.query!("UPDATE crm_external_identities SET revision = revision - 1 WHERE id = ?", [
      stale["id"]
    ])

    name_only =
      Enum.map(contacts, fn contact ->
        %{contact | "phones" => [], "emails" => [], "impps" => [], "social_profiles" => []}
      end)

    stub_contacts({:ok, name_only})

    assert {:error, "no_unique_exact_match"} =
             ChatActivity.confirm_suggested_identities(
               Enum.map(candidates, &{&1["id"], &1["revision"]})
             )

    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities WHERE status = 'confirmed'").rows ==
             [[0]]
  end

  test "bulk ignore validates the whole bounded selection before purging any row" do
    Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())
    {batch, _contacts} = two_identity_review_fixture()
    assert {:ok, _} = ChatActivity.ingest(@installation, batch)
    assert_receive {:data_source_updated, "crm", "chat-activity"}
    assert {:ok, %{identities: candidates}} = ChatActivity.list_identities()
    selections = Enum.map(candidates, &{&1["id"], &1["revision"]})

    assert {:error, "invalid_review"} =
             ChatActivity.ignore_identities(List.duplicate({1, 1}, 101))

    [{stale_id, _revision} | _] = selections

    Repo.query!("UPDATE crm_external_identities SET revision = revision + 1 WHERE id = ?", [
      stale_id
    ])

    assert {:error, "review_conflict"} = ChatActivity.ignore_identities(selections)

    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities WHERE status = 'ignored'").rows ==
             [[0]]

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[2]]

    current =
      Enum.map(selections, fn
        {^stale_id, revision} -> {stale_id, revision + 1}
        selection -> selection
      end)

    assert {:ok, %{"count" => 2, "identities" => ignored}} =
             ChatActivity.ignore_identities(current)

    refute_receive {:data_source_updated, _mcp, _source_id}
    assert Enum.all?(ignored, &(&1["status"] == "ignored"))
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[0]]
  end

  test "manual search normalizes formatted phones and outer terms of longer human names" do
    searchable = %{contact() | "name" => "Alice CardDAV"}
    stub_contacts({:ok, [searchable]})

    assert {:ok, %{contacts: [%{"uid" => "card-alice"}]}} =
             ChatActivity.search_contacts("+12025550100")

    assert {:ok, %{contacts: [%{"uid" => "card-alice"}]}} =
             ChatActivity.search_contacts("Alice Marie CardDAV")

    searchable = %{searchable | "name" => "Alice Marie CardDAV"}
    stub_contacts({:ok, [searchable]})

    assert {:ok, %{contacts: [%{"uid" => "card-alice"}]}} =
             ChatActivity.search_contacts("Alice CardDAV")
  end

  test "manual search remains bounded and reports omitted contact-point evidence" do
    contacts =
      for index <- 1..25 do
        contact("card-#{index}", "Matching Person #{index}")
      end

    incomplete =
      contact("card-incomplete", "Unrelated")
      |> Map.put("emails", [])
      |> Map.put("emails_incomplete", true)

    stub_contacts({:ok, contacts ++ [incomplete]})

    assert {:ok,
            %{
              contacts: results,
              source_truncated?: false,
              contact_points_incomplete?: true
            }} = ChatActivity.search_contacts("Matching")

    assert length(results) == 20
  end

  test "later activity-only batches retain prior non-null identity hints" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    activity_only =
      payload(%{
        "batch_id" => "batch-2",
        "sequence" => 2,
        "identities" => [%{"network" => "signal", "peer_id" => "signal-peer-42"}]
      })

    assert {:ok, _} = ChatActivity.ingest(@installation, activity_only)
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    assert candidate["display_name"] == "Alice Example"
    assert candidate["phone_e164"] == "+12025550100"
    assert candidate["username"] == "alice.42"
  end

  test "peer pseudonyms are unlinkable across account namespaces" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    other_account =
      payload(%{
        "account_id" => "account-signal-secondary",
        "batch_id" => "other-account-batch"
      })

    assert {:ok, _} = ChatActivity.ingest(@installation, other_account)

    assert %{rows: rows} =
             Repo.query!(
               "SELECT account_hash, peer_hash FROM crm_external_identities ORDER BY id"
             )

    assert rows |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq() |> length() == 2

    assert {:ok, %{identities: identities}} = ChatActivity.list_identities()
    account_refs = Enum.map(identities, & &1["account_ref"])
    assert account_refs |> Enum.uniq() |> length() == 2
    assert Enum.all?(account_refs, &String.starts_with?(&1, "beeper-account-"))

    for {[account_hash, _peer_hash], account_ref} <- Enum.zip(rows, Enum.reverse(account_refs)) do
      refute String.ends_with?(account_ref, String.slice(account_hash, 0, 16))
    end

    stub_contacts({:ok, [contact()]})

    for identity <- identities do
      assert {:ok, _} =
               ChatActivity.confirm_identity(
                 identity["id"],
                 identity["revision"],
                 "card-alice"
               )
    end

    assert {:ok, activity} = ChatActivity.list_activity(%{contact_uid: "card-alice"})
    assert activity |> Enum.map(& &1["account_ref"]) |> Enum.uniq() |> length() == 2
  end

  test "source status reports only the latest upload coverage, not an accumulated span" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    latest =
      payload(%{
        "batch_id" => "batch-2",
        "sequence" => 2,
        "coverage" => %{
          "from_utc" => "2026-08-08T08:10:00Z",
          "to_utc" => "2026-08-08T11:50:00Z",
          "complete" => true
        }
      })

    assert {:ok, _} = ChatActivity.ingest(@installation, latest)
    status = ChatActivity.source_status()
    assert status.coverage_from_utc == "2026-08-08T08:10:00.000000Z"
    assert status.coverage_to_utc == "2026-08-08T11:50:00.000000Z"
    assert status.coverage_complete

    assert Enum.any?(Mcp.Crm.Provider.source().details, fn detail ->
             detail.label == "latest upload coverage" and detail.value =~ "complete"
           end)
  end

  test "latest source coverage follows the newest batch across same-millisecond lanes" do
    assert {:ok, _} =
             ChatActivity.ingest(
               "bridge-installation-older",
               payload_for_day("2026-08-05", %{"batch_id" => "older-1"})
             )

    assert {:ok, _} =
             ChatActivity.ingest(
               "bridge-installation-newer",
               payload_for_day("2026-08-06", %{"batch_id" => "newer-1"})
             )

    assert {:ok, _} =
             ChatActivity.ingest(
               "bridge-installation-older",
               payload_for_day("2026-08-07", %{
                 "batch_id" => "older-2",
                 "sequence" => 2,
                 "coverage" => %{"complete" => true}
               })
             )

    Repo.query!(
      "UPDATE crm_chat_source_instances SET last_success_at = ?",
      ["2026-08-07T12:00:00.000000Z"]
    )

    status = ChatActivity.source_status()
    assert status.instances == 2
    assert status.last_success_at == "2026-08-07T12:00:00.000000Z"
    assert status.coverage_from_utc == "2026-08-07T08:00:00.000000Z"
    assert status.coverage_to_utc == "2026-08-07T12:00:00.000000Z"
    assert status.coverage_complete
  end

  test "source admission enforces per-account and global limits without blocking existing lanes" do
    Application.put_env(:mcp, :crm_chat_storage_limits, %{
      source_instances_global: 3,
      source_instances_per_account: 1
    })

    assert {:ok, _} = ChatActivity.ingest("installation-a", payload())

    assert {:ok, _} =
             ChatActivity.ingest(
               "installation-b",
               payload(%{
                 "account_id" => "account-signal-secondary",
                 "batch_id" => "secondary-1"
               })
             )

    assert {:error, "source_capacity"} =
             ChatActivity.ingest(
               "installation-a-2",
               payload(%{"batch_id" => "primary-other-installation"})
             )

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[2]]

    Application.put_env(:mcp, :crm_chat_storage_limits, %{
      source_instances_global: 2,
      source_instances_per_account: 2
    })

    assert {:error, "source_capacity"} =
             ChatActivity.ingest(
               "installation-c",
               payload(%{
                 "account_id" => "account-signal-third",
                 "batch_id" => "third-1"
               })
             )

    assert {:ok, _} =
             ChatActivity.ingest(
               "installation-a",
               payload(%{"batch_id" => "primary-2", "sequence" => 2})
             )

    assert Repo.query!("SELECT last_sequence FROM crm_chat_source_instances ORDER BY id").rows ==
             [
               [2],
               [1]
             ]
  end

  test "identity capacity rejects new rows and rolls the whole batch back" do
    Application.put_env(:mcp, :crm_chat_storage_limits, %{
      identities_global: 1,
      identities_per_account: 1
    })

    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    second_identity = %{
      "network" => "telegram",
      "peer_id" => "telegram-peer-7",
      "username" => "other_user"
    }

    second_day = %{
      "network" => "telegram",
      "peer_id" => "telegram-peer-7",
      "chat_type" => "direct",
      "local_date" => "2026-08-08",
      "first_at_utc" => "2026-08-08T09:00:00Z",
      "last_at_utc" => "2026-08-08T10:00:00Z",
      "inbound_count" => 1,
      "outbound_count" => 1
    }

    over_capacity =
      payload(%{
        "batch_id" => "batch-2",
        "sequence" => 2,
        "identities" => payload()["identities"] ++ [second_identity],
        "activity_days" => payload()["activity_days"] ++ [second_day]
      })

    assert {:error, "identity_capacity"} = ChatActivity.ingest(@installation, over_capacity)

    assert Repo.query!("SELECT COUNT(*), MAX(revision) FROM crm_external_identities").rows == [
             [1, 1]
           ]

    assert Repo.query!("SELECT COUNT(*), MAX(accepted_order) FROM crm_chat_activity_days").rows ==
             [[1, 1]]

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
    assert Repo.query!("SELECT last_sequence FROM crm_chat_source_instances").rows == [[1]]
  end

  test "activity capacity is atomic while an in-place deletion remains admissible" do
    Application.put_env(:mcp, :crm_chat_storage_limits, %{
      activity_days_global: 1,
      activity_days_per_account: 1
    })

    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    assert {:error, "activity_capacity"} =
             ChatActivity.ingest(
               @installation,
               payload_for_day("2026-08-09", %{"batch_id" => "batch-2", "sequence" => 2})
             )

    assert Repo.query!("SELECT COUNT(*), MAX(accepted_order) FROM crm_chat_activity_days").rows ==
             [[1, 1]]

    assert Repo.query!("SELECT COUNT(*), MAX(revision) FROM crm_external_identities").rows == [
             [1, 1]
           ]

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]

    deletion =
      payload(%{
        "batch_id" => "batch-delete",
        "sequence" => 2,
        "identities" => [%{"network" => "signal", "peer_id" => "signal-peer-42"}],
        "activity_days" => [
          %{
            "network" => "signal",
            "peer_id" => "signal-peer-42",
            "chat_type" => "direct",
            "local_date" => "2026-08-08",
            "deleted" => true
          }
        ]
      })

    assert {:ok, _} = ChatActivity.ingest(@installation, deletion)

    assert Repo.query!(
             "SELECT COUNT(*), MAX(deleted), MAX(accepted_order) FROM crm_chat_activity_days"
           ).rows == [[1, 1, 2]]
  end

  test "ingest receipts are retained per lane without weakening the retained replay window" do
    Application.put_env(:mcp, :crm_chat_storage_limits, %{ingest_batches_per_source: 2})

    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    assert {:ok, _} =
             ChatActivity.ingest(
               @installation,
               payload(%{"batch_id" => "batch-2", "sequence" => 2})
             )

    third_payload = payload(%{"batch_id" => "batch-3", "sequence" => 3})
    assert {:ok, third} = ChatActivity.ingest(@installation, third_payload)

    assert Repo.query!("SELECT sequence FROM crm_chat_ingest_batches ORDER BY id").rows == [
             [2],
             [3]
           ]

    assert {:ok, duplicate} = ChatActivity.ingest(@installation, third_payload)
    assert duplicate["operation"] == "duplicate"
    assert duplicate["receipt_id"] == third["receipt_id"]

    assert {:error, %{"code" => "sequence_conflict", "expected_sequence" => 4}} =
             ChatActivity.ingest(@installation, payload())

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[2]]
  end

  test "owner confirmation revalidates CardDAV and only outbound activity advances cadence" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()

    stub_contacts({:error, "CardDAV unavailable"})

    assert {:error, "CardDAV unavailable"} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "card-alice")

    stub_contacts({:ok, [contact()]})

    assert {:ok, %{"status" => "confirmed", "contact" => "Alice CardDAV"}} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "card-alice")

    assert {:error, "review_conflict"} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "card-alice")

    assert {:ok, [day]} = ChatActivity.list_activity(%{contact_uid: "card-alice"})
    assert day["inbound_count"] == 3
    assert day["outbound_count"] == 2

    assert {:ok, profile} = Crm.get_profile("card-alice")
    assert profile["last_contacted_on"] == "2026-08-08"
    assert profile["chat_activity_day_count"] == 1

    assert {:ok, _} = Crm.set_cadence(%{contact_uid: "card-alice", interval_days: 1})

    inbound_only =
      payload(%{
        "batch_id" => "batch-2",
        "sequence" => 2,
        "coverage" => %{
          "from_utc" => "2026-08-09T08:00:00Z",
          "to_utc" => "2026-08-09T12:00:00Z",
          "complete" => false
        },
        "activity_days" => [
          payload()["activity_days"]
          |> hd()
          |> Map.merge(%{
            "local_date" => "2026-08-09",
            "first_at_utc" => "2026-08-09T08:15:00Z",
            "last_at_utc" => "2026-08-09T11:45:00Z",
            "inbound_count" => 5,
            "outbound_count" => 0
          })
        ]
      })

    assert {:ok, _} = ChatActivity.ingest(@installation, inbound_only)
    assert {:ok, profile} = Crm.get_profile("card-alice")
    assert profile["last_contacted_on"] == "2026-08-08"

    assert {:ok, [overdue]} = Crm.overdue(%{as_of: ~D[2026-08-10]})
    assert overdue["last_contacted_on"] == "2026-08-08"
  end

  test "an explicit deleted day retracts bad activity without losing ordering state" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    stub_contacts({:ok, [contact()]})

    assert {:ok, _} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "card-alice")

    assert {:ok, _} = Crm.set_cadence(%{contact_uid: "card-alice", interval_days: 30})
    assert {:ok, [_day]} = ChatActivity.list_activity(%{contact_uid: "card-alice"})

    deletion =
      payload(%{
        "batch_id" => "batch-2",
        "sequence" => 2,
        "identities" => [%{"network" => "signal", "peer_id" => "signal-peer-42"}],
        "activity_days" => [
          %{
            "network" => "signal",
            "peer_id" => "signal-peer-42",
            "chat_type" => "direct",
            "local_date" => "2026-08-08",
            "deleted" => true
          }
        ]
      })

    assert {:ok, _} = ChatActivity.ingest(@installation, deletion)
    assert {:ok, []} = ChatActivity.list_activity(%{contact_uid: "card-alice"})

    assert Repo.query!(
             "SELECT deleted, first_at_utc, last_at_utc, inbound_count, outbound_count, accepted_order FROM crm_chat_activity_days"
           ).rows == [[1, nil, nil, 0, 0, 2]]

    assert {:ok, profile} = Crm.get_profile("card-alice")
    assert profile["chat_activity_day_count"] == 0
    assert profile["last_contacted_on"] == nil

    assert {:ok, [overdue]} = Crm.overdue(%{as_of: ~D[2026-08-10]})
    assert overdue["never_contacted"]
  end

  test "confirmed account and peer mappings survive a new bridge installation" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    stub_contacts({:ok, [contact()]})

    assert {:ok, _} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "card-alice")

    next_day =
      payload(%{
        "coverage" => %{
          "from_utc" => "2026-08-09T08:00:00Z",
          "to_utc" => "2026-08-09T12:00:00Z",
          "complete" => false
        },
        "activity_days" => [
          payload()["activity_days"]
          |> hd()
          |> Map.merge(%{
            "local_date" => "2026-08-09",
            "first_at_utc" => "2026-08-09T08:15:00Z",
            "last_at_utc" => "2026-08-09T11:45:00Z"
          })
        ]
      })

    assert {:ok, _} = ChatActivity.ingest("bridge-installation-beta", next_day)
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[2]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[1]]
    assert {:ok, %{total: 1}} = ChatActivity.list_identities(%{status: "confirmed"})
    assert {:ok, activity} = ChatActivity.list_activity(%{contact_uid: "card-alice"})
    assert Enum.map(activity, & &1["local_date"]) == ["2026-08-09", "2026-08-08"]
  end

  test "review suggestions bound untrusted CardDAV values and reject malformed UIDs" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())

    oversized = %{
      contact()
      | "name" => String.duplicate("n", 500),
        "emails" => ["alice@example.test" | List.duplicate(String.duplicate("e", 300), 9)],
        "phones" => ["+1 202 555 0100" | List.duplicate(String.duplicate("1", 100), 9)],
        "impps" =>
          [%{"service" => "Signal", "username" => "alice.42"}] ++
            List.duplicate(
              %{
                "service" => String.duplicate("s", 400),
                "username" => "other",
                "uri" => String.duplicate("u", 400)
              },
              9
            )
    }

    stub_contacts({:ok, [oversized]})

    assert {:ok, %{identities: [%{"suggested_contact" => suggestion}]}} =
             ChatActivity.load_review()

    assert String.length(suggestion["name"]) == 160
    assert length(suggestion["emails"]) == 3
    assert String.length(Enum.at(suggestion["emails"], 1)) == 254
    assert length(suggestion["phones"]) == 3
    assert String.length(Enum.at(suggestion["phones"], 1)) == 40
    assert length(suggestion["impps"]) == 3
    assert String.length(Enum.at(suggestion["impps"], 1)["service"]) == 256

    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    malformed_uid = "card\nmalformed"
    stub_contacts({:ok, [%{contact(malformed_uid) | "phones" => ["+12025550100"]}]})

    assert {:error, "contact_not_found"} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], malformed_uid)
  end

  test "ignore purges activity and later batches cannot silently reactivate the identity" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()

    assert {:ok, %{"status" => "ignored"}} =
             ChatActivity.ignore_identity(candidate["id"], candidate["revision"])

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[0]]

    later = payload(%{"batch_id" => "batch-2", "sequence" => 2})
    assert {:ok, _} = ChatActivity.ingest(@installation, later)
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[0]]
    assert ChatActivity.candidate_count() == {:ok, 0}

    cross_install = payload(%{"batch_id" => "beta-1", "sequence" => 1})
    assert {:ok, _} = ChatActivity.ingest("bridge-installation-beta", cross_install)
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[1]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[0]]

    assert {:ok, %{identities: [ignored]}} =
             ChatActivity.list_identities(%{status: "ignored"})

    refute Map.has_key?(ignored, "display_name")
    refute Map.has_key?(ignored, "phone_e164")

    assert {:ok, %{"status" => "candidate"}} =
             ChatActivity.reconsider_identity(ignored["id"], ignored["revision"])

    resumed = payload(%{"batch_id" => "batch-3", "sequence" => 3})
    assert {:ok, _} = ChatActivity.ingest(@installation, resumed)
    assert ChatActivity.candidate_count() == {:ok, 1}
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[1]]
  end

  test "relink moves confirmed mappings and forget leaves a replay suppression tombstone" do
    assert {:ok, _} = ChatActivity.ingest(@installation, payload())
    assert {:ok, %{identities: [candidate]}} = ChatActivity.list_identities()
    stub_contacts({:ok, [contact()]})

    assert {:ok, _} =
             ChatActivity.confirm_identity(candidate["id"], candidate["revision"], "card-alice")

    assert {:ok, result} = Crm.relink("card-alice", "card-alice-v2", "Alice V2")
    assert result["external_identities_moved"] == 1
    assert {:ok, [%{"contact_uid" => "card-alice-v2"}]} = ChatActivity.list_activity()

    assert {:ok, forgotten} = Crm.forget("card-alice-v2")
    assert forgotten["external_identities_deleted"] == 1
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identity_tombstones").rows == [[1]]

    replay = payload(%{"batch_id" => "batch-2", "sequence" => 2})
    assert {:ok, _} = ChatActivity.ingest(@installation, replay)
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[0]]

    cross_install = payload(%{"batch_id" => "beta-1", "sequence" => 1})
    assert {:ok, _} = ChatActivity.ingest("bridge-installation-beta", cross_install)
    assert Repo.query!("SELECT COUNT(*) FROM crm_external_identities").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_activity_days").rows == [[0]]
  end

  defp payload_for_day(date, overrides) do
    base =
      payload(%{
        "coverage" => %{
          "from_utc" => "#{date}T08:00:00Z",
          "to_utc" => "#{date}T12:00:00Z",
          "complete" => false
        },
        "activity_days" => [
          payload()["activity_days"]
          |> hd()
          |> Map.merge(%{
            "local_date" => date,
            "first_at_utc" => "#{date}T08:15:00Z",
            "last_at_utc" => "#{date}T11:45:00Z"
          })
        ]
      })

    deep_merge(base, overrides)
  end

  defp two_identity_review_fixture do
    alice = hd(payload()["identities"])
    alice_day = hd(payload()["activity_days"])

    bob = %{
      "network" => "signal",
      "peer_id" => "signal-peer-43",
      "display_name" => "Bob Exact",
      "phone_e164" => "+12025550101",
      "username" => "bob.43"
    }

    bob_day =
      Map.merge(alice_day, %{
        "peer_id" => "signal-peer-43",
        "inbound_count" => 1,
        "outbound_count" => 1
      })

    bob_contact = %{
      contact("card-bob", "Bob Exact")
      | "phones" => ["+1 202 555 0101"],
        "emails" => [],
        "impps" => [%{"service" => "Signal", "username" => "bob.43"}]
    }

    {payload(%{"identities" => [alice, bob], "activity_days" => [alice_day, bob_day]}),
     [contact(), bob_contact]}
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
