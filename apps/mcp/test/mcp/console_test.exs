defmodule Mcp.ConsoleTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Repos.Audit, as: AuditRepo
  alias Mcp.Auth.{Client, Token}

  setup do
    # overview/0 reads the Auth repo (clients/tokens) and the Audit repo (the
    # request-log activity pulse), so both need a checked-out sandbox owner.
    auth = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    audit = Ecto.Adapters.SQL.Sandbox.start_owner!(AuditRepo, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(auth)
      Ecto.Adapters.SQL.Sandbox.stop_owner(audit)
    end)

    :ok
  end

  test "overview exposes operational metrics without duplicating the tool catalog" do
    o = Mcp.Console.overview()
    assert o.tool_count == Mcp.Registry.count()
    assert o.context_count > 0
    assert o.runtime.uptime_seconds >= 0
    assert o.runtime.memory_bytes > 0
    assert o.requests.window_seconds == 86_400
    assert o.llm.month =~ ~r/^\d{4}-\d{2}$/
    assert o.storage.databases == length(Application.fetch_env!(:mcp, :ecto_repos))
    assert o.storage.sqlite_bytes == o.storage.database_bytes + o.storage.wal_file_bytes
    assert o.storage.nonempty_wal_files >= 0
    assert o.storage.nonempty_wal_files <= o.storage.databases

    assert Enum.map(o.storage.categories, & &1.id) == [
             "sqlite-databases",
             "sqlite-wal",
             "documents",
             "food-photos"
           ]

    assert Enum.all?(
             o.storage.largest_databases,
             &(&1.bytes == &1.database_bytes + &1.wal_file_bytes)
           )

    assert Enum.all?(o.storage.largest_databases, &(!String.contains?(&1.name, "/")))

    largest_database_names = Enum.map(o.storage.largest_databases, & &1.name)
    assert Enum.all?(largest_database_names, &(!String.contains?(&1, "_test")))
    refute Map.has_key?(o, :scopes_supported)
    refute Map.has_key?(o, :contexts)
  end

  @tag :tmp_dir
  test "storage summary separates database bytes from WAL file bytes", %{tmp_dir: tmp_dir} do
    database_path = Path.join(tmp_dir, "storage_probe.db")
    database_bytes = 37
    wal_file_bytes = 19

    File.write!(database_path, :binary.copy(<<0>>, database_bytes))
    File.write!(database_path <> "-wal", :binary.copy(<<0>>, wal_file_bytes))

    original_repos = Application.fetch_env!(:mcp, :ecto_repos)
    original_repo_config = Application.fetch_env(:mcp, Mcp.SQLiteContentionRepo)

    Application.put_env(:mcp, :ecto_repos, [Mcp.SQLiteContentionRepo])

    Application.put_env(:mcp, Mcp.SQLiteContentionRepo,
      database: database_path,
      pool_size: 1
    )

    on_exit(fn ->
      Application.put_env(:mcp, :ecto_repos, original_repos)

      case original_repo_config do
        {:ok, config} -> Application.put_env(:mcp, Mcp.SQLiteContentionRepo, config)
        :error -> Application.delete_env(:mcp, Mcp.SQLiteContentionRepo)
      end
    end)

    summary = Mcp.Console.storage_summary()

    assert summary.database_bytes == database_bytes
    assert summary.wal_file_bytes == wal_file_bytes
    assert summary.sqlite_bytes == database_bytes + wal_file_bytes
    assert summary.nonempty_wal_files == 1

    assert %{
             bytes: ^database_bytes,
             count: 1
           } = Enum.find(summary.categories, &(&1.id == "sqlite-databases"))

    assert %{
             bytes: ^wal_file_bytes,
             count: 1,
             label: "WAL file bytes"
           } = Enum.find(summary.categories, &(&1.id == "sqlite-wal"))

    assert [
             %{
               name: "sq_lite_contention_repo",
               database_bytes: ^database_bytes,
               wal_file_bytes: ^wal_file_bytes,
               bytes: 56
             }
           ] = summary.largest_databases

    File.write!(database_path <> "-wal", "")
    empty_wal_summary = Mcp.Console.storage_summary()
    assert empty_wal_summary.wal_file_bytes == 0
    assert empty_wal_summary.nonempty_wal_files == 0

    refute inspect(summary) =~ tmp_dir
  end

  test "tool_specs are namespaced by context with their scopes + description" do
    specs = Mcp.Console.tool_specs()
    whoami = Enum.find(specs, &(&1.name == "mcp.whoami"))
    assert whoami.context == "mcp"
    assert whoami.scopes == ["mcp:read"]
    # description is the tool's MCP description (its component moduledoc)
    assert is_binary(whoami.description) and whoami.description =~ "subject"
  end

  test "connections aggregate a client's tokens + active granted scopes" do
    now = System.system_time(:second)

    {:ok, _c} =
      Repo.insert(%Client{
        client_id: "cid1",
        client_name: "Claude.ai",
        redirect_uris: "https://x/cb"
      })

    # an active token + a revoked one for the same client
    {:ok, _} =
      Repo.insert(%Token{
        access_token_hash: "a" <> String.duplicate("0", 40),
        client_id: "cid1",
        scope: "parqet:read cron:read",
        access_expires_at: now + 3600,
        refresh_expires_at: now + 86_400,
        family_id: "fam1",
        revoked: false
      })

    {:ok, _} =
      Repo.insert(%Token{
        access_token_hash: "b" <> String.duplicate("0", 40),
        client_id: "cid1",
        scope: "parqet:read",
        access_expires_at: now + 3600,
        family_id: "fam0",
        revoked: true
      })

    [conn] = Mcp.Console.connections()
    assert conn.client_name == "Claude.ai"
    assert conn.active_tokens == 1
    assert conn.total_tokens == 2
    assert conn.revoked_tokens == 1
    assert conn.status == :active
    assert conn.scopes == ["cron:read", "parqet:read"]
    assert length(conn.tokens) == 2
  end

  test "the approval executor performs a staged bulk removal and audits both kinds" do
    apid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(apid) end)

    now = System.system_time(:second)

    for id <- ~w(bulk-a bulk-b bulk-keep) do
      Repo.insert!(%Client{
        client_id: id,
        client_name: id,
        redirect_uris: "x",
        client_id_issued_at: now
      })
    end

    Repo.insert!(%Token{
      client_id: "bulk-a",
      access_token_hash: "t" <> String.duplicate("0", 40),
      scope: "time:read",
      family_id: "fam-bulk",
      access_expires_at: now + 3600,
      revoked: false
    })

    {:ok, %{id: t1}} = Mcp.Auth.ServiceTokens.create("lethe", ["food:read"])
    {:ok, %{id: t2}} = Mcp.Auth.ServiceTokens.create("n8n", ["food:read"])

    assert {:ok, summary} =
             Mcp.Approvals.Executor.run("console.remove_clients", %{
               "oauth_client_ids" => ["bulk-a", "bulk-b"],
               "oauth_client_names" => ["bulk-a", "bulk-b"],
               # ids survive the staged-row JSON round-trip as integers, but the
               # executor also accepts strings
               "service_token_ids" => [t1, to_string(t2)],
               "service_token_names" => ["lethe", "n8n"],
               "created_by" => "console:owner"
             })

    assert summary == %{
             "clients_removed" => 2,
             "oauth_tokens_revoked" => 1,
             "service_tokens_deleted" => 2
           }

    assert Enum.map(Mcp.Console.connections(), & &1.client_id) == ["bulk-keep"]
    assert Mcp.Auth.ServiceTokens.list() == []

    # both removal kinds land in the console audit chain, attributed to the stager
    audits = Mcp.Repos.Approvals.all(Mcp.Approvals.ConsoleAuditEntry)
    actions = Enum.map(audits, & &1.action)
    assert "connection_remove_bulk" in actions
    assert "service_token_delete_bulk" in actions
    assert Enum.all?(audits, &(&1.actor == "console:owner"))
  end

  test "the removal executor with no oauth ids deletes only the staged service tokens" do
    apid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(apid) end)

    {:ok, %{id: t1}} = Mcp.Auth.ServiceTokens.create("only", ["food:read"])

    assert {:ok,
            %{
              "clients_removed" => 0,
              "oauth_tokens_revoked" => 0,
              "service_tokens_deleted" => 1
            }} =
             Mcp.Approvals.Executor.run("console.remove_clients", %{
               "oauth_client_ids" => [],
               "service_token_ids" => [t1],
               "created_by" => "console:owner"
             })

    assert Mcp.Auth.ServiceTokens.list() == []
    # no oauth removal happened, so only the token deletion is audited
    actions = Mcp.Repos.Approvals.all(Mcp.Approvals.ConsoleAuditEntry) |> Enum.map(& &1.action)
    assert actions == ["service_token_delete_bulk"]
  end

  test "an idle connection (access expired, refresh valid) still shows its granted scopes" do
    now = System.system_time(:second)

    {:ok, _c} =
      Repo.insert(%Client{client_id: "cid-idle", client_name: "Claude", redirect_uris: "x"})

    {:ok, _} =
      Repo.insert(%Token{
        access_token_hash: "i" <> String.duplicate("0", 40),
        client_id: "cid-idle",
        scope: "time:read logbook:read",
        access_expires_at: now - 60,
        refresh_expires_at: now + 86_400,
        family_id: "fam-idle",
        revoked: false
      })

    [conn] = Mcp.Console.connections()
    assert conn.active_tokens == 0
    assert conn.status == :idle
    # the grant persists even though no access token is currently live
    assert conn.scopes == ["logbook:read", "time:read"]
  end
end
