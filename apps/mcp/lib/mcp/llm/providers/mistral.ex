defmodule Mcp.Llm.Providers.Mistral do
  @moduledoc """
  Mistral first-party provider (§11) — OpenAI-compatible /v1/chat/completions
  over Mcp.Finch, keyed by `:mistral_api_key` (MISTRAL_API_KEY, shared with the
  vault's OCR client). Exists for single-vendor privacy routing: contexts whose
  content must not transit OpenRouter (the vault classification pass over OCR'd
  document text) route here via the LLM route table. API-key only, like every
  provider in this gateway.

  Mistral does not return cost in usage, so `cost_usd` stays nil in the ledger
  (the vault's flat-rate OCR cost is recorded separately by the OCR client).
  """
  @behaviour Mcp.Llm.Provider

  @endpoint "https://api.mistral.ai/v1/chat/completions"
  @default_timeout 60_000

  @impl true
  def chat(model, messages, opts) do
    case api_key() do
      key when is_binary(key) and key != "" ->
        do_chat(key, model, messages, opts)

      _ ->
        {:error, "MISTRAL_API_KEY is not set"}
    end
  end

  defp do_chat(key, model, messages, opts) do
    body = build_body(model, messages, opts)

    headers = [
      {"authorization", "Bearer #{key}"},
      {"content-type", "application/json"}
    ]

    case request(:post, @endpoint, headers, Jason.encode!(body), timeout(opts)) do
      {:ok, %Finch.Response{status: s, body: raw}} when s in 200..299 ->
        parse_response(model, raw)

      {:ok, %Finch.Response{status: s, body: raw}} ->
        {:error, "Mistral #{s}: #{format_error(raw)}"}

      {:error, e} ->
        {:error, "Mistral request failed: #{Exception.message(e)}"}
    end
  end

  # Injectable HTTP — stubbed in tests via :mistral_chat_request.
  defp request(method, url, headers, body, timeout) do
    fun = Application.get_env(:mcp, :mistral_chat_request, &__MODULE__.default_request/5)
    fun.(method, url, headers, body, timeout)
  end

  @doc false
  def default_request(method, url, headers, body, timeout) do
    Finch.request(Finch.build(method, url, headers, body), Mcp.Finch, receive_timeout: timeout)
  end

  @doc "Build the request body (pure/testable). Mistral speaks the OpenAI shape."
  def build_body(model, messages, opts) do
    %{"model" => model, "messages" => messages}
    |> put_opt("max_tokens", opts[:max_tokens])
    |> put_opt("temperature", opts[:temperature])
    |> put_opt("response_format", opts[:response_format])
  end

  defp put_opt(map, _k, nil), do: map
  defp put_opt(map, k, v), do: Map.put(map, k, v)

  @doc "Parse a Mistral chat completion response (pure/testable)."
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
        {:error, "Mistral: unexpected response shape: #{inspect(Map.keys(body))}"}

      _ ->
        {:error, "Mistral: non-JSON response"}
    end
  end

  defp usage(%{} = u) do
    %{
      prompt_tokens: u["prompt_tokens"],
      completion_tokens: u["completion_tokens"],
      total_tokens: u["total_tokens"],
      cost_usd: nil
    }
  end

  defp usage(_),
    do: %{prompt_tokens: nil, completion_tokens: nil, total_tokens: nil, cost_usd: nil}

  defp format_error(raw) do
    case Jason.decode(raw || "") do
      {:ok, %{"message" => m}} when is_binary(m) -> m
      {:ok, %{"error" => %{"message" => m}}} -> m
      _ -> String.slice(raw || "", 0, 200)
    end
  end

  defp api_key, do: Application.get_env(:mcp, :mistral_api_key)

  defp timeout(opts), do: opts[:timeout] || @default_timeout
end
