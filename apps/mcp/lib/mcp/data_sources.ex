defmodule Mcp.DataSources do
  @moduledoc """
  Registry of external data sources that MCP contexts expose to the owner, powering
  the Console Data Sources screen. Sources may be OAuth connections,
  credential-backed scheduled syncs, or separately authenticated push intakes.

  Each source is an `Mcp.Provider` adapter listed in `@providers`. The screen renders
  its capability-specific state and actions, so adding a future provider remains a
  registry change plus its adapter. Display groups are independent of each source's
  canonical MCP context; group order follows registry order.

  Timestamps in each source map are unix-SECONDS (the Console's `rel_time`/`abs_time`
  helpers consume seconds); adapters normalize from their underlying ms/ISO stores.
  """

  # Ordered: adapters sharing a `group().id` are listed consecutively so they
  # render as one section (see `groups/0`).
  @providers [
    Mcp.Health.Provider.Whoop,
    Mcp.Health.Provider.Withings,
    Mcp.Parqet.Provider,
    Mcp.Scalable.Provider,
    Mcp.Music.Provider,
    Mcp.Environment.LocationProvider,
    Mcp.Environment.Provider,
    Mcp.Email.Provider,
    Mcp.Crm.Provider,
    Mcp.Food.AnalysisProvider,
    Mcp.Food.ArchiveProvider,
    Mcp.Llm.ModelsProvider
  ]

  @doc false
  def providers, do: @providers

  @doc "Whether `{mcp, source_id}` names a registered external data source."
  def registered_source?(mcp, source_id) when is_binary(mcp) and is_binary(source_id) do
    Enum.any?(@providers, &(&1.mcp() == mcp and &1.id() == source_id))
  end

  def registered_source?(_mcp, _source_id), do: false

  @doc "Every data-source group, each with its providers' live status."
  def groups do
    @providers
    |> Enum.chunk_by(& &1.group().id)
    |> Enum.map(fn mods ->
      sources = Enum.map(mods, &source_with_failure_history/1)
      mods |> hd() |> apply(:group, []) |> Map.put(:sources, sources)
    end)
  end

  defp source_with_failure_history(provider) do
    source = provider.source()
    %{count: count, latest: latest} = Mcp.SyncFailures.summary(source.mcp, source.id)

    latest_at = if latest, do: latest.occurred_at

    Map.put(source, :failure_history, %{count: count, latest_at: latest_at})
  end

  @doc "Disconnect (forget the stored tokens for) a source. `:ok | :error`."
  def disconnect(mcp, id) when is_binary(mcp) and is_binary(id) do
    case Enum.find(@providers, fn mod -> mod.mcp() == mcp and mod.id() == id end) do
      nil -> :error
      mod -> if function_exported?(mod, :disconnect, 0), do: mod.disconnect(), else: :error
    end
  end

  def disconnect(_mcp, _id), do: :error
end
