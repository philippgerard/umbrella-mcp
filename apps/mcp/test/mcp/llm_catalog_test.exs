defmodule Mcp.LlmCatalogTest do
  @moduledoc """
  Live-catalog fetch/cache/refresh (Mcp.Llm.Models) and the OpenRouter chat HTTP
  path (Mcp.Llm.Providers.OpenRouter), both over stubbed transports — no network.
  Complements llm_test.exs (pure parse) + llm_models_test.exs (pure parse/fallback).
  """
  # async: false — drives the shared Models GenServer + global app env.
  use ExUnit.Case, async: false

  alias Mcp.Llm.Models
  alias Mcp.Llm.Providers.OpenRouter

  @table :mcp_llm_models

  setup do
    prev = %{
      key: Application.get_env(:mcp, :openrouter_api_key),
      models_req: Application.get_env(:mcp, :llm_models_request),
      or_req: Application.get_env(:mcp, :openrouter_request),
      sync_recorder: Application.get_env(:mcp, :sync_failures_record)
    }

    on_exit(fn ->
      restore(:openrouter_api_key, prev.key)
      restore(:llm_models_request, prev.models_req)
      restore(:openrouter_request, prev.or_req)
      restore(:sync_failures_record, prev.sync_recorder)
      # Leave the shared catalog empty so the async fallback test isn't polluted.
      if :ets.whereis(@table) != :undefined,
        do: :ets.insert(@table, [{:models, []}, {:fetched_at, nil}])
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, val), do: Application.put_env(:mcp, key, val)

  # Force the queued :refresh cast to be processed before we assert (FIFO barrier).
  defp sync, do: :sys.get_state(Models)
  defp reset_catalog, do: :ets.insert(@table, [{:models, []}, {:fetched_at, nil}])

  defp models_ok(body),
    do: fn _m, _u, _h -> {:ok, %Finch.Response{status: 200, headers: [], body: body}} end

  describe "Models catalog (fetch -> parse -> ETS cache)" do
    setup do
      Application.put_env(:mcp, :openrouter_api_key, "test-key")
      reset_catalog()
      :ok
    end

    test "a successful fetch caches the sorted ids and stamps fetched_at" do
      Application.put_env(
        :mcp,
        :llm_models_request,
        models_ok(~s({"data":[{"id":"openai/gpt-5.1"},{"id":"anthropic/claude"}]}))
      )

      Models.refresh()
      sync()

      assert Models.list() == ["anthropic/claude", "openai/gpt-5.1"]
      assert Models.count() == 2
      assert is_integer(Models.fetched_at())
    end

    test "a stale cache triggers a refresh on the next list/0" do
      Application.put_env(:mcp, :llm_models_request, models_ok(~s({"data":[{"id":"a/one"}]})))
      Models.refresh()
      sync()
      assert Models.list() == ["a/one"]

      # Age the cache past the 24h TTL, then point the transport at a new catalog.
      :ets.insert(@table, {:fetched_at, System.system_time(:second) - 25 * 3600})
      Application.put_env(:mcp, :llm_models_request, models_ok(~s({"data":[{"id":"b/two"}]})))

      # The stale read returns the old list AND kicks off an async refresh.
      assert Models.list() == ["a/one"]
      sync()
      assert Models.list() == ["b/two"]
    end

    test "an empty live catalog keeps the cache empty -> list falls back to config" do
      Application.put_env(:mcp, :llm_models_request, models_ok(~s({"data":[]})))
      Models.refresh()
      sync()

      assert Models.count() == 0
      assert Models.list() == Application.get_env(:mcp, Mcp.Llm, [])[:models]
    end

    test "a transport/HTTP error keeps the cache empty -> list falls back to config" do
      test_pid = self()

      Application.put_env(:mcp, :sync_failures_record, fn attrs ->
        send(test_pid, {:sync_failure, attrs})
        :ok
      end)

      Application.put_env(:mcp, :llm_models_request, fn _m, _u, _h ->
        {:ok,
         %Finch.Response{
           status: 503,
           headers: [],
           body: "upstream down; token=must-not-be-stored"
         }}
      end)

      Models.refresh()
      sync()

      assert Models.list() == Application.get_env(:mcp, Mcp.Llm, [])[:models]

      assert_receive {:sync_failure, failure}
      assert failure.mcp == "llm"
      assert failure.source_id == "openrouter-models"
      assert failure.resource == "model_catalog"
      assert failure.outcome == "failed"
      assert [%{kind: "http_error", http_status: 503, retryable: true}] = failure.errors
      refute inspect(failure) =~ "must-not-be-stored"
    end
  end

  describe "OpenRouter.chat/3 (HTTP path over the stubbed transport)" do
    setup do
      Application.put_env(:mcp, :openrouter_api_key, "test-key")
      :ok
    end

    defp chat_stub(fun), do: Application.put_env(:mcp, :openrouter_request, fun)

    test "a 2xx completion yields text, model and usage incl. cost" do
      raw =
        Jason.encode!(%{
          "model" => "google/gemini-3.5-flash",
          "choices" => [%{"message" => %{"content" => "hi there"}}],
          "usage" => %{
            "prompt_tokens" => 7,
            "completion_tokens" => 3,
            "total_tokens" => 10,
            "cost" => 0.00042
          }
        })

      chat_stub(fn _m, _u, _h, _b, _t ->
        {:ok, %Finch.Response{status: 200, headers: [], body: raw}}
      end)

      assert {:ok, r} = OpenRouter.chat("model-x", [%{role: "user", content: "hi"}], [])
      assert r.text == "hi there"
      assert r.model == "google/gemini-3.5-flash"
      assert r.usage.total_tokens == 10
      assert r.usage.cost_usd == 0.00042
    end

    test "cost falls back to cost_details.upstream_inference_cost" do
      raw =
        Jason.encode!(%{
          "choices" => [%{"message" => %{"content" => "x"}}],
          "usage" => %{"cost_details" => %{"upstream_inference_cost" => 0.009}}
        })

      chat_stub(fn _m, _u, _h, _b, _t ->
        {:ok, %Finch.Response{status: 200, headers: [], body: raw}}
      end)

      assert {:ok, r} = OpenRouter.chat("m", [%{role: "user", content: "hi"}], [])
      assert r.usage.cost_usd == 0.009
    end

    test "a non-2xx status surfaces the error envelope message" do
      chat_stub(fn _m, _u, _h, _b, _t ->
        {:ok,
         %Finch.Response{
           status: 400,
           headers: [],
           body: ~s({"error":{"message":"bad request"}})
         }}
      end)

      assert {:error, "OpenRouter 400: bad request"} =
               OpenRouter.chat("m", [%{role: "user", content: "hi"}], [])
    end

    test "a transport error is wrapped" do
      chat_stub(fn _m, _u, _h, _b, _t -> {:error, %RuntimeError{message: "boom"}} end)

      assert {:error, "OpenRouter request failed: boom"} =
               OpenRouter.chat("m", [%{role: "user", content: "hi"}], [])
    end

    test "fails closed (no transport) when no API key is configured" do
      Application.delete_env(:mcp, :openrouter_api_key)
      chat_stub(fn _m, _u, _h, _b, _t -> flunk("transport must not be called without a key") end)

      assert {:error, "OPENROUTER_API_KEY is not set"} =
               OpenRouter.chat("m", [%{role: "user", content: "hi"}], [])
    end
  end
end
