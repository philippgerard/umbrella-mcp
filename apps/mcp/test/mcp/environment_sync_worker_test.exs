defmodule Mcp.EnvironmentSyncWorkerTest do
  use ExUnit.Case, async: false

  alias Mcp.Environment.{LocationSyncWorker, SyncWorker}

  setup do
    previous_weather = Application.get_env(:mcp, :environment_weather_sync)
    previous_location = Application.get_env(:mcp, :environment_location_sync)

    on_exit(fn ->
      restore_env(:environment_weather_sync, previous_weather)
      restore_env(:environment_location_sync, previous_location)
    end)

    :ok
  end

  test "scheduled Weather runs storage-only refresh options" do
    owner = self()

    Application.put_env(:mcp, :environment_weather_sync, fn opts ->
      send(owner, {:weather_sync, opts})
      {:ok, %{status: :ok}}
    end)

    assert :ok =
             SyncWorker.perform(%Oban.Job{
               args: %{
                 "force" => true,
                 "reconcile" => true,
                 "from" => "2000-01-07",
                 "to" => "2000-01-08"
               }
             })

    assert_receive {:weather_sync, opts}
    assert opts[:force] == true
    assert opts[:from] == ~D[2000-01-07]
    assert opts[:to] == ~D[2000-01-08]
    refute Keyword.has_key?(opts, :reconcile)

    weather_job = SyncWorker.new(%{})
    assert Ecto.Changeset.get_field(weather_job, :max_attempts) == 3
  end

  test "a retryable partial Weather result fails the job for Oban retry" do
    Application.put_env(:mcp, :environment_weather_sync, fn _opts ->
      {:ok,
       %{
         status: :partial,
         retryable?: true,
         errors: ["Open-Meteo weather request failed (HTTP 503)"]
       }}
    end)

    assert {:error, "Weather sync completed partially; retryable gaps remain"} =
             SyncWorker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 3})

    assert SyncWorker.backoff(%Oban.Job{attempt: 1}) == 30
    assert SyncWorker.backoff(%Oban.Job{attempt: 2}) == 120
  end

  test "a permanent partial Weather result is discarded without retry" do
    Application.put_env(:mcp, :environment_weather_sync, fn _opts ->
      {:ok,
       %{
         status: :partial,
         retryable?: false,
         errors: ["Open-Meteo weather request failed (HTTP 400)"]
       }}
    end)

    assert {:discard, "Weather sync completed partially with permanent errors"} =
             SyncWorker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 3})
  end

  test "calendar location reconciliation has its own worker" do
    owner = self()

    Application.put_env(:mcp, :environment_location_sync, fn opts ->
      send(owner, {:location_sync, opts})
      {:ok, %{status: :ok}}
    end)

    assert :ok = LocationSyncWorker.perform(%Oban.Job{args: %{}})
    assert_receive {:location_sync, opts}
    assert opts == [force: false]

    weather_job = SyncWorker.new(%{})
    location_job = LocationSyncWorker.new(%{})

    assert Ecto.Changeset.get_field(weather_job, :worker) !=
             Ecto.Changeset.get_field(location_job, :worker)

    assert Ecto.Changeset.get_field(location_job, :max_attempts) == 3
  end

  test "a retryable partial Location result fails the job for Oban retry" do
    Application.put_env(:mcp, :environment_location_sync, fn _opts ->
      {:ok,
       %{
         status: :partial,
         retryable?: true,
         errors: ["CalDAV calendar request failed: CalDAV REPORT failed: connection refused"]
       }}
    end)

    assert {:error, "Location forecast sync completed partially; retryable gaps remain"} =
             LocationSyncWorker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 3})

    assert LocationSyncWorker.backoff(%Oban.Job{attempt: 1}) == 30
    assert LocationSyncWorker.backoff(%Oban.Job{attempt: 2}) == 120
  end

  test "a permanent partial Location result is discarded without retry" do
    Application.put_env(:mcp, :environment_location_sync, fn _opts ->
      {:ok,
       %{
         status: :partial,
         retryable?: false,
         errors: ["no geocoding match for \"Sample City\""]
       }}
    end)

    assert {:discard, "Location forecast sync completed partially with permanent errors"} =
             LocationSyncWorker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 3})
  end

  test "Location hard failures retry only classified transient errors" do
    Application.put_env(:mcp, :environment_location_sync, fn _opts ->
      {:error,
       "CalDAV calendar request failed: CalDAV REPORT https://example.invalid failed: connection refused"}
    end)

    assert {:error, "Location forecast sync failed with a retryable error"} =
             LocationSyncWorker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 3})

    Application.put_env(:mcp, :environment_location_sync, fn _opts ->
      {:error,
       "CalDAV calendar request failed: CalDAV REPORT https://example.invalid -> HTTP 400: bad request"}
    end)

    assert {:discard, "Location forecast sync failed with a permanent error"} =
             LocationSyncWorker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 3})
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
