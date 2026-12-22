defmodule Mcp.Music.SyncTestStore do
  @moduledoc false

  @key {__MODULE__, :state}

  def reset do
    Process.put(@key, %{
      backfill: nil,
      commits: [],
      reconciliations: [],
      syncs: %{},
      records: [],
      library: %{
        scrobble_count: 0,
        earliest_scrobbled_at: nil,
        latest_scrobbled_at: nil
      }
    })

    :ok
  end

  def snapshot, do: Process.get(@key) || raise("sync test store was not initialized")

  def put_library_stats(stats) do
    update(fn state -> %{state | library: stats} end)
  end

  def backfill_state, do: snapshot().backfill

  def begin_backfill(cutoff_s, attrs \\ []) do
    state = %{
      status: "running",
      username: option(attrs, :username),
      cutoff_s: cutoff_s,
      next_page: 1,
      rows_imported: 0
    }

    update(fn current ->
      %{current | backfill: state, syncs: Map.put(current.syncs, "backfill", state)}
    end)

    {:ok, state}
  end

  def commit_backfill_page(tracks, metadata) do
    update(fn state ->
      imported = Map.get(state.backfill || %{}, :rows_imported, 0) + length(tracks)

      checkpoint =
        (state.backfill || %{})
        |> Map.merge(metadata)
        |> Map.put(
          :status,
          if(option(metadata, :complete) == true, do: "complete", else: "running")
        )
        |> Map.put(:rows_imported, imported)

      %{
        state
        | backfill: checkpoint,
          syncs: Map.put(state.syncs, "backfill", checkpoint),
          commits: [{tracks, metadata} | state.commits]
      }
    end)

    {:ok, backfill_state()}
  end

  def complete_backfill(attrs) do
    update(fn state ->
      checkpoint =
        (state.backfill || %{})
        |> Map.merge(attrs)
        |> Map.put(:status, "complete")

      %{state | backfill: checkpoint, syncs: Map.put(state.syncs, "backfill", checkpoint)}
    end)

    {:ok, backfill_state()}
  end

  def reconcile_window(tracks, from_s, to_s) do
    update(fn state ->
      reconciliation = %{tracks: tracks, from_s: from_s, to_s: to_s}
      %{state | reconciliations: [reconciliation | state.reconciliations]}
    end)

    %{inserted: length(tracks), deleted: 0, total: length(tracks)}
  end

  def get_sync_state(kind), do: Map.get(snapshot().syncs, kind)

  def record_sync(kind, attrs) do
    update(fn state ->
      sync = Map.merge(Map.get(state.syncs, kind, %{}), attrs)

      state =
        %{
          state
          | syncs: Map.put(state.syncs, kind, sync),
            records: [{kind, attrs} | state.records]
        }

      if kind == "backfill", do: %{state | backfill: sync}, else: state
    end)

    {:ok, get_sync_state(kind)}
  end

  def library_stats, do: snapshot().library

  defp update(fun) do
    Process.put(@key, fun.(snapshot()))
    :ok
  end

  defp option(attrs, key) when is_list(attrs), do: Keyword.get(attrs, key)

  defp option(attrs, key) when is_map(attrs) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
  end
end
