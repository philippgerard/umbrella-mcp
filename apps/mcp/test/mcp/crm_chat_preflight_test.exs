defmodule Mcp.CrmChatPreflightTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Mcp.Crm.ChatActivity
  alias Mcp.Repos.Crm, as: Repo

  @installation "bridge-installation-alpha"
  @account "account-signal-primary"

  setup do
    owner = Sandbox.start_owner!(Repo, shared: true)
    previous_vault = Application.get_env(:mcp, Mcp.Vault)

    on_exit(fn ->
      stop_owner(owner)
      restore_env(Mcp.Vault, previous_vault)
    end)

    {:ok, owner: owner}
  end

  test "returns the exact contract for a new lane without persisting or echoing identifiers" do
    assert {:ok, response} = ChatActivity.preflight(@installation, preflight_payload())

    assert response == %{
             "schema_version" => 1,
             "source" => "beeper",
             "timezone" => "Europe/Berlin",
             "expected_sequence" => 1,
             "limits" => %{
               "max_batch_bytes" => 512_000,
               "max_identities" => 200,
               "max_activity_days" => 500,
               "max_daily_count" => 100_000,
               "max_coverage_days" => 7_305
             }
           }

    encoded = Jason.encode!(response)
    refute encoded =~ @installation
    refute encoded =~ @account
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
  end

  test "reports the next sequence only for the matching installation and account lane" do
    assert {:ok, %{"sequence" => 1}} = ChatActivity.ingest(@installation, batch_payload())

    assert {:ok, %{"expected_sequence" => 2}} =
             ChatActivity.preflight(@installation, preflight_payload())

    assert {:ok, %{"expected_sequence" => 1}} =
             ChatActivity.preflight("bridge-installation-beta", preflight_payload())

    assert {:ok, %{"expected_sequence" => 1}} =
             ChatActivity.preflight(
               @installation,
               preflight_payload(%{"account_id" => "account-telegram-secondary"})
             )

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[1]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[1]]
  end

  test "rejects missing, unknown, unsupported, and invalid request fields without persistence" do
    cases = [
      {Map.delete(preflight_payload(), "account_id"), "missing_field"},
      {Map.put(preflight_payload(), "text", "CONTENT-CANARY"), "unknown_field"},
      {Map.put(preflight_payload(), "schema_version", 2), "unsupported_schema"},
      {Map.put(preflight_payload(), "source", "other"), "invalid_source"},
      {Map.put(preflight_payload(), "account_id", "contains space"), "invalid_identifier"}
    ]

    for {payload, expected_error} <- cases do
      assert {:error, ^expected_error} = ChatActivity.preflight(@installation, payload)
    end

    assert {:error, "invalid_identifier"} =
             ChatActivity.preflight("contains space", preflight_payload())

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]
    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_ingest_batches").rows == [[0]]
  end

  test "fails closed when the identity HMAC key is unavailable" do
    Application.put_env(:mcp, Mcp.Vault, key: "not-32-bytes")

    assert {:error, "identity_key_unavailable"} =
             ChatActivity.preflight(@installation, preflight_payload())

    assert Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances").rows == [[0]]
  end

  test "fails closed when CRM storage is unavailable", %{owner: owner} do
    Sandbox.stop_owner(owner)

    assert {:error, "storage_error"} =
             ChatActivity.preflight(@installation, preflight_payload())
  end

  defp preflight_payload(overrides \\ %{}) do
    Map.merge(
      %{
        "schema_version" => 1,
        "source" => "beeper",
        "account_id" => @account
      },
      overrides
    )
  end

  defp batch_payload do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "account_id" => @account,
      "batch_id" => "batch-1",
      "sequence" => 1,
      "timezone" => "Europe/Berlin",
      "coverage" => %{
        "from_utc" => "2026-08-08T08:00:00Z",
        "to_utc" => "2026-08-08T09:00:00Z",
        "complete" => false
      },
      "identities" => [],
      "activity_days" => []
    }
  end

  defp stop_owner(owner) do
    Sandbox.stop_owner(owner)
  catch
    :exit, _reason -> :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
