defmodule Mcp.Email.UnknownSendReconciliationTest do
  use ExUnit.Case, async: false

  alias Mcp.Approvals.ConsoleAuditEntry
  alias Mcp.DataSources.Events
  alias Mcp.Email
  alias Mcp.Email.{SendClaim, SentMessage, UnknownSendReconciliation}
  alias Mcp.Repos.Approvals, as: ApprovalsRepo
  alias Mcp.Repos.Email, as: EmailRepo

  @crid "mcp-unknown-1"
  @message_id "<unknown-1@example.com>"

  setup do
    email_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(EmailRepo, shared: true)
    approvals_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(ApprovalsRepo, shared: true)
    previous_mailbox = Application.fetch_env(:mcp, :email_sent_mailbox)
    previous_checker = Application.fetch_env(:mcp, :email_sent_evidence_checker)
    previous_sender = Application.fetch_env(:mcp, :email_smtp_sender)

    Application.put_env(:mcp, :email_sent_mailbox, "Sent")

    on_exit(fn ->
      restore_env(:email_sent_mailbox, previous_mailbox)
      restore_env(:email_sent_evidence_checker, previous_checker)
      restore_env(:email_smtp_sender, previous_sender)
      Ecto.Adapters.SQL.Sandbox.stop_owner(email_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(approvals_owner)
    end)

    :ok
  end

  describe "list_unknown_sends/0" do
    test "returns only the bounded owner-review metadata" do
      insert_claim()

      assert [
               %{
                 client_request_id: @crid,
                 subject: "Quarterly report",
                 recipients: ["owner@example.com", "copy@trusted.example"],
                 message_id: @message_id,
                 claimed_at: 1_753_800_000
               } = item
             ] = UnknownSendReconciliation.list_unknown_sends()

      assert Map.keys(item) |> Enum.sort() ==
               [:claimed_at, :client_request_id, :message_id, :recipients, :subject]

      refute Map.has_key?(item, :body)
      refute Map.has_key?(item, :from)
      refute Map.has_key?(item, :to)
      refute Map.has_key?(item, :cc)
    end

    test "caps the newest-first display while reporting the complete count" do
      rows =
        for n <- 1..101 do
          %{
            client_request_id: "mcp-bounded-#{String.pad_leading(to_string(n), 3, "0")}",
            state: "outcome_unknown",
            attempt_owner: :erlang.term_to_binary(self()),
            connection_id: "conn-email",
            from_addr: "owner@example.com",
            to_json: ~s(["owner@example.com"]),
            cc_json: "[]",
            recipients_json: ~s(["owner@example.com"]),
            subject: "Message #{n}",
            message_id: "<bounded-#{n}@example.com>",
            claimed_at: n
          }
        end

      assert {101, nil} = EmailRepo.insert_all(SendClaim, rows)
      items = UnknownSendReconciliation.list_unknown_sends()

      assert length(items) == 100
      assert hd(items).client_request_id == "mcp-bounded-101"
      assert List.last(items).client_request_id == "mcp-bounded-002"
      refute Enum.any?(items, &(&1.client_request_id == "mcp-bounded-001"))
      assert UnknownSendReconciliation.unknown_send_count() == 101
      assert Email.unknown_send_count() == 101
    end
  end

  describe "in-flight crash recovery" do
    test "an indeterminate attempt becoming reviewable emits a privacy-safe lifecycle event" do
      claim = SendClaim.from_effect(claim_effect(), 1_753_800_000)
      EmailRepo.insert!(claim)
      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())

      assert {:ok, %SendClaim{state: "outcome_unknown"}} =
               UnknownSendReconciliation.mark_outcome_unknown(claim)

      assert_receive {:data_source_updated, "email", "delivery"}
    end

    test "the synchronous boot barrier makes abandoned claims reviewable" do
      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      owner_ref = Process.monitor(owner)
      send(owner, :stop)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}

      effect = claim_effect()
      EmailRepo.insert!(SendClaim.from_effect(effect, 1_753_800_000, owner))

      assert %SendClaim{state: "in_flight"} = EmailRepo.get(SendClaim, @crid)

      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())
      start_supervised!({Mcp.Email.SendClaimBoot, name: nil})

      assert_receive {:data_source_updated, "email", "delivery"}
      assert %SendClaim{state: "outcome_unknown"} = EmailRepo.get(SendClaim, @crid)

      assert [%{client_request_id: @crid}] =
               UnknownSendReconciliation.list_unknown_sends()

      assert UnknownSendReconciliation.unknown_send_count() == 1
    end

    test "the boot barrier is never restarted on its own" do
      assert %{restart: :temporary} = Mcp.Email.SendClaimBoot.child_spec([])
    end
  end

  describe "check_unknown_send/1" do
    test "requires an explicitly configured Sent mailbox and retains the claim" do
      insert_claim()
      Application.delete_env(:mcp, :email_sent_mailbox)

      assert {:error, :sent_mailbox_not_configured} =
               UnknownSendReconciliation.check_unknown_send(@crid)

      assert_claim_retained()
      assert EmailRepo.aggregate(SentMessage, :count, :id) == 0
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 0
    end

    test "rejects a malformed or injectable Message-ID before the checker runs" do
      insert_claim(message_id: "<safe@example.com>\r\nALL")
      test_pid = self()

      Application.put_env(:mcp, :email_sent_evidence_checker, fn _mailbox, _criteria ->
        send(test_pid, :checker_called)
        {:ok, []}
      end)

      assert {:error, :malformed_message_id} =
               UnknownSendReconciliation.check_unknown_send(@crid)

      refute_receive :checker_called
      assert_claim_retained()
    end

    test "rejects malformed persisted metadata before checking provider evidence" do
      insert_claim()

      EmailRepo.update_all(SendClaim, set: [recipients_json: "not-json"])
      test_pid = self()

      Application.put_env(:mcp, :email_sent_evidence_checker, fn _mailbox, _criteria ->
        send(test_pid, :checker_called)
        {:ok, []}
      end)

      assert {:error, :malformed_claim} =
               UnknownSendReconciliation.check_unknown_send(@crid)

      refute_receive :checker_called
      assert_claim_retained()
    end

    test "uses an injection-safe exact Message-ID candidate query" do
      assert {:ok, ~s(HEADER Message-ID "#{@message_id}")} =
               UnknownSendReconciliation.message_id_search_criteria(@message_id)

      assert {:error, :malformed_message_id} =
               UnknownSendReconciliation.message_id_search_criteria("<safe@example.com>\"\r\nALL")
    end

    test "retains the claim on transport errors without recording a resolution audit" do
      insert_claim()

      Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
        {:error, :timeout}
      end)

      assert {:error, :timeout} = UnknownSendReconciliation.check_unknown_send(@crid)
      assert_claim_retained()
      assert EmailRepo.aggregate(SentMessage, :count, :id) == 0
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 0
    end

    test "treats IMAP SEARCH hits as candidates and requires an exact fetched header" do
      insert_claim()
      test_pid = self()

      Application.put_env(:mcp, :email_sent_evidence_checker, fn mailbox, criteria ->
        send(test_pid, {:evidence_query, mailbox, criteria})

        {:ok,
         [
           %{
             "headers" => %{
               "message-id" => @message_id <> ".substring-only"
             }
           }
         ]}
      end)

      assert {:ok, :not_found} = UnknownSendReconciliation.check_unknown_send(@crid)

      assert_receive {:evidence_query, "Sent", ~s(HEADER Message-ID "#{@message_id}")}
      assert_claim_retained()
      assert EmailRepo.aggregate(SentMessage, :count, :id) == 0
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 0
    end

    test "exact Sent evidence atomically records success, removes the claim, and audits no payload" do
      insert_claim()

      Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
        {:ok, [%{"headers" => %{"message-id" => "  #{@message_id}  "}}]}
      end)

      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())
      assert {:ok, :resolved} = UnknownSendReconciliation.check_unknown_send(@crid)
      assert_receive {:data_source_updated, "email", "delivery"}

      assert EmailRepo.get(SendClaim, @crid) == nil
      row = EmailRepo.get_by!(SentMessage, client_request_id: @crid)
      assert row.status == "sent"
      assert row.message_id == @message_id
      assert row.sent_at == 1_753_800_000
      assert row.smtp_response == "verified in configured Sent mailbox"

      [audit] = ApprovalsRepo.all(ConsoleAuditEntry)
      assert audit.actor == "console"
      assert audit.action == "email_send_reconcile_sent_evidence"
      assert audit.target == @crid
      refute inspect(audit) =~ "Quarterly report"
      refute inspect(audit) =~ "owner@example.com"

      # A repeated operator click observes the terminal ledger and does not add
      # a second audit row or lifecycle event.
      assert {:ok, :resolved} = UnknownSendReconciliation.check_unknown_send(@crid)
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 1
      refute_receive {:data_source_updated, "email", "delivery"}
    end

    test "concurrent exact-evidence checks resolve once and append one resolution audit" do
      insert_claim()

      Application.put_env(:mcp, :email_sent_evidence_checker, fn "Sent", _criteria ->
        {:ok, [%{"headers" => %{"message-id" => @message_id}}]}
      end)

      results =
        1..2
        |> Task.async_stream(
          fn _ -> UnknownSendReconciliation.check_unknown_send(@crid) end,
          max_concurrency: 2,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert results == [{:ok, :resolved}, {:ok, :resolved}]
      assert EmailRepo.aggregate(SentMessage, :count, :id) == 1
      assert EmailRepo.aggregate(SendClaim, :count, :client_request_id) == 0
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 1
    end

    test "malformed checker responses fail closed and retain the claim" do
      insert_claim()
      Application.put_env(:mcp, :email_sent_evidence_checker, fn _, _ -> {:ok, %{}} end)

      assert {:error, :malformed_sent_evidence_response} =
               UnknownSendReconciliation.check_unknown_send(@crid)

      assert_claim_retained()
    end
  end

  describe "manual Console resolution" do
    test "the Console-only reconciliation tool is never delegated" do
      insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 :delivered,
                 "console:owner"
               )

      assert {:fallback, :not_auto_eligible} =
               Mcp.Approvals.Policy.evaluate(
                 "conn-email",
                 "console.reconcile_email_send",
                 effect
               )
    end

    test "prepare returns the complete nested claim snapshot without a message body" do
      insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 :delivered,
                 "console:owner"
               )

      assert effect == %{
               "client_request_id" => @crid,
               "resolution" => "delivered",
               "expected" => %{
                 "connection_id" => "conn-email",
                 "from" => "owner@example.com",
                 "to" => ["owner@example.com"],
                 "cc" => ["copy@trusted.example"],
                 "recipients" => ["owner@example.com", "copy@trusted.example"],
                 "subject" => "Quarterly report",
                 "message_id" => @message_id,
                 "claimed_at" => 1_753_800_000
               },
               "created_by" => "console:owner"
             }

      refute Map.has_key?(effect, "body")
      refute Map.has_key?(effect["expected"], "body")
    end

    test "delivered writes a sent ledger row and permanently suppresses SMTP replay" do
      original_effect = insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 "delivered",
                 "console:owner"
               )

      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())

      assert {:ok,
              %{
                "client_request_id" => @crid,
                "resolution" => "delivered",
                "status" => "sent"
              }} =
               Mcp.Approvals.Executor.run("console.reconcile_email_send", effect)

      assert_receive {:data_source_updated, "email", "delivery"}
      assert EmailRepo.get(SendClaim, @crid) == nil
      assert EmailRepo.get_by!(SentMessage, client_request_id: @crid).status == "sent"
      assert_resolution_audit("console:owner", "email_send_reconcile_delivered")

      test_pid = self()

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        send(test_pid, :smtp_called)
        {:ok, "250 queued"}
      end)

      assert {:ok, %{"idempotent" => true}} = Email.transmit(original_effect)
      refute_receive :smtp_called
    end

    test "not_delivered writes a failed ledger row and requires a new request id to resend" do
      original_effect = insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 :not_delivered,
                 "console:owner"
               )

      assert {:ok, %{"resolution" => "not_delivered", "status" => "failed"}} =
               Mcp.Approvals.Executor.run("console.reconcile_email_send", effect)

      row = EmailRepo.get_by!(SentMessage, client_request_id: @crid)
      assert row.status == "failed"
      assert row.error =~ "owner confirmed non-delivery"
      assert EmailRepo.get(SendClaim, @crid) == nil
      assert_resolution_audit("console:owner", "email_send_reconcile_not_delivered")

      test_pid = self()

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        send(test_pid, :smtp_called)
        {:ok, "250 queued"}
      end)

      assert {:error, {:previous_send_failed, error}} = Email.transmit(original_effect)
      assert error =~ "owner confirmed non-delivery"
      refute_receive :smtp_called
    end

    test "full-snapshot drift consumes no claim and writes no ledger or mutation audit" do
      insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 :delivered,
                 "console:owner"
               )

      drifted = put_in(effect, ["expected", "subject"], "A different subject")
      Phoenix.PubSub.subscribe(Mcp.PubSub, Events.topic())

      assert {:error, :drift} =
               Mcp.Approvals.Executor.run("console.reconcile_email_send", drifted)

      refute_receive {:data_source_updated, "email", "delivery"}
      assert_claim_retained()
      assert EmailRepo.aggregate(SentMessage, :count, :id) == 0
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 0
    end

    test "executor rejects missing or malformed preconditions" do
      assert {:error, :missing_precondition} =
               Mcp.Approvals.Executor.run("console.reconcile_email_send", %{
                 "client_request_id" => @crid,
                 "resolution" => "delivered",
                 "created_by" => "console:owner"
               })

      assert {:error, :missing_precondition} =
               Mcp.Approvals.Executor.run("console.reconcile_email_send", %{
                 "client_request_id" => @crid,
                 "resolution" => "delivered",
                 "expected" => %{},
                 "created_by" => "console:owner"
               })

      insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 :delivered,
                 "console:owner"
               )

      assert {:error, :missing_precondition} =
               effect
               |> Map.put("body", "must never be staged for reconciliation")
               |> then(&Mcp.Approvals.Executor.run("console.reconcile_email_send", &1))

      assert_claim_retained()
    end

    test "concurrent approvals transition one claim exactly once" do
      insert_claim()

      assert {:ok, effect} =
               UnknownSendReconciliation.prepare_unknown_send_resolution(
                 @crid,
                 :delivered,
                 "console:owner"
               )

      results =
        1..2
        |> Task.async_stream(
          fn _ -> Mcp.Approvals.Executor.run("console.reconcile_email_send", effect) end,
          max_concurrency: 2,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &match?({:ok, %{"status" => "sent"}}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :drift})) == 1
      assert EmailRepo.aggregate(SentMessage, :count, :id) == 1
      assert EmailRepo.aggregate(SendClaim, :count, :client_request_id) == 0
      assert ApprovalsRepo.aggregate(ConsoleAuditEntry, :count, :id) == 1
    end
  end

  defp insert_claim(overrides \\ []) do
    effect = claim_effect(overrides)

    claim = SendClaim.from_effect(effect, 1_753_800_000)
    EmailRepo.insert!(%{claim | state: "outcome_unknown"})
    effect
  end

  defp claim_effect(overrides \\ []) do
    %{
      "client_request_id" => @crid,
      "connection_id" => "conn-email",
      "from" => "owner@example.com",
      "to" => ["owner@example.com"],
      "cc" => ["copy@trusted.example"],
      "recipients" => ["owner@example.com", "copy@trusted.example"],
      "subject" => "Quarterly report",
      "message_id" => Keyword.get(overrides, :message_id, @message_id),
      "body" => "sensitive message body that must never enter the claim"
    }
  end

  defp assert_claim_retained do
    assert %SendClaim{} = EmailRepo.get(SendClaim, @crid)
  end

  defp assert_resolution_audit(actor, action) do
    [audit] = ApprovalsRepo.all(ConsoleAuditEntry)
    assert audit.actor == actor
    assert audit.action == action
    assert audit.target == @crid
    refute inspect(audit) =~ "Quarterly report"
    refute inspect(audit) =~ "owner@example.com"
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:mcp, key)
end
