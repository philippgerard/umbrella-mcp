defmodule Mcp.RequestLogTest do
  @moduledoc "Request-log serialization, filtered reads, and retention pruning."
  use ExUnit.Case, async: false

  alias Mcp.RequestLog
  alias Mcp.RequestLog.Entry
  alias Mcp.Repos.Audit, as: Repo

  setup do
    # Unrelated tool tests may still have casts queued on the global writer.
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: false)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp insert(attrs), do: Repo.insert!(struct(%Entry{at: 0, tool: "x.y", status: "ok"}, attrs))

  describe "encode/1" do
    test "atom-keyed map serializes to JSON" do
      assert RequestLog.encode(%{foo: "bar", n: 3}) =~ ~s("foo":"bar")
    end

    test "a struct serializes to JSON without __meta__" do
      json = RequestLog.encode(%Entry{tool: "a.b", status: "ok"})
      assert json =~ ~s("tool":"a.b")
      refute json =~ "__meta__"
    end

    test "exotic terms (pids/tuples) fall back to a string, never raising" do
      assert is_binary(RequestLog.encode({:ok, self()}))
    end

    test "nil stays nil" do
      assert RequestLog.encode(nil) == nil
    end

    test "oversized bodies are capped" do
      big = String.duplicate("a", 100_000)
      out = RequestLog.encode(%{blob: big})
      assert byte_size(out) < 70_000
      assert out =~ "truncated"
    end
  end

  describe "recent/1 + filtering" do
    test "orders newest-first and filters by tool / status / free text" do
      insert(%{at: 100, tool: "email.send", status: "ok", params_json: ~s({"to":"a@b"})})
      insert(%{at: 200, tool: "alpaca.place_stock_order", status: "error", result_json: "boom"})

      assert [%{at: 200}, %{at: 100}] = RequestLog.recent()
      assert [%{tool: "email.send"}] = RequestLog.recent(tool: "email.send")
      assert [%{status: "error"}] = RequestLog.recent(status: "error")
      assert [%{tool: "email.send"}] = RequestLog.recent(query: "a@b")
      assert RequestLog.recent(query: "nonsense") == []
    end
  end

  describe "summary/2" do
    test "returns a body-free 24-hour traffic aggregate" do
      now = 1_800_000_000

      insert(%{
        at: now - 60,
        client_id: "client-a",
        tool: "email.send",
        status: "ok",
        duration_ms: 10
      })

      insert(%{
        at: now - 120,
        client_id: "client-a",
        tool: "email.send",
        status: "error",
        duration_ms: 100
      })

      insert(%{
        at: now - 3_600,
        client_id: "client-b",
        tool: "health.summary",
        status: "ok",
        duration_ms: 20
      })

      insert(%{
        at: now - 7_200,
        client_id: nil,
        tool: "health.summary",
        status: "ok",
        duration_ms: 30
      })

      insert(%{
        at: now - 90_000,
        client_id: "stale",
        tool: "stale.tool",
        status: "error",
        duration_ms: 999
      })

      summary = RequestLog.summary(86_400, now: now)

      assert summary.calls == 4
      assert summary.ok == 3
      assert summary.errors == 1
      assert summary.avg_duration_ms == 40
      assert summary.p95_duration_ms == 100
      assert summary.active_clients == 2
      assert summary.retained == 5
      assert length(summary.buckets) == 24
      assert Enum.sum(Enum.map(summary.buckets, & &1.calls)) == 4

      assert [
               %{tool: "email.send", calls: 2, errors: 1},
               %{tool: "health.summary", calls: 2, errors: 0}
             ] = summary.top_tools
    end
  end

  describe "latest_persona_context_responses/2" do
    test "returns the newest valid retained context response for requested agents" do
      _direct =
        insert(%{
          at: 100,
          client_id: "direct-client",
          tool: "persona.get_today",
          result_json: actual_tool_result(persona("coaching"))
        })

      insert(%{
        at: 200,
        client_id: "bootstrap-client",
        tool: "mcp.get_context",
        result_json: actual_tool_result(%{"persona" => persona("coaching")})
      })

      _later_signal =
        insert(%{
          at: 250,
          client_id: "signal-client",
          tool: "persona.record_signal",
          result_json:
            tool_result(%{
              "operation" => "inserted",
              "persona" => persona("finance")
            })
        })

      insert(%{
        at: 300,
        client_id: "missing-persona",
        tool: "mcp.get_context",
        result_json: tool_result(%{"identity" => %{}})
      })

      insert(%{
        at: 400,
        client_id: "error-client",
        tool: "mcp.get_context",
        result_json: tool_result(%{"persona" => persona("health")}, true)
      })

      insert(%{
        at: 500,
        client_id: "invalid-client",
        tool: "mcp.get_context",
        result_json: tool_result(%{"persona" => persona("Not Canonical")})
      })

      insert(%{
        at: 600,
        client_id: "malformed-client",
        tool: "mcp.get_context",
        result_json: "{truncated"
      })

      insert(%{
        at: 550,
        client_id: "ambiguous-client",
        tool: "mcp.get_context",
        result_json:
          Jason.encode!(%{
            "content" => [
              %{
                "type" => "text",
                "text" => Jason.encode!(%{"persona" => persona("coaching")})
              }
            ]
          })
      })

      insert(%{
        at: 575,
        client_id: "newer-error-client",
        tool: "mcp.get_context",
        result_json: tool_result(%{"persona" => persona("coaching")}, true)
      })

      insert(%{
        at: 650,
        client_id: "unrequested-client",
        tool: "mcp.get_context",
        result_json: tool_result(%{"persona" => persona("ghost")})
      })

      insert(%{
        at: 700,
        client_id: "unrelated-client",
        tool: "health.get_daily_summary",
        result_json: tool_result(persona("health"))
      })

      insert(%{
        at: -3_000_000,
        client_id: "stale-client",
        tool: "mcp.get_context",
        result_json: tool_result(%{"persona" => persona("shopping")})
      })

      assert RequestLog.latest_persona_context_responses(
               ~w(coaching finance health shopping),
               now: 1_000
             ) == %{
               "coaching" => %{
                 "at" => 200,
                 "tool" => "mcp.get_context"
               }
             }
    end
  end

  describe "prune/0" do
    test "drops entries older than the 30-day retention window" do
      now = System.system_time(:second)
      insert(%{at: now, tool: "fresh.x"})
      insert(%{at: now - 40 * 86_400, tool: "stale.x"})

      RequestLog.prune()

      tools = RequestLog.recent() |> Enum.map(& &1.tool)
      assert "fresh.x" in tools
      refute "stale.x" in tools
    end

    test "the writer enforces retention even when no new requests arrive" do
      # Drain prior tool calls before granting access to this test's transaction.
      _ = :sys.get_state(RequestLog)
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), Process.whereis(RequestLog))

      now = System.system_time(:second)
      insert(%{at: now, tool: "fresh.periodic"})
      insert(%{at: now - 40 * 86_400, tool: "stale.periodic"})

      send(RequestLog, :prune)
      _ = :sys.get_state(RequestLog)

      tools = RequestLog.recent() |> Enum.map(& &1.tool)
      assert "fresh.periodic" in tools
      refute "stale.periodic" in tools
    end
  end

  defp tool_result(payload, error? \\ false) do
    Jason.encode!(%{
      "content" => [%{"type" => "text", "text" => Jason.encode!(payload)}],
      "isError" => error?
    })
  end

  defp actual_tool_result(payload) do
    Anubis.Server.Response.tool()
    |> Anubis.Server.Response.json(payload)
    |> RequestLog.encode()
  end

  defp persona(agent), do: %{"agent" => agent, "simulated" => true, "status" => "ready"}
end
