defmodule Mcp.Llm.Models do
  @moduledoc """
  Live OpenRouter model catalog for the Console model picker, cached 24h.

  Fetched authenticated with the account's `OPENROUTER_API_KEY` from
  `/api/v1/models`, so the list reflects the account; OpenRouter still enforces the
  account's data/ZDR policy at request time (the catalog endpoint has no per-model
  policy field to pre-filter on). Falls back to the config allow-list
  (`config :mcp, Mcp.Llm, models:`) when unfetched or on error, so the picker
  always has options.

  Reads go straight to an ETS table (no GenServer round-trip on the hot resolve
  path); the GenServer owns the table and refreshes it on boot + every 24h.
  """
  use GenServer

  @endpoint "https://openrouter.ai/api/v1/models"
  @table :mcp_llm_models
  @ttl_seconds 24 * 3600
  @refresh_ms 24 * 60 * 60 * 1000

  # ── public API ──────────────────────────────────────────────────────────────

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Sorted model ids — the live catalog when available, else the config allow-list."
  def list do
    case lookup(:models) do
      l when is_list(l) and l != [] ->
        if stale?(), do: refresh()
        l

      _ ->
        fallback()
    end
  end

  @doc "Force an async refresh of the catalog."
  def refresh do
    try do
      GenServer.cast(__MODULE__, :refresh)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  @doc "Unix seconds of the last successful fetch, or nil."
  def fetched_at, do: lookup(:fetched_at)

  @doc "Count of live (non-fallback) catalog entries."
  def count do
    case lookup(:models) do
      l when is_list(l) -> length(l)
      _ -> 0
    end
  end

  defp fallback, do: Application.get_env(:mcp, Mcp.Llm, [])[:models] || []

  defp stale? do
    case lookup(:fetched_at) do
      t when is_integer(t) -> System.system_time(:second) - t > @ttl_seconds
      _ -> true
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, v}] -> v
      _ -> nil
    end
  rescue
    # table not created yet (GenServer not started, e.g. in some tests)
    _ -> nil
  end

  # ── parsing (pure / testable) ────────────────────────────────────────────────

  @doc "Extract sorted, de-duped model ids from a `/api/v1/models` JSON body."
  def parse_models(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"data" => data}} when is_list(data) ->
        data |> Enum.map(&id_of/1) |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()

      _ ->
        []
    end
  end

  def parse_models(_), do: []

  defp id_of(%{"id" => id}), do: id
  defp id_of(_), do: nil

  # ── GenServer ────────────────────────────────────────────────────────────────

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, [{:models, []}, {:fetched_at, nil}])
    send(self(), :refresh)
    :timer.send_interval(@refresh_ms, :refresh)
    {:ok, %{}}
  end

  @impl true
  def handle_cast(:refresh, state) do
    do_refresh()
    {:noreply, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    do_refresh()
    {:noreply, state}
  end

  defp do_refresh do
    started_ms = System.monotonic_time(:millisecond)
    occurred_at = System.system_time(:millisecond)

    case fetch() do
      {:ok, models} when is_list(models) and models != [] ->
        :ets.insert(@table, [{:models, models}, {:fetched_at, System.system_time(:second)}])

      {:error, :no_key} ->
        :ok

      {:error, error} ->
        record_failure(error, occurred_at, started_ms)
    end
  end

  defp record_failure(error, occurred_at, started_ms) do
    persist_failure(%{
      mcp: "llm",
      source_id: "openrouter-models",
      resource: "model_catalog",
      outcome: "failed",
      summary: "OpenRouter model catalog refresh failed",
      errors: [error],
      row_count: 0,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: occurred_at
    })
  rescue
    _ -> :ok
  end

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp invalid_catalog_error(status) do
    %{
      phase: "catalog_fetch",
      kind: "invalid_catalog",
      message: "OpenRouter returned an empty or invalid model catalog",
      http_status: status,
      retryable: true
    }
  end

  defp http_error(status) do
    %{
      phase: "catalog_fetch",
      kind: "http_error",
      message: "OpenRouter model catalog returned HTTP #{status}",
      http_status: status,
      retryable: status >= 500 or status == 429
    }
  end

  defp transport_error(reason) do
    timeout? =
      reason in [:timeout, :recv_timeout] or
        (is_exception(reason) and
           String.contains?(String.downcase(Exception.message(reason)), "timeout"))

    %{
      phase: "catalog_fetch",
      kind: if(timeout?, do: "timeout", else: "transport"),
      message:
        if(timeout?,
          do: "OpenRouter model catalog request timed out",
          else: "OpenRouter model catalog request failed"
        ),
      retryable: true
    }
  end

  defp unexpected_response_error do
    %{
      phase: "catalog_fetch",
      kind: "unexpected_response",
      message: "OpenRouter model catalog returned an unexpected response",
      retryable: true
    }
  end

  defp exception_error(exception) do
    %{
      phase: "catalog_fetch",
      kind: "exception",
      message: "OpenRouter model catalog refresh raised #{exception_kind(exception)}",
      retryable: true
    }
  end

  defp exception_kind(exception) do
    exception.__struct__
    |> Module.split()
    |> Enum.join(".")
  end

  defp fetch do
    case Application.get_env(:mcp, :openrouter_api_key) do
      key when is_binary(key) and key != "" ->
        headers = [{"authorization", "Bearer #{key}"}, {"x-title", "mcp-umbrella"}]

        case request(:get, @endpoint, headers) do
          {:ok, %Finch.Response{status: status, body: body}} when status in 200..299 ->
            case parse_models(body) do
              models when is_list(models) and models != [] -> {:ok, models}
              _ -> {:error, invalid_catalog_error(status)}
            end

          {:ok, %Finch.Response{status: status}} ->
            {:error, http_error(status)}

          {:error, reason} ->
            {:error, transport_error(reason)}

          _other ->
            {:error, unexpected_response_error()}
        end

      _ ->
        {:error, :no_key}
    end
  rescue
    exception -> {:error, exception_error(exception)}
  catch
    _kind, _reason -> {:error, unexpected_response_error()}
  end

  # Injectable HTTP — stubbed in tests via :llm_models_request; default keeps prod identical.
  defp request(method, url, headers) do
    fun = Application.get_env(:mcp, :llm_models_request, &__MODULE__.default_request/3)
    fun.(method, url, headers)
  end

  @doc false
  def default_request(method, url, headers) do
    Finch.request(Finch.build(method, url, headers), Mcp.Finch, receive_timeout: 15_000)
  end
end
