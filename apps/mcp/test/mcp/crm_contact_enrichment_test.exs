defmodule Mcp.CrmContactEnrichmentTestContacts do
  @moduledoc false

  def prepare_add_messaging_identity_at_href(contact_uid, href, identity) do
    send(test_pid(), {:prepare_add_messaging_identity_at_href, contact_uid, href, identity})
    Application.fetch_env!(:mcp, :crm_contact_enrichment_test_prepare_result)
  end

  def prepare_add_messaging_identities_at_href(contact_uid, href, identities) do
    send(test_pid(), {:prepare_add_messaging_identities_at_href, contact_uid, href, identities})

    case Application.fetch_env!(:mcp, :crm_contact_enrichment_test_prepare_result) do
      fun when is_function(fun, 3) -> fun.(contact_uid, href, identities)
      result -> result
    end
  end

  def put_contact(href, etag, vcard) do
    send(test_pid(), {:put_contact, href, etag, vcard})

    case Application.fetch_env!(:mcp, :crm_contact_enrichment_test_put_result) do
      fun when is_function(fun, 3) -> fun.(href, etag, vcard)
      result -> result
    end
  end

  defp test_pid, do: Application.fetch_env!(:mcp, :crm_contact_enrichment_test_pid)
end

defmodule Mcp.CrmContactEnrichmentTestDirectory do
  @moduledoc false

  def resolve_contact_href(contact_uid) do
    send(test_pid(), {:resolve_contact_href, contact_uid})

    case Application.fetch_env!(:mcp, :crm_contact_enrichment_test_directory_result) do
      fun when is_function(fun, 1) -> fun.(contact_uid)
      result -> result
    end
  end

  defp test_pid, do: Application.fetch_env!(:mcp, :crm_contact_enrichment_test_pid)
end

