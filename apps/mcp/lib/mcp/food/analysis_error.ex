defmodule Mcp.Food.AnalysisError do
  @moduledoc false

  @retryable_http_statuses [402, 408, 409, 425, 429, 500, 502, 503, 504]

  @doc false
  def classify_pipeline(%{"status" => status} = pipeline) do
    items = pipeline["items"] || []
    reason = pipeline["status_reason"] || ""

    cond do
      status in ["analyzed", "needs_review", "partial"] ->
        :complete

      items != [] ->
        :complete

      retryable_reason?(reason) ->
        {:retryable, safe_reason(reason)}

      true ->
        {:terminal, safe_reason(reason)}
    end
  end

  def classify_pipeline(_pipeline), do: {:terminal, "food analysis returned an invalid result"}

  @doc false
  def classify_exception(%{__struct__: module}) when is_atom(module) do
    {:terminal, "food analysis encountered an internal error", module_name(module)}
  end

  def classify_exception({kind, _reason}) when is_atom(kind) do
    {:terminal, "food analysis encountered an internal error", Atom.to_string(kind)}
  end

  def classify_exception(_reason) do
    {:terminal, "food analysis encountered an internal error", "unknown"}
  end

  @doc false
  def terminal_message(message), do: message <> " after the configured retries"

  defp retryable_reason?(reason) do
    case http_status(reason) do
      status when status in @retryable_http_statuses ->
        true

      _ ->
        contains_any?(reason, [
          "OpenRouter request failed",
          "request timed out",
          "timeout",
          "temporarily unavailable",
          "provider unavailable",
          "could not parse model output",
          "unexpected response shape",
          "non-JSON response"
        ])
    end
  end

  defp safe_reason(reason) do
    case http_status(reason) do
      402 ->
        "OpenRouter credits are temporarily unavailable"

      408 ->
        "OpenRouter timed out the analysis request"

      409 ->
        "OpenRouter could not route the analysis request"

      425 ->
        "OpenRouter asked the analysis request to retry later"

      429 ->
        "OpenRouter is temporarily rate limited"

      status when status in [500, 502, 503, 504] ->
        "OpenRouter or its upstream model provider is temporarily unavailable"

      status when is_integer(status) ->
        "OpenRouter rejected the analysis request (HTTP #{status})"

      nil ->
        safe_reason_without_status(reason)
    end
  end

  defp safe_reason_without_status(reason) do
    cond do
      contains_any?(reason, ["request failed", "timed out", "timeout"]) ->
        "OpenRouter could not complete the analysis request"

      contains_any?(reason, [
        "could not parse model output",
        "unexpected response shape",
        "non-JSON response"
      ]) ->
        "OpenRouter returned an unusable analysis response"

      String.contains?(reason, "identifier returned no items") ->
        "food analysis produced no usable items"

      reason == "" ->
        "food analysis could not complete"

      true ->
        "food analysis could not complete"
    end
  end

  defp http_status(reason) when is_binary(reason) do
    case Regex.run(~r/OpenRouter\s+(\d{3})/i, reason, capture: :all_but_first) do
      [status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp http_status(_reason), do: nil

  defp contains_any?(reason, needles) when is_binary(reason) do
    downcased = String.downcase(reason)
    Enum.any?(needles, &String.contains?(downcased, String.downcase(&1)))
  end

  defp contains_any?(_reason, _needles), do: false

  defp module_name(module) do
    module
    |> Module.split()
    |> List.last()
  rescue
    _ -> "exception"
  end
end
