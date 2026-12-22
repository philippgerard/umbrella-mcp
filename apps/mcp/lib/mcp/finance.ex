defmodule Mcp.Finance do
  @moduledoc """
  Finance entry: a read-only view across the peer account sources (Parqet, Alpaca,
  Scalable Capital, Bank) behind the `Mcp.Finance.AccountSource` behaviour. Powers
  the `finance_*` aggregate tools.

  HONEST BY DESIGN: every figure is shown per-source and per-currency. The umbrella
  computes NO cross-source or cross-currency grand total — sources can overlap
  (Parqet already aggregates broker-synced accounts, possibly including the
  Alpaca/bank assets) and no FX rate is fabricated. Each source's own currency-keyed
  value is the trustworthy number; combining them is a judgement the owner makes
  knowing their account topology.

  The source list is injectable (`:finance_sources`) so the aggregator can be tested
  without touching the live Parqet/Alpaca network paths. `finance:read` deliberately
  covers every configured source; source adapters may declare an explicit
  `read_scope/0` when it differs from the legacy `<source_id>:read` convention.
  """

  @default_sources [
    Mcp.Finance.Source.Parqet,
    Mcp.Finance.Source.Alpaca,
    Mcp.Finance.Source.Scalable,
    Mcp.Finance.Source.Bank
  ]

  @no_total_note "No cross-source or cross-currency total is computed: sources may " <>
                   "overlap (Parqet already aggregates broker-synced accounts) and no FX " <>
                   "rate is fabricated. Trust each source's own currency-keyed value."

  defp sources, do: Application.get_env(:mcp, :finance_sources, @default_sources)

  @doc """
  The configured source ids ("parqet"/"alpaca"/"scalable"/"bank" by default),
  in source order. Each adapter's `source_id/0` must be a constant.
  """
  def source_ids, do: Enum.map(sources(), & &1.source_id())

  @doc """
  The per-source read scopes whose data is included by `finance:read`, in configured
  source order. An optional `read_scope/0` lets a source decouple its authorization
  namespace from its display/source id while preserving legacy adapters.
  """
  def source_read_scopes do
    Enum.map(sources(), &effective_read_scope/1)
  end

  @doc """
  Authorization namespaces owned by built-in or currently configured account
  sources. Built-ins remain present when `:finance_sources` replaces the
  aggregate adapter list so a still-supported direct scope cannot be
  declassified by runtime source configuration. Both the source id and an
  overridden read-scope namespace are included for future adapters.
  """
  def authorization_scope_namespaces do
    (@default_sources ++ sources())
    |> Enum.uniq()
    |> Enum.flat_map(fn source ->
      [source.source_id(), scope_namespace(effective_read_scope(source))]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp effective_read_scope(source) do
    if Code.ensure_loaded?(source) and function_exported?(source, :read_scope, 0) do
      source.read_scope()
    else
      source.source_id() <> ":read"
    end
  end

  defp scope_namespace(scope) do
    case String.split(scope, ":", parts: 2) do
      [namespace, action] when namespace != "" and action != "" -> namespace
      _ -> nil
    end
  end

  # Isolate each source: an adapter that RAISES (e.g. a transient SQLite
  # "database is locked" from Repo.query!/Repo.all, or an unexpected upstream
  # shape) must not abort the whole aggregate and discard the healthy sources.
  # Any raise/exit becomes that source's `{:error, _}`, matching the documented
  # three-way status.
  defp call(fun) do
    fun.()
  rescue
    _ -> {:error, "source failed unexpectedly"}
  catch
    :exit, _ -> {:error, "source failed unexpectedly"}
  end

  @doc """
  Per-source net worth, each keyed by its own currency. `opts[:currency]` is a hint
  passed to sources that FX-convert (Parqet); others report their native currency.
  """
  def net_worth(opts \\ []) do
    rows =
      Enum.map(sources(), fn s ->
        base = %{source: s.source_id(), label: s.label()}

        case availability(s) do
          {:ok, available?} ->
            base = Map.put(base, :available, available?)

            case call(fn -> s.net_worth(opts) end) do
              {:ok, m} ->
                Map.merge(base, %{
                  status: "ok",
                  currencies: m.currencies,
                  detail: Map.get(m, :detail),
                  note: Map.get(m, :note)
                })

              {:unavailable, why} ->
                Map.merge(base, %{status: "unavailable", reason: why})

              {:error, msg} ->
                Map.merge(base, %{status: "error", error: msg})
            end

          {:error, msg} ->
            Map.merge(base, %{available: false, status: "error", error: msg})
        end
      end)

    %{sources: rows, note: @no_total_note}
  end

  @doc "Per-source cash / account balances (sources that expose `balances/0`)."
  def balances, do: collect(:balances)

  @doc "Per-source position-level holdings (sources that expose `holdings/0`)."
  def holdings, do: collect(:holdings)

  defp availability(source) do
    case call(fn -> source.available?() end) do
      available? when is_boolean(available?) -> {:ok, available?}
      {:error, message} -> {:error, "availability check failed: #{message}"}
      _other -> {:error, "availability check returned an invalid value"}
    end
  end

  defp collect(fun) do
    rows =
      sources()
      |> Enum.filter(&function_exported?(&1, fun, 0))
      |> Enum.map(fn s ->
        base = %{source: s.source_id(), label: s.label()}

        case call(fn -> apply(s, fun, []) end) do
          {:ok, items} -> Map.merge(base, %{status: "ok", items: items})
          {:unavailable, why} -> Map.merge(base, %{status: "unavailable", reason: why})
          {:error, msg} -> Map.merge(base, %{status: "error", error: msg})
        end
      end)

    %{sources: rows, note: @no_total_note}
  end
end
