defmodule McpWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  @sqlite_busy_messages ["busy", "database busy", "database is busy", "database is locked"]
  @sqlite_busy_counter_event [:mcp, :repo, :query, :busy]

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    repos =
      :mcp
      |> Application.fetch_env!(:ecto_repos)
      |> Map.new(&{&1, repo_label(&1)})

    children = [
      {McpWeb.Telemetry.MetricsHistory,
       busy?: &sqlite_busy?/1, metric: sqlite_busy_metric(), repos: repos},
      # Telemetry poller will execute the given period measurements
      # every 10_000ms. Learn more here: https://telemetry-metrics.hexdocs.pm
      {:telemetry_poller, measurements: periodic_measurements(), period: 10_000}
      # Add reporters as children of your supervision tree.
      # {Telemetry.Metrics.ConsoleReporter, metrics: metrics()}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      repo_summary("mcp.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      repo_summary("mcp.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      repo_summary("mcp.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      repo_summary("mcp.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      repo_summary("mcp.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),
      sqlite_busy_metric(),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ]
  end

  defp periodic_measurements do
    [
      # A module, function and arguments to be invoked periodically.
      # This function must call :telemetry.execute/3 and a metric must be added above.
      # {McpWeb, :count_users, []}
    ]
  end

  defp repo_summary(name, options) do
    summary(
      name,
      Keyword.merge(
        [tags: [:repo], tag_values: &repo_tag_values/1],
        options
      )
    )
  end

  defp sqlite_busy_metric do
    last_value("mcp.repo.query.busy.count",
      event_name: @sqlite_busy_counter_event,
      measurement: :count,
      tags: [:repo],
      tag_values: &repo_tag_values/1,
      description:
        "The cumulative number of queries that ended with SQLITE_BUSY since collector startup"
    )
  end

  defp repo_tag_values(%{repo: repo} = metadata) when is_atom(repo) do
    Map.put(metadata, :repo, repo_label(repo))
  end

  defp repo_tag_values(metadata), do: metadata

  defp repo_label(repo) do
    repo
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  @doc false
  def sqlite_busy?(%{result: {:error, %Exqlite.Error{message: message}}})
      when is_binary(message) do
    message
    |> String.trim()
    |> String.downcase()
    |> then(&(&1 in @sqlite_busy_messages))
  end

  def sqlite_busy?(_metadata), do: false
end