defmodule Mcp.CrmContactEnrichmentTest do
  use ExUnit.Case, async: false

  alias Mcp.Approvals.Executor
  alias Mcp.Crm.ChatActivity
  alias Mcp.Crm.ContactEnrichment
  alias Mcp.Repos.Crm, as: Repo

  @href "https://dav.example.test/contacts/alice.vcf"
  @etag ~s("card-v1")
  @vcard "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:card-alice\r\nFN:Alice\r\nSOCIALPROFILE;SERVICE-TYPE=Signal;VALUE=text:alice.42\r\nEND:VCARD\r\n"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)

    previous_module =
      Application.get_env(:mcp, :crm_contact_enrichment_contacts_module)

    previous_directory_module =
      Application.get_env(:mcp, :crm_contact_enrichment_directory_module)

    previous_pid = Application.get_env(:mcp, :crm_contact_enrichment_test_pid)

    previous_directory =
      Application.get_env(:mcp, :crm_contact_enrichment_test_directory_result)

    previous_prepare = Application.get_env(:mcp, :crm_contact_enrichment_test_prepare_result)
    previous_put = Application.get_env(:mcp, :crm_contact_enrichment_test_put_result)
    previous_identity_contacts = Application.get_env(:mcp, :crm_identity_contacts)

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_contacts_module,
      Mcp.CrmContactEnrichmentTestContacts
    )

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_directory_module,
      Mcp.CrmContactEnrichmentTestDirectory
    )

    Application.put_env(:mcp, :crm_contact_enrichment_test_pid, self())

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_directory_result,
      {:ok, @href}
    )

    Application.put_env(:mcp, :crm_contact_enrichment_test_put_result, {:ok, %{}})

    Application.put_env(:mcp, :crm_identity_contacts, fn ->
      {:ok,
       [
         %{
           "uid" => "card-alice",
           "name" => "Alice CardDAV",
           "phones" => [],
           "emails" => [],
           "impps" => [],
           "social_profiles" => []
         }
       ], false}
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      restore_env(:crm_contact_enrichment_contacts_module, previous_module)
      restore_env(:crm_contact_enrichment_directory_module, previous_directory_module)
      restore_env(:crm_contact_enrichment_test_pid, previous_pid)
      restore_env(:crm_contact_enrichment_test_directory_result, previous_directory)
      restore_env(:crm_contact_enrichment_test_prepare_result, previous_prepare)
      restore_env(:crm_contact_enrichment_test_put_result, previous_put)
      restore_env(:crm_identity_contacts, previous_identity_contacts)
    end)

    :ok
  end

  test "prepares an exact bound effect and executes it with a locator-free outcome" do
    identity_id = insert_identity()
    stub_prepared(changed: true)

    assert {:ok, effect} = ContactEnrichment.prepare(identity_id)

    assert_received {:resolve_contact_href, "card-alice"}

    assert_received {:prepare_add_messaging_identity_at_href, "card-alice", @href,
                     %{
                       "network" => "signal",
                       "phone_e164" => "+12025550100",
                       "username" => "alice.42"
                     }}

    assert effect["identity_id"] == identity_id
    assert effect["network"] == "signal"
    assert effect["contact"] == "Alice CardDAV"
    assert effect["contact_uid"] == "card-alice"
    assert effect["href"] == @href
    assert effect["etag"] == @etag
    assert effect["vcard"] == @vcard
    assert effect["changed"]
    assert String.match?(effect["identity_state_sha256"], ~r/\A[0-9a-f]{64}\z/)

    refute Map.has_key?(effect, "account_hash")
    refute Map.has_key?(effect, "peer_hash")
    refute Map.has_key?(effect, "account_ref")
    refute inspect(effect["vcard"]) =~ "beeper"

    assert {:ok,
            %{
              "updated" => true,
              "already_present" => false,
              "addition_count" => 1
            } = outcome} = Executor.run("console.add_contact_messaging_endpoint", effect)

    assert_received {:put_contact, @href, @etag, @vcard}
    refute inspect(outcome) =~ "dav.example"
    refute inspect(outcome) =~ "card-alice"
    refute inspect(outcome) =~ "VCARD"
  end

  test "routine ingest revision changes do not invalidate a prepared effect" do
    identity_id = insert_identity()
    stub_prepared(changed: true)

    assert {:ok, effect} = ContactEnrichment.prepare(identity_id)
    assert_received {:resolve_contact_href, "card-alice"}

    Repo.query!(
      "UPDATE crm_external_identities SET revision = revision + 1, last_seen_at = ? WHERE id = ?",
      ["2026-08-12T13:00:00Z", identity_id]
    )

    assert {:ok, %{"updated" => true}} = ContactEnrichment.execute(effect)
    assert_received {:put_contact, @href, @etag, @vcard}
  end

  test "same-second reconsider and reconfirm invalidates the older staged effect" do
    identity_id = insert_identity(unique_suffix(), status: "candidate", contact_uid: nil)

    assert {:ok, first_confirmation} = ChatActivity.confirm_identity(identity_id, 1, "card-alice")

    [[first_confirmed_at, first_nonce]] =
      Repo.query!(
        "SELECT confirmed_at, confirmation_nonce FROM crm_external_identities WHERE id = ?",
        [identity_id]
      ).rows

    stub_prepared(changed: true)

    assert {:ok, effect} = ContactEnrichment.prepare(identity_id)

    assert {:ok, reconsidered} =
             ChatActivity.reconsider_identity(identity_id, first_confirmation["revision"])

    assert {:ok, _second_confirmation} =
             ChatActivity.confirm_identity(identity_id, reconsidered["revision"], "card-alice")

    [[second_nonce]] =
      Repo.query!(
        "SELECT confirmation_nonce FROM crm_external_identities WHERE id = ?",
        [identity_id]
      ).rows

    assert byte_size(first_nonce) == 64
    assert byte_size(second_nonce) == 64
    refute first_nonce == second_nonce

    # Prove the nonce, rather than SQLite's second-resolution timestamp, is the
    # precondition that distinguishes the two confirmation instances.
    Repo.query!("UPDATE crm_external_identities SET confirmed_at = ? WHERE id = ?", [
      first_confirmed_at,
      identity_id
    ])

    assert {:error, :identity_changed} = ContactEnrichment.execute(effect)
    refute_receive {:put_contact, _, _, _}
  end

  test "legacy confirmed rows without a confirmation nonce fail closed" do
    identity_id = insert_identity(unique_suffix(), confirmation_nonce: nil)

    assert {:error, :identity_not_confirmed} = ContactEnrichment.prepare(identity_id)
    refute_receive {:resolve_contact_href, _}
    refute_receive {:prepare_add_messaging_identity_at_href, _, _, _}
  end

  test "contact-link and portable-hint drift fail before CardDAV is dialed" do
    for {column, value, expected_error} <- [
          {"contact_uid", "card-bob", :contact_changed},
          {"phone_e164", "+12025550101", :identity_changed},
          {"username", "other.42", :identity_changed}
        ] do
      identity_id = insert_identity(unique_suffix())
      stub_prepared(changed: true)
      assert {:ok, effect} = ContactEnrichment.prepare(identity_id)
      assert_received {:resolve_contact_href, _}
      assert_received {:prepare_add_messaging_identity_at_href, _, _, _}

      Repo.query!("UPDATE crm_external_identities SET #{column} = ? WHERE id = ?", [
        value,
        identity_id
      ])

      assert {:error, ^expected_error} = ContactEnrichment.execute(effect)
      refute_receive {:put_contact, _, _, _}
    end
  end

  test "an existing portable contact entry needs no staged effect or PUT" do
    identity_id = insert_identity()
    stub_prepared(changed: false)

    assert {:ok, :already_present} = ContactEnrichment.prepare(identity_id)
    assert_received {:resolve_contact_href, "card-alice"}
    assert_received {:prepare_add_messaging_identity_at_href, "card-alice", @href, _identity}
    refute_receive {:put_contact, _, _, _}
  end

  test "candidate and hint-free identities fail without consulting CardDAV" do
    candidate_id = insert_identity(unique_suffix(), status: "candidate", contact_uid: nil)

    assert {:error, :identity_not_confirmed} = ContactEnrichment.prepare(candidate_id)
    refute_receive {:resolve_contact_href, _}
    refute_receive {:prepare_add_messaging_identity_at_href, _, _, _}

    confirmed_id =
      insert_identity(unique_suffix(), network: "whatsapp", phone_e164: nil, username: "opaque")

    assert {:error, :no_portable_identity_hint} = ContactEnrichment.prepare(confirmed_id)
    refute_receive {:resolve_contact_href, _}
    refute_receive {:prepare_add_messaging_identity_at_href, _, _, _}
  end

  test "malformed effects fail closed and provider drift propagates safely" do
    assert {:error, :missing_precondition} =
             Executor.run("console.add_contact_messaging_endpoint", %{"identity_id" => 1})

    identity_id = insert_identity()
    stub_prepared(changed: true)
    assert {:ok, effect} = ContactEnrichment.prepare(identity_id)
    assert_received {:resolve_contact_href, "card-alice"}

    Application.put_env(:mcp, :crm_contact_enrichment_test_put_result, {:error, :drift})
    assert {:error, :drift} = Executor.run("console.add_contact_messaging_endpoint", effect)
  end

  test "provider errors cannot leak CardDAV locators into the persisted approval outcome" do
    identity_id = insert_identity()
    stub_prepared(changed: true)
    assert {:ok, effect} = ContactEnrichment.prepare(identity_id)

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_put_result,
      {:error, "CardDAV PUT https://private.example.test/alice.vcf -> HTTP 500"}
    )

    assert {:error, :carddav_update_failed} =
             Executor.run("console.add_contact_messaging_endpoint", effect)

    assert_received {:put_contact, @href, @etag, @vcard}
  end

  test "CardDAV preparation errors are reduced to a safe public reason" do
    identity_id = insert_identity()

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_prepare_result,
      {:error, "CardDAV GET https://private.example.test/alice.vcf -> HTTP 500"}
    )

    assert {:error, :carddav_prepare_failed} = ContactEnrichment.prepare(identity_id)
  end

  test "directory target errors fail before a raw CardDAV GET is prepared" do
    identity_id = insert_identity()

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_directory_result,
      {:error, "contact_directory_unavailable"}
    )

    assert {:error, :carddav_prepare_failed} = ContactEnrichment.prepare(identity_id)
    assert_received {:resolve_contact_href, "card-alice"}
    refute_receive {:prepare_add_messaging_identity_at_href, _, _, _}
  end

  test "batch preparation groups identities for one contact into one exact write" do
    first_id = insert_identity("batch-signal")

    second_id =
      insert_identity("batch-whatsapp",
        network: "whatsapp",
        phone_e164: "+12025550101",
        username: nil
      )

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_prepare_result,
      fn contact_uid, href, identities ->
        assert contact_uid == "card-alice"
        assert href == @href
        assert length(identities) == 2

        {:ok,
         %{
           "href" => @href,
           "etag" => @etag,
           "vcard" => @vcard,
           "uid" => "card-alice",
           "name" => "Alice CardDAV",
           "additions" => [
             %{"kind" => "social_profile", "service" => "Signal", "value" => "alice.42"},
             %{"kind" => "social_profile", "service" => "WhatsApp", "value" => "+12025550101"}
           ],
           "changed" => true
         }}
      end
    )

    assert {:ok, effect} = ContactEnrichment.prepare_batch([second_id, first_id])
    assert effect["identity_count"] == 2
    assert effect["contact_count"] == 1
    assert effect["addition_count"] == 2
    assert [%{"identity_ids" => identity_ids}] = effect["cards"]
    assert Enum.sort(identity_ids) == Enum.sort([first_id, second_id])

    assert_received {:resolve_contact_href, "card-alice"}
    assert_received {:prepare_add_messaging_identities_at_href, "card-alice", @href, identities}
    assert length(identities) == 2
    refute_receive {:prepare_add_messaging_identity_at_href, _, _, _}

    assert {:ok,
            %{
              "updated_contact_count" => 1,
              "identity_count" => 2,
              "addition_count" => 2
            } = outcome} =
             Executor.run("console.add_contact_messaging_endpoints", effect)

    assert_received {:put_contact, @href, @etag, @vcard}
    refute inspect(outcome) =~ "card-alice"
    refute inspect(outcome) =~ "dav.example"
    refute inspect(effect["identities"]) =~ "account-batch"
    refute inspect(effect["identities"]) =~ "peer-batch"
  end

  test "batch execution revalidates every identity before the first provider write" do
    first_id = insert_identity("batch-current")
    second_id = insert_identity("batch-stale")
    stub_batch_prepared()

    assert {:ok, effect} = ContactEnrichment.prepare_batch([first_id, second_id])

    Repo.query!("UPDATE crm_external_identities SET phone_e164 = ? WHERE id = ?", [
      "+12025550103",
      second_id
    ])

    assert {:error, :identity_changed} = ContactEnrichment.execute_batch(effect)
    refute_receive {:put_contact, _, _, _}
  end

  test "batch execution reports concurrent provider failures without claiming a clean no-write" do
    first_id = insert_identity("batch-alice")
    second_id = insert_identity("batch-bob", contact_uid: "card-bob")

    Application.put_env(:mcp, :crm_contact_enrichment_test_directory_result, fn uid ->
      {:ok, "https://dav.example.test/contacts/#{uid}.vcf"}
    end)

    Application.put_env(:mcp, :crm_contact_enrichment_test_prepare_result, fn uid, href, _ids ->
      {:ok,
       %{
         "href" => href,
         "etag" => @etag,
         "vcard" => "BEGIN:VCARD\r\nUID:#{uid}\r\nEND:VCARD\r\n",
         "uid" => uid,
         "name" => uid,
         "additions" => [
           %{"kind" => "social_profile", "service" => "Signal", "value" => "alice.42"}
         ],
         "changed" => true
       }}
    end)

    assert {:ok, effect} = ContactEnrichment.prepare_batch([first_id, second_id])

    Application.put_env(:mcp, :crm_contact_enrichment_test_put_result, fn href, _etag, _vcard ->
      if String.contains?(href, "card-alice"),
        do: {:ok, %{}},
        else: {:error, "private provider error"}
    end)

    assert {:error, :carddav_batch_possibly_partial} = ContactEnrichment.execute_batch(effect)
    assert_received {:put_contact, _, _, _}
    assert_received {:put_contact, _, _, _}

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_put_result,
      {:error, "private provider error"}
    )

    assert {:error, :carddav_batch_outcome_uncertain} = ContactEnrichment.execute_batch(effect)
  end

  test "batch caps selected identities and total staged bytes" do
    assert {:error, :invalid_identity_batch} =
             ContactEnrichment.prepare_batch(Enum.to_list(1..26))

    identity_id = insert_identity("oversized-batch")

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_prepare_result,
      {:ok,
       %{
         "href" => @href,
         "etag" => @etag,
         "vcard" => String.duplicate("x", 1_100_000),
         "uid" => "card-alice",
         "name" => "Alice CardDAV",
         "additions" => [
           %{"kind" => "social_profile", "service" => "Signal", "value" => "alice.42"}
         ],
         "changed" => true
       }}
    )

    assert {:error, :batch_payload_too_large} = ContactEnrichment.prepare_batch([identity_id])
  end

  defp stub_prepared(opts) do
    changed = Keyword.fetch!(opts, :changed)

    additions =
      if changed,
        do: [%{"kind" => "social_profile", "service" => "Signal", "value" => "alice.42"}],
        else: []

    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_prepare_result,
      {:ok,
       %{
         "href" => @href,
         "etag" => @etag,
         "vcard" => @vcard,
         "uid" => "card-alice",
         "name" => "Alice CardDAV",
         "network" => "signal",
         "additions" => additions,
         "changed" => changed
       }}
    )
  end

  defp stub_batch_prepared do
    Application.put_env(
      :mcp,
      :crm_contact_enrichment_test_prepare_result,
      {:ok,
       %{
         "href" => @href,
         "etag" => @etag,
         "vcard" => @vcard,
         "uid" => "card-alice",
         "name" => "Alice CardDAV",
         "additions" => [
           %{"kind" => "social_profile", "service" => "Signal", "value" => "alice.42"}
         ],
         "changed" => true
       }}
    )
  end

  defp insert_identity(suffix \\ "primary", opts \\ []) do
    status = Keyword.get(opts, :status, "confirmed")
    contact_uid = Keyword.get(opts, :contact_uid, "card-alice")
    network = Keyword.get(opts, :network, "signal")
    phone_e164 = Keyword.get(opts, :phone_e164, "+12025550100")
    username = Keyword.get(opts, :username, "alice.42")
    confirmed_at = if status == "confirmed", do: "2026-08-12T12:00:00Z", else: nil

    default_confirmation_nonce =
      if status == "confirmed" do
        :crypto.hash(:sha256, "confirmation:#{suffix}")
        |> Base.encode16(case: :lower)
      end

    confirmation_nonce = Keyword.get(opts, :confirmation_nonce, default_confirmation_nonce)

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO crm_external_identities (
          account_hash, network, peer_hash, status, contact_uid,
          observed_display_name, phone_e164, username,
          first_seen_at, last_seen_at, confirmed_at, confirmation_nonce
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        RETURNING id
        """,
        [
          "account-#{suffix}",
          network,
          "peer-#{suffix}",
          status,
          contact_uid,
          "Alice",
          phone_e164,
          username,
          "2026-08-12T11:00:00Z",
          "2026-08-12T12:00:00Z",
          confirmed_at,
          confirmation_nonce
        ]
      )

    id
  end

  defp unique_suffix, do: System.unique_integer([:positive]) |> Integer.to_string()

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
