defmodule Mcp.Health.Replay.ProductionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mcp.Health.Replay.{Production, ProductionCLI, Runtime}
  alias Mix.Tasks.Mcp.Health.Replay.Production, as: ProductionTask

  test "orchestrates the fixed mounts and production runtime mode" do
    parent = self()
    as_of = ~U[2026-08-01 12:00:00Z]

    guard = fn source, work ->
      send(parent, {:guard, source, work})
      :ok
    end

    dependency_starter = fn ->
      send(parent, :dependencies)
      :ok
    end

    snapshot = fn source, work, callback ->
      send(parent, {:snapshot, source, work})
      callback.("/work/private/snapshot")
    end

    runtime = fn snapshot_dir, received_as_of, opts ->
      send(parent, {:runtime, snapshot_dir, received_as_of, opts})
      {:ok, %{"schema_version" => 1, "status" => "passed"}}
    end

    assert {:ok, %{"status" => "passed"}} =
             Production.run(as_of, "Europe/Berlin",
               environment: :prod,
               marker: "1",
               guard: guard,
               dependency_starter: dependency_starter,
               snapshot: snapshot,
               runtime: runtime
             )

    assert_received {:guard, "/source", "/work"}
    assert_received :dependencies
    assert_received {:snapshot, "/source", "/work"}

    assert_received {:runtime, "/work/private/snapshot", ^as_of,
                     [tz: "Europe/Berlin", mode: :production_job]}
  end

  test "default release dependency bootstrap is safe when dependencies are already loaded" do
    snapshot = fn _source, _work, callback -> callback.("/work/private/snapshot") end
    runtime = fn _snapshot, _as_of, _opts -> {:ok, %{"status" => "passed"}} end

    assert {:ok, %{"status" => "passed"}} =
             Production.run(~U[2026-08-01 12:00:00Z], "Europe/Berlin",
               environment: :prod,
               marker: "1",
               guard: fn _, _ -> :ok end,
               snapshot: snapshot,
               runtime: runtime
             )
  end

  test "refuses non-production or unmarked execution before invoking any seam" do
    denied = fn _, _ -> flunk("guard must not run") end

    assert {:error, %{"code" => "production_replay_job_required"}} =
             Production.run(~U[2026-08-01 12:00:00Z], "Europe/Berlin",
               environment: :test,
               marker: "1",
               guard: denied
             )

    assert {:error, %{"code" => "production_replay_job_required"}} =
             Production.run(~U[2026-08-01 12:00:00Z], "Europe/Berlin",
               environment: :prod,
               marker: nil,
               guard: denied
             )
  end

  test "guard, dependency, and seam exceptions collapse to static failure codes" do
    assert {:error, %{"code" => "source_mount_not_read_only"}} =
             run_with(guard: fn _, _ -> {:error, %{"code" => "source_mount_not_read_only"}} end)

    assert {:error, %{"code" => "dependency_start_failed"}} =
             run_with(dependency_starter: fn -> {:error, :private_reason} end)

    assert {:error, %{"code" => "production_replay_failed"}} =
             run_with(guard: fn _, _ -> raise "private-canary" end)

    assert {:error, %{"code" => "production_guard_failed"}} =
             run_with(guard: fn _, _ -> :unexpected end)

    assert {:error, %{"code" => "invalid_production_guard"}} = run_with(guard: :invalid)

    assert {:error, %{"code" => "dependency_start_failed"}} =
             run_with(dependency_starter: :invalid)

    assert {:error, %{"code" => "invalid_production_replay_job"}} =
             run_with(snapshot: :invalid)

    assert {:error, %{"code" => "invalid_production_replay_job"}} =
             run_with(runtime: :invalid)

    assert {:error, %{"code" => "production_replay_failed"}} =
             run_with(runtime: fn _, _, _ -> :unexpected end)

    assert {:error, %{"code" => "production_replay_exit"}} =
             run_with(guard: fn _, _ -> exit(:private_canary) end)

    assert {:error, %{"code" => "production_replay_failed"}} =
             run_with(guard: fn _, _ -> throw(:private_canary) end)

    assert {:error, %{"code" => "invalid_production_replay_arguments"}} =
             Production.run(:invalid, :invalid)
  end

  test "production Mix task parser requires explicit stable time inputs" do
    arguments = [
      "--as-of",
      "2026-08-01T12:00:00Z",
      "--timezone",
      "Europe/Berlin"
    ]

    assert {:ok, %{as_of: ~U[2026-08-01 12:00:00Z], timezone: "Europe/Berlin"}} =
             ProductionTask.parse(arguments, :prod)

    assert {:error, "production health replay must run with MIX_ENV=prod"} =
             ProductionTask.parse(arguments, :test)

    assert :help = ProductionTask.parse(["--help"], :test)
    assert {:error, "--as-of is required"} = ProductionTask.parse([], :prod)

    assert {:error, "--as-of or --timezone is invalid"} =
             ProductionTask.parse(List.replace_at(arguments, 1, "not-a-date"), :prod)

    assert {:error, "invalid production replay arguments"} =
             ProductionTask.parse(arguments ++ ["unexpected"], :prod)
  end

  test "runtime has no unguarded third execution mode" do
    assert {:error, %{"code" => "invalid_replay_mode"}} =
             Runtime.run("/unused", ~U[2026-08-01 12:00:00Z],
               tz: "Europe/Berlin",
               mode: :unexpected
             )
  end

  test "container CLI defaults to failure and emits only bounded JSON" do
    assert {:error, payload} = ProductionCLI.dispatch([])

    assert %{
             "schema_version" => 1,
             "status" => "failed",
             "code" => "invalid_production_replay_arguments"
           } = Jason.decode!(payload)

    assert {:ok, help} = ProductionCLI.dispatch(["--help"])
    assert help =~ "--as-of"

    runner = fn _as_of, _timezone ->
      {:error, %{"code" => "source_mount_not_read_only", "private" => "not returned"}}
    end

    assert {:error, failure} =
             ProductionCLI.dispatch(
               [
                 "--as-of",
                 "2026-08-01T12:00:00Z",
                 "--timezone",
                 "Europe/Berlin"
               ],
               runner
             )

    assert Jason.decode!(failure) == %{
             "schema_version" => 1,
             "status" => "failed",
             "code" => "source_mount_not_read_only"
           }

    refute failure =~ "private"

    oversized = fn _as_of, _timezone ->
      {:ok, %{"status" => "passed", "unexpected" => String.duplicate("x", 1_048_576)}}
    end

    assert {:error, oversized_failure} =
             ProductionCLI.dispatch(
               [
                 "--as-of",
                 "2026-08-01T12:00:00Z",
                 "--timezone",
                 "Europe/Berlin"
               ],
               oversized
             )

    assert Jason.decode!(oversized_failure)["code"] == "production_replay_report_too_large"

    valid_arguments = [
      "--as-of",
      "2026-08-01T12:00:00Z",
      "--timezone",
      "Europe/Berlin"
    ]

    assert {:ok, success} =
             ProductionCLI.dispatch(valid_arguments, fn _, _ ->
               {:ok, %{"schema_version" => 1, "status" => "passed"}}
             end)

    assert %{"status" => "passed"} = Jason.decode!(success)

    assert {:error, report_failure} =
             ProductionCLI.dispatch(valid_arguments, fn _, _ ->
               {:error,
                %{
                  "code" => "replay_checks_failed",
                  "report" => %{"schema_version" => 1, "status" => "failed"}
                }}
             end)

    assert %{"status" => "failed", "code" => "replay_checks_failed"} =
             Jason.decode!(report_failure)

    assert {:error, invalid_result} =
             ProductionCLI.dispatch(valid_arguments, fn _, _ -> :unexpected end)

    assert Jason.decode!(invalid_result)["code"] == "production_replay_failed"

    assert {:error, raised} =
             ProductionCLI.dispatch(valid_arguments, fn _, _ -> raise "private-canary" end)

    assert Jason.decode!(raised)["code"] == "production_replay_failed"

    assert {:error, thrown} =
             ProductionCLI.dispatch(valid_arguments, fn _, _ -> throw(:private_canary) end)

    assert Jason.decode!(thrown)["code"] == "production_replay_failed"

    oversized_report = fn _as_of, _timezone ->
      {:error,
       %{
         "code" => "replay_checks_failed",
         "report" => %{"unexpected" => String.duplicate("x", 1_048_576)}
       }}
    end

    assert {:error, oversized_report_failure} =
             ProductionCLI.dispatch(valid_arguments, oversized_report)

    assert Jason.decode!(oversized_report_failure)["code"] ==
             "production_replay_report_too_large"

    assert {:error, invalid_dispatch} = ProductionCLI.dispatch(:invalid, :invalid)
    assert Jason.decode!(invalid_dispatch)["code"] == "invalid_production_replay_arguments"
  end

  test "container CLI main preserves stdout, stderr, and exit-code boundaries" do
    help =
      capture_io(fn ->
        assert ProductionCLI.main(["--help"]) == 0
      end)

    assert help =~ "--as-of"

    invalid =
      capture_io(:stderr, fn ->
        assert ProductionCLI.main([]) == 1
      end)

    assert %{"code" => "invalid_production_replay_arguments"} = Jason.decode!(invalid)

    invalid_type =
      capture_io(:stderr, fn ->
        assert ProductionCLI.main(:invalid) == 1
      end)

    assert %{"code" => "invalid_production_replay_arguments"} = Jason.decode!(invalid_type)
  end

  test "production Mix task help and invalid input stay operator-safe" do
    help = capture_io(fn -> assert ProductionTask.run(["--help"]) == :ok end)
    assert help =~ "--as-of"

    capture_io(:stderr, fn ->
      assert_raise Mix.Error, ~r/must run with MIX_ENV=prod/, fn ->
        ProductionTask.run([])
      end
    end)

    assert {:error, "invalid production replay arguments"} = ProductionTask.parse(:invalid, :prod)
    assert {:error, _reason} = ProductionTask.parse([])
  end

  defp run_with(overrides) do
    defaults = [
      environment: :prod,
      marker: "1",
      guard: fn _, _ -> :ok end,
      dependency_starter: fn -> :ok end,
      snapshot: fn _, _, callback -> callback.("/work/snapshot") end,
      runtime: fn _, _, _ -> {:ok, %{"status" => "passed"}} end
    ]

    Production.run(
      ~U[2026-08-01 12:00:00Z],
      "Europe/Berlin",
      Keyword.merge(defaults, overrides)
    )
  end
end
