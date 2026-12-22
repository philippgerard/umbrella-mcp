defmodule Mcp.LlmTest do
  use ExUnit.Case, async: false

  alias Mcp.Llm
  alias Mcp.Llm.Providers.OpenRouter
  alias Mcp.Repos.Llm, as: Repo
  alias Mcp.Llm.Call
  import Ecto.Query

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  describe "route resolution (most-specific-wins)" do
    test "exact {context, task}, then context-only, then default; override wins" do
      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("foodlog", "identify", nil)

      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("foodlog", "whatever", nil)

      # unknown context falls back to default provider + fallback model
      assert {:openrouter, "google/gemini-3.5-flash"} = Llm.resolve_route("nope", "x", nil)
      # explicit model override always wins
      assert {:openrouter, "anthropic/claude"} =
               Llm.resolve_route("foodlog", "identify", "anthropic/claude")
    end

    test "every gateway-calling context has a config route entry (picker pre-listing)" do
      # The Console model picker only lists contexts present in the config
      # routes or the ledger — a context without a route entry is invisible
      # (and its model un-pickable) until its first ledgered call. Add a route
      # entry when a context gains LLM use.
      route_ctxs =
        Application.get_env(:mcp, Mcp.Llm)[:routes]
        |> Map.keys()
        |> Enum.map(fn
          {ctx, _task} -> ctx
          ctx when is_binary(ctx) -> ctx
        end)

      for ctx <- ["environment", "foodlog", "health", "mood"] do
        assert ctx in route_ctxs,
               "context #{ctx} calls Mcp.Llm but has no config route entry"
      end

      # health resolves through its route (not the bare built-in fallback)
      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("health", "regimen_normalize", nil)

      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("health", "symptom_normalize", nil)

      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("mood", "label_normalize", nil)

      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("environment", "location_normalize", nil)
    end
  end

  describe "OpenRouter request/response (pure)" do
    test "build_body shapes the OpenAI-compatible request + drops nils" do
      body =
        OpenRouter.build_body("m", [%{role: "user", content: "hi"}],
          max_tokens: 100,
          effort: "high"
        )

      assert body["model"] == "m"
      assert body["messages"] == [%{role: "user", content: "hi"}]
      assert body["usage"] == %{"include" => true}
      assert body["max_tokens"] == 100
      assert body["reasoning"] == %{"effort" => "high"}
      refute Map.has_key?(body, "temperature")
    end

    test "parse_response extracts text, model, usage (incl. cost)" do
      raw =
        Jason.encode!(%{
          "model" => "google/gemini-3.5-flash",
          "choices" => [%{"message" => %{"content" => "hello"}}],
          "usage" => %{
            "prompt_tokens" => 10,
            "completion_tokens" => 5,
            "total_tokens" => 15,
            "cost" => 0.0001
          }
        })

      assert {:ok, r} = OpenRouter.parse_response("fallback", raw)
      assert r.text == "hello"
      assert r.model == "google/gemini-3.5-flash"
      assert r.usage.total_tokens == 15
      assert r.usage.cost_usd == 0.0001
    end

    test "parse_response handles unexpected + non-JSON shapes" do
      assert {:error, _} = OpenRouter.parse_response("m", Jason.encode!(%{"weird" => true}))
      assert {:error, _} = OpenRouter.parse_response("m", "<html>nope")
    end
  end

  describe "vision message" do
    test "builds text + image_url blocks" do
      msg = Llm.vision_message("what is this?", ["https://x/img.jpg"])
      assert %{role: "user", content: [%{"type" => "text"}, %{"type" => "image_url"}]} = msg
    end
  end

  describe "per-context model overrides (D4, allow-list validated)" do
    alias Mcp.Llm.{Overrides, Override}

    test "set an allowed model; resolve_route + model_for honor it; reset falls back" do
      assert {:ok, _} = Overrides.set("foodlog", nil, "google/gemini-3.5-pro", "console:owner")
      assert Overrides.model_for("foodlog", nil) == "google/gemini-3.5-pro"
      # override beats the static route table
      assert {:openrouter, "google/gemini-3.5-pro"} =
               Llm.resolve_route("foodlog", "identify", nil)

      :ok = Overrides.clear("foodlog", nil)
      assert Overrides.model_for("foodlog", nil) == nil

      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("foodlog", "identify", nil)
    end

    test "a model outside the allow-list is rejected at write" do
      assert {:error, :not_allowed} = Overrides.set("foodlog", nil, "evil/model", "console:owner")
    end

    test "a stored model later removed from the allow-list is ignored at resolve (fail-safe)" do
      Repo.insert!(%Override{context: "foodlog", task: nil, model: "ghost/model", updated_at: 0})
      assert Overrides.model_for("foodlog", nil) == nil

      assert {:openrouter, "google/gemini-3.5-flash"} =
               Llm.resolve_route("foodlog", "identify", nil)
    end
  end

  describe "cost stats (D3)" do
    alias Mcp.Llm.{Stats, Call}

    test "monthly_by_context groups calls by month + context with summed cost/tokens" do
      # 2026-06 (1717200000 = 2026-06-01 UTC-ish) two foodlog calls + one other
      insert_call("foodlog", 1_717_300_000, 0.01, 100)
      insert_call("foodlog", 1_717_400_000, 0.02, 200)
      insert_call("zettel", 1_717_500_000, 0.005, 50)

      rows = Stats.monthly_by_context()
      # both foodlog calls fall in the same month -> one grouped row
      foodlog = Enum.find(rows, &(&1.context == "foodlog"))
      assert foodlog.month == "2024-06"
      assert foodlog.calls == 2
      assert foodlog.total_tokens == 300
      assert_in_delta foodlog.cost_usd, 0.03, 1.0e-9
      assert Enum.any?(rows, &(&1.context == "zettel"))
    end

    test "monthly_by_context_and_model splits a context's spend across the models it used" do
      # same context, same month, two models -> two rows; one model logged twice
      insert_call("foodlog", 1_717_300_000, 0.01, 100, "google/gemini-3.5-flash")
      insert_call("foodlog", 1_717_400_000, 0.02, 150, "google/gemini-3.5-flash")
      insert_call("foodlog", 1_717_450_000, 0.05, 400, "anthropic/claude-haiku-4.5")

      foodlog = Enum.filter(Stats.monthly_by_context_and_model(), &(&1.context == "foodlog"))
      assert length(foodlog) == 2

      gem = Enum.find(foodlog, &(&1.model == "google/gemini-3.5-flash"))
      claude = Enum.find(foodlog, &(&1.model == "anthropic/claude-haiku-4.5"))

      assert gem.calls == 2 and gem.total_tokens == 250
      assert_in_delta gem.cost_usd, 0.03, 1.0e-9
      assert claude.calls == 1 and claude.total_tokens == 400
      assert_in_delta claude.cost_usd, 0.05, 1.0e-9
      # ordered biggest-spend first within the context
      assert hd(foodlog).model == "anthropic/claude-haiku-4.5"
    end

    test "monthly_by_context_and_model labels a null model as (unknown)" do
      insert_call("zettel", 1_717_300_000, 0.01, 100, nil)

      row = Enum.find(Stats.monthly_by_context_and_model(), &(&1.context == "zettel"))
      assert row.model == "(unknown)"
    end

    test "current_month_totals includes the busiest contexts for the overview" do
      now = System.system_time(:second)
      insert_call("health", now, 0.02, 200)
      insert_call("foodlog", now, 0.01, 100)

      totals = Stats.current_month_totals()

      assert totals.calls == 2
      assert totals.total_tokens == 300
      assert Enum.map(totals.contexts, & &1.context) == ["health", "foodlog"]
    end

    defp insert_call(context, at, cost, tokens, model \\ "google/gemini-3.5-flash") do
      Repo.insert!(%Call{
        at: at,
        provider: "openrouter",
        model: model,
        context: context,
        task: "identify",
        total_tokens: tokens,
        cost_usd: cost,
        status: "ok"
      })
    end
  end

  describe "gateway fail-closed + ledger" do
    test "complete without an API key errors AND writes an error ledger row" do
      assert {:error, msg} =
               Llm.complete([%{role: "user", content: "hi"}],
                 context: "foodlog",
                 task: "identify"
               )

      assert msg =~ "OPENROUTER_API_KEY"

      row = Repo.one(from(c in Call, order_by: [desc: c.id], limit: 1))
      assert row.status == "error"
      assert row.provider == "openrouter"
      assert row.context == "foodlog"
      assert row.model == "google/gemini-3.5-flash"
      assert is_binary(row.prompt_sha) and String.length(row.prompt_sha) == 64
      # metadata only — no body columns exist
      refute Map.has_key?(Map.from_struct(row), :prompt)
    end

    test "text/2 convenience also fails closed" do
      assert {:error, _} = Llm.text("hi", context: "foodlog", task: "identify")
    end
  end
end
