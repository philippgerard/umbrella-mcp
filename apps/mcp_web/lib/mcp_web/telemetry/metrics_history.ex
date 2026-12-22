defmodule McpWeb.Telemetry.MetricsHistory do
  @moduledoc false

  use GenServer

  @handler_id {__MODULE__, :sqlite_busy}
  @repo_query_event [:mcp, :repo, :query]

  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def history(metric, server \\ __MODULE__) do
    GenServer.call(server, {:history, metric.name})
  end

  @doc false
  def handle_event(_event_name, _measurements, metadata, {server, busy?}) do
    case metadata do
      %{repo: repo} ->
        if busy?.(metadata), do: GenServer.cast(server, {:increment, repo})

      _metadata ->
        :ok
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    busy? = Keyword.fetch!(opts, :busy?)
    metric = Keyword.fetch!(opts, :metric)
    repos = Keyword.fetch!(opts, :repos)
    handler_id = Keyword.get(opts, :handler_id, @handler_id)

    # An untrappable exit skips terminate/2. Replace any stale singleton handler
    # so the supervised collector can still restart.
    :telemetry.detach(handler_id)

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        &__MODULE__.handle_event/4,
        {self(), busy?}
      )

    {:ok,
     %{
       counts: Map.new(repos, fn {repo, _label} -> {repo, 0} end),
       handler_id: handler_id,
       metric_event: metric.event_name,
       metric_name: metric.name,
       repos: repos
     }}
  end

  @impl true
  def handle_call({:history, metric_name}, _from, %{metric_name: metric_name} = state) do
    time = System.system_time(:microsecond)

    snapshots =
      state.repos
      |> Enum.sort_by(fn {_repo, label} -> label end)
      |> Enum.flat_map(fn {repo, label} ->
        case Map.fetch!(state.counts, repo) do
          0 -> []
          count -> [%{label: label, measurement: count, time: time}]
        end
      end)

    {:reply, snapshots, state}
  end

  def handle_call({:history, _metric_name}, _from, state) do
    {:reply, [], state}
  end

  @impl true
  def handle_cast({:increment, repo}, %{counts: counts} = state) do
    case Map.fetch(counts, repo) do
      {:ok, count} ->
        count = count + 1
        label = Map.fetch!(state.repos, repo)

        :telemetry.execute(
          state.metric_event,
          %{count: count},
          %{repo: label}
        )

        {:noreply, %{state | counts: Map.put(counts, repo, count)}}

      :error ->
        {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, %{handler_id: handler_id}) do
    :telemetry.detach(handler_id)
    :ok
  end
end
