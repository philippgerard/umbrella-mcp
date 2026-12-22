defmodule Mcp.BeeperWriterApprovalTest do
  use ExUnit.Case, async: false

  alias Mcp.Approvals.Executor
  alias Mcp.Crm.ChatActivity
  alias Mcp.Repos.Crm, as: Repo

  @installation "approval-race-installation-alpha"
  @writer_grant String.duplicate("approval_writer_a", 2)
  @other_writer_grant String.duplicate("approval_writer_b", 2)

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "the Console executor releases only the revision-bound held lease" do
    now = System.system_time(:second)

    Repo.query!(
      """
      INSERT INTO crm_chat_writer_lease (
        singleton, owner_installation_hash, writer_epoch, grant_hash,
        lease_expires_at, released_at, revision, acquired_at, renewed_at
      ) VALUES (1, 'private-installation-hash', 4, 'private-grant-hash', ?, NULL, 9, ?, ?)
      """,
      [now + 900, now - 60, now]
    )

    effect = %{
      "expected_revision" => 9,
      "reviewed_writer_epoch" => 4,
      "created_by" => "console:owner"
    }

    assert {:ok, %{"status" => "released", "epoch" => 4, "revision" => 10} = status} =
             Executor.run("console.release_beeper_writer", effect)

    refute Map.has_key?(status, "owner_installation_hash")
    refute Map.has_key?(status, "grant_hash")

    assert {:error, "writer_lease_conflict"} =
             Executor.run("console.release_beeper_writer", effect)
  end

  test "the Console executor rejects malformed writer-release effects" do
    assert {:error, :missing_precondition} =
             Executor.run("console.release_beeper_writer", %{"expected_revision" => 1})
  end

  test "forced release racing a same-holder renewal releases the reviewed lease exactly once" do
    assert {:ok, %{"epoch" => 1}} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    effect = release_effect(1, 1)

    results =
      race([
        fn -> {:forced_release, Executor.run("console.release_beeper_writer", effect)} end,
        fn ->
          {:renew,
           ChatActivity.writer_lease(
             @installation,
             lease_request("renew", @writer_grant, 1)
           )}
        end
      ])

    assert Enum.any?(
             results,
             &match?(
               {:forced_release, {:ok, %{"status" => "released", "epoch" => 1, "revision" => 2}}},
               &1
             )
           )

    assert Enum.any?(results, fn
             {:renew, {:ok, %{"status" => "active", "epoch" => 1}}} -> true
             {:renew, {:error, "writer_superseded"}} -> true
             _other -> false
           end)

    assert {:ok, status} = ChatActivity.writer_lease_status()
    assert status["status"] == "released"
    assert status["epoch"] == 1
    assert status["revision"] == 2
  end

  test "forced release racing a released-row successor never releases that successor" do
    assert {:ok, %{"epoch" => 1}} =
             ChatActivity.writer_lease(
               @installation,
               lease_request("acquire", @writer_grant)
             )

    effect = release_effect(1, 1)

    results =
      race([
        fn -> {:forced_release, Executor.run("console.release_beeper_writer", effect)} end,
        fn ->
          assert {:ok, %{"status" => "released", "epoch" => 1}} =
                   ChatActivity.writer_lease(
                     @installation,
                     lease_request("release", @writer_grant, 1)
                   )

          {:successor,
           ChatActivity.writer_lease(
             "approval-race-installation-beta",
             lease_request("acquire", @other_writer_grant)
           )}
        end
      ])

    assert Enum.any?(
             results,
             &match?({:successor, {:ok, %{"status" => "active", "epoch" => 2}}}, &1)
           )

    assert Enum.any?(results, fn
             {:forced_release, {:ok, %{"status" => "released", "epoch" => 1, "revision" => 2}}} ->
               true

             {:forced_release, {:error, "writer_lease_conflict"}} ->
               true

             _other ->
               false
           end)

    assert {:ok, successor} = ChatActivity.writer_lease_status()
    assert successor["status"] == "held"
    assert successor["epoch"] == 2
    assert successor["revision"] == 3
  end

  defp lease_request(operation, grant_id, epoch \\ nil) do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "operation" => operation,
      "grant_id" => grant_id
    }
    |> then(fn request -> if epoch, do: Map.put(request, "epoch", epoch), else: request end)
  end

  defp release_effect(revision, epoch) do
    %{
      "expected_revision" => revision,
      "reviewed_writer_epoch" => epoch,
      "created_by" => "console:owner"
    }
  end

  defp race(functions) do
    parent = self()

    tasks =
      Enum.map(functions, fn function ->
        Task.async(fn ->
          send(parent, {:approval_race_ready, self()})

          receive do
            :approval_race_start -> function.()
          end
        end)
      end)

    Enum.each(tasks, fn _task ->
      assert_receive {:approval_race_ready, _pid}, 1_000
    end)

    Enum.each(tasks, &send(&1.pid, :approval_race_start))
    Enum.map(tasks, &Task.await(&1, :infinity))
  end
end
