defmodule Mcp.EmailTest do
  @moduledoc """
  The send safety core (§10.3). Exercises the non-negotiables with zero network
  (the SMTP sender is stubbed via the :email_smtp_sender app env): From-pin,
  global recipient boundary (including unrestricted + execute-time drift),
  Bcc-forbidden, header-injection guard, daily cap, exactly-once transmit, and
  delegated auto-execution within the global boundary.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Mcp.Email
  alias Mcp.Repos.Email, as: Repo
  alias Mcp.Email.{SendClaim, SentMessage}

  @conn "conn-email-1"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    # Mcp.Approvals.Policy.evaluate reads the Approvals repo (active_policy).
    pid2 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    previous_daily_cap = Application.get_env(:mcp, :email_daily_send_cap)
    previous_clock = Application.fetch_env(:mcp, :email_clock)
    previous_tz = Application.fetch_env(:mcp, :local_tz)

    on_exit(fn ->
      Application.delete_env(:mcp, :email_smtp_sender)
      Application.delete_env(:mcp, :email_allowed_recipients_override)
      Application.put_env(:mcp, :email_daily_send_cap, previous_daily_cap)
      restore_env(:email_clock, previous_clock)
      restore_env(:local_tz, previous_tz)
      restore_allowed()
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid2)
    end)

    :ok
  end

  # A sender stub that records the SMTP envelope to the test process and succeeds.
  defp stub_ok do
    test = self()

    Application.put_env(:mcp, :email_smtp_sender, fn {from, rcpts, mime}, _opts ->
      send(test, {:smtp, from, rcpts, mime})
      {:ok, "250 2.0.0 Ok: queued"}
    end)
  end

  defp stub_error(reason) do
    Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts -> {:error, reason} end)
  end

  defp set_allowed(list), do: Application.put_env(:mcp, :email_allowed_recipients, list)
  defp restore_allowed, do: set_allowed(["owner@example.com", "@trusted.example"])

  # Mirror the real path: the executor reads the resolved payload back from the
  # staged row (JSON), so round-trip before transmit.
  defp roundtrip(effect), do: effect |> Jason.encode!() |> Jason.decode!()

  defp send_args(overrides \\ %{}) do
    Map.merge(
      %{"to" => ["owner@example.com"], "subject" => "hi", "body" => "hello there"},
      overrides
    )
  end

  describe "prepare_send / resolve" do
    test "resolves a self-send into a content-bound effect" do
      assert {:ok, effect} = Email.prepare_send(send_args(), @conn)
      assert effect["from"] == "owner@example.com"
      assert effect["to"] == ["owner@example.com"]
      assert effect["recipients"] == ["owner@example.com"]
      assert effect["connection_id"] == @conn
      assert is_binary(effect["client_request_id"])
      assert String.starts_with?(effect["message_id"], "<")
      assert effect["date"] =~ ~r/\+0000$/
    end

    test "pins From — an agent-supplied from is ignored" do
      assert {:ok, effect} =
               Email.prepare_send(send_args(%{"from" => "attacker@evil.test"}), @conn)

      assert effect["from"] == "owner@example.com"
    end

    test "enforces the recipient allow-list (exact + domain)" do
      assert {:ok, _} =
               Email.prepare_send(send_args(%{"to" => ["someone@trusted.example"]}), @conn)

      assert {:error, msg} =
               Email.prepare_send(send_args(%{"to" => ["stranger@evil.test"]}), @conn)

      assert msg =~ "outside the global recipient boundary"
    end

    test "missing and empty global lists allow any syntactically valid recipient" do
      Application.delete_env(:mcp, :email_allowed_recipients)

      assert Email.allowed_recipients() == []

      assert {:ok, _effect} =
               Email.prepare_send(send_args(%{"to" => ["person@outside.example"]}), @conn)

      set_allowed([])

      assert {:ok, effect} =
               Email.prepare_send(send_args(%{"to" => ["another@outside.example"]}), @conn)

      assert effect["allowlist_snapshot"] == []
    end

    test "normalizes non-empty global rules and fails closed on malformed config" do
      set_allowed([" Owner@Example.COM ", "@TRUSTED.EXAMPLE", "owner@example.com"])

      assert Email.allowed_recipients() == ["owner@example.com", "@trusted.example"]

      set_allowed("owner@example.com")
      assert Email.allowed_recipients() == nil

      assert {:error, msg} =
               Email.prepare_send(send_args(%{"to" => ["owner@example.com"]}), @conn)

      assert msg =~ "malformed"

      set_allowed(["not-an-address"])
      assert Email.allowed_recipients() == nil
    end

    test "send policy makes the unrestricted global state explicit" do
      set_allowed([])

      policy = Email.send_policy(@conn)

      assert policy["allowed_recipients"] == []
      assert policy["all_recipients_allowed"] == true
      assert policy["note"] =~ "unrestricted"
      assert policy["note"] =~ "delegated Automation policy"
    end

    test "allow-list applies across to + cc union" do
      args = send_args(%{"to" => ["owner@example.com"], "cc" => ["stranger@evil.test"]})
      assert {:error, msg} = Email.prepare_send(args, @conn)
      assert msg =~ "stranger@evil.test"
    end

    test "forbids Bcc for agent sends" do
      assert {:error, msg} =
               Email.prepare_send(send_args(%{"bcc" => ["x@trusted.example"]}), @conn)

      assert msg =~ "Bcc is not allowed"
    end

    test "rejects header injection in subject and recipients" do
      assert {:error, m1} =
               Email.prepare_send(send_args(%{"subject" => "hi\r\nBcc: evil@x"}), @conn)

      assert m1 =~ "newline"

      assert {:error, m2} =
               Email.prepare_send(
                 send_args(%{"to" => ["owner@example.com\nRcpt: evil@x"]}),
                 @conn
               )

      assert m2 =~ "newline" or m2 =~ "invalid address"
    end

    test "rejects a malformed address" do
      assert {:error, msg} = Email.prepare_send(send_args(%{"to" => ["not-an-email"]}), @conn)
      assert msg =~ "invalid address"
    end

    test "requires a non-empty body" do
      assert {:error, msg} = Email.prepare_send(send_args(%{"body" => ""}), @conn)
      assert msg =~ "body is required"
    end

    test "enforces the per-connection daily cap" do
      Application.put_env(:mcp, :email_daily_send_cap, 2)
      on_exit(fn -> Application.put_env(:mcp, :email_daily_send_cap, 20) end)

      for _ <- 1..2, do: insert_sent(@conn)
      assert {:error, msg} = Email.prepare_send(send_args(), @conn)
      assert msg =~ "Daily send cap"
    end
  end

  describe "transmit / execute" do
    test "an unrestricted staged send executes through the SMTP seam" do
      set_allowed([])
      stub_ok()

      {:ok, effect} =
        Email.prepare_send(send_args(%{"to" => ["person@outside.example"]}), @conn)

      assert {:ok, outcome} = Email.transmit(roundtrip(effect))
      assert outcome["recipients"] == ["person@outside.example"]
      assert_receive {:smtp, "owner@example.com", ["person@outside.example"], _mime}
    end

    test "unrestricted config still rejects malformed execute-time recipients" do
      set_allowed([])
      stub_ok()
      {:ok, effect} = Email.prepare_send(send_args(), @conn)

      malformed = Map.put(roundtrip(effect), "recipients", ["not-an-address"])

      assert {:error, :drift} = Email.transmit(malformed)
      refute_receive {:smtp, _, _, _}, 50
    end

    test "sends, records, and reports the outcome" do
      stub_ok()
      {:ok, effect} = Email.prepare_send(send_args(%{"subject" => "report"}), @conn)

      assert {:ok, outcome} = Email.transmit(roundtrip(effect))
      assert outcome["recipients"] == ["owner@example.com"]
      refute outcome["idempotent"]
      assert_receive {:smtp, "owner@example.com", ["owner@example.com"], mime}
      assert mime =~ "Subject: report"
      assert mime =~ "From: owner@example.com"

      row = Repo.get_by(SentMessage, client_request_id: effect["client_request_id"])
      assert row.status == "sent"
    end

    test "is exactly-once on the client_request_id (idempotent re-execute)" do
      stub_ok()
      {:ok, effect} = Email.prepare_send(send_args(), @conn)
      payload = roundtrip(effect)

      assert {:ok, _} = Email.transmit(payload)
      assert_receive {:smtp, _, _, _}

      # A second execute of the same staged bytes must NOT hit SMTP again.
      assert {:ok, outcome2} = Email.transmit(payload)
      assert outcome2["idempotent"] == true
      refute_receive {:smtp, _, _, _}, 50

      assert Repo.aggregate(SentMessage, :count, :id) == 1
    end

    test "hard-fails with :drift if the global boundary narrowed since staging" do
      stub_ok()
      {:ok, effect} = Email.prepare_send(send_args(%{"to" => ["someone@trusted.example"]}), @conn)
      payload = roundtrip(effect)

      # Owner removes the trusted domain from the allow-list after staging.
      set_allowed(["owner@example.com"])
      assert {:error, :drift} = Email.transmit(payload)
      refute_receive {:smtp, _, _, _}, 50
      assert Repo.aggregate(SentMessage, :count, :id) == 0
    end

    test "hard-fails with :drift when unrestricted staging is narrowed before execute" do
      set_allowed([])
      stub_ok()

      {:ok, effect} =
        Email.prepare_send(send_args(%{"to" => ["person@outside.example"]}), @conn)

      set_allowed(["owner@example.com"])

      assert {:error, :drift} = Email.transmit(roundtrip(effect))
      refute_receive {:smtp, _, _, _}, 50
      assert Repo.aggregate(SentMessage, :count, :id) == 0
    end

    test "records a failed transmit and surfaces the error" do
      stub_error(:nxdomain)
      {:ok, effect} = Email.prepare_send(send_args(), @conn)

      assert {:error, :nxdomain} = Email.transmit(roundtrip(effect))
      row = Repo.get_by(SentMessage, client_request_id: effect["client_request_id"])
      assert row.status == "failed"
    end

    test "executor enforces the live cap across effects staged before any send" do
      Application.put_env(:mcp, :email_daily_send_cap, 2)
      stub_ok()

      effects =
        for n <- 1..3 do
          assert {:ok, effect} =
                   Email.prepare_send(send_args(%{"subject" => "staged #{n}"}), @conn)

          roundtrip(effect)
        end

      assert [
               {:ok, %{"subject" => "staged 1"}},
               {:ok, %{"subject" => "staged 2"}},
               {:error, cap_error}
             ] =
               Enum.map(effects, &Mcp.Approvals.Executor.run("email.send", &1))

      assert cap_error =~ "Daily send cap reached"
      assert Repo.aggregate(SentMessage, :count, :id) == 2
      assert_receive {:smtp, _, _, _}
      assert_receive {:smtp, _, _, _}
      refute_receive {:smtp, _, _, _}, 50
    end

    test "executor cap remains scoped to each connection" do
      Application.put_env(:mcp, :email_daily_send_cap, 1)
      stub_ok()

      {:ok, first} = Email.prepare_send(send_args(%{"subject" => "first"}), @conn)
      {:ok, second} = Email.prepare_send(send_args(%{"subject" => "second"}), "other-connection")

      assert {:ok, _} = Email.transmit(roundtrip(first))
      assert {:ok, _} = Email.transmit(roundtrip(second))
      assert Email.today_count(@conn) == 1
      assert Email.today_count("other-connection") == 1
      assert_receive {:smtp, _, _, _}
      assert_receive {:smtp, _, _, _}
    end

    test "concurrent effects atomically reserve the last daily slot" do
      Application.put_env(:mcp, :email_daily_send_cap, 1)
      parent = self()

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        send(parent, {:smtp_started, self()})

        receive do
          :release_smtp -> {:ok, "250 queued"}
        end
      end)

      effects =
        for n <- 1..2 do
          assert {:ok, effect} =
                   Email.prepare_send(send_args(%{"subject" => "concurrent #{n}"}), @conn)

          roundtrip(effect)
        end

      tasks = concurrent_transmits(effects)
      assert_receive {:smtp_started, smtp_pid}, 500

      yielded = Task.yield_many(tasks, 1_000)

      assert [{_task, {:ok, {:error, cap_error}}}] =
               Enum.reject(yielded, fn {_task, result} -> is_nil(result) end)

      assert cap_error =~ "Daily send cap reached"
      assert [{pending, nil}] = Enum.filter(yielded, fn {_task, result} -> is_nil(result) end)

      send(smtp_pid, :release_smtp)
      assert {:ok, _outcome} = Task.await(pending, 1_000)
      refute_receive {:smtp_started, _}, 50
      assert Repo.aggregate(SentMessage, :count, :id) == 1
    end

    test "concurrent execution of one idempotency key reaches SMTP only once even without a cap" do
      Application.put_env(:mcp, :email_daily_send_cap, 0)
      parent = self()

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        send(parent, {:smtp_started, self()})

        receive do
          :release_smtp -> {:ok, "250 queued"}
        end
      end)

      {:ok, effect} = Email.prepare_send(send_args(), @conn)
      payload = roundtrip(effect)
      tasks = concurrent_transmits([payload, payload])
      assert_receive {:smtp_started, smtp_pid}, 500

      yielded = Task.yield_many(tasks, 1_000)

      assert [{_task, {:ok, {:error, :send_outcome_unknown}}}] =
               Enum.reject(yielded, fn {_task, result} -> is_nil(result) end)

      assert [{pending, nil}] = Enum.filter(yielded, fn {_task, result} -> is_nil(result) end)

      send(smtp_pid, :release_smtp)
      assert {:ok, _outcome} = Task.await(pending, 1_000)
      refute_receive {:smtp_started, _}, 50

      assert {:ok, %{"idempotent" => true}} = Email.transmit(payload)
      assert Repo.aggregate(SentMessage, :count, :id) == 1
    end

    test "a live in-flight SMTP claim is never exposed or manually resolvable" do
      parent = self()

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        send(parent, {:smtp_in_flight, self()})

        receive do
          :release_smtp -> {:ok, "250 queued"}
        end
      end)

      {:ok, effect} = Email.prepare_send(send_args(%{"subject" => "still sending"}), @conn)
      payload = roundtrip(effect)
      transmitter = Task.async(fn -> Email.transmit(payload) end)

      assert_receive {:smtp_in_flight, smtp_pid}, 500

      assert %SendClaim{state: "in_flight"} =
               Repo.get(SendClaim, effect["client_request_id"])

      claim = Repo.get!(SendClaim, effect["client_request_id"])
      assert :erlang.binary_to_term(claim.attempt_owner, [:safe]) == smtp_pid
      refute smtp_pid == transmitter.pid

      assert Email.list_unknown_sends() == []
      assert Email.unknown_send_count() == 0
      assert {:error, :send_in_flight} = Email.check_unknown_send(effect["client_request_id"])

      assert {:error, :send_in_flight} =
               Email.prepare_unknown_send_resolution(
                 effect["client_request_id"],
                 :not_delivered,
                 "console:owner"
               )

      send(smtp_pid, :release_smtp)
      assert {:ok, %{"subject" => "still sending"}} = Task.await(transmitter, 1_000)
      assert Repo.get(SendClaim, effect["client_request_id"]) == nil

      assert Repo.get_by!(SentMessage, client_request_id: effect["client_request_id"]).status ==
               "sent"
    end

    test "a killed SMTP attempt becomes reviewable in the same BEAM lifetime" do
      parent = self()

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        send(parent, {:smtp_in_flight, self()})

        receive do
          :never_released -> {:ok, "250 queued"}
        end
      end)

      {:ok, effect} = Email.prepare_send(send_args(%{"subject" => "sender died"}), @conn)
      transmitter = Task.async(fn -> Email.transmit(roundtrip(effect)) end)
      assert_receive {:smtp_in_flight, smtp_pid}, 500
      refute smtp_pid == transmitter.pid
      assert %SendClaim{state: "in_flight"} = Repo.get(SendClaim, effect["client_request_id"])
      assert Email.list_unknown_sends() == []

      monitor = Process.monitor(smtp_pid)
      Process.exit(smtp_pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, _, :killed}, 500

      assert {:error, {:send_outcome_unknown, :attempt_process_terminated}} =
               Task.await(transmitter, 1_000)

      assert [%{client_request_id: client_request_id}] = Email.list_unknown_sends()
      assert client_request_id == effect["client_request_id"]

      assert %SendClaim{state: "outcome_unknown"} =
               Repo.get(SendClaim, effect["client_request_id"])

      assert Email.unknown_send_count() == 1
      assert Repo.aggregate(SentMessage, :count, :id) == 0
    end

    test "a recorded SMTP failure is returned instead of silently retried" do
      Application.put_env(:mcp, :email_daily_send_cap, 1)
      stub_error(:nxdomain)
      {:ok, effect} = Email.prepare_send(send_args(), @conn)
      payload = roundtrip(effect)

      assert {:error, :nxdomain} = Email.transmit(payload)

      stub_ok()

      assert {:error, {:previous_send_failed, ":nxdomain"}} = Email.transmit(payload)
      refute_receive {:smtp, _, _, _}, 50

      {:ok, replacement} = Email.prepare_send(send_args(%{"subject" => "replacement"}), @conn)
      assert {:ok, _} = Email.transmit(roundtrip(replacement))
      assert_receive {:smtp, _, _, _}

      assert Email.today_count(@conn) == 1
      assert Repo.aggregate(SentMessage, :count, :id) == 2
      assert Repo.aggregate(SendClaim, :count, :client_request_id) == 0
    end

    test "an indeterminate SMTP attempt leaves a durable no-retry claim" do
      Application.put_env(:mcp, :email_daily_send_cap, 1)

      Application.put_env(:mcp, :email_smtp_sender, fn _mail, _opts ->
        raise "transport crashed after accepting the attempt"
      end)

      {:ok, effect} = Email.prepare_send(send_args(), @conn)
      payload = roundtrip(effect)

      log =
        capture_info_log(fn ->
          assert {:error,
                  {:send_outcome_unknown,
                   {:exception, "transport crashed after accepting the attempt"}}} =
                   Email.transmit(payload)
        end)

      assert log =~ "email OUTCOME UNKNOWN"

      stub_ok()

      assert {:error, :send_outcome_unknown} = Email.transmit(payload)
      refute_receive {:smtp, _, _, _}, 50

      {:ok, replacement} = Email.prepare_send(send_args(%{"subject" => "replacement"}), @conn)

      assert {:error, cap_error} = Email.transmit(roundtrip(replacement))
      assert cap_error =~ "Daily send cap reached"

      assert Repo.aggregate(SentMessage, :count, :id) == 0
      assert Repo.aggregate(SendClaim, :count, :client_request_id) == 1

      assert %SendClaim{state: "outcome_unknown"} =
               Repo.get(SendClaim, effect["client_request_id"])

      assert [%{client_request_id: client_request_id}] = Email.list_unknown_sends()
      assert client_request_id == effect["client_request_id"]
      assert Email.unknown_send_count() == 1
    end

    test "a production post-DATA network error retains its claim and capacity slot" do
      Application.put_env(:mcp, :email_daily_send_cap, 1)

      reason =
        {:send, {:network_failure, "smtp.example.test", {:error, :timeout}}}

      stub_error(reason)
      {:ok, effect} = Email.prepare_send(send_args(), @conn)
      payload = roundtrip(effect)

      log =
        capture_info_log(fn ->
          assert {:error, {:send_outcome_unknown, ^reason}} = Email.transmit(payload)
        end)

      assert log =~ "email OUTCOME UNKNOWN"
      assert Repo.aggregate(SentMessage, :count, :id) == 0
      assert Repo.aggregate(SendClaim, :count, :client_request_id) == 1

      stub_ok()

      assert {:error, :send_outcome_unknown} = Email.transmit(payload)
      {:ok, replacement} = Email.prepare_send(send_args(%{"subject" => "replacement"}), @conn)
      assert {:error, cap_error} = Email.transmit(roundtrip(replacement))
      assert cap_error =~ "Daily send cap reached"
      refute_receive {:smtp, _, _, _}, 50

      auto_log =
        capture_info_log(fn ->
          Mcp.Approvals.Notifier.auto_executed(
            "email.send",
            @conn,
            %{id: "request-1234"},
            {:error, {:send_outcome_unknown, reason}}
          )
        end)

      assert auto_log =~ "auto-exec OUTCOME UNKNOWN"
    end

    test "takes the quota clock sample after acquiring the executor lock" do
      Application.put_env(:mcp, :email_daily_send_cap, 1)
      Application.put_env(:mcp, :local_tz, "Etc/UTC")
      stub_ok()

      {:ok, effect} = Email.prepare_send(send_args(%{"subject" => "after midnight"}), @conn)
      payload = roundtrip(effect)
      {:ok, before_midnight_dt, 0} = DateTime.from_iso8601("2026-07-29T23:59:59Z")
      {:ok, after_midnight_dt, 0} = DateTime.from_iso8601("2026-07-30T00:00:01Z")
      before_midnight = DateTime.to_unix(before_midnight_dt)
      after_midnight = DateTime.to_unix(after_midnight_dt)
      insert_sent(@conn, before_midnight)
      clock = start_supervised!({Agent, fn -> before_midnight end})
      parent = self()

      Application.put_env(:mcp, :email_clock, fn ->
        send(parent, {:email_clock_read, self()})
        Agent.get(clock, & &1)
      end)

      blocker =
        Task.async(fn ->
          Repo.transaction(
            fn ->
              send(parent, {:email_repo_locked, self()})

              receive do
                :release_email_repo -> :ok
              end
            end,
            mode: :immediate
          )
        end)

      assert_receive {:email_repo_locked, blocker_pid}, 500

      transmitter =
        Task.async(fn ->
          send(parent, :email_transmit_started)
          Email.transmit(payload)
        end)

      assert_receive :email_transmit_started, 500
      refute_receive {:email_clock_read, _}, 50

      Agent.update(clock, fn _ -> after_midnight end)
      send(blocker_pid, :release_email_repo)
      assert {:ok, :ok} = Task.await(blocker, 500)
      assert_receive {:email_clock_read, transmitter_pid}, 500
      refute transmitter_pid == transmitter.pid
      assert {:ok, outcome} = Task.await(transmitter, 1_000)
      assert outcome["sent_at"] == after_midnight
      refute_receive {:email_clock_read, _}, 50
      assert Email.today_count(@conn) == 1
    end
  end

  describe "delegated auto-execution (same framework as alpaca/cal)" do
    test "with no policy, email.send stages for passkey" do
      {:ok, effect} = Email.prepare_send(send_args(), @conn)
      assert {:fallback, :no_policy} = Mcp.Approvals.Policy.evaluate(@conn, "email.send", effect)
      assert {:pending, _row} = Mcp.Approvals.submit("email.send", effect, connection_id: @conn)
    end

    test "auto-executes within bounds when a delegated policy authorizes it" do
      stub_ok()

      {:ok, _} =
        Mcp.Approvals.Policy.create(%{
          "connection_id" => @conn,
          "tool" => "email.send",
          "constraints" => %{"daily_count_cap" => 5, "allowlist" => ["owner@example.com"]},
          "expires_at" => Mcp.Approvals.Policy.now() + 30 * 86_400
        })

      {:ok, effect} = Email.prepare_send(send_args(), @conn)

      assert {:auto_ok, outcome} =
               Mcp.Approvals.submit("email.send", effect, connection_id: @conn)

      assert outcome["recipients"] == ["owner@example.com"]
      assert_receive {:smtp, _, _, _}
    end

    test "falls back to staging when a recipient is outside the policy allow-list" do
      {:ok, _} =
        Mcp.Approvals.Policy.create(%{
          "connection_id" => @conn,
          "tool" => "email.send",
          "constraints" => %{"daily_count_cap" => 5, "allowlist" => ["someone@trusted.example"]},
          "expires_at" => Mcp.Approvals.Policy.now() + 30 * 86_400
        })

      # owner@example.com is globally allowed but NOT in this connection's policy.
      {:ok, effect} = Email.prepare_send(send_args(), @conn)

      assert {:fallback, :not_in_allowlist} =
               Mcp.Approvals.Policy.evaluate(@conn, "email.send", effect)
    end

    test "every recipient must be in the policy allow-list (not just one)" do
      {:ok, _} =
        Mcp.Approvals.Policy.create(%{
          "connection_id" => @conn,
          "tool" => "email.send",
          "constraints" => %{"daily_count_cap" => 5, "allowlist" => ["owner@example.com"]},
          "expires_at" => Mcp.Approvals.Policy.now() + 30 * 86_400
        })

      # Two globally-allowed recipients, but only one is in the policy allow-list.
      args = send_args(%{"to" => ["owner@example.com", "someone@trusted.example"]})
      {:ok, effect} = Email.prepare_send(args, @conn)

      assert {:fallback, :not_in_allowlist} =
               Mcp.Approvals.Policy.evaluate(@conn, "email.send", effect)
    end
  end

  describe "redact/1 (inbound secret stripping — email:read is an exfil vector)" do
    test "redacts OTP codes of 4-8 digits (not only 6)" do
      assert Email.redact("Your code is 1234.") =~ "[redacted-code]"
      refute Email.redact("Your code is 1234.") =~ "1234"
      assert Email.redact("PIN 90210") =~ "[redacted-code]"
      assert Email.redact("one-time code: 12345678") =~ "[redacted-code]"
    end

    test "redacts JWTs and base64/high-entropy tokens" do
      jwt =
        Enum.join(
          [
            "eyJhbGciOiJIUzI1NiJ9",
            "eyJzdWIiOiIxMjM0In0",
            "dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk"
          ],
          "."
        )

      assert Email.redact("token " <> jwt) =~ "[redacted-token]"
      refute Email.redact("token " <> jwt) =~ "eyJhbGci"
      assert Email.redact("key AKIAIOSFODNN7EXAMPLEsecretKEY0123456789") =~ "[redacted-token]"
    end

    test "redacts opaque magic links that carry no keyword" do
      assert Email.redact("Open https://acme.test/s/Ab12Cd34Ef56Gh78 now") =~ "[redacted-link]"
      assert Email.redact("Go https://acme.test/x?signin=abcd1234efgh") =~ "[redacted-link]"
    end

    test "sees through quoted-printable splitting" do
      # "123456" split across a QP soft break would dodge a naive \\d{6} scan
      out = Email.redact("code 123=\n456 here")
      assert out =~ "[redacted-code]"
      refute out =~ "123456"
    end
  end

  defp insert_sent(conn, sent_at \\ System.system_time(:second)) do
    Repo.insert!(%SentMessage{
      client_request_id:
        "mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false),
      connection_id: conn,
      from_addr: "owner@example.com",
      to_json: "[]",
      cc_json: "[]",
      recipients_json: "[]",
      status: "sent",
      sent_at: sent_at
    })
  end

  defp concurrent_transmits(effects) do
    parent = self()

    tasks =
      Enum.map(effects, fn effect ->
        Task.async(fn ->
          send(parent, {:transmit_ready, self()})

          receive do
            :transmit -> Email.transmit(effect)
          end
        end)
      end)

    for _task <- tasks, do: assert_receive({:transmit_ready, _pid}, 500)
    Enum.each(tasks, &send(&1.pid, :transmit))
    tasks
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:mcp, key)

  defp capture_info_log(fun) do
    previous_level = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log(fun)
    after
      Logger.configure(level: previous_level)
    end
  end
end
