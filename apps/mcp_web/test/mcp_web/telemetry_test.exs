defmodule McpWeb.TelemetryTest do
  use ExUnit.Case, async: false

  alias McpWeb.Telemetry.MetricsHistory

  @repo_query_event [:mcp, :repo, :query]
  @sqlite_busy_counter_event [:mcp, :repo, :query, :busy]

  test "database metrics subscribe to the shared event and label every repo" do
    all_metrics = McpWeb.Telemetry.metrics()
    metrics = Enum.filter(all_metrics, &(&1.event_name == @repo_query_event))

    assert length(metrics) == 5
    assert Enum.all?(metrics, &(&1.tags == [:repo]))

    total_time = Enum.find(metrics, &(&1.name == [:mcp, :repo, :query, :total_time]))
    assert is_function(total_time.measurement, 1)
    assert total_time.tag_values.(%{repo: Mcp.Repos.Auth}) == %{repo: "auth"}

    busy = Enum.find(all_metrics, &(&1.name == [:mcp, :repo, :query, :busy, :count]))
    assert busy.__struct__ == Telemetry.Metrics.LastValue
    assert busy.event_name == @sqlite_busy_counter_event
    assert busy.measurement == :count
    assert busy.tags == [:repo]
    assert busy.tag_values.(%{repo: "auth"}) == %{repo: "auth"}

    assert McpWeb.Telemetry.sqlite_busy?(%{
             result: {:error, %Exqlite.Error{message: "Database is busy"}}
           })

    assert McpWeb.Telemetry.sqlite_busy?(%{
             result: {:error, %Exqlite.Error{message: "database is locked"}}
           })

    assert McpWeb.Telemetry.sqlite_busy?(%{
             result: {:error, %Exqlite.Error{message: "  DATABASE BUSY  "}}
           })

    refute McpWeb.Telemetry.sqlite_busy?(%{
             result: {:error, %Exqlite.Error{message: "UNIQUE constraint failed"}}
           })

    refute McpWeb.Telemetry.sqlite_busy?(%{
             result: {:error, %Exqlite.Error{message: "database table is locked"}}
           })

    refute McpWeb.Telemetry.sqlite_busy?(%{result: {:ok, %{}}})
  end

  test "retains bounded absolute counts and returns current nonzero snapshots" do
    busy =
      McpWeb.Telemetry.metrics()
      |> Enum.find(&(&1.name == [:mcp, :repo, :query, :busy, :count]))

    repos = %{
      __MODULE__.RepoOne => "repo_one",
      __MODULE__.RepoTwo => "repo_two"
    }

    history =
      start_supervised!(
        {MetricsHistory,
         name: nil,
         busy?: &McpWeb.Telemetry.sqlite_busy?/1,
         metric: busy,
         repos: repos,
         handler_id: {__MODULE__, make_ref()}}
      )

    counter_handler_id = {__MODULE__, make_ref()}

    on_exit(fn -> :telemetry.detach(counter_handler_id) end)

    assert :ok =
             :telemetry.attach(
               counter_handler_id,
               @sqlite_busy_counter_event,
               &__MODULE__.forward_busy_count/4,
               self()
             )

    assert MetricsHistory.history(busy, history) == []

    emit_repo_query(__MODULE__.RepoOne, "Database busy")
    assert_receive {:busy_count, %{count: 1}, %{repo: "repo_one"}}

    emit_repo_query(__MODULE__.RepoOne, "UNIQUE constraint failed")
    refute_receive {:busy_count, _, _}

    emit_repo_query(__MODULE__.RepoOne, "database is locked")
    assert_receive {:busy_count, %{count: 2}, %{repo: "repo_one"}}

    emit_repo_query(__MODULE__.RepoTwo, "Database is busy")
    assert_receive {:busy_count, %{count: 1}, %{repo: "repo_two"}}

    emit_repo_query(__MODULE__.UnknownRepo, "Database is busy")
    refute_receive {:busy_count, _, _}

    snapshots = MetricsHistory.history(busy, history)

    assert Enum.map(snapshots, &{&1.label, &1.measurement}) == [
             {"repo_one", 2},
             {"repo_two", 1}
           ]

    assert snapshots |> Enum.map(& &1.time) |> Enum.uniq() |> length() == 1

    total_time =
      McpWeb.Telemetry.metrics()
      |> Enum.find(&(&1.name == [:mcp, :repo, :query, :total_time]))

    assert MetricsHistory.history(total_time, history) == []
  end

  test "starts the metrics history collector under the telemetry supervisor" do
    assert is_pid(Process.whereis(MetricsHistory))

    assert Enum.any?(
             Supervisor.which_children(McpWeb.Telemetry),
             fn {id, pid, _type, _modules} ->
               id == MetricsHistory and pid == Process.whereis(MetricsHistory)
             end
           )
  end

  test "detaches its handler during supervised shutdown so it can restart" do
    busy =
      McpWeb.Telemetry.metrics()
      |> Enum.find(&(&1.name == [:mcp, :repo, :query, :busy, :count]))

    handler_id = {__MODULE__, make_ref()}
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    repos = %{__MODULE__.RepoOne => "repo_one"}

    assert {:ok, history} =
             DynamicSupervisor.start_child(
               supervisor,
               {MetricsHistory,
                name: nil,
                busy?: &McpWeb.Telemetry.sqlite_busy?/1,
                metric: busy,
                repos: repos,
                handler_id: handler_id}
             )

    assert Enum.any?(:telemetry.list_handlers(@repo_query_event), &(&1.id == handler_id))
    assert :ok = DynamicSupervisor.terminate_child(supervisor, history)
    refute Enum.any?(:telemetry.list_handlers(@repo_query_event), &(&1.id == handler_id))

    assert {:ok, restarted} =
             DynamicSupervisor.start_child(
               supervisor,
               {MetricsHistory,
                name: nil,
                busy?: &McpWeb.Telemetry.sqlite_busy?/1,
                metric: busy,
                repos: repos,
                handler_id: handler_id}
             )

    assert is_pid(restarted)
  end

  test "replaces a stale handler after an untrappable collector exit" do
    busy =
      McpWeb.Telemetry.metrics()
      |> Enum.find(&(&1.name == [:mcp, :repo, :query, :busy, :count]))

    handler_id = {__MODULE__, make_ref()}

    options = [
      name: nil,
      busy?: &McpWeb.Telemetry.sqlite_busy?/1,
      metric: busy,
      repos: %{__MODULE__.RepoOne => "repo_one"},
      handler_id: handler_id
    ]

    assert {:ok, history} = MetricsHistory.start_link(options)
    Process.unlink(history)
    ref = Process.monitor(history)
    Process.exit(history, :kill)
    assert_receive {:DOWN, ^ref, :process, ^history, :killed}

    assert Enum.any?(:telemetry.list_handlers(@repo_query_event), &(&1.id == handler_id))

    assert {:ok, restarted} = MetricsHistory.start_link(options)
    Process.unlink(restarted)

    on_exit(fn ->
      GenServer.stop(restarted)
      :telemetry.detach(handler_id)
    end)

    assert Enum.count(:telemetry.list_handlers(@repo_query_event), &(&1.id == handler_id)) == 1
  end

  test "a repo query emits the event consumed by the dashboard metrics" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Auth, shared: true)
    handler_id = {__MODULE__, make_ref()}

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    assert :ok =
             :telemetry.attach(
               handler_id,
               @repo_query_event,
               &__MODULE__.forward_repo_query/4,
               self()
             )

    assert {:ok, _} = Ecto.Adapters.SQL.query(Mcp.Repos.Auth, "SELECT 1")

    assert_receive {:repo_query, %{repo: Mcp.Repos.Auth, result: {:ok, _}}}
  end

  @doc false
  def forward_repo_query(_event, _measurements, metadata, pid) do
    send(pid, {:repo_query, metadata})
  end

  @doc false
  def forward_busy_count(_event, measurements, metadata, pid) do
    send(pid, {:busy_count, measurements, metadata})
  end

  defp emit_repo_query(repo, message) do
    :telemetry.execute(
      @repo_query_event,
      %{total_time: 10},
      %{repo: repo, result: {:error, %Exqlite.Error{message: message}}}
    )
  end
end
