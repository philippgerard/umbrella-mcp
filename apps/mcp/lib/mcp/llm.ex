defmodule Mcp.Llm do
  @moduledoc """
  Native in-process LLM gateway (§11). API-keys ONLY, INTERNAL-only — never an MCP
  tool, never reachable by a connection. Contexts (e.g. foodlog) call it directly.
  Provider-agnostic: a `{context, task}` route table (most-specific-wins) maps to
  `{provider, model}`; add a provider via the `Mcp.Llm.Provider` behaviour + a
  route entry + a vault key. Every completion writes a metadata-only ledger row
  (`llm.db`) and emits `[:mcp, :llm, :call]` telemetry — no prompt/response bodies.
  """
  require Logger
  alias Mcp.Repos.Llm, as: Repo
  alias Mcp.Llm.Call

  @providers %{
    openrouter: Mcp.Llm.Providers.OpenRouter,
    mistral: Mcp.Llm.Providers.Mistral
  }
  @fallback_model "google/gemini-3.5-flash"

  @doc """
  Run a chat completion. `messages` are OpenAI-shaped (`%{role, content}`; content
  may be a string or vision content blocks). Opts: `:context`, `:task`, `:model`
  (override), `:connection_id`, `:max_tokens`, `:temperature`, `:response_format`,
  `:effort`. Returns `{:ok, %{text, usage, model}}` | `{:error, reason}`.
  """
  def complete(messages, opts \\ []) when is_list(messages) do
    context = opts[:context]
    task = opts[:task]
    {provider_key, model} = resolve_route(context, task, opts[:model])
    mod = Map.get(@providers, provider_key)

    cond do
      is_nil(mod) ->
        {:error, "no LLM provider configured for #{inspect(provider_key)}"}

      true ->
        t0 = System.monotonic_time(:millisecond)
        result = chat(mod, model, messages, opts)
        latency = System.monotonic_time(:millisecond) - t0
        ledger(provider_key, model, context, task, opts, messages, result, latency)
        result
    end
  end

  # ── injectable provider call ────────────────────────────────────────────────
  # The provider HTTP POST routes through this dispatcher so tests can stub
  # `:llm_request` with a canned `{:ok, %{text, usage, model}}` (no network).
  defp chat(mod, model, messages, opts) do
    fun = Application.get_env(:mcp, :llm_request, &__MODULE__.default_request/4)
    fun.(mod, model, messages, opts)
  end

  @doc false
  def default_request(mod, model, messages, opts), do: mod.chat(model, messages, opts)

  @doc "Convenience: a single user-text prompt. Returns {:ok, text} | {:error, reason}."
  def text(prompt, opts \\ []) when is_binary(prompt) do
    case complete([%{role: "user", content: prompt}], opts) do
      {:ok, %{text: text}} -> {:ok, text}
      err -> err
    end
  end

  @doc "Build a vision user message (text + image_url blocks) for `complete/2`."
  def vision_message(text, image_urls) when is_binary(text) and is_list(image_urls) do
    blocks =
      [%{"type" => "text", "text" => text}] ++
        Enum.map(image_urls, &%{"type" => "image_url", "image_url" => %{"url" => &1}})

    %{role: "user", content: blocks}
  end

  # ── routing ───────────────────────────────────────────────────────────────────

  @doc """
  Resolve {provider, model} for {context, task}. Precedence: an explicit
  per-call `model_override`, then the runtime per-context override (Console D4,
  allow-list-validated), then the static route table, then the default model.
  """
  def resolve_route(context, task, model_override) do
    cfg = Application.get_env(:mcp, __MODULE__, [])
    routes = cfg[:routes] || %{}

    {provider, route_model} =
      routes[{context, task}] || routes[{context, :any}] || routes[context] ||
        {cfg[:default_provider] || :openrouter, nil}

    # Console runtime overrides are validated against the OpenRouter model
    # allow-list, so they only apply to OpenRouter-routed contexts — a context
    # pinned to another provider (e.g. vault → mistral, a privacy routing)
    # must not have an OpenRouter slug swapped under it.
    runtime_override =
      if provider == :openrouter, do: Mcp.Llm.Overrides.model_for(context, task)

    model = model_override || runtime_override || route_model || default_model(cfg)

    {provider, model}
  end

  defp default_model(cfg) do
    Application.get_env(:mcp, :openrouter_model) || cfg[:default_model] || @fallback_model
  end

  # ── ledger (metadata only) ──────────────────────────────────────────────────

  @doc """
  Record a NON-chat AI API call (e.g. the vault's Mistral OCR, flat page
  pricing) in the same ledger + telemetry stream as completions, so the
  Console cost pages and any telemetry consumer see every paid call. Attrs:
  `:provider`, `:model`, `:context`, `:task`, `:cost_usd`, `:latency_ms`,
  `:status` ("ok"|"error"), `:error`, optional token counts. Never raises.
  """
  def record(attrs) when is_map(attrs) do
    :telemetry.execute(
      [:mcp, :llm, :call],
      %{
        latency_ms: attrs[:latency_ms] || 0,
        total_tokens: attrs[:total_tokens] || 0,
        cost_usd: attrs[:cost_usd] || 0.0
      },
      %{
        provider: attrs[:provider],
        model: attrs[:model],
        context: attrs[:context],
        task: attrs[:task],
        status: attrs[:status] || "ok"
      }
    )

    %Call{
      at: System.system_time(:second),
      provider: to_string(attrs[:provider] || "unknown"),
      model: attrs[:model],
      context: attrs[:context] && to_string(attrs[:context]),
      task: attrs[:task] && to_string(attrs[:task]),
      connection_id: attrs[:connection_id],
      prompt_tokens: attrs[:prompt_tokens],
      completion_tokens: attrs[:completion_tokens],
      total_tokens: attrs[:total_tokens],
      cost_usd: as_float(attrs[:cost_usd]),
      latency_ms: attrs[:latency_ms],
      status: attrs[:status] || "ok",
      error: attrs[:error] && to_string_safe(attrs[:error]),
      prompt_sha: nil
    }
    |> Repo.insert!()

    :ok
  rescue
    e ->
      Logger.warning("LLM ledger record failed: #{Exception.message(e)}")
      :ok
  end

  defp ledger(provider, model, context, task, opts, messages, result, latency) do
    {status, usage, error} =
      case result do
        {:ok, %{usage: u}} -> {"ok", u, nil}
        {:error, reason} -> {"error", %{}, to_string_safe(reason)}
      end

    :telemetry.execute(
      [:mcp, :llm, :call],
      %{
        latency_ms: latency,
        total_tokens: usage[:total_tokens] || 0,
        cost_usd: usage[:cost_usd] || 0.0
      },
      %{provider: provider, model: model, context: context, task: task, status: status}
    )

    %Call{
      at: System.system_time(:second),
      provider: to_string(provider),
      model: model,
      context: context && to_string(context),
      task: task && to_string(task),
      connection_id: opts[:connection_id],
      prompt_tokens: usage[:prompt_tokens],
      completion_tokens: usage[:completion_tokens],
      total_tokens: usage[:total_tokens],
      cost_usd: as_float(usage[:cost_usd]),
      latency_ms: latency,
      status: status,
      error: error,
      prompt_sha: prompt_sha(messages)
    }
    |> Repo.insert!()
  rescue
    e -> Logger.warning("LLM ledger write failed: #{Exception.message(e)}")
  end

  defp prompt_sha(messages) do
    :crypto.hash(:sha256, Jason.encode!(messages)) |> Base.encode16(case: :lower)
  end

  defp as_float(n) when is_integer(n), do: n * 1.0
  defp as_float(n) when is_float(n), do: n
  defp as_float(_), do: nil

  defp to_string_safe(r) when is_binary(r), do: String.slice(r, 0, 500)
  defp to_string_safe(r), do: r |> inspect() |> String.slice(0, 500)
end
