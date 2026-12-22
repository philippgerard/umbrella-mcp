defmodule Mcp.EmailBranchesTest do
  @moduledoc """
  Pure-branch coverage for Mcp.Email not hit by email_test: the send policy,
  unrestricted boundary, to/recipient validation edges, dedup, Bcc-empty, the
  not-configured guard, and redaction passthrough/keyword-link branches. No
  network (SMTP transmit + IMAP are a separate phase).
  """
  use ExUnit.Case, async: false

  alias Mcp.Email
  alias Mcp.Repos.Email, as: Repo
  alias Mcp.Email.SentMessage

  @conn "conn-email-branches"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    pid2 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)

    on_exit(fn ->
      restore_allowed()
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid2)
    end)

    :ok
  end

  defp set_allowed(list), do: Application.put_env(:mcp, :email_allowed_recipients, list)
  defp restore_allowed, do: set_allowed(["owner@example.com", "@trusted.example"])

  defp send_args(overrides \\ %{}) do
    Map.merge(
      %{"to" => ["owner@example.com"], "subject" => "hi", "body" => "hello there"},
      overrides
    )
  end

  describe "send_policy / config" do
    test "send_policy is the secret-free agent view" do
      policy = Email.send_policy(@conn)
      assert policy["configured"] == true
      assert policy["from"] == "owner@example.com"
      assert policy["bcc_allowed"] == false
      assert policy["daily_cap"] == 20
      assert is_list(policy["allowed_recipients"])
      assert policy["all_recipients_allowed"] == false
      assert is_integer(policy["sent_today"])
      assert policy["note"] =~ "approval"
    end

    test "allowed_recipients is unrestricted when the list is empty" do
      set_allowed([])
      assert Email.allowed_recipients() == []
      assert Email.send_policy(@conn)["all_recipients_allowed"] == true
    end
  end

  describe "prepare_send validation edges" do
    test "errors when email is not configured" do
      Application.delete_env(:mcp, :email_from)
      on_exit(fn -> Application.put_env(:mcp, :email_from, "owner@example.com") end)

      assert {:error, msg} = Email.prepare_send(send_args(), @conn)
      assert msg =~ "not configured"
    end

    test "a missing or empty `to` is required" do
      assert {:error, m1} = Email.prepare_send(%{"subject" => "x", "body" => "y"}, @conn)
      assert m1 =~ "to is required"

      assert {:error, m2} = Email.prepare_send(send_args(%{"to" => ""}), @conn)
      assert m2 =~ "to is required"
    end

    test "an empty recipient list is rejected as at-least-one" do
      assert {:error, msg} = Email.prepare_send(send_args(%{"to" => []}), @conn)
      assert msg =~ "At least one recipient"
    end

    test "recipients are de-duplicated across to + cc" do
      args = send_args(%{"to" => ["owner@example.com"], "cc" => ["owner@example.com"]})
      assert {:ok, effect} = Email.prepare_send(args, @conn)
      assert effect["recipients"] == ["owner@example.com"]
    end

    test "an empty Bcc is allowed (only a populated Bcc is forbidden)" do
      assert {:ok, _} = Email.prepare_send(send_args(%{"bcc" => []}), @conn)
      assert {:ok, _} = Email.prepare_send(send_args(%{"bcc" => ""}), @conn)
    end
  end

  describe "daily-cap accounting" do
    test "today_count is 0 for a connection with no sends and counts only sent rows" do
      assert Email.today_count("nobody") == 0
      insert_sent(@conn)
      assert Email.today_count(@conn) == 1
    end
  end

  describe "redact passthrough + keyword links" do
    test "non-binary input passes through unchanged" do
      assert Email.redact(nil) == nil
      assert Email.redact(123) == 123
    end

    test "keyword magic/verify links are stripped" do
      assert Email.redact("Confirm at https://app.test/verify?t=xyz now") =~ "[redacted-link]"
      assert Email.redact("Reset https://app.test/reset/abc") =~ "[redacted-link]"
    end
  end

  defp insert_sent(conn) do
    Repo.insert!(%SentMessage{
      client_request_id:
        "mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false),
      connection_id: conn,
      from_addr: "owner@example.com",
      to_json: "[]",
      cc_json: "[]",
      recipients_json: "[]",
      status: "sent",
      sent_at: System.system_time(:second)
    })
  end
end
