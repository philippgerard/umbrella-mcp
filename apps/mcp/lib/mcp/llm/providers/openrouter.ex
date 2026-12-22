defmodule Mcp.Llm.Providers.OpenRouter do
  @moduledoc """
  OpenRouter provider (§11) — OpenAI-compatible /chat/completions over Mcp.Finch.
  Provider-agnostic by construction: the `model` string ("google/gemini-3.5-flash",
  "anthropic/claude-...", etc.) selects the upstream. API key from
  `:openrouter_api_key` (OPENROUTER_API_KEY); unset ⇒ a clear "not set" error.
  `usage.include` is requested so the response carries cost.
  """
  @behaviour Mcp.Llm.Provider

  @endpoint "https://openrouter.ai/api/v1/chat/completions"
  @default_timeout 60_000

  @impl true
  def chat(model, messages, opts) do
    case api_key() do
      key when is_binary(key) and key != "" ->
        do_chat(key, model, messages, opts)

      _ ->
        {:error, "OPENROUTER_API_KEY is not set"}
    end
  end

  defp do_chat(key, model, messages, opts) do
    body = build_body(model, messages, opts)

    headers = [
      {"authorization", "Bearer #{key}"},
      {"content-type", "application/json"},
      {"x-title", "mcp-umbrella"}
    ]

    case request(:post, @endpoint, headers, Jason.encode!(body), timeout(opts)) do
      {:ok, %Finch.Response{status: s, body: raw}} when s in 200..299 ->
        parse_response(model, raw)

      {:ok, %Finch.Response{status: s, body: raw}} ->
        {:error, "OpenRouter #{s}: #{format_error(raw)}"}

      {:error, e} ->
        {:error, "OpenRouter request failed: #{Exception.message(e)}"}
    end
  end

  # Injectable HTTP — stubbed in tests via :openrouter_request; default keeps prod identical.
  defp request(method, url, headers, body, timeout) do
    fun = Application.get_env(:mcp, :openrouter_request, &__MODULE__.default_request/5)
    fun.(method, url, headers, body, timeout)
  end

  @doc false
  def default_request(method, url, headers, body, timeout) do
    Finch.request(Finch.build(method, url, headers, body), Mcp.Finch, receive_timeout: timeout)
  end

  @doc "Build the OpenAI-compatible request body (pure/testable)."
  def build_body(model, messages, opts) do
    %{"model" => model, "messages" => messages, "usage" => %{"include" => true}}
    |> put_opt("max_tokens", opts[:max_tokens])
    |> put_opt("temperature", opts[:temperature])
    |> put_opt("response_format", opts[:response_format])
    |> put_opt("reasoning", reasoning(opts[:effort]))
    |> put_opt("provider", google_provider(model))
  end

  # Pin Google's first-party providers for Gemini SKUs (matches the earlier
  # TypeScript server): some third-party routes mishandle strict json_schema requests.
  defp google_provider("google/" <> _), do: %{"order" => ["Google AI Studio", "Google Vertex"]}
  defp google_provider(_), do: nil

  defp reasoning(nil), do: nil
  defp reasoning(effort) when effort in ["low", "medium", "high"], do: %{"effort" => effort}
  defp reasoning(_), do: nil

  defp put_opt(map, _k, nil), do: map
  defp put_opt(map, k, v), do: Map.put(map, k, v)

  @doc "Parse an OpenRouter/OpenAI completion response (pure/testable)."
  def parse_response(model, raw) do
    case Jason.decode(raw) do
      {:ok, %{"choices" => [%{"message" => %{"content" => content}} | _]} = body} ->
        {:ok,
         %{
           text: content || "",
           model: body["model"] || model,
           usage: usage(body["usage"])
         }}

      {:ok, body} ->
        {:error, "OpenRouter: unexpected response shape: #{inspect(Map.keys(body))}"}

      _ ->
        {:error, "OpenRouter: non-JSON response"}
    end
  end

  defp usage(%{} = u) do
    %{
      prompt_tokens: u["prompt_tokens"],
      completion_tokens: u["completion_tokens"],
      total_tokens: u["total_tokens"],
      cost_usd: u["cost"] || get_in(u, ["cost_details", "upstream_inference_cost"])
    }
  end

  defp usage(_),
    do: %{prompt_tokens: nil, completion_tokens: nil, total_tokens: nil, cost_usd: nil}

  defp format_error(raw) do
    case Jason.decode(raw) do
      {:ok, %{"error" => %{"message" => m}}} -> m
      {:ok, %{"error" => e}} when is_binary(e) -> e
      _ -> String.slice(raw || "", 0, 200)
    end
  end

  defp api_key, do: Application.get_env(:mcp, :openrouter_api_key)

  defp timeout(opts),
    do: opts[:timeout] || Application.get_env(:mcp, :openrouter_timeout_ms) || @default_timeout
end
