defmodule Mcp.Approvals.PolicyTest do
  @moduledoc "Delegated auto-execution policy engine — the decision matrix is fail-safe by construction."
  use ExUnit.Case, async: false

  alias Mcp.Approvals
  alias Mcp.Approvals.{AutoPolicy, Policy, PendingAction}
  alias Mcp.Repos.Approvals, as: Repo

  @conn "client-trader"
  @tool "alpaca.place_stock_order"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp stub_position(body, status \\ 200) do
    keys = [:alpaca_api_key, :alpaca_secret_key, :alpaca_paper, :alpaca_request]
    previous = Map.new(keys, &{&1, Application.fetch_env(:mcp, &1)})

    Application.put_env(:mcp, :alpaca_api_key, "key-test")
    Application.put_env(:mcp, :alpaca_secret_key, "secret-test")
    Application.put_env(:mcp, :alpaca_paper, true)

    Application.put_env(:mcp, :alpaca_request, fn :get, url, nil ->
      assert url =~ "/v2/positions/"
      {:ok, %Finch.Response{status: status, body: body}}
    end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)
    end)
  end

  # A minimally-bounded grant: tests that aren't about the floor get a default
  # daily-count cap + a 30-day expiry so they satisfy §13.6, while staying free to
  # override either via `constraints` / `expires_at`.
  defp grant(constraints \\ %{}, expires_at \\ nil) do
    {:ok, p} =
      Policy.create(%{
        "connection_id" => @conn,
        "tool" => @tool,
        "constraints" => Map.merge(%{"daily_count_cap" => 100}, constraints),
        "expires_at" => expires_at || Policy.now() + 30 * 86_400,
        "created_by" => "webauthn:test"
      })

    p
  end

  defp grant_for(tool, constraints) do
    %{
      "connection_id" => @conn,
      "tool" => tool,
      "constraints" => Map.merge(%{"daily_count_cap" => 100}, constraints),
      "expires_at" => Policy.now() + 30 * 86_400,
      "created_by" => "webauthn:test"
    }
  end

  defp order(over \\ %{}),
    do: Map.merge(%{"symbol" => "AAPL", "side" => "buy", "notional" => 100}, over)

  describe "evaluate — fail-safe defaults" do
    test "no connection / no policy falls back to approval" do
      assert {:fallback, :no_connection} = Policy.evaluate(nil, @tool, order())
      assert {:fallback, :no_policy} = Policy.evaluate(@conn, @tool, order())
    end

    test "a bounded policy auto-approves a normal order" do
      grant()
      assert :auto = Policy.evaluate(@conn, @tool, order())
    end

    test "a revoked policy no longer authorizes" do
      p = grant()
      {:ok, _} = Policy.revoke(p.id)
      assert {:fallback, :no_policy} = Policy.evaluate(@conn, @tool, order())
    end

    test "an expired policy falls back" do
      grant(%{}, Policy.now() - 10)
      assert {:fallback, :expired} = Policy.evaluate(@conn, @tool, order())
    end
  end

  describe "evaluate — per-action cap" do
    test "under cap auto, over cap falls back" do
      grant(%{"per_action_cap" => 500})
      assert :auto = Policy.evaluate(@conn, @tool, order(%{"notional" => 499}))

      assert {:fallback, :over_per_action_cap} =
               Policy.evaluate(@conn, @tool, order(%{"notional" => 501}))
    end

    test "unknown amount under a cap fails safe (qty order, no price available)" do
      grant(%{"per_action_cap" => 500})
      effect = %{"symbol" => "AAPL", "side" => "buy", "qty" => 10}
      assert {:fallback, :amount_unknown} = Policy.evaluate(@conn, @tool, effect)
    end
  end

  describe "evaluate — allow-list" do
    test "in-list auto, out-of-list falls back" do
      grant(%{"allowlist" => ["AAPL", "MSFT"]})
      assert :auto = Policy.evaluate(@conn, @tool, order(%{"symbol" => "AAPL"}))

      assert {:fallback, :not_in_allowlist} =
               Policy.evaluate(@conn, @tool, order(%{"symbol" => "TSLA"}))
    end
  end

  describe "evaluate — daily caps" do
    test "daily count cap falls back once today's auto-execs reach it" do
      grant(%{"daily_count_cap" => 1})
      assert :auto = Policy.evaluate(@conn, @tool, order())
      insert_auto_executed(%{"symbol" => "AAPL", "notional" => 100})
      assert {:fallback, :over_daily_count} = Policy.evaluate(@conn, @tool, order())
    end

    test "daily notional cap sums today's auto-execs" do
      grant(%{"daily_notional_cap" => 250})
      insert_auto_executed(%{"symbol" => "AAPL", "notional" => 200})
      assert :auto = Policy.evaluate(@conn, @tool, order(%{"notional" => 40}))

      assert {:fallback, :over_daily_notional} =
               Policy.evaluate(@conn, @tool, order(%{"notional" => 60}))
    end

    test "an in-flight approved reservation (not yet executed) counts toward the cap (M3)" do
      grant(%{"daily_count_cap" => 1})
      # a slot reserved by a concurrent claim is `approved` before it executes;
      # it must already consume the daily budget so the next claim fails closed.
      insert_auto_approved(%{"symbol" => "AAPL", "notional" => 100})
      assert {:fallback, :over_daily_count} = Policy.evaluate(@conn, @tool, order())
    end

    test "a pre-boundary approved reservation stays charged through execution today" do
      utc_start = utc_day_start()
      row = insert_auto_approved_at(utc_start - 1, 100)

      # The reservation may still execute after midnight. It must therefore
      # reserve both dimensions before execution instead of disappearing from
      # today's admission check at the UTC rollover.
      assert Policy.today_usage(@conn, @tool) == {1, 100.0}

      grant(%{"daily_count_cap" => 1})

      assert {:fallback, :over_daily_count} =
               Policy.evaluate(@conn, @tool, order(%{"notional" => 25}))

      grant(%{"daily_count_cap" => 100, "daily_notional_cap" => 120})

      assert {:fallback, :over_daily_notional} =
               Policy.evaluate(@conn, @tool, order(%{"notional" => 25}))

      assert {:ok, :executed} = Approvals.execute(row.id, fn _payload -> {:ok, :executed} end)

      # Moving the reservation to `executed` must not open a second admission
      # window: the execution timestamp now charges the same current-day slot.
      assert Policy.today_usage(@conn, @tool) == {1, 100.0}
    end

    test "UTC usage is invariant under extreme or invalid LOCAL_TZ changes" do
      preserve_local_tz()
      utc_start = utc_day_start()

      insert_auto_executed_at(utc_start - 1, 900)
      insert_auto_executed_at(min(utc_start + 1, Policy.now()), 100)

      for timezone <- ["Etc/UTC", "Pacific/Kiritimati", "Etc/GMT+12", "not/a-time-zone"] do
        Application.put_env(:mcp, :local_tz, timezone)
        assert Policy.today_usage(@conn, @tool) == {1, 100.0}
      end
    end

    test "LOCAL_TZ cannot reset or extend delegated count and notional budgets" do
      preserve_local_tz()
      utc_start = utc_day_start()

      # Place one reservation immediately before and one immediately after the
      # UTC boundary. A mutable local-day window would count either zero or both
      # under the extreme zones below; a stable UTC window counts exactly one.
      insert_auto_executed_at(utc_start - 1, 900)
      insert_auto_executed_at(min(utc_start + 1, Policy.now()), 100)

      grant(%{"daily_count_cap" => 1})

      for timezone <- ["Pacific/Kiritimati", "Etc/GMT+12"] do
        Application.put_env(:mcp, :local_tz, timezone)

        assert {:fallback, :over_daily_count} =
                 Policy.evaluate(@conn, @tool, order(%{"notional" => 40}))
      end

      grant(%{"daily_count_cap" => 2})

      for timezone <- ["Pacific/Kiritimati", "Etc/GMT+12"] do
        Application.put_env(:mcp, :local_tz, timezone)
        assert :auto = Policy.evaluate(@conn, @tool, order(%{"notional" => 40}))
      end

      grant(%{"daily_count_cap" => 100, "daily_notional_cap" => 120})

      for timezone <- ["Pacific/Kiritimati", "Etc/GMT+12"] do
        Application.put_env(:mcp, :local_tz, timezone)

        assert {:fallback, :over_daily_notional} =
                 Policy.evaluate(@conn, @tool, order(%{"notional" => 40}))
      end

      grant(%{"daily_count_cap" => 100, "daily_notional_cap" => 200})

      for timezone <- ["Pacific/Kiritimati", "Etc/GMT+12"] do
        Application.put_env(:mcp, :local_tz, timezone)
        assert :auto = Policy.evaluate(@conn, @tool, order(%{"notional" => 40}))
      end
    end
  end

  describe "evaluate — amount dimensions (bundle grants)" do
    test "close_position uses its resolved absolute position notional for a per-action cap" do
      stub_position(~s({"symbol":"AAPL","market_value":"-499.50","current_price":"100"}))
      {:ok, _} = Policy.create(grant_for("alpaca.close_position", %{"per_action_cap" => 500}))
      assert :auto = Policy.evaluate(@conn, "alpaca.close_position", %{"symbol" => "AAPL"})
    end

    test "close_position over the per-action cap falls back" do
      stub_position(~s({"symbol":"AAPL","market_value":"501","current_price":"100"}))
      {:ok, _} = Policy.create(grant_for("alpaca.close_position", %{"per_action_cap" => 500}))

      assert {:fallback, :over_per_action_cap} =
               Policy.evaluate(@conn, "alpaca.close_position", %{"symbol" => "AAPL"})
    end

    test "an unresolved close_position amount fails closed even without a dollar cap" do
      stub_position(~s({"symbol":"AAPL","market_value":"not-a-number"}))

      Repo.insert!(%AutoPolicy{
        id: Ecto.UUID.generate(),
        connection_id: @conn,
        tool: "alpaca.close_position",
        enabled: true,
        constraints_json: nil,
        expires_at: nil,
        created_at: Policy.now(),
        created_by: "owner",
        revoked: false
      })

      assert {:fallback, :amount_unknown} =
               Policy.evaluate(@conn, "alpaca.close_position", %{"symbol" => "AAPL"})
    end

    test "a prepared close evaluation cannot replace its amount with not-applicable" do
      stub_position(~s({"symbol":"AAPL","market_value":"100","current_price":"100"}))
      {:ok, _} = Policy.create(grant_for("alpaca.close_position", %{}))
      effect = %{"symbol" => "AAPL"}

      assert {:ok, {:ok, 100.0}} =
               Policy.prepare_evaluation(@conn, "alpaca.close_position", effect)

      assert {:fallback, :amount_unknown} =
               Policy.evaluate_prepared(
                 @conn,
                 "alpaca.close_position",
                 effect,
                 :not_applicable
               )
    end

    test "a per-action cap is rejected for cancel_order, which has no notional dimension" do
      assert {:error, "notional constraints do not apply to this tool"} =
               Policy.create(grant_for("alpaca.cancel_order", %{"per_action_cap" => 500}))
    end

    test "an allow-list still applies to close_position (it has a symbol dimension)" do
      stub_position(~s({"symbol":"AAPL","market_value":"100","current_price":"100"}))
      {:ok, _} = Policy.create(grant_for("alpaca.close_position", %{"allowlist" => ["AAPL"]}))
      assert :auto = Policy.evaluate(@conn, "alpaca.close_position", %{"symbol" => "AAPL"})

      assert {:fallback, :not_in_allowlist} =
               Policy.evaluate(@conn, "alpaca.close_position", %{"symbol" => "TSLA"})
    end

    test "an allow-list is rejected for a targetless tool" do
      assert {:error, "target lists do not apply to this tool"} =
               Policy.create(grant_for("alpaca.cancel_order", %{"allowlist" => ["AAPL"]}))
    end

    test "a deny-list is rejected for a targetless tool" do
      assert {:error, "target lists do not apply to this tool"} =
               Policy.create(grant_for("alpaca.cancel_order", %{"denylist" => ["TSLA"]}))
    end

    test "a legacy targetless policy with an unsupported list fails closed at evaluation" do
      Repo.insert!(%AutoPolicy{
        id: Ecto.UUID.generate(),
        connection_id: @conn,
        tool: "alpaca.cancel_order",
        enabled: true,
        constraints_json: Jason.encode!(%{"allowlist" => ["AAPL"]}),
        expires_at: Policy.now() + 86_400,
        created_at: Policy.now(),
        created_by: "owner",
        revoked: false
      })

      assert {:fallback, :target_constraint_not_applicable} =
               Policy.evaluate(@conn, "alpaca.cancel_order", %{"order_id" => "o1"})
    end
  end

  describe "evaluate — deny-list" do
    test "a denied target falls back; others auto" do
      grant(%{"denylist" => ["TSLA"]})
      assert :auto = Policy.evaluate(@conn, @tool, order(%{"symbol" => "AAPL"}))

      assert {:fallback, :in_denylist} =
               Policy.evaluate(@conn, @tool, order(%{"symbol" => "TSLA"}))
    end

    test "deny-list matching is case-insensitive (a case-variant target is still denied)" do
      grant(%{"denylist" => ["TSLA"]})

      # The lists are a HARD control gating no-passkey auto-execution: a lowercase
      # (or mixed-case) symbol must not slip past a deny-list entry.
      assert {:fallback, :in_denylist} =
               Policy.evaluate(@conn, @tool, order(%{"symbol" => "tsla"}))

      assert {:fallback, :in_denylist} =
               Policy.evaluate(@conn, @tool, order(%{"symbol" => "Tsla"}))
    end
  end

  describe "evaluate — case-insensitive allow-list" do
    test "a case-variant target is still allowed" do
      grant(%{"allowlist" => ["AAPL"]})
      assert :auto = Policy.evaluate(@conn, @tool, order(%{"symbol" => "aapl"}))
      assert :auto = Policy.evaluate(@conn, @tool, order(%{"symbol" => "AaPl"}))

      assert {:fallback, :not_in_allowlist} =
               Policy.evaluate(@conn, @tool, order(%{"symbol" => "MSFT"}))
    end
  end

  describe "grant capability validation" do
    test "todo.sync cannot receive new delegated grants" do
      assert {:error, "tool is not eligible for delegated auto-execution"} =
               Policy.validate_grant(grant_for("todo.sync", %{}))
    end

    test "contact lists match a vCard UID case-sensitively and fall back to href" do
      tool = "contacts.update_contact"
      href = "https://dav.example.test/addressbooks/personal/contact.vcf"

      {:ok, _policy} =
        Policy.create(
          grant_for(tool, %{
            "allowlist" => ["Contact-UID-1"],
            "daily_count_cap" => 3
          })
        )

      assert :auto = Policy.evaluate(@conn, tool, %{"uid" => "Contact-UID-1", "href" => href})

      assert {:fallback, :not_in_allowlist} =
               Policy.evaluate(@conn, tool, %{"uid" => "contact-uid-1", "href" => href})

      assert Mcp.Tools.ContactsUpdateContact.policy_target(%{
               "uid" => "Contact-UID-1",
               "href" => href
             }) == "Contact-UID-1"

      assert Mcp.Tools.ContactsUpdateContact.policy_target(%{"uid" => nil, "href" => href}) ==
               href
    end

    test "malformed and inapplicable constraints are rejected instead of ignored" do
      assert {:error, "daily_count_cap must be a positive integer"} =
               Policy.validate_grant(grant_for(@tool, %{"daily_count_cap" => "3"}))

      assert {:error, "allowlist contains an invalid target"} =
               Policy.validate_grant(grant_for(@tool, %{"allowlist" => "AAPL"}))

      assert {:error, "constraints must be a map"} =
               Policy.validate_grant(%{
                 "connection_id" => @conn,
                 "tool" => @tool,
                 "constraints" => false,
                 "expires_at" => nil
               })

      assert {:error, "tool is not eligible for delegated auto-execution"} =
               Policy.validate_grant(grant_for("time.get_current_time", %{}))
    end

    test "a malformed stored constraint document fails closed without crashing" do
      policy =
        Repo.insert!(%AutoPolicy{
          id: Ecto.UUID.generate(),
          connection_id: @conn,
          tool: "cal.update_event",
          enabled: true,
          constraints_json: "false",
          expires_at: nil,
          created_at: Policy.now(),
          created_by: "owner",
          revoked: false
        })

      assert {:fallback, :invalid_constraints} =
               Policy.evaluate(@conn, "cal.update_event", %{})

      assert Policy.authorization_status(policy) == {:invalid, :invalid_constraints}
      assert Policy.constraints(policy) == %{}
    end

    test "a row for a nondelegatable tool is not classified as active" do
      policy = %AutoPolicy{
        tool: "time.get_current_time",
        enabled: true,
        revoked: false,
        constraints_json: nil,
        expires_at: nil
      }

      assert Policy.authorization_status(policy) == {:invalid, :not_auto_eligible}
    end

    test "batch validation leaves the existing policy unchanged when any grant is invalid" do
      {:ok, original} = Policy.create(grant_for(@tool, %{"per_action_cap" => 100}))

      assert {:error, "notional constraints do not apply to this tool"} =
               Policy.create_many([
                 grant_for(@tool, %{"per_action_cap" => 200}),
                 grant_for("alpaca.cancel_order", %{"per_action_cap" => 200})
               ])

      assert Policy.active_policy(@conn, @tool).id == original.id
      assert Policy.constraints(Policy.active_policy(@conn, @tool))["per_action_cap"] == 100
    end

    test "the executor's top-level connection cannot be overridden by a nested grant" do
      assert {:ok, %{"created" => 1}} =
               Mcp.Approvals.Executor.run("console.grant_auto_policy", %{
                 "connection_id" => @conn,
                 "created_by" => "console:owner",
                 "grants" => [
                   %{
                     "connection_id" => "redirected-client",
                     "created_by" => "nested",
                     "tool" => "alpaca.cancel_order",
                     "constraints" => %{},
                     "expires_at" => nil
                   }
                 ]
               })

      policy = Policy.active_policy(@conn, "alpaca.cancel_order")
      assert policy.created_by == "console:owner"
      refute Policy.active_policy("redirected-client", "alpaca.cancel_order")
    end

    test "a legacy Todo policy has no delegated authority" do
      policy =
        Repo.insert!(%AutoPolicy{
          id: Ecto.UUID.generate(),
          connection_id: @conn,
          tool: "todo.sync",
          enabled: true,
          constraints_json: Jason.encode!(%{"daily_count_cap" => 5}),
          expires_at: nil,
          created_at: Policy.now(),
          created_by: "owner",
          revoked: false
        })

      assert Policy.authorization_status(policy) == {:invalid, :not_auto_eligible}

      assert {:fallback, :not_auto_eligible} =
               Policy.evaluate(@conn, "todo.sync", %{"plan" => []})
    end
  end

  describe "grant executor (multi-tool)" do
    test "one capability-correct grant creates a policy per tool" do
      assert {:ok, %{"created" => 3}} =
               Mcp.Approvals.Executor.run("console.grant_auto_policy", %{
                 "connection_id" => @conn,
                 "grants" => [
                   %{
                     "tool" => "alpaca.place_stock_order",
                     "constraints" => %{"per_action_cap" => 500},
                     "expires_at" => Policy.now() + 30 * 86_400
                   },
                   %{
                     "tool" => "alpaca.close_position",
                     "constraints" => %{"per_action_cap" => 500},
                     "expires_at" => Policy.now() + 30 * 86_400
                   },
                   %{
                     "tool" => "alpaca.cancel_order",
                     "constraints" => %{},
                     "expires_at" => Policy.now() + 30 * 86_400
                   }
                 ],
                 "created_by" => "webauthn:test"
               })

      assert Policy.active_policy(@conn, "alpaca.place_stock_order")
      assert Policy.active_policy(@conn, "alpaca.close_position")
      assert Policy.active_policy(@conn, "alpaca.cancel_order")
    end

    test "a shared constraint incompatible with one tool rejects the whole batch" do
      assert {:error, :invalid_grant} =
               Mcp.Approvals.Executor.run("console.grant_auto_policy", %{
                 "connection_id" => @conn,
                 "tools" =>
                   ~w(alpaca.place_stock_order alpaca.close_position alpaca.cancel_order),
                 "constraints" => %{"per_action_cap" => 500},
                 "created_by" => "webauthn:test"
               })

      refute Policy.active_policy(@conn, "alpaca.place_stock_order")
      refute Policy.active_policy(@conn, "alpaca.close_position")
      refute Policy.active_policy(@conn, "alpaca.cancel_order")
    end
  end

  test "the grantable + sensitive sets are derived from tool policies" do
    grantable = Mcp.Registry.auto_grantable_tools()
    assert "alpaca.place_stock_order" in grantable
    assert "alpaca.close_position" in grantable
    assert "alpaca.cancel_order" in grantable
    assert "cal.delete_event" in grantable
    assert "cal.update_event" in grantable
    refute "todo.sync" in grantable
    refute "todo.sync" in Mcp.Registry.sensitive_tools()
    refute "alpaca.get_account" in grantable
    refute "time.get_current_time" in grantable
  end

  describe "submit routing" do
    test "no policy stages for approval" do
      assert {:pending, row} = Approvals.submit(@tool, order(), connection_id: @conn)
      assert row.status == "pending"
      assert row.expires_at - row.requested_at == 600
    end

    test "ETag-bound contact and calendar edits stay approvable for a day" do
      for tool <-
            ~w(contacts.update_contact contacts.delete_contact cal.update_event cal.delete_event) do
        assert {:pending, row} =
                 Approvals.submit(tool, %{"href" => "/x", "etag" => "\"v1\""},
                   connection_id: @conn
                 )

        assert row.expires_at - row.requested_at == 86_400
      end
    end

    test "calendar and contact requests without a single version ETag use the default lifetime" do
      for tool <-
            ~w(cal.delete_event cal.update_event contacts.update_contact contacts.delete_contact),
          etag <- [nil, "", " ", "*", ~s("old", "new")] do
        assert {:pending, row} =
                 Approvals.submit(tool, %{"href" => "/x", "etag" => etag}, connection_id: @conn)

        assert row.expires_at - row.requested_at == 600
      end
    end

    test "an auto reservation keeps the short default lifetime" do
      {:ok, _} =
        Policy.create(%{
          "connection_id" => "client-cal-ttl",
          "tool" => "cal.delete_event",
          "constraints" => %{"daily_count_cap" => 5},
          "created_by" => "webauthn:test"
        })

      assert {:auto_error, _} =
               Approvals.submit("cal.delete_event", %{"href" => "/ttl", "etag" => "v1"},
                 connection_id: "client-cal-ttl"
               )

      row =
        Mcp.Repos.Approvals.get_by!(Mcp.Approvals.PendingAction,
          origin_connection_id: "client-cal-ttl"
        )

      assert row.expires_at - row.requested_at == 600
    end

    test "an authorized action takes the auto path (executes; fails closed here without creds)" do
      {:ok, _} =
        Policy.create(%{
          "connection_id" => "client-cal",
          "tool" => "cal.delete_event",
          "constraints" => %{"daily_count_cap" => 5},
          "expires_at" => Policy.now() + 30 * 86_400,
          "created_by" => "webauthn:test"
        })

      assert {:auto_error, _} =
               Approvals.submit("cal.delete_event", %{"href" => "/x"},
                 connection_id: "client-cal"
               )
    end
  end

  describe "CRUD" do
    test "create supersedes the prior policy for the same (connection, tool)" do
      p1 = grant(%{"per_action_cap" => 1})
      p2 = grant(%{"per_action_cap" => 2})
      assert Policy.get(p1.id).revoked
      assert Policy.active_policy(@conn, @tool).id == p2.id
      assert length(Policy.list()) == 1
    end
  end

  describe "bounds — optional (owner decision), enforced when set" do
    test "create allows a grant with no expiry" do
      {:ok, p} =
        Policy.create(%{
          "connection_id" => @conn,
          "tool" => @tool,
          "constraints" => %{"per_action_cap" => 100},
          "expires_at" => nil,
          "created_by" => "webauthn:test"
        })

      assert p.expires_at == nil
      assert Policy.active_policy(@conn, @tool).id == p.id
    end

    test "create allows a grant with an expiry but no cap" do
      {:ok, p} =
        Policy.create(%{
          "connection_id" => @conn,
          "tool" => @tool,
          "constraints" => %{},
          "expires_at" => Policy.now() + 86_400,
          "created_by" => "webauthn:test"
        })

      assert Policy.active_policy(@conn, @tool).id == p.id
    end

    test "create clamps an over-horizon expiry down to the max" do
      far = Policy.now() + 10_000 * 86_400

      {:ok, p} =
        Policy.create(%{
          "connection_id" => @conn,
          "tool" => @tool,
          "constraints" => %{"daily_count_cap" => 1},
          "expires_at" => far,
          "created_by" => "webauthn:test"
        })

      assert p.expires_at < far
      assert p.expires_at <= Policy.now() + Policy.max_horizon_days() * 86_400
    end

    test "evaluate auto-executes an unbounded policy (no expiry, no cap)" do
      Repo.insert!(%Mcp.Approvals.AutoPolicy{
        id: Ecto.UUID.generate(),
        connection_id: @conn,
        tool: @tool,
        enabled: true,
        constraints_json: nil,
        expires_at: nil,
        created_at: Policy.now(),
        created_by: "owner",
        revoked: false
      })

      assert :auto = Policy.evaluate(@conn, @tool, order())
    end

    test "the grant executor applies a bundle that includes an unbounded grant" do
      assert {:ok, %{"created" => 2}} =
               Mcp.Approvals.Executor.run("console.grant_auto_policy", %{
                 "connection_id" => @conn,
                 "grants" => [
                   %{
                     "tool" => @tool,
                     "constraints" => %{"per_action_cap" => 100},
                     "expires_at" => Policy.now() + 86_400
                   },
                   %{"tool" => "alpaca.cancel_order", "constraints" => %{}, "expires_at" => nil}
                 ],
                 "created_by" => "webauthn:test"
               })

      assert Policy.active_policy(@conn, @tool)
      assert Policy.active_policy(@conn, "alpaca.cancel_order")
    end
  end

  # helpers

  defp insert_auto_executed(payload) do
    now = System.system_time(:second)

    Repo.insert!(%PendingAction{
      id: Ecto.UUID.generate(),
      tool: @tool,
      payload_json: Jason.encode!(payload),
      payload_sha256: "x",
      nonce: "n",
      status: "executed",
      origin_connection_id: @conn,
      approved_by: "auto:#{@conn}",
      requested_at: now,
      expires_at: now + 600,
      executed_at: now,
      notional_usd: (payload["notional"] || 0) * 1.0
    })
  end

  defp insert_auto_approved(payload) do
    now = System.system_time(:second)

    Repo.insert!(%PendingAction{
      id: Ecto.UUID.generate(),
      tool: @tool,
      payload_json: Jason.encode!(payload),
      payload_sha256: "x",
      nonce: "n",
      status: "approved",
      origin_connection_id: @conn,
      approved_by: "auto:#{@conn}",
      requested_at: now,
      expires_at: now + 600,
      approved_at: now,
      notional_usd: (payload["notional"] || 0) * 1.0
    })
  end

  defp insert_auto_approved_at(approved_at, notional_usd) do
    Repo.insert!(%PendingAction{
      id: Ecto.UUID.generate(),
      tool: @tool,
      payload_json: Jason.encode!(%{"symbol" => "AAPL", "notional" => notional_usd}),
      payload_sha256: "x",
      nonce: "n",
      status: "approved",
      origin_connection_id: @conn,
      approved_by: "auto:#{@conn}",
      requested_at: approved_at,
      expires_at: approved_at + 600,
      approved_at: approved_at,
      notional_usd: notional_usd * 1.0
    })
  end

  defp insert_auto_executed_at(executed_at, notional_usd) do
    Repo.insert!(%PendingAction{
      id: Ecto.UUID.generate(),
      tool: @tool,
      payload_json: Jason.encode!(%{"symbol" => "AAPL", "notional" => notional_usd}),
      payload_sha256: "x",
      nonce: "n",
      status: "executed",
      origin_connection_id: @conn,
      approved_by: "auto:#{@conn}",
      requested_at: executed_at,
      expires_at: executed_at + 600,
      executed_at: executed_at,
      notional_usd: notional_usd * 1.0
    })
  end

  defp utc_day_start do
    Policy.now()
    |> DateTime.from_unix!()
    |> DateTime.to_date()
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    |> DateTime.to_unix()
  end

  defp preserve_local_tz do
    previous = Application.fetch_env(:mcp, :local_tz)

    on_exit(fn ->
      case previous do
        {:ok, timezone} -> Application.put_env(:mcp, :local_tz, timezone)
        :error -> Application.delete_env(:mcp, :local_tz)
      end
    end)
  end
end
