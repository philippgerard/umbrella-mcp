defmodule Mcp.SecretsBootTest do
  use ExUnit.Case, async: false

  alias Mcp.Secrets
  alias Mcp.Secrets.Boot
  alias Mcp.Repos.Secrets, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous_key = Application.fetch_env(:mcp, :kagi_api_key)

    on_exit(fn ->
      restore_env(:kagi_api_key, previous_key)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "application starts the override barrier after migrations and before consumers" do
    children = Mcp.Application.children()
    migrator_index = child_index!(children, Ecto.Migrator)
    send_claim_boot_index = child_index!(children, Mcp.Email.SendClaimBoot)
    todo_sync_boot_index = child_index!(children, Mcp.Todos.SyncRunBoot)
    boot_index = child_index!(children, Boot)

    for repo <- Application.fetch_env!(:mcp, :ecto_repos) do
      assert child_index!(children, repo) < migrator_index
    end

    assert child_index!(children, Mcp.Vault) < migrator_index
    assert send_claim_boot_index == migrator_index + 1
    assert todo_sync_boot_index == send_claim_boot_index + 1
    assert boot_index == todo_sync_boot_index + 1

    for consumer <- [Finch, Mcp.Llm.Models, Oban, Mcp.Server] do
      assert send_claim_boot_index < child_index!(children, consumer)
      assert todo_sync_boot_index < child_index!(children, consumer)
      assert boot_index < child_index!(children, consumer)
    end
  end

  test "a later supervised consumer sees the encrypted override before startup work" do
    assert :ok = Secrets.put("kagi", "api_key", "stored-override", "test")
    Application.put_env(:mcp, :kagi_api_key, "runtime-fallback")

    parent = self()

    _supervisor =
      start_supervised!(
        supervisor_child([
          {Boot, name: nil},
          consumer_child(parent)
        ])
      )

    assert_receive {:consumer_started, "stored-override"}
  end

  test "an override load failure aborts startup before later consumers" do
    parent = self()

    Repo.query!(
      "INSERT INTO secrets (context, key, value, updated_at) VALUES (?, ?, ?, ?)",
      ["kagi", "api_key", <<0, 1, 2>>, 1]
    )

    result =
      start_supervised(
        supervisor_child([
          {Boot, name: nil},
          consumer_child(parent)
        ])
      )

    assert {:error, reason} = result
    assert inspect(reason) =~ "secrets_override_load_failed"
    refute_receive {:consumer_started, _value}
  end

  defp consumer_child(parent) do
    %{
      id: :settings_consumer,
      restart: :temporary,
      start:
        {Task, :start_link,
         [
           fn ->
             send(parent, {:consumer_started, Application.get_env(:mcp, :kagi_api_key)})

             receive do
               :stop -> :ok
             end
           end
         ]}
    }
  end

  defp supervisor_child(children) do
    %{
      id: :settings_boot_test_supervisor,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    }
  end

  defp child_index!(children, module) do
    Enum.find_index(children, fn
      ^module -> true
      {^module, _opts} -> true
      _child -> false
    end) || flunk("missing child #{inspect(module)}")
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:mcp, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:mcp, key)
end
