defmodule Mcp.ApprovalsTest do
  @moduledoc """
  The §13.5.9 negative-test matrix (server-side portions) for the approval
  substrate. The WebAuthn assertion-signature verification (Wax) and the
  notification-token deep link are Console-layer concerns; this exercises the
  anti-substitution authority, the atomic single-use transitions, drift
  hard-fail, the speed block, and the hash-chained audit.
  """
  use ExUnit.Case, async: false

  alias Mcp.Approvals
  alias Mcp.Repos.Approvals, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    # confirm_with_assertion reaches the Auth repo (enrolled passkeys) via Mcp.Webauthn.
    pid2 = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid2)
    end)

    :ok
  end

  # A clientDataJSON whose challenge is correctly derived from the staged row.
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

  describe "stage (layer 1: content-bound resolved effect)" do
    test "writes a pending row, hashes the canonical payload, broadcasts a non-sensitive summary" do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Approvals.inbox_topic())
      # cal.delete_event is a registered sensitive tool (policy.sensitive).
      row = stage("cal.delete_event", %{"href" => "/cal/1.ics", "summary" => "hi"})

      assert row.status == "pending"
      assert String.length(row.payload_sha256) == 64
      assert row.payload_sha256 == sha_of(row.payload_json)
      assert_received {:new_pending, summary}
      assert summary.id == row.id
      assert summary.sensitive
      refute Map.has_key?(summary, :payload)
      refute Map.has_key?(summary, :payload_json)
    end

    test "canonical_json is key-order independent (stable hash)" do
      a = Approvals.canonical_json(%{"b" => 1, "a" => %{"y" => 2, "x" => 1}})
      b = Approvals.canonical_json(%{"a" => %{"x" => 1, "y" => 2}, "b" => 1})
      assert a == b
    end

    test "stage_once reuses an identical pending idempotent effect" do
      effect = %{"connection_id" => "client-1", "scopes" => ["email:send", "time:read"]}

      assert {:ok, first, :staged} =
               Approvals.stage_once("console.set_connection_scopes", effect,
                 connection_id: "console"
               )

      assert {:ok, second, :existing} =
               Approvals.stage_once("console.set_connection_scopes", effect,
                 connection_id: "console"
               )

      assert second.id == first.id

      assert Repo.aggregate(Mcp.Approvals.PendingAction, :count, :id) == 1
    end

    test "stage_once keeps different origins and effects distinct" do
      effect = %{"connection_id" => "client-1", "scopes" => ["email:send"]}

      assert {:ok, first, :staged} =
               Approvals.stage_once("console.set_connection_scopes", effect,
                 connection_id: "console-a"
               )

      assert {:ok, other_origin, :staged} =
               Approvals.stage_once("console.set_connection_scopes", effect,
                 connection_id: "console-b"
               )

      assert {:ok, other_effect, :staged} =
               Approvals.stage_once(
                 "console.set_connection_scopes",
                 %{effect | "scopes" => ["bank:read"]},
                 connection_id: "console-a"
               )

      assert MapSet.size(MapSet.new([first.id, other_origin.id, other_effect.id])) == 3
    end

    test "stage_once reuses one pending row for different effects on the same target" do
      first_effect = %{"connection_id" => "client-1", "scopes" => ["email:send"]}
      changed_effect = %{"connection_id" => "client-1", "scopes" => ["bank:read"]}

      assert {:ok, first, :staged} =
               Approvals.stage_once("console.set_connection_scopes", first_effect,
                 connection_id: "console",
                 dedupe_fields: ["connection_id"]
               )

      assert {:ok, reused, :existing} =
               Approvals.stage_once("console.set_connection_scopes", changed_effect,
                 connection_id: "console",
                 dedupe_fields: ["connection_id"]
               )

      assert reused.id == first.id
      assert Approvals.resolved_payload(reused) == first_effect
      assert Repo.aggregate(Mcp.Approvals.PendingAction, :count, :id) == 1
    end

    test "stage_once keeps different logical targets separate" do
      assert {:ok, first, :staged} =
               Approvals.stage_once(
                 "console.set_connection_scopes",
                 %{"connection_id" => "client-1", "scopes" => ["email:send"]},
                 connection_id: "console",
                 dedupe_fields: ["connection_id"]
               )

      assert {:ok, second, :staged} =
               Approvals.stage_once(
                 "console.set_connection_scopes",
                 %{"connection_id" => "client-2", "scopes" => ["email:send"]},
                 connection_id: "console",
                 dedupe_fields: ["connection_id"]
               )

      refute second.id == first.id
      assert Repo.aggregate(Mcp.Approvals.PendingAction, :count, :id) == 2
    end

    test "stage_once broadcasts only after the new row is readable" do
      parent = self()

      start_supervised!(
        {Task,
         fn ->
           Phoenix.PubSub.subscribe(Mcp.PubSub, Approvals.inbox_topic())
           send(parent, :subscriber_ready)

           receive do
             {:new_pending, %{id: id}} -> send(parent, {:row_on_broadcast, Approvals.get(id)})
           end
         end}
      )

      assert_receive :subscriber_ready

      assert {:ok, row, :staged} =
               Approvals.stage_once(
                 "console.set_connection_scopes",
                 %{"connection_id" => "client-1", "scopes" => ["email:send"]},
                 connection_id: "console",
                 dedupe_fields: ["connection_id"]
               )

      assert_receive {:row_on_broadcast, %Mcp.Approvals.PendingAction{id: id}}
      assert id == row.id
    end

    test "terminal transitions broadcast inbox resolution" do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Approvals.inbox_topic())
      row = stage()
      assert_received {:new_pending, %{id: id}}
      assert id == row.id

      assert {:ok, denied} = Approvals.deny(row.id)
      assert_received {:resolved, %{id: ^id, status: "denied"}}
      assert denied.status == "denied"
    end

    test "approval does not broadcast resolution until execution is terminal" do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Approvals.inbox_topic())
      row = stage()
      assert_received {:new_pending, %{id: id}}

      assert {:ok, approved} = Approvals.confirm(row.id, good_assertion(row))
      assert approved.status == "approved"
      refute_received {:resolved, %{id: ^id}}

      assert {:ok, %{done: true}} = Approvals.execute(row.id, fn _ -> {:ok, %{done: true}} end)

      assert_received {:resolved, %{id: ^id, status: "executed", execution_ok: true} = summary}

      refute Map.has_key?(summary, :payload)
      refute Map.has_key?(summary, :outcome)
    end

    test "failed execution broadcasts the persisted failure state without its outcome" do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Approvals.inbox_topic())
      row = stage()
      assert_received {:new_pending, %{id: id}}

      assert {:ok, _approved} = Approvals.confirm(row.id, good_assertion(row))
      assert {:error, :drift} = Approvals.execute(row.id, fn _ -> {:error, :drift} end)

      assert_received {:resolved, %{id: ^id, status: "executed", execution_ok: false} = summary}

      refute Map.has_key?(summary, :payload)
      refute Map.has_key?(summary, :outcome)
    end
  end

  describe "confirm (layers 2+3: row-derived challenge, atomic single-use)" do
    test "happy path: a valid assertion approves; execute runs the resolved bytes" do
      row = stage()
      assert {:ok, approved} = Approvals.confirm(row.id, good_assertion(row))
      assert approved.status == "approved"
      assert approved.approved_by == "webauthn:credA"

      assert {:ok, %{"deleted" => true}} =
               Approvals.execute(row.id, fn payload ->
                 assert payload["href"] == "/c/1.ics"
                 {:ok, %{"deleted" => true}}
               end)

      assert Approvals.get(row.id).status == "executed"
      assert Approvals.verify_chain(:approval) == :ok
    end

    # §13.5.9a — a retargeted challenge/origin is rejected.
    test "a tampered challenge is rejected (anti-substitution)" do
      row = stage()
      a = good_assertion(row)
      bad = %{a | client_data_json: tamper(a.client_data_json, "challenge", "AAAA")}
      assert {:error, :challenge_mismatch} = Approvals.confirm(row.id, bad)
      assert Approvals.get(row.id).status == "pending"
    end

    test "a wrong origin is rejected" do
      row = stage()
      a = good_assertion(row)
      bad = %{a | client_data_json: tamper(a.client_data_json, "origin", "https://evil.example")}
      assert {:error, :origin_mismatch} = Approvals.confirm(row.id, bad)
    end

    test "the derived challenge changes with id/sha/nonce" do
      r1 = stage()
      r2 = stage()
      assert Approvals.challenge_b64(r1) != Approvals.challenge_b64(r2)
      # cross-row replay: r1's assertion must not approve r2
      assert {:error, :challenge_mismatch} = Approvals.confirm(r2.id, good_assertion(r1))
    end

    # §13.5.9b — a replayed approval (second confirm) fails.
    test "double-confirm is rejected (single-use)" do
      row = stage()
      assert {:ok, _} = Approvals.confirm(row.id, good_assertion(row))
      assert {:error, {:not_pending, "approved"}} = Approvals.confirm(row.id, good_assertion(row))
    end

    # §13.5.9e — humanly-impossible-speed approve is blocked + flagged.
    test "an approve faster than the human floor is blocked and audited" do
      Application.put_env(:mcp, :approvals_min_human_seconds, 10)
      on_exit(fn -> Application.put_env(:mcp, :approvals_min_human_seconds, 0) end)

      row = stage()
      assert {:error, :too_fast} = Approvals.confirm(row.id, good_assertion(row))
      assert Approvals.get(row.id).status == "pending"
      assert audit_has_event?(row.id, "speed_block")
    end
  end

  describe "execute (layer 1 re-validation)" do
    # §13.5.9c — drift hard-fails and the row stays consumed (no silent retry).
    test "executor drift hard-fails; the staged bytes cannot be re-run" do
      row = stage()
      {:ok, _} = Approvals.confirm(row.id, good_assertion(row))

      assert {:error, :drift} = Approvals.execute(row.id, fn _ -> {:error, :drift} end)
      consumed = Approvals.get(row.id)
      assert consumed.status == "executed"
      assert consumed.outcome_json =~ "drift"

      # re-running the same staged row is impossible (single-use)
      assert {:error, {:conflict, "executed"}} =
               Approvals.execute(row.id, fn _ -> {:ok, :should_not_run} end)
    end

    test "execute on a non-approved row is refused" do
      row = stage()
      assert {:error, {:conflict, "pending"}} = Approvals.execute(row.id, fn _ -> {:ok, :x} end)
    end

    test "an exception in the executor is caught and recorded, not raised" do
      row = stage()
      {:ok, _} = Approvals.confirm(row.id, good_assertion(row))
      assert {:error, {:exception, _}} = Approvals.execute(row.id, fn _ -> raise "boom" end)
      assert Approvals.get(row.id).status == "executed"
    end
  end

  describe "deny / expiry" do
    test "deny needs no passkey and is atomic" do
      row = stage()
      assert {:ok, denied} = Approvals.deny(row.id)
      assert denied.status == "denied"
      # a denied row cannot then be approved
      assert {:error, {:not_pending, "denied"}} = Approvals.confirm(row.id, good_assertion(row))
    end

    test "an expired row is rejected at confirm and swept" do
      {:ok, row} = Approvals.stage("cal.delete_event", %{"href" => "/x"}, ttl: 0)
      assert {:error, :expired} = Approvals.confirm(row.id, good_assertion(row))
      assert Approvals.get(row.id).status == "expired"
    end

    test "sweep_expired marks stale pending rows expired" do
      {:ok, row} = Approvals.stage("cal.delete_event", %{"href" => "/y"}, ttl: 0)
      assert Approvals.sweep_expired() >= 1
      assert Approvals.get(row.id).status == "expired"
    end

    test "sweep atomically releases an expired auto reservation and blocks a late executor" do
      connection_id = "orphaned-auto-reservation"
      tool = "alpaca.place_stock_order"
      row = insert_expired_auto_reservation(connection_id, tool)

      assert Mcp.Approvals.Policy.today_usage(connection_id, tool) == {1, 75.0}
      assert Approvals.sweep_expired() == 1
      assert Approvals.get(row.id).status == "expired"
      assert Mcp.Approvals.Policy.today_usage(connection_id, tool) == {0, 0.0}

      assert {:error, {:conflict, "expired"}} =
               Approvals.execute(row.id, fn _payload ->
                 send(self(), :late_executor_ran)
                 {:ok, :unexpected}
               end)

      refute_received :late_executor_ran
      assert audit_has_event?(row.id, "expired")
    end

    test "expiry and a late execute race have one safe winner" do
      connection_id = "auto-expiry-race"
      tool = "alpaca.place_stock_order"
      row = insert_expired_auto_reservation(connection_id, tool)
      parent = self()

      sweep =
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> Approvals.sweep_expired()
          end
        end)

      execute =
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go ->
              Approvals.execute(row.id, fn _payload ->
                send(parent, {:race_executor_ran, row.id})
                {:ok, :executed}
              end)
          end
        end)

      assert_receive {:ready, sweep_pid}
      assert_receive {:ready, execute_pid}
      send(sweep_pid, :go)
      send(execute_pid, :go)

      sweep_result = Task.await(sweep)
      execute_result = Task.await(execute)

      case Approvals.get(row.id).status do
        "expired" ->
          assert sweep_result == 1
          assert execute_result == {:error, {:conflict, "expired"}}
          refute_received {:race_executor_ran, _}
          assert Mcp.Approvals.Policy.today_usage(connection_id, tool) == {0, 0.0}

        "executed" ->
          assert sweep_result == 0
          assert execute_result == {:ok, :executed}
          assert_received {:race_executor_ran, id}
          assert id == row.id
          assert Mcp.Approvals.Policy.today_usage(connection_id, tool) == {1, 75.0}
      end
    end
  end

  describe "tiering + reads" do
    test "the sensitive set is derived from each tool's declared policy/0" do
      # Registered sensitive tools (policy.sensitive == true).
      assert Approvals.sensitive_tool?("cal.delete_event")
      assert Approvals.sensitive_tool?("cal.update_event")
      assert Approvals.sensitive_tool?("alpaca.place_stock_order")
      # email.send self-registers (policy.sensitive) and is auto-grantable through
      # the same delegated framework as the other contexts (§10.3).
      assert Approvals.sensitive_tool?("email.send")
      assert "email.send" in Mcp.Registry.auto_grantable_tools()
      # Non-sensitive registered tools.
      refute Approvals.sensitive_tool?("cal.list_calendars")
      refute Approvals.sensitive_tool?("time.get_current_time")
      # bank tools aren't built yet, so they're not in the set — they'll
      # self-register (policy.sensitive) once implemented.
      refute Approvals.sensitive_tool?("bank.auth_start")
    end

    test "list_pending excludes expired and never leaks the payload" do
      live = stage()
      {:ok, _expired} = Approvals.stage("cal.delete_event", %{"href" => "/z"}, ttl: 0)
      Approvals.sweep_expired()

      ids = Approvals.list_pending() |> Enum.map(& &1.id)
      assert live.id in ids
      assert Enum.all?(Approvals.list_pending(), &(not Map.has_key?(&1, :payload)))
    end
  end

  describe "assertion orchestration + dispatch (the gate)" do
    test "the executor dispatches by tool and refuses unknown tools" do
      assert {:error, {:no_executor, "nope.tool"}} = Mcp.Approvals.Executor.run("nope.tool", %{})
    end

    test "the executor dispatches the alpaca-trade tools to the (fail-closed) client" do
      assert {:error, m} = Mcp.Approvals.Executor.run("alpaca.cancel_order", %{"order_id" => "x"})
      assert m =~ "ALPACA_API_KEY"

      assert {:error, _} =
               Mcp.Approvals.Executor.run("alpaca.place_stock_order", %{
                 "symbol" => "AAPL",
                 "side" => "buy",
                 "qty" => 1
               })
    end

    test "the executor applies a console.set_secret (staged host rebinding) via Secrets.put" do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)

      on_exit(fn ->
        Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
        # Secrets.put mirrors the value into app env live; restore the config/test.exs
        # default so later email tests still see a configured relay (don't delete it).
        Application.put_env(:mcp, :email_smtp_relay, "smtp.example.test")
      end)

      assert {:ok, expected_revision} =
               Mcp.Secrets.mutation_revision("email", "smtp_relay")

      payload = %{
        "context" => "email",
        "key" => "smtp_relay",
        "value" => "smtp.example.net",
        "expected_revision" => expected_revision,
        "label" => "SMTP server",
        "created_by" => "console:owner"
      }

      assert {:ok, %{"saved" => "email.smtp_relay"}} =
               Mcp.Approvals.Executor.run("console.set_secret", payload)

      assert Mcp.Secrets.get("email", "smtp_relay") == "smtp.example.net"
      assert Application.get_env(:mcp, :email_smtp_relay) == "smtp.example.net"

      # a blank staged value is rejected by Secrets, not applied
      assert {:error, :empty} =
               Mcp.Approvals.Executor.run("console.set_secret", %{
                 "context" => "email",
                 "key" => "smtp_relay",
                 "value" => "   ",
                 "expected_revision" => expected_revision
               })

      assert {:error, :missing_precondition} =
               Mcp.Approvals.Executor.run("console.set_secret", %{
                 "context" => "email",
                 "key" => "smtp_relay",
                 "value" => "smtp.example.org"
               })
    end

    test "the settings executor delegates typed list validation and revision checks to Secrets" do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)
      previous = Application.fetch_env(:mcp, :email_allowed_recipients)

      on_exit(fn ->
        Ecto.Adapters.SQL.Sandbox.stop_owner(pid)

        case previous do
          {:ok, value} -> Application.put_env(:mcp, :email_allowed_recipients, value)
          :error -> Application.delete_env(:mcp, :email_allowed_recipients)
        end
      end)

      Application.put_env(:mcp, :email_allowed_recipients, [])

      assert {:ok, revision} =
               Mcp.Secrets.mutation_revision("email", "allowed_recipients")

      assert {:ok, %{"saved" => "email.allowed_recipients"}} =
               Mcp.Approvals.Executor.run("console.set_secret", %{
                 "context" => "email",
                 "key" => "allowed_recipients",
                 "value" => [" Owner@Example.com ", "@EXAMPLE.COM"],
                 "expected_revision" => revision
               })

      assert Mcp.Secrets.get("email", "allowed_recipients") ==
               ["owner@example.com", "@example.com"]

      assert {:error, :invalid_string_list} =
               Mcp.Approvals.Executor.run("console.set_secret", %{
                 "context" => "email",
                 "key" => "allowed_recipients",
                 "value" => %{"unexpected" => true},
                 "expected_revision" => revision
               })

      assert {:error, :setting_changed} =
               Mcp.Approvals.Executor.run("console.set_secret", %{
                 "context" => "email",
                 "key" => "allowed_recipients",
                 "value" => [],
                 "expected_revision" => revision
               })
    end

    test "the executor clears only catalog entries that require Settings step-up" do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)
      previous_tz = Application.fetch_env(:mcp, :local_tz)
      previous_env = System.get_env("LOCAL_TZ")
      System.delete_env("LOCAL_TZ")

      on_exit(fn ->
        Ecto.Adapters.SQL.Sandbox.stop_owner(pid)

        case previous_tz do
          {:ok, value} -> Application.put_env(:mcp, :local_tz, value)
          :error -> Application.delete_env(:mcp, :local_tz)
        end

        case previous_env do
          nil -> System.delete_env("LOCAL_TZ")
          value -> System.put_env("LOCAL_TZ", value)
        end
      end)

      assert :ok = Mcp.Secrets.put("environment", "local_tz", "Europe/Berlin", "test")
      assert {:ok, plan} = Mcp.Secrets.clear_plan("environment", "local_tz")

      assert {:ok, %{"cleared" => "environment.local_tz"}} =
               Mcp.Approvals.Executor.run("console.clear_secret", %{
                 "context" => "environment",
                 "key" => "local_tz",
                 "fallback" => plan.fallback,
                 "expected_revision" => plan.expected_revision,
                 "created_by" => "console:owner"
               })

      assert Mcp.Secrets.get("environment", "local_tz") == nil
      assert Application.get_env(:mcp, :local_tz) == "Etc/UTC"

      assert {:error, :not_step_up_setting} =
               Mcp.Approvals.Executor.run("console.clear_secret", %{
                 "context" => "environment",
                 "key" => "sync_enabled",
                 "fallback" => false,
                 "expected_revision" => "reviewed"
               })
    end

    test "secret recovery requires trusted context and persists only a safe outcome" do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)
      session_id = "executor-secret-session-0123456789"
      request_id = Ecto.UUID.generate()
      token = String.duplicate("z", 32)
      previous = Application.fetch_env(:mcp, :beeper_ingest_token)

      on_exit(fn ->
        Mcp.Security.SecretRevealGrants.revoke_console_session(session_id)
        Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
        restore_app_env(:beeper_ingest_token, previous)
      end)

      assert :ok = Mcp.Secrets.put("beeper", "ingest_token", token, "test")
      assert {:ok, plan} = Mcp.Secrets.reveal_plan("beeper", "ingest_token")

      payload = %{
        "context" => "beeper",
        "key" => "ingest_token",
        "label" => "Bridge ingest token",
        "expected_revision" => plan.expected_revision,
        "created_by" => "console:owner"
      }

      assert {:error, :missing_execution_context} =
               Mcp.Approvals.Executor.run("console.reveal_secret", payload)

      assert {:error, :reveal_unavailable} =
               Mcp.Approvals.Executor.preflight("console.reveal_secret", payload, %{})

      assert :ok =
               Mcp.Security.SecretRevealGrants.prepare(
                 request_id,
                 session_id,
                 "beeper",
                 "ingest_token",
                 plan.expected_revision,
                 self()
               )

      context = %{pending_id: request_id, console_session_id: session_id}
      assert :ok = Mcp.Approvals.Executor.preflight("console.reveal_secret", payload, context)

      assert {:ok, outcome} =
               Mcp.Approvals.Executor.run("console.reveal_secret", payload, context)

      assert outcome == %{
               "delivery" => "ephemeral",
               "expires_in_seconds" => 30
             }

      assert {:ok, redemption_capability} =
               Mcp.Security.SecretRevealGrants.claim_delivery(request_id)

      refute inspect(payload) =~ token
      refute inspect(outcome) =~ token
      refute inspect(outcome) =~ redemption_capability
    end

    test "secret recovery executor fails closed when the stored revision drifts" do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Secrets, shared: true)
      session_id = "executor-drift-session-0123456789"
      request_id = Ecto.UUID.generate()
      previous = Application.fetch_env(:mcp, :beeper_ingest_token)

      on_exit(fn ->
        Mcp.Security.SecretRevealGrants.revoke_console_session(session_id)
        Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
        restore_app_env(:beeper_ingest_token, previous)
      end)

      assert :ok =
               Mcp.Secrets.put("beeper", "ingest_token", String.duplicate("a", 32), "test")

      assert {:ok, plan} = Mcp.Secrets.reveal_plan("beeper", "ingest_token")

      payload = %{
        "context" => "beeper",
        "key" => "ingest_token",
        "expected_revision" => plan.expected_revision
      }

      assert :ok =
               Mcp.Security.SecretRevealGrants.prepare(
                 request_id,
                 session_id,
                 "beeper",
                 "ingest_token",
                 plan.expected_revision,
                 self()
               )

      assert :ok =
               Mcp.Secrets.put("beeper", "ingest_token", String.duplicate("b", 32), "test")

      context = %{pending_id: request_id, console_session_id: session_id}
      assert :ok = Mcp.Approvals.Executor.preflight("console.reveal_secret", payload, context)

      assert {:error, :setting_changed} =
               Mcp.Approvals.Executor.run("console.reveal_secret", payload, context)

      assert {:error, :not_found} =
               Mcp.Security.SecretRevealGrants.claim_delivery(request_id)
    end

    test "confirm_with_assertion on a missing id is not_found" do
      assert {:error, :not_found} = Approvals.confirm_with_assertion("nope", %{})
    end

    test "confirm_with_assertion with no enrolled passkey / bad assertion never executes" do
      row = stage("cal.delete_event", %{"href" => "/c/9.ics", "etag" => "W/x"})

      bad = %{
        credential_id: "x",
        authenticator_data: "y",
        signature: "z",
        client_data_json: "w"
      }

      assert {:error, _} = Approvals.confirm_with_assertion(row.id, bad)
      # never approved, never executed — stays pending
      assert Approvals.get(row.id).status == "pending"
    end

    test "public_status reflects lifecycle without leaking the payload" do
      row = stage()
      status = Approvals.public_status(row.id)
      assert status["status"] == "pending"
      assert status["request_id"] == row.id
      refute Map.has_key?(status, "payload_json")
      assert Approvals.public_status("missing") == nil
    end

    test "public_status_for_connection requires the matching connection and allowed tool" do
      row = stage()

      assert %{"request_id" => request_id, "tool" => "cal.delete_event"} =
               Approvals.public_status_for_connection(
                 row.id,
                 "conn-1",
                 ["cal.delete_event", "cal.update_event"]
               )

      assert request_id == row.id

      assert Approvals.public_status_for_connection(
               row.id,
               "conn-other",
               ["cal.delete_event"]
             ) == nil

      assert Approvals.public_status_for_connection(row.id, "conn-1", ["email.send"]) == nil
      assert Approvals.public_status_for_connection(row.id, nil, ["cal.delete_event"]) == nil
      assert Approvals.public_status_for_connection(row.id, "conn-1", []) == nil

      # Trusted internal callers retain the global lookup.
      assert Approvals.public_status(row.id)["request_id"] == row.id
    end
  end

  describe "console audit chain (13a)" do
    test "console_audit hash-chains and verifies" do
      Approvals.console_audit("owner", "scope_edit", "conn-1")
      Approvals.console_audit("owner", "revoke", "conn-1")
      assert Approvals.verify_chain(:console) == :ok
    end

    test "ChainVerifier.perform/1 checks both chains and completes" do
      stage()
      Approvals.console_audit("owner", "verify_probe", nil)
      assert Mcp.Approvals.ChainVerifier.perform(%Oban.Job{}) == :ok
    end
  end

  describe "audit chain serialization (fork race)" do
    # Regression for the head-read/insert race: two concurrent appends could
    # both read the same head hash and fork the chain. Appends now take the
    # SQLite write lock for read-head + insert, so concurrent writers serialize
    # and every entry links a distinct predecessor.
    test "concurrent console appends never fork the chain" do
      1..25
      |> Task.async_stream(
        fn i -> Approvals.console_audit("owner", "race_probe", "target-#{i}") end,
        max_concurrency: 25,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.run()

      assert Approvals.verify_chain(:console) == :ok

      prevs =
        Mcp.Approvals.ConsoleAuditEntry
        |> Repo.all()
        |> Enum.map(& &1.prev_hash)

      assert length(prevs) == 25
      assert prevs == Enum.uniq(prevs)
    end

    test "concurrent stages keep the approval chain intact" do
      1..15
      |> Task.async_stream(
        fn i ->
          {:ok, _} = Approvals.stage("cal.delete_event", %{"href" => "/race/#{i}.ics"})
        end,
        max_concurrency: 15,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.run()

      assert Approvals.verify_chain(:approval) == :ok

      prevs =
        Mcp.Approvals.AuditEntry
        |> Repo.all()
        |> Enum.map(& &1.prev_hash)

      assert length(prevs) == 15
      assert prevs == Enum.uniq(prevs)
    end
  end

  # helpers

  defp sha_of(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_app_env(key, :error), do: Application.delete_env(:mcp, key)

  defp tamper(json, key, val) do
    json |> Jason.decode!() |> Map.put(key, val) |> Jason.encode!()
  end

  defp audit_has_event?(pending_id, event) do
    import Ecto.Query

    Repo.exists?(
      from(a in Mcp.Approvals.AuditEntry,
        where: a.pending_id == ^pending_id and a.event == ^event
      )
    )
  end

  defp insert_expired_auto_reservation(connection_id, tool) do
    now = Approvals.now()

    Repo.insert!(%Mcp.Approvals.PendingAction{
      id: Ecto.UUID.generate(),
      tool: tool,
      payload_json: Jason.encode!(%{"symbol" => "AAPL", "notional" => 75}),
      payload_sha256: "orphaned-auto-reservation",
      nonce: "nonce",
      status: "approved",
      origin_connection_id: connection_id,
      requested_at: now - 10,
      expires_at: now - 1,
      approved_at: now - 10,
      approved_by: "auto:#{connection_id}",
      notional_usd: 75.0
    })
  end
end
