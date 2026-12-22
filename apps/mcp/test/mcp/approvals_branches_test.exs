defmodule Mcp.ApprovalsBranchesTest do
  @moduledoc "Branch coverage for Mcp.Approvals paths not hit by approvals_test/policy_test."
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Mcp.Approvals
  alias Mcp.Approvals.{AuditEntry, ConsoleAuditEntry}
  alias Mcp.Repos.Approvals, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    pid2 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid2)
    end)

    :ok
  end

  defp good_assertion(row, cred_id \\ "credA") do
    cd =
      Jason.encode!(%{
        "type" => "webauthn.get",
        "challenge" => Approvals.challenge_b64(row),
        "origin" => Approvals.console_origin()
      })

    %{credential_id: cred_id, client_data_json: cd}
  end

  defp stage(tool \\ "cal.delete_event", effect \\ %{"href" => "/c/1.ics", "etag" => "W/abc"}) do
    {:ok, row} = Approvals.stage(tool, effect, connection_id: "conn-1")
    row
  end

  defp audit_has_event?(pending_id, event) do
    Repo.exists?(from(a in AuditEntry, where: a.pending_id == ^pending_id and a.event == ^event))
  end

  describe "challenge derivation + summary" do
    test "challenge/1 is 32 raw bytes" do
      assert byte_size(Approvals.challenge(stage())) == 32
    end

    test "summary of a non-sensitive tool flags sensitive=false and a 12-char sha" do
      row = stage("time.get_current_time", %{"q" => 1})
      s = Approvals.summary(row)
      assert s.sensitive == false
      assert String.length(s.sha_short) == 12
      refute Map.has_key?(s, :payload_json)
    end
  end

  describe "reads" do
    test "recent/1 returns leak-free summaries newest-first" do
      a = stage()
      b = stage()
      ids = Approvals.recent() |> Enum.map(& &1.id)
      assert a.id in ids and b.id in ids
      assert Enum.all?(Approvals.recent(), &(not Map.has_key?(&1, :payload_json)))
    end

    test "resolved_payload/1 decodes the staged bytes (post-ceremony echo)" do
      row = stage("cal.delete_event", %{"href" => "/c/42.ics", "etag" => "W/z"})
      payload = Approvals.resolved_payload(Approvals.get(row.id))
      assert payload["href"] == "/c/42.ics"
      assert payload["etag"] == "W/z"
    end

    test "public_status surfaces the outcome after execute" do
      row = stage()
      assert Approvals.public_status(row.id)["approval_url"] == Approvals.approval_url(row)

      {:ok, _} = Approvals.confirm(row.id, good_assertion(row))
      {:ok, _} = Approvals.execute(row.id, fn _ -> {:ok, %{"deleted" => true}} end)

      status = Approvals.public_status(row.id)
      assert status["status"] == "executed"
      assert status["outcome"]["outcome"]["deleted"] == true
      refute Map.has_key?(status, "approval_url")
    end
  end

  describe "confirm rejection branches" do
    test "malformed client_data is rejected and audited as a generic reject" do
      row = stage()
      bad = %{credential_id: "x", client_data_json: "not-json{"}
      assert {:error, :bad_client_data} = Approvals.confirm(row.id, bad)
      assert Approvals.get(row.id).status == "pending"
      assert audit_has_event?(row.id, "confirm_rejected")
    end

    test "a missing client_data_json is rejected" do
      row = stage()
      assert {:error, :bad_client_data} = Approvals.confirm(row.id, %{credential_id: "x"})
    end

    test "a wrong clientData type is rejected" do
      row = stage()
      a = good_assertion(row)

      bad = %{
        a
        | client_data_json:
            a.client_data_json
            |> Jason.decode!()
            |> Map.put("type", "webauthn.create")
            |> Jason.encode!()
      }

      assert {:error, :bad_type} = Approvals.confirm(row.id, bad)
    end

    test "a replayed confirm on an approved row is audited as a replay" do
      row = stage()
      {:ok, _} = Approvals.confirm(row.id, good_assertion(row))
      assert {:error, {:not_pending, "approved"}} = Approvals.confirm(row.id, good_assertion(row))
      assert audit_has_event?(row.id, "replay")
    end
  end

  describe "deny / confirm_with_assertion guards" do
    test "deny on an already-approved row conflicts" do
      row = stage()
      {:ok, _} = Approvals.confirm(row.id, good_assertion(row))
      assert {:error, {:conflict, "approved"}} = Approvals.deny(row.id)
    end

    test "confirm_with_assertion on a non-pending row is refused before any ceremony" do
      row = stage()
      {:ok, _} = Approvals.deny(row.id)
      assert {:error, {:not_pending, "denied"}} = Approvals.confirm_with_assertion(row.id, %{})
    end
  end

  describe "hash-chain tamper detection" do
    test "verify_chain(:approval) flags a corrupted audit row" do
      stage()
      stage()
      assert Approvals.verify_chain(:approval) == :ok

      last = Repo.one(from(a in AuditEntry, order_by: [desc: a.id], limit: 1))
      Repo.update_all(from(a in AuditEntry, where: a.id == ^last.id), set: [event: "tampered"])

      assert {:error, _id} = Approvals.verify_chain(:approval)
    end

    test "verify_chain(:console) flags a corrupted console-audit row" do
      Approvals.console_audit("owner", "scope_edit", "conn-1")
      Approvals.console_audit("owner", "revoke", "conn-1")
      assert Approvals.verify_chain(:console) == :ok

      last = Repo.one(from(a in ConsoleAuditEntry, order_by: [desc: a.id], limit: 1))

      Repo.update_all(from(a in ConsoleAuditEntry, where: a.id == ^last.id),
        set: [action: "tampered"]
      )

      assert {:error, _id} = Approvals.verify_chain(:console)
    end
  end
end
