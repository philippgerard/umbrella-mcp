defmodule Mcp.AlpacaEmailTools.FakeImap do
  @moduledoc false
  # Replays :email_imap_fake_bytes in 48-byte chunks so framing must reassemble
  # across recvs; ignores client writes (the stream is authored with matching tags).
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts),
    do: Agent.start_link(fn -> Application.get_env(:mcp, :email_imap_fake_bytes, "") end)

  @impl true
  def send(_sock, _data), do: :ok

  @impl true
  def recv(sock, _len, _timeout) do
    Agent.get_and_update(sock, fn
      "" ->
        {{:error, :closed}, ""}

      buf ->
        take = min(48, byte_size(buf))
        <<chunk::binary-size(^take), rest::binary>> = buf
        {{:ok, chunk}, rest}
    end)
  end

  @impl true
  def close(sock) do
    if Process.alive?(sock), do: Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.AlpacaEmailTools.SendFailImap do
  @moduledoc false
  # Serves the greeting, then fails every client write — exercises the command
  # send-error branch.
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts), do: Agent.start_link(fn -> "* OK ready\r\n" end)

  @impl true
  def send(_sock, _data), do: {:error, :epipe}

  @impl true
  def recv(sock, _len, _timeout) do
    Agent.get_and_update(sock, fn
      "" -> {{:error, :closed}, ""}
      buf -> {{:ok, buf}, ""}
    end)
  end

  @impl true
  def close(sock) do
    if Process.alive?(sock), do: Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.AlpacaEmailToolsTest do
  @moduledoc """
  Tool-wrapper coverage (via `call_tool`) for the Alpaca + Email tools over the
  injection seams (`:alpaca_request`, `:email_imap_transport`, `:email_smtp_sender`)
  plus the residual IMAP framing/error branches the IO tests miss. No lib changes,
  no network/credentials.
  """
  use ExUnit.Case, async: false
  import Ecto.Query, only: [from: 2]
  import Mcp.ToolHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Mcp.Approvals
  alias Mcp.Approvals.Policy
  alias Mcp.Email
  alias Mcp.Email.Imap
  alias Mcp.Tools

  # ── shared helpers ────────────────────────────────────────────────────────────

  defp stub(fun), do: Application.put_env(:mcp, :alpaca_request, fun)
  defp ok(status, body), do: {:ok, %Finch.Response{status: status, body: body}}
  defp put_stream(bytes), do: Application.put_env(:mcp, :email_imap_fake_bytes, bytes)

  # call_tool with an OAuth-authorized frame (so Mcp.Tools.Conn.id resolves a
  # connection_id) — the send tier keys daily-cap accounting on it.
  defp call_conn(mod, params, conn) do
    auth = %Anubis.Server.Context{auth: %{client_id: conn}}
    {:reply, %Anubis.Server.Response{} = r, _f} = mod.execute(params, %{frame() | context: auth})
    text = text_content(r)

    cond do
      r.isError -> {:error, text || ""}
      is_binary(text) -> with({:error, _} <- Jason.decode(text), do: {:text, text})
      true -> {:ok, nil}
    end
  end

  defp poll_alpaca(request_id, connection_id \\ "conn-poll") do
    call_conn(
      Tools.AlpacaCheckApprovalStatus,
      %{request_id: request_id},
      connection_id
    )
  end

  defp fetch_response(seq, uid, flags, size, hblock) do
    ~s|* #{seq} FETCH (UID #{uid} FLAGS (#{flags}) INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE #{size} BODY[HEADER.FIELDS (FROM TO SUBJECT DATE)] {#{byte_size(hblock)}}\r\n| <>
      hblock <> ")\r\n"
  end

  defp alpaca_creds(_ctx) do
    Application.put_env(:mcp, :alpaca_api_key, "key-test")
    Application.put_env(:mcp, :alpaca_secret_key, "secret-test")
    Application.put_env(:mcp, :alpaca_paper, true)

    on_exit(fn ->
      for k <- [:alpaca_api_key, :alpaca_secret_key, :alpaca_paper, :alpaca_request],
          do: Application.delete_env(:mcp, k)
    end)

    :ok
  end

  defp approvals_sandbox(_ctx) do
    pid = Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end

  defp stage_for(connection_id, symbol) do
    {:ok, row} =
      Approvals.stage("alpaca.close_position", %{"symbol" => symbol},
        connection_id: connection_id
      )

    row
  end

  # `requested_at` is epoch seconds, so same-test stagings tie; backdating gives
  # the ordering assertions a real gap to sort on.
  defp backdate(row, seconds) do
    Mcp.Repos.Approvals.update_all(
      from(p in Mcp.Approvals.PendingAction, where: p.id == ^row.id),
      set: [requested_at: row.requested_at - seconds]
    )

    row
  end

  defp grant_auto(connection_id, tool, constraints) do
    Policy.create(%{
      "connection_id" => connection_id,
      "tool" => tool,
      "constraints" => constraints,
      "expires_at" => Policy.now() + 86_400,
      "created_by" => "webauthn:test"
    })
  end

  defp good_assertion(row) do
    client_data_json =
      Jason.encode!(%{
        "type" => "webauthn.get",
        "challenge" => Approvals.challenge_b64(row),
        "origin" => Approvals.console_origin()
      })

    %{credential_id: "alpaca-test-credential", client_data_json: client_data_json}
  end

  defp approve(row), do: Approvals.confirm(row.id, good_assertion(row))

  defp email_send_sandboxes(_ctx) do
    pid = Sandbox.start_owner!(Mcp.Repos.Email, shared: true)
    pid2 = Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)

    on_exit(fn ->
      Sandbox.stop_owner(pid)
      Sandbox.stop_owner(pid2)
    end)

    :ok
  end

  defp imap_fake(_ctx) do
    Application.put_env(:mcp, :email_imap_transport, Mcp.AlpacaEmailTools.FakeImap)
    Application.put_env(:mcp, :email_imap_host, "imap.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.com")
    Application.put_env(:mcp, :email_imap_password, "pw")

    on_exit(fn ->
      for k <- [
            :email_imap_transport,
            :email_imap_host,
            :email_imap_username,
            :email_imap_password,
            :email_imap_fake_bytes
          ],
          do: Application.delete_env(:mcp, k)
    end)

    :ok
  end

  # ── alpaca read tools (alpaca:read) ───────────────────────────────────────────

  describe "alpaca read tool wrappers" do
    setup :alpaca_creds

    test "get_position routes to the positions endpoint" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/positions/AAPL"
        ok(200, ~s({"symbol":"AAPL","qty":"5"}))
      end)

      assert {:ok, %{"symbol" => "AAPL", "qty" => "5"}} =
               call_tool(Tools.AlpacaGetPosition, %{symbol: "AAPL"})
    end

    test "get_orders folds filters into the query" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/orders?"
        assert url =~ "status=open"
        ok(200, ~s([{"id":"o1"}]))
      end)

      assert {:ok, [%{"id" => "o1"}]} =
               call_tool(Tools.AlpacaGetOrders, %{status: "open", symbols: ["AAPL"]})
    end

    test "get_order fetches one order by id" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/orders/ord-1"
        ok(200, ~s({"id":"ord-1"}))
      end)

      assert {:ok, %{"id" => "ord-1"}} = call_tool(Tools.AlpacaGetOrder, %{order_id: "ord-1"})
    end

    test "get_clock decodes the market clock" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/clock"
        ok(200, ~s({"is_open":true}))
      end)

      assert {:ok, %{"is_open" => true}} = call_tool(Tools.AlpacaGetClock, %{})
    end

    test "get_calendar passes the date range" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/calendar?"
        assert url =~ "start=2026-01-01"
        ok(200, ~s([{"date":"2026-01-02"}]))
      end)

      assert {:ok, [%{"date" => "2026-01-02"}]} =
               call_tool(Tools.AlpacaGetCalendar, %{start: "2026-01-01", end: "2026-01-31"})
    end

    test "get_asset fetches reference data by symbol" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/assets/AAPL"
        ok(200, ~s({"symbol":"AAPL","tradable":true}))
      end)

      assert {:ok, %{"tradable" => true}} = call_tool(Tools.AlpacaGetAsset, %{symbol: "AAPL"})
    end

    test "get_watchlists lists watchlists" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/watchlists"
        ok(200, ~s([{"id":"w1"}]))
      end)

      assert {:ok, [%{"id" => "w1"}]} = call_tool(Tools.AlpacaGetWatchlists, %{})
    end

    test "get_portfolio_history passes the period" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/account/portfolio/history"
        assert url =~ "period=1M"
        ok(200, ~s({"equity":[1,2]}))
      end)

      assert {:ok, %{"equity" => [1, 2]}} =
               call_tool(Tools.AlpacaGetPortfolioHistory, %{period: "1M"})
    end

    test "get_stock_snapshot hits the market-data snapshots endpoint" do
      stub(fn :get, url, nil ->
        assert url =~ "data.alpaca.markets/v2/stocks/snapshots"
        ok(200, ~s({"AAPL":{"latestTrade":{"p":1.0}}}))
      end)

      assert {:ok, %{"AAPL" => _}} = call_tool(Tools.AlpacaGetStockSnapshot, %{symbols: ["AAPL"]})
    end

    test "get_stock_latest_quote decodes the latest quote" do
      stub(fn :get, url, nil ->
        assert url =~ "stocks/quotes/latest"
        ok(200, ~s({"quotes":{"AAPL":{"bp":1.0}}}))
      end)

      assert {:ok, %{"quotes" => _}} =
               call_tool(Tools.AlpacaGetStockLatestQuote, %{symbols: ["AAPL"]})
    end

    test "get_stock_latest_trade decodes the latest trade" do
      stub(fn :get, url, nil ->
        assert url =~ "stocks/trades/latest"
        ok(200, ~s({"trades":{"AAPL":{"p":1.0}}}))
      end)

      assert {:ok, %{"trades" => _}} =
               call_tool(Tools.AlpacaGetStockLatestTrade, %{symbols: ["AAPL"]})
    end

    test "get_crypto_bars hits the crypto market-data endpoint" do
      stub(fn :get, url, nil ->
        assert url =~ "/v1beta3/crypto/us/bars"
        ok(200, ~s({"bars":{"BTC/USD":[]}}))
      end)

      assert {:ok, %{"bars" => _}} = call_tool(Tools.AlpacaGetCryptoBars, %{symbols: ["BTC/USD"]})
    end

    test "a read tool surfaces the Alpaca error envelope on non-2xx" do
      stub(fn :get, _url, nil -> ok(422, ~s({"code":40010001,"message":"bad symbol"})) end)
      assert {:error, msg} = call_tool(Tools.AlpacaGetOrders, %{})
      assert msg =~ "Alpaca 422"
      assert msg =~ "bad symbol"
    end
  end

  # ── alpaca trade tools (alpaca:trade, approval-gated) ─────────────────────────

  describe "alpaca trade tool wrappers route through the gate" do
    setup :approvals_sandbox

    test "place_stock_order returns the complete pending-approval envelope" do
      assert {:ok, pending} =
               call_tool(Tools.AlpacaPlaceStockOrder, %{symbol: "AAPL", side: "buy", qty: 1})

      assert pending["status"] == "pending_approval"
      assert is_binary(pending["request_id"])
      assert is_binary(pending["approval_url"])
      assert pending["poll_with"] == "alpaca_check_approval_status"
      assert is_integer(pending["expires_at"])
      refute Map.has_key?(pending, "auto")
    end

    test "place_stock_order rejects missing qty and notional" do
      assert {:error, msg} =
               call_tool(Tools.AlpacaPlaceStockOrder, %{symbol: "AAPL", side: "buy"})

      assert msg =~ "either qty or notional"
    end

    test "place_stock_order rejects qty and notional together" do
      assert {:error, msg} =
               call_tool(Tools.AlpacaPlaceStockOrder, %{
                 symbol: "AAPL",
                 side: "buy",
                 qty: 1,
                 notional: 100
               })

      assert msg =~ "not both"
    end

    test "cancel_order stages for approval" do
      assert {:ok, %{"status" => "pending_approval"}} =
               call_tool(Tools.AlpacaCancelOrder, %{order_id: "ord-1"})
    end

    test "close_position permits a full close and stages it for approval" do
      assert {:ok, %{"status" => "pending_approval", "request_id" => request_id}} =
               call_tool(Tools.AlpacaClosePosition, %{symbol: "AAPL"})

      assert Approvals.resolved_payload(Approvals.get(request_id)) == %{"symbol" => "AAPL"}
    end

    test "close_position preserves valid qty and percentage in the staged effect" do
      for {params, expected} <- [
            {%{symbol: "AAPL", qty: 1.5}, %{"symbol" => "AAPL", "qty" => 1.5}},
            {%{symbol: "MSFT", percentage: 50}, %{"symbol" => "MSFT", "percentage" => 50}}
          ] do
        assert {:ok, %{"status" => "pending_approval", "request_id" => request_id}} =
                 call_tool(Tools.AlpacaClosePosition, params)

        assert Approvals.resolved_payload(Approvals.get(request_id)) == expected
      end
    end

    test "close_position rejects qty plus percentage before staging" do
      assert {:error, message} =
               call_tool(Tools.AlpacaClosePosition, %{
                 symbol: "AAPL",
                 qty: 1,
                 percentage: 50
               })

      assert message =~ "not both"
      assert Approvals.list_pending() == []
    end

    test "close_position rejects non-positive qty before staging" do
      for qty <- [0, -1, "0"] do
        assert {:error, message} =
                 call_tool(Tools.AlpacaClosePosition, %{symbol: "AAPL", qty: qty})

        assert message =~ "qty must be greater than 0"
      end

      assert Approvals.list_pending() == []
    end

    test "close_position rejects percentages outside (0, 100] before staging" do
      for percentage <- [0, -1, 100.01, 101, "not-a-number"] do
        assert {:error, message} =
                 call_tool(Tools.AlpacaClosePosition, %{
                   symbol: "AAPL",
                   percentage: percentage
                 })

        assert message =~ "percentage must be greater than 0 and at most 100"
      end

      assert Approvals.list_pending() == []
    end

    test "check_approval_status reports an unknown request_id" do
      assert {:error, msg} = poll_alpaca("nope")
      assert msg =~ "No such request_id"
    end

    test "check_approval_status returns a staged action's status" do
      {:ok, %{"request_id" => rid}} =
        call_conn(
          Tools.AlpacaPlaceStockOrder,
          %{symbol: "AAPL", side: "buy", qty: 1},
          "conn-poll"
        )

      assert {:ok, %{"status" => "pending", "request_id" => ^rid}} =
               poll_alpaca(rid)
    end

    test "check_approval_status exposes pending, approved, denied, and expired states" do
      {:ok, pending} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "AAPL"},
          connection_id: "conn-poll"
        )

      assert {:ok, %{"status" => "pending", "approval_url" => approval_url}} =
               poll_alpaca(pending.id)

      assert is_binary(approval_url)

      {:ok, approved} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "MSFT"},
          connection_id: "conn-poll"
        )

      assert {:ok, _} = approve(approved)

      assert {:ok, %{"status" => "approved"}} =
               poll_alpaca(approved.id)

      {:ok, denied} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "GOOG"},
          connection_id: "conn-poll"
        )

      assert {:ok, _} = Approvals.deny(denied.id)

      assert {:ok, %{"status" => "denied"}} =
               poll_alpaca(denied.id)

      {:ok, expired} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "META"},
          connection_id: "conn-poll",
          ttl: 0
        )

      assert Approvals.sweep_expired() == 1

      assert {:ok, %{"status" => "expired"}} =
               poll_alpaca(expired.id)
    end

    test "an in-flight execution claim stays approved until its outcome is recorded" do
      parent = self()

      {:ok, row} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "AAPL"},
          connection_id: "conn-poll"
        )

      assert {:ok, _} = approve(row)

      task =
        Task.async(fn ->
          Approvals.execute(row.id, fn _payload ->
            send(parent, {:executor_started, self()})

            receive do
              :finish_execution ->
                {:ok, %{"id" => "order-new", "status" => "new"}}
            end
          end)
        end)

      assert_receive {:executor_started, executor_pid}
      assert Approvals.get(row.id).status == "executed"
      assert Approvals.get(row.id).outcome_json == nil

      assert {:ok, %{"status" => "approved", "outcome" => nil}} =
               poll_alpaca(row.id)

      send(executor_pid, :finish_execution)
      assert {:ok, %{"id" => "order-new", "status" => "new"}} = Task.await(task)

      assert {:ok, %{"status" => "executed", "outcome" => %{"ok" => true}}} =
               poll_alpaca(row.id)
    end

    test "check_approval_status nests a successful executed order without claiming a fill" do
      {:ok, row} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "AAPL"},
          connection_id: "conn-poll"
        )

      assert {:ok, _} = approve(row)

      assert {:ok, _} =
               Approvals.execute(row.id, fn _payload ->
                 {:ok, %{"id" => "order-new", "status" => "new", "filled_qty" => "0"}}
               end)

      assert {:ok, response} = poll_alpaca(row.id)

      assert response["status"] == "executed"

      assert response["outcome"] == %{
               "ok" => true,
               "outcome" => %{
                 "id" => "order-new",
                 "status" => "new",
                 "filled_qty" => "0"
               }
             }

      refute Map.has_key?(response, "filled")
      refute Map.has_key?(response["outcome"], "filled")
    end

    test "check_approval_status nests a failed executed outcome" do
      {:ok, row} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "AAPL"},
          connection_id: "conn-poll"
        )

      assert {:ok, _} = approve(row)

      assert {:error, :alpaca_rejected} =
               Approvals.execute(row.id, fn _ -> {:error, :alpaca_rejected} end)

      assert {:ok,
              %{
                "status" => "executed",
                "outcome" => %{"ok" => false, "error" => ":alpaca_rejected"}
              }} = poll_alpaca(row.id)
    end
  end

  describe "list_approval_requests recovers a lost request_id" do
    setup :approvals_sandbox

    test "returns only the calling connection's approval-gated alpaca requests" do
      mine_a = stage_for("conn-mine", "AAPL")
      mine_b = stage_for("conn-mine", "MSFT")
      _theirs = stage_for("conn-other", "TSLA")

      assert {:ok, %{"count" => 2, "requests" => requests}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert Enum.map(requests, & &1["request_id"]) |> Enum.sort() ==
               Enum.sort([mine_a.id, mine_b.id])

      assert Enum.map(requests, & &1["target"]) |> Enum.sort() == ["AAPL", "MSFT"]
      refute "TSLA" in Enum.map(requests, & &1["target"])
    end

    test "a connection that staged nothing gets an empty listing, not everyone's" do
      stage_for("conn-mine", "AAPL")

      assert {:ok, %{"count" => 0, "requests" => []}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-readonly")
    end

    test "non-alpaca requests from the same connection are excluded" do
      alpaca = stage_for("conn-mine", "AAPL")

      {:ok, _email} =
        Approvals.stage("email.send", %{"to" => ["x@example.com"]}, connection_id: "conn-mine")

      assert {:ok, %{"count" => 1, "requests" => [only]}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert only["request_id"] == alpaca.id
      assert only["tool"] == "alpaca.close_position"
    end

    test "entries carry the pollable shape and never the staged payload" do
      row = stage_for("conn-mine", "AAPL")

      assert {:ok, %{"requests" => [entry]}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert entry["request_id"] == row.id
      assert entry["status"] == "pending"
      assert entry["target"] == "AAPL"
      assert entry["approval_url"] == Approvals.approval_url(row)
      assert is_integer(entry["requested_at"])
      assert is_integer(entry["expires_at"])
      assert entry["outcome"] == nil
      refute Map.has_key?(entry, "payload_json")
      refute Map.has_key?(entry, "payload")
    end

    test "orders newest first" do
      oldest = stage_for("conn-mine", "AAPL") |> backdate(120)
      middle = stage_for("conn-mine", "MSFT") |> backdate(60)
      newest = stage_for("conn-mine", "GOOG")

      assert {:ok, %{"requests" => requests}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert Enum.map(requests, & &1["request_id"]) == [newest.id, middle.id, oldest.id]
    end

    test "limit defaults to 20, is honoured, and rejects nonsense" do
      for n <- 1..22, do: stage_for("conn-mine", "SYM#{n}")

      assert {:ok, %{"count" => 20}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert {:ok, %{"count" => 3}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{limit: 3}, "conn-mine")

      assert {:ok, %{"count" => 20}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{limit: 0}, "conn-mine")

      assert {:ok, %{"count" => 20}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{limit: -5}, "conn-mine")
    end

    test "limit clamps at 100 however large the caller asks" do
      for n <- 1..101, do: stage_for("conn-mine", "SYM#{n}")

      assert {:ok, %{"count" => 100}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{limit: 5000}, "conn-mine")
    end

    test "offset pages past the newest rows so nothing is permanently unreachable" do
      rows = for n <- 1..105, do: stage_for("conn-mine", "SYM#{n}")
      oldest = List.first(rows)

      assert {:ok, %{"requests" => page2, "offset" => 100}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{offset: 100}, "conn-mine")

      # The oldest request is beyond the 100-row cap, but reachable by paging.
      assert oldest.id in Enum.map(page2, & &1["request_id"])

      assert {:ok, %{"count" => 0, "offset" => 500}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{offset: 500}, "conn-mine")

      assert {:ok, %{"offset" => 0}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{offset: -3}, "conn-mine")
    end

    test "pages do not overlap or drop rows when every request ties on requested_at" do
      staged = for n <- 1..10, do: stage_for("conn-mine", "SYM#{n}")
      staged_ids = Enum.map(staged, & &1.id)
      requested_at = hd(staged).requested_at

      assert {10, nil} =
               Mcp.Repos.Approvals.update_all(
                 from(p in Mcp.Approvals.PendingAction, where: p.id in ^staged_ids),
                 set: [requested_at: requested_at]
               )

      paged =
        Enum.flat_map(0..9, fn i ->
          {:ok, %{"requests" => r}} =
            call_conn(Tools.AlpacaListApprovalRequests, %{limit: 1, offset: i}, "conn-mine")

          Enum.map(r, & &1["request_id"])
        end)

      assert length(Enum.uniq(paged)) == 10
      # Same-second ties resolve by insertion order, so newest-first is real.
      assert paged == Enum.reverse(staged_ids)
    end

    test "cancellations are discriminated by order id, not left nil" do
      {:ok, a} =
        Approvals.stage("alpaca.cancel_order", %{"order_id" => "ord-a"},
          connection_id: "conn-mine"
        )

      {:ok, b} =
        Approvals.stage("alpaca.cancel_order", %{"order_id" => "ord-b"},
          connection_id: "conn-mine"
        )

      assert {:ok, %{"requests" => requests}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      by_id = Map.new(requests, &{&1["request_id"], &1})
      assert by_id[a.id]["descriptor"] == "cancel ord-a"
      assert by_id[b.id]["descriptor"] == "cancel ord-b"
      # cancel declares no delegation target, and that stays true.
      assert by_id[a.id]["target"] == nil
    end

    test "a request staged through the real tool describes what was actually staged" do
      assert {:ok, %{"request_id" => rid}} =
               call_conn(
                 Tools.AlpacaPlaceStockOrder,
                 %{symbol: "AAPL", side: "buy", qty: 1, type: "limit", limit_price: 150},
                 "conn-mine"
               )

      assert {:ok, %{"requests" => [entry]}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert entry["request_id"] == rid
      # time_in_force is defaulted by the tool, not the caller, and still shows up.
      assert entry["descriptor"] == "buy 1 AAPL limit day @150"
      # The server-minted client_order_id is never surfaced.
      refute entry["descriptor"] =~ "mcp-"
    end

    test "orders differing only in execution details get different descriptors" do
      # Same symbol, side and size — they differ only in how they execute.
      variants = [
        %{"type" => "market", "time_in_force" => "day"},
        %{"type" => "limit", "time_in_force" => "day", "limit_price" => 150},
        %{"type" => "limit", "time_in_force" => "gtc", "limit_price" => 150},
        %{"type" => "limit", "time_in_force" => "gtc", "limit_price" => 151},
        %{"type" => "stop", "time_in_force" => "day", "stop_price" => 145},
        %{"type" => "market", "time_in_force" => "day", "extended_hours" => true}
      ]

      for v <- variants do
        {:ok, _} =
          Approvals.stage(
            "alpaca.place_stock_order",
            Map.merge(%{"symbol" => "AAPL", "side" => "buy", "qty" => 2}, v),
            connection_id: "conn-mine"
          )
      end

      assert {:ok, %{"requests" => requests}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      descriptors = Enum.map(requests, & &1["descriptor"])

      assert length(Enum.uniq(descriptors)) == length(variants)
      assert "buy 2 AAPL market day" in descriptors
      assert "buy 2 AAPL limit gtc @150" in descriptors
      assert "buy 2 AAPL stop day stop 145" in descriptors
      assert "buy 2 AAPL market day ext" in descriptors
    end

    test "same-symbol orders and closes are separated by descriptor" do
      {:ok, buy1} =
        Approvals.stage(
          "alpaca.place_stock_order",
          %{"symbol" => "AAPL", "side" => "buy", "qty" => 2},
          connection_id: "conn-mine"
        )

      {:ok, buy2} =
        Approvals.stage(
          "alpaca.place_stock_order",
          %{"symbol" => "AAPL", "side" => "buy", "notional" => 500},
          connection_id: "conn-mine"
        )

      {:ok, half} =
        Approvals.stage(
          "alpaca.close_position",
          %{"symbol" => "AAPL", "percentage" => 50},
          connection_id: "conn-mine"
        )

      {:ok, whole} =
        Approvals.stage("alpaca.close_position", %{"symbol" => "AAPL"},
          connection_id: "conn-mine"
        )

      assert {:ok, %{"requests" => requests}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      by_id = Map.new(requests, &{&1["request_id"], &1})

      assert by_id[buy1.id]["descriptor"] == "buy 2 AAPL"
      assert by_id[buy2.id]["descriptor"] == "buy $500 AAPL"
      assert by_id[half.id]["descriptor"] == "close 50% AAPL"
      assert by_id[whole.id]["descriptor"] == "close all AAPL"

      # target stays the coarse delegation dimension for all four.
      assert Enum.map([buy1, buy2, half, whole], &by_id[&1.id]["target"]) ==
               ["AAPL", "AAPL", "AAPL", "AAPL"]

      # ...which is exactly why descriptor is needed: target alone collides.
      assert requests |> Enum.map(& &1["descriptor"]) |> Enum.uniq() |> length() == 4
    end

    test "a descriptor cannot bloat the listing" do
      {:ok, row} =
        Approvals.stage("alpaca.cancel_order", %{"order_id" => String.duplicate("x", 5000)},
          connection_id: "conn-mine"
        )

      assert {:ok, %{"requests" => [entry]}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert entry["request_id"] == row.id
      assert String.length(entry["descriptor"]) == 120
    end

    test "terminal requests stay listed so an executed order is not mistaken for unstaged" do
      executed = stage_for("conn-mine", "AAPL")
      assert {:ok, _} = approve(executed)

      assert {:ok, _} =
               Approvals.execute(executed.id, fn _ -> {:ok, %{"id" => "order-1"}} end)

      denied = stage_for("conn-mine", "MSFT")
      assert {:ok, _} = Approvals.deny(denied.id)

      assert {:ok, %{"requests" => requests}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      by_id = Map.new(requests, &{&1["request_id"], &1})

      assert by_id[executed.id]["status"] == "executed"
      assert by_id[executed.id]["outcome"] == %{"ok" => true, "outcome" => %{"id" => "order-1"}}
      assert by_id[denied.id]["status"] == "denied"
    end

    test "an in-flight claim lists as approved with no outcome, not as executed" do
      parent = self()
      row = stage_for("conn-mine", "AAPL")
      assert {:ok, _} = approve(row)

      task =
        Task.async(fn ->
          Approvals.execute(row.id, fn _ ->
            send(parent, {:executor_started, self()})
            receive do: (:finish -> {:ok, %{"id" => "order-1"}})
          end)
        end)

      assert_receive {:executor_started, executor_pid}

      assert {:ok, %{"requests" => [entry]}} =
               call_conn(Tools.AlpacaListApprovalRequests, %{}, "conn-mine")

      assert entry["status"] == "approved"
      assert entry["outcome"] == nil

      send(executor_pid, :finish)
      assert {:ok, _} = Task.await(task)
    end

    test "refuses to list without a connection identity rather than listing everything" do
      stage_for("conn-mine", "AAPL")

      assert {:error, msg} = call_tool(Tools.AlpacaListApprovalRequests, %{})
      assert msg =~ "connection identity"
    end
  end

  describe "alpaca delegated auto-execution response contract" do
    setup [:approvals_sandbox, :alpaca_creds]

    test "auto close returns executed without request_id and resolves notional once" do
      test_pid = self()

      stub(fn
        :get, url, nil ->
          refute Mcp.Repos.Approvals.in_transaction?()
          send(test_pid, {:alpaca_request, :get, url})
          ok(200, ~s({"symbol":"AAPL","market_value":"-400","current_price":"200"}))

        :delete, url, nil ->
          send(test_pid, {:alpaca_request, :delete, url})
          ok(200, ~s({"id":"close-order","status":"new","filled_qty":"0"}))
      end)

      assert {:ok, _} =
               grant_auto("conn-auto-close", "alpaca.close_position", %{
                 "per_action_cap" => 500,
                 "allowlist" => ["AAPL"]
               })

      assert {:ok, response} =
               call_conn(Tools.AlpacaClosePosition, %{symbol: "AAPL"}, "conn-auto-close")

      assert response == %{
               "status" => "executed",
               "auto" => true,
               "outcome" => %{
                 "id" => "close-order",
                 "status" => "new",
                 "filled_qty" => "0"
               }
             }

      refute Map.has_key?(response, "request_id")
      assert_received {:alpaca_request, :get, get_url}
      assert get_url =~ "/v2/positions/AAPL"
      assert_received {:alpaca_request, :delete, delete_url}
      assert delete_url =~ "/v2/positions/AAPL"
      refute_received {:alpaca_request, :get, _}

      [summary] = Approvals.recent(1)
      assert Approvals.get(summary.id).notional_usd == 400.0
    end

    test "auto-execution failure is one tool error without request_id or retry" do
      test_pid = self()

      stub(fn :post, url, _body ->
        send(test_pid, {:alpaca_request, :post, url})
        ok(503, ~s({"message":"temporarily unavailable"}))
      end)

      assert {:ok, _} =
               grant_auto("conn-auto-order", "alpaca.place_stock_order", %{
                 "per_action_cap" => 500
               })

      assert {:error, message} =
               call_conn(
                 Tools.AlpacaPlaceStockOrder,
                 %{symbol: "AAPL", side: "buy", notional: 100},
                 "conn-auto-order"
               )

      assert message =~ "Auto-execution failed"
      refute message =~ "request_id"
      assert_received {:alpaca_request, :post, post_url}
      assert post_url =~ "/v2/orders"
      refute_received {:alpaca_request, :post, _}
      assert Approvals.list_pending() == []
    end
  end

  # ── alpaca trade policy hooks (used by the auto-execution engine) ─────────────

  describe "place_stock_order policy hooks" do
    setup :alpaca_creds

    test "policy_amount uses an explicit notional" do
      assert {:ok, 150} = Tools.AlpacaPlaceStockOrder.policy_amount(%{"notional" => 150})
      assert {:ok, 150.5} = Tools.AlpacaPlaceStockOrder.policy_amount(%{"notional" => "150.5"})
    end

    test "policy_amount derives notional from qty x latest trade price" do
      stub(fn :get, url, nil ->
        assert url =~ "stocks/trades/latest"
        ok(200, ~s({"trades":{"AAPL":{"p":200.0}}}))
      end)

      assert {:ok, 400.0} =
               Tools.AlpacaPlaceStockOrder.policy_amount(%{"qty" => 2, "symbol" => "AAPL"})
    end

    test "policy_amount values a qty stop order at the worst case (stop above market)" do
      stub(fn :get, _url, nil -> ok(200, ~s({"trades":{"AAPL":{"p":200.0}}})) end)

      assert {:ok, 500.0} =
               Tools.AlpacaPlaceStockOrder.policy_amount(%{
                 "qty" => 2,
                 "symbol" => "AAPL",
                 "type" => "stop",
                 "stop_price" => 250.0
               })
    end

    test "policy_amount values a qty stop_limit order at its limit price when highest" do
      stub(fn :get, _url, nil -> ok(200, ~s({"trades":{"AAPL":{"p":200.0}}})) end)

      assert {:ok, 540.0} =
               Tools.AlpacaPlaceStockOrder.policy_amount(%{
                 "qty" => 2,
                 "symbol" => "AAPL",
                 "type" => "stop_limit",
                 "stop_price" => 250.0,
                 "limit_price" => "270"
               })
    end

    test "policy_amount stays conservative for a resting limit buy below market" do
      stub(fn :get, _url, nil -> ok(200, ~s({"trades":{"AAPL":{"p":200.0}}})) end)

      # the market price is the worst case, never less than qty x limit
      assert {:ok, 400.0} =
               Tools.AlpacaPlaceStockOrder.policy_amount(%{
                 "qty" => 2,
                 "symbol" => "AAPL",
                 "type" => "limit",
                 "limit_price" => 150.0
               })
    end

    test "policy_amount stays unknown when no market price resolves, even with a stop price" do
      stub(fn :get, _url, nil -> ok(200, ~s({"trades":{}})) end)

      assert :unknown =
               Tools.AlpacaPlaceStockOrder.policy_amount(%{
                 "qty" => 2,
                 "symbol" => "AAPL",
                 "type" => "stop",
                 "stop_price" => 250.0
               })
    end

    test "policy_amount is unknown without qty/notional, a bad number, or a non-binary symbol" do
      assert :unknown = Tools.AlpacaPlaceStockOrder.policy_amount(%{})
      assert :unknown = Tools.AlpacaPlaceStockOrder.policy_amount(%{"notional" => "abc"})
      assert :unknown = Tools.AlpacaPlaceStockOrder.policy_amount(%{"qty" => 1, "symbol" => 123})
    end

    test "policy_amount is unknown when the latest-trade lookup lacks a price" do
      stub(fn :get, _url, nil -> ok(200, ~s({"trades":{}})) end)

      assert :unknown =
               Tools.AlpacaPlaceStockOrder.policy_amount(%{"qty" => 1, "symbol" => "AAPL"})
    end

    test "policy_target is the order/position symbol" do
      assert Tools.AlpacaPlaceStockOrder.policy_target(%{"symbol" => "AAPL"}) == "AAPL"
      assert Tools.AlpacaClosePosition.policy_target(%{"symbol" => "TSLA"}) == "TSLA"
    end
  end

  describe "close_position policy hooks" do
    setup :alpaca_creds

    test "full close uses the absolute current market value" do
      stub(fn :get, url, nil ->
        assert url =~ "/v2/positions/AAPL"
        ok(200, ~s({"symbol":"AAPL","market_value":"-625.50","current_price":"125.10"}))
      end)

      assert {:ok, 625.5} =
               Tools.AlpacaClosePosition.policy_amount(%{"symbol" => "AAPL"})
    end

    test "qty close uses quantity times the conservative current position price" do
      stub(fn :get, _url, nil ->
        ok(200, ~s({"symbol":"AAPL","market_value":"900","current_price":"120.25"}))
      end)

      assert {:ok, 300.625} =
               Tools.AlpacaClosePosition.policy_amount(%{
                 "symbol" => "AAPL",
                 "qty" => "2.5"
               })
    end

    test "percentage close uses absolute market value times percentage" do
      stub(fn :get, _url, nil ->
        ok(200, ~s({"symbol":"AAPL","market_value":"-800","current_price":"100"}))
      end)

      assert {:ok, 200.0} =
               Tools.AlpacaClosePosition.policy_amount(%{
                 "symbol" => "AAPL",
                 "percentage" => 25
               })
    end

    test "missing position and unavailable or unparseable fields are unknown" do
      stub(fn :get, _url, nil -> ok(404, ~s({"message":"position does not exist"})) end)
      assert :unknown = Tools.AlpacaClosePosition.policy_amount(%{"symbol" => "AAPL"})

      for body <- [
            ~s({"symbol":"AAPL","market_value":"not-a-number","current_price":"100"}),
            ~s({"symbol":"AAPL","current_price":"100"}),
            ~s({"symbol":"AAPL","market_value":"500","current_price":"missing"})
          ] do
        stub(fn :get, _url, nil -> ok(200, body) end)

        effect =
          if String.contains?(body, ~s("market_value":"500")),
            do: %{"symbol" => "AAPL", "qty" => 1},
            else: %{"symbol" => "AAPL"}

        assert :unknown = Tools.AlpacaClosePosition.policy_amount(effect)
      end
    end

    test "invalid close modes are unknown to the delegated policy" do
      stub(fn :get, _url, nil -> flunk("invalid modes must fail before a position lookup") end)

      assert :unknown =
               Tools.AlpacaClosePosition.policy_amount(%{
                 "symbol" => "AAPL",
                 "qty" => 1,
                 "percentage" => 50
               })

      assert :unknown =
               Tools.AlpacaClosePosition.policy_amount(%{"symbol" => "AAPL", "qty" => 0})

      assert :unknown =
               Tools.AlpacaClosePosition.policy_amount(%{"symbol" => "AAPL", "percentage" => 101})
    end
  end

  # ── email send tier (email:send) ──────────────────────────────────────────────

  describe "email send tool wrappers" do
    setup :email_send_sandboxes

    test "email_send stages for approval and returns a request_id" do
      assert {:ok, %{"status" => "pending_approval", "request_id" => rid}} =
               call_conn(
                 Tools.EmailSend,
                 %{to: ["owner@example.com"], subject: "hi", body: "hello"},
                 "conn-ae-1"
               )

      assert is_binary(rid)
    end

    test "email_send fails closed when not configured" do
      Application.delete_env(:mcp, :email_from)
      on_exit(fn -> Application.put_env(:mcp, :email_from, "owner@example.com") end)

      assert {:error, msg} =
               call_conn(
                 Tools.EmailSend,
                 %{to: ["owner@example.com"], subject: "x", body: "y"},
                 "conn-ae-1"
               )

      assert msg =~ "not configured"
    end

    test "email_get_send_policy returns the secret-free policy view" do
      assert {:ok, policy} = call_conn(Tools.EmailGetSendPolicy, %{}, "conn-ae-1")
      assert policy["from"] == "owner@example.com"
      assert policy["bcc_allowed"] == false
      assert policy["all_recipients_allowed"] == false
    end

    test "email_check_approval_status reports an unknown request_id" do
      assert {:error, msg} =
               call_conn(Tools.EmailCheckApprovalStatus, %{request_id: "nope"}, "conn-ae-1")

      assert msg =~ "No such request_id"
    end

    test "email_check_approval_status returns a staged send's status" do
      {:ok, %{"request_id" => rid}} =
        call_conn(
          Tools.EmailSend,
          %{to: ["owner@example.com"], subject: "hi", body: "hello"},
          "conn-ae-1"
        )

      assert {:ok, %{"status" => "pending", "request_id" => ^rid}} =
               call_conn(Tools.EmailCheckApprovalStatus, %{request_id: rid}, "conn-ae-1")
    end
  end

  # ── email read/draft tiers (email:read / email:write) over the IMAP fake ──────

  describe "email read/draft tool wrappers" do
    setup :imap_fake

    test "email_list_mailboxes returns folder names" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\n| <> "a1 OK LIST completed\r\n"
      )

      assert {:ok, %{"mailboxes" => ["INBOX"]}} = call_tool(Tools.EmailListMailboxes, %{})
    end

    test "email_list_messages returns an empty list when nothing matches" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 0 EXISTS\r\na1 OK EXAMINE completed\r\n* SEARCH\r\na2 OK SEARCH completed\r\n"
      )

      assert {:ok, %{"mailbox" => "INBOX", "messages" => []}} =
               call_tool(Tools.EmailListMessages, %{mailbox: "INBOX"})
    end

    test "email_search returns matching headers" do
      hblock = "From: Bob <bob@trusted.example>\r\nSubject: Found\r\n\r\n"

      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 5 EXISTS\r\na1 OK EXAMINE completed\r\n" <>
          "* SEARCH 2\r\na2 OK SEARCH completed\r\n" <>
          fetch_response(2, 102, "\\Seen", 512, hblock) <> "a3 OK FETCH completed\r\n"
      )

      assert {:ok, %{"messages" => [m]}} = call_tool(Tools.EmailSearch, %{query: "hello"})
      assert m["subject"] == "Found"
    end

    test "email_get_message returns headers and a body" do
      hdr = "From: Bank <noreply@trusted.example>\r\nSubject: Plain\r\n\r\n"

      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 5 EXISTS\r\na1 OK EXAMINE completed\r\n" <>
          fetch_response(2, 102, "\\Seen", 512, hdr) <>
          "a2 OK FETCH completed\r\n" <>
          ~s|* 2 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" 5 1 NIL NIL NIL NIL))\r\na3 OK FETCH completed\r\n| <>
          ~s|* 2 FETCH (BODY[1]<0> {5}\r\nhello)\r\na4 OK FETCH completed\r\n|
      )

      assert {:ok, %{"message" => m}} = call_tool(Tools.EmailGetMessage, %{seq: 2})
      assert m["subject"] == "Plain"
      assert m["body"] == "hello"
      assert m["content_complete"] == true
    end

    test "email_save_draft appends and reports saved" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n+ OK\r\na1 OK [APPENDUID 1 9] APPEND completed\r\n"
      )

      assert {:ok, %{"status" => "saved"}} =
               call_tool(Tools.EmailSaveDraft, %{
                 to: ["x@trusted.example"],
                 subject: "Note",
                 body: "hi"
               })
    end

    test "email_list_mailboxes fails closed when IMAP is not configured" do
      for k <- [:email_imap_host, :email_imap_username, :email_imap_password],
          do: Application.delete_env(:mcp, k)

      assert {:error, msg} = call_tool(Tools.EmailListMailboxes, %{})
      assert msg =~ "not configured"
    end
  end

  # ── residual IMAP framing/error branches (email/imap.ex) ──────────────────────

  describe "imap framing + error residual" do
    setup :imap_fake

    test "a dropped connection before the greeting surfaces a recv error" do
      put_stream("")
      assert {:error, msg} = Email.list_mailboxes()
      assert msg =~ "IMAP error"
    end

    test "a truncated FETCH literal surfaces a recv error" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 1 EXISTS\r\na1 OK EXAMINE completed\r\n" <>
          "* SEARCH 1\r\na2 OK SEARCH completed\r\n" <>
          "* 1 FETCH (UID 1 RFC822.SIZE 10 BODY[HEADER] {500}\r\nshort"
      )

      assert {:error, msg} = Email.list_messages(%{"mailbox" => "INBOX"})
      assert msg =~ "IMAP error"
    end

    test "a command send failure surfaces as an IMAP error" do
      Application.put_env(:mcp, :email_imap_transport, Mcp.AlpacaEmailTools.SendFailImap)
      assert {:error, msg} = Email.list_mailboxes()
      assert msg =~ "IMAP error"
    end

    test "a dropped APPEND continuation surfaces a recv error" do
      put_stream("* OK ready\r\na0 OK LOGIN completed\r\n")

      assert {:error, msg} =
               Email.save_draft(%{
                 "to" => ["x@trusted.example"],
                 "subject" => "n",
                 "body" => "hi"
               })

      assert msg =~ "IMAP error"
    end

    test "examine/select surface BAD and unknown tagged statuses" do
      put_stream("* OK ready\r\na0 OK LOGIN completed\r\na1 BAD parse error\r\na2 WHAT now\r\n")

      result =
        Imap.with_session(fn conn ->
          {:ok, conn, e} = Imap.examine(conn, "INBOX")
          {:ok, _conn, s} = Imap.select(conn, "X")
          {e.status, s.status}
        end)

      assert result == {:bad, :unknown}
    end

    test "parse_fetch tolerates a FETCH lacking UID/FLAGS/SIZE/INTERNALDATE" do
      parsed = Imap.parse_fetch(%{lines: ["* 1 FETCH (BODY[HEADER] {3})"], literals: ["x:y"]})
      assert [%{"seq" => 1, "headers" => %{"x" => "y"}} = only] = parsed
      refute Map.has_key?(only, "uid")
      refute Map.has_key?(only, "flags")
    end

    test "parse_headers drops a line without a colon" do
      assert Imap.parse_headers("garbage-no-colon\r\nFrom: a@b") == %{"from" => "a@b"}
    end

    test "parse_list reads an unquoted mailbox name" do
      assert Imap.parse_list([~s|* LIST (\\HasNoChildren) "/" INBOX|]) ==
               [{"INBOX", "/", ["\\HasNoChildren"]}]
    end

    test "config is not_configured for a blank or non-binary host" do
      Application.put_env(:mcp, :email_imap_host, "")
      assert Imap.config() == :not_configured
      Application.put_env(:mcp, :email_imap_host, :bogus)
      assert Imap.config() == :not_configured
    end
  end
end
