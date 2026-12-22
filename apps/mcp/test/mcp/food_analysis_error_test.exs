defmodule Mcp.FoodAnalysisErrorTest do
  use ExUnit.Case, async: true

  alias Mcp.Food.AnalysisError

  test "treats temporary credits, rate limits, provider failures, and transport errors as retryable" do
    for reason <- [
          "identify_failed: identify: OpenRouter 402: Insufficient credits",
          "identify_failed: identify: OpenRouter 429: rate limited",
          "identify_failed: identify: OpenRouter 503: provider unavailable",
          "identify_failed: identify: OpenRouter request failed: request timed out"
        ] do
      assert {:retryable, message} =
               AnalysisError.classify_pipeline(%{
                 "status" => "unanalyzed",
                 "status_reason" => reason,
                 "items" => []
               })

      refute message =~ "Insufficient credits"
    end
  end

  test "does not retry rejected requests or terminal empty results" do
    assert {:terminal, "OpenRouter rejected the analysis request (HTTP 401)"} =
             AnalysisError.classify_pipeline(%{
               "status" => "unanalyzed",
               "status_reason" => "identify_failed: identify: OpenRouter 401: bad key",
               "items" => []
             })

    assert {:terminal, "food analysis produced no usable items"} =
             AnalysisError.classify_pipeline(%{
               "status" => "failed",
               "status_reason" => "identifier returned no items",
               "items" => []
             })
  end

  test "unexpected internal exceptions are terminal and expose only their safe class" do
    assert {:terminal, "food analysis encountered an internal error", "ArgumentError"} =
             AnalysisError.classify_exception(%ArgumentError{message: "Bearer secret"})

    assert {:terminal, "food analysis encountered an internal error", "throw"} =
             AnalysisError.classify_exception({:throw, "private payload"})
  end

  test "keeps complete and partial results instead of retrying paid work" do
    assert :complete =
             AnalysisError.classify_pipeline(%{
               "status" => "analyzed",
               "items" => [%{"food_label" => "Rice"}]
             })

    assert :complete =
             AnalysisError.classify_pipeline(%{
               "status" => "partial",
               "status_reason" => "one of two items could not be resolved",
               "items" => [%{"food_label" => "Rice"}]
             })
  end
end
