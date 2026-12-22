defmodule McpWeb.OAuth.ProviderControllerTest do
  use McpWeb.ConnCase, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Health.{OAuth, Providers}

  setup do
    orig_url = Application.get_env(:mcp, :public_url)
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :whoop_adapter_enabled, true)
    Application.put_env(:mcp, :withings_client_id, "vc")
    Application.put_env(:mcp, :withings_client_secret, "vs")
    Application.put_env(:mcp, :withings_adapter_enabled, true)
    Application.put_env(:mcp, :public_url, "https://mcp.example.test")

    on_exit(fn ->
      Application.delete_env(:mcp, :whoop_client_id)
      Application.delete_env(:mcp, :whoop_client_secret)
      Application.delete_env(:mcp, :whoop_adapter_enabled)
      Application.delete_env(:mcp, :withings_client_id)
      Application.delete_env(:mcp, :withings_client_secret)
      Application.delete_env(:mcp, :withings_adapter_enabled)
      Application.delete_env(:mcp, :health_oauth_poster)
      Application.delete_env(:mcp, :health_post_connect_enqueue)
      # restore (don't delete) — other test files read :public_url as the OAuth issuer
      Application.put_env(:mcp, :public_url, orig_url)
    end)

    :ok
  end

  test "start without a valid connect-key is refused", %{conn: conn} do
    conn = get(conn, "/oauth/whoop/start")
    assert html_response(conn, 403) =~ "connect link is invalid"
  end

  test "start with a valid connect-key redirects to the provider", %{conn: conn} do
    key = OAuth.sign_connect_key(:whoop)
    conn = get(conn, "/oauth/whoop/start?k=#{key}")
    assert redirected_to(conn, 302) =~ "https://api.prod.whoop.com/oauth/oauth2/auth"
  end

  test "start for an unknown provider is 404", %{conn: conn} do
    key = OAuth.sign_connect_key(:whoop)
    conn = get(conn, "/oauth/fitbit/start?k=#{key}")
    assert html_response(conn, 404) =~ "Unknown"
  end

  test "callback exchanges the code and stores the tokens", %{conn: conn} do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200,
       Jason.encode!(%{
         access_token: "AT",
         refresh_token: "RT",
         expires_in: 3600,
         scope: "read:recovery"
       })}
    end)

    state = Providers.create_state(:whoop)
    conn = get(conn, "/oauth/whoop/callback?code=abc&state=#{state}")

    assert html_response(conn, 200) =~ "Connected"
    assert Providers.connected?(:whoop)
    assert Providers.load_tokens(:whoop).access_token == "AT"
    version = Providers.authorization_version(:whoop)
    assert Providers.authorization_pending?(:whoop)

    assert_enqueued(
      worker: Mcp.Health.Whoop.SyncWorker,
      args: %{"authorization_version" => version}
    )
  end

  test "Withings callback stores a fresh authorization and queues its recovery sync", %{
    conn: conn
  } do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200,
       Jason.encode!(%{
         status: 0,
         body: %{
           userid: 363,
           access_token: "WITHINGS-AT",
           refresh_token: "WITHINGS-RT",
           expires_in: 3600,
           scope: "user.metrics"
         }
       })}
    end)

    state = Providers.create_state(:withings)
    conn = get(conn, "/oauth/withings/callback?code=abc&state=#{state}")

    assert html_response(conn, 200) =~ "fresh health-data sync is queued"
    assert Providers.load_tokens(:withings).access_token == "WITHINGS-AT"

    assert {:ok, connection_id} =
             Mcp.Health.Withings.SourceIdentity.from_oauth(%{"userid" => 363})

    assert Providers.authorization_connection_id(:withings) == connection_id
    version = Providers.authorization_version(:withings)

    assert_enqueued(
      worker: Mcp.Health.Withings.SyncWorker,
      args: %{"authorization_version" => version}
    )
  end

  test "Withings callback rejects a token response without userid and stores nothing", %{
    conn: conn
  } do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200,
       Jason.encode!(%{
         status: 0,
         body: %{
           access_token: "WITHINGS-AT",
           refresh_token: "WITHINGS-RT",
           expires_in: 3600
         }
       })}
    end)

    state = Providers.create_state(:withings)
    conn = get(conn, "/oauth/withings/callback?code=abc&state=#{state}")
    body = html_response(conn, 502)

    assert body =~ "token response missing required fields"
    refute Providers.connected?(:withings)
    assert Providers.authorization_connection_id(:withings) == nil
    assert all_enqueued(worker: Mcp.Health.Withings.SyncWorker) == []
  end

  test "Withings callback cannot replace a bound account with another userid", %{conn: conn} do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
      {userid, access_token, refresh_token} =
        case params["code"] do
          "first" -> {101, "FIRST-ACCESS", "FIRST-REFRESH"}
          "other" -> {202, "OTHER-ACCESS", "OTHER-REFRESH"}
        end

      {:ok, 200,
       Jason.encode!(%{
         status: 0,
         body: %{
           userid: userid,
           access_token: access_token,
           refresh_token: refresh_token,
           expires_in: 3600
         }
       })}
    end)

    first_state = Providers.create_state(:withings)
    first = get(conn, "/oauth/withings/callback?code=first&state=#{first_state}")
    assert html_response(first, 200) =~ "Connected"

    first_connection = Providers.authorization_connection_id(:withings)
    first_version = Providers.authorization_version(:withings)

    other_state = Providers.create_state(:withings)

    other =
      get(
        Phoenix.ConnTest.build_conn(),
        "/oauth/withings/callback?code=other&state=#{other_state}"
      )

    body = html_response(other, 400)
    assert body =~ "Could not complete authorization"
    refute body =~ "202"

    assert Providers.load_tokens(:withings).access_token == "FIRST-ACCESS"
    assert Providers.load_tokens(:withings).refresh_token == "FIRST-REFRESH"
    assert Providers.authorization_connection_id(:withings) == first_connection
    assert Providers.authorization_version(:withings) == first_version
  end

  test "queue failure preserves the new connection and reports scheduled fallback", %{conn: conn} do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      token_response("AT", "RT")
    end)

    Application.put_env(:mcp, :health_post_connect_enqueue, fn :whoop, version ->
      assert is_integer(version)
      :deferred
    end)

    state = Providers.create_state(:whoop)
    conn = get(conn, "/oauth/whoop/callback?code=abc&state=#{state}")
    body = html_response(conn, 200)

    assert body =~ "immediate sync could not be queued"
    assert body =~ "normal schedule"
    assert Providers.connected?(:whoop)
    assert Providers.authorization_pending?(:whoop)
  end

  test "a disabled adapter saves the connection without claiming a queued sync", %{conn: conn} do
    Application.put_env(:mcp, :whoop_adapter_enabled, false)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      token_response("AT", "RT")
    end)

    state = Providers.create_state(:whoop)
    conn = get(conn, "/oauth/whoop/callback?code=abc&state=#{state}")
    body = html_response(conn, 200)

    assert body =~ "Automatic sync is disabled"
    assert Providers.connected?(:whoop)
    assert all_enqueued(worker: Mcp.Health.Whoop.SyncWorker) == []
  end

  test "a newer reconnect waits for an in-flight callback and wins", %{conn: conn} do
    owner = self()
    supervisor = start_supervised!({Task.Supervisor, []})
    old_state = Providers.create_state(:whoop)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
      case params["code"] do
        "old-code" ->
          send(owner, {:old_exchange_started, self()})

          receive do
            :finish_old_exchange ->
              token_response("OLD-ACCESS", "OLD-REFRESH")
          end

        "new-code" ->
          token_response("NEW-ACCESS", "NEW-REFRESH")
      end
    end)

    old_callback =
      Task.Supervisor.async_nolink(supervisor, fn ->
        get(conn, "/oauth/whoop/callback?code=old-code&state=#{old_state}")
      end)

    assert_receive {:old_exchange_started, exchange_pid}
    key = OAuth.sign_connect_key(:whoop)

    reconnect =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(owner, :reconnect_started)
        reconnect_conn = get(Phoenix.ConnTest.build_conn(), "/oauth/whoop/start?k=#{key}")
        send(owner, :reconnect_finished)
        reconnect_conn
      end)

    assert_receive :reconnect_started
    refute_receive :reconnect_finished, 100

    send(exchange_pid, :finish_old_exchange)
    assert html_response(Task.await(old_callback), 200) =~ "Connected"

    reconnect_conn = Task.await(reconnect)
    assert_received :reconnect_finished
    redirect_url = redirected_to(reconnect_conn, 302)

    new_state =
      redirect_url
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")

    new_callback =
      get(
        Phoenix.ConnTest.build_conn(),
        "/oauth/whoop/callback?code=new-code&state=#{new_state}"
      )

    assert html_response(new_callback, 200) =~ "Connected"
    assert Providers.load_tokens(:whoop).access_token == "NEW-ACCESS"
    assert Providers.load_tokens(:whoop).refresh_token == "NEW-REFRESH"
  end

  test "callback waits for an in-flight sync before exchanging and replacing tokens" do
    owner = self()
    supervisor = start_supervised!({Task.Supervisor, []})
    state = Providers.create_state(:whoop)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      send(owner, :callback_exchange_started)
      token_response("NEW-ACCESS", "NEW-REFRESH")
    end)

    sync =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Providers.with_sync_lock(:whoop, fn ->
          send(owner, {:sync_lock_acquired, self()})

          receive do
            :finish_sync -> :ok
          end
        end)
      end)

    assert_receive {:sync_lock_acquired, sync_pid}

    callback =
      Task.Supervisor.async_nolink(supervisor, fn ->
        get(
          Phoenix.ConnTest.build_conn(),
          "/oauth/whoop/callback?code=code&state=#{state}"
        )
      end)

    refute_receive :callback_exchange_started, 100
    send(sync_pid, :finish_sync)
    assert :ok = Task.await(sync)
    assert_receive :callback_exchange_started, 1_000
    assert html_response(Task.await(callback), 200) =~ "Connected"
    assert Providers.load_tokens(:whoop).access_token == "NEW-ACCESS"
  end

  test "disconnect waits for an in-flight callback and remains final", %{conn: conn} do
    owner = self()
    supervisor = start_supervised!({Task.Supervisor, []})
    state = Providers.create_state(:whoop)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      send(owner, {:exchange_started, self()})

      receive do
        :finish_exchange -> token_response("CALLBACK-ACCESS", "CALLBACK-REFRESH")
      end
    end)

    callback =
      Task.Supervisor.async_nolink(supervisor, fn ->
        get(conn, "/oauth/whoop/callback?code=code&state=#{state}")
      end)

    assert_receive {:exchange_started, exchange_pid}

    disconnect =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(owner, :disconnect_started)
        result = Providers.clear_tokens(:whoop)
        send(owner, {:disconnect_finished, result})
        result
      end)

    assert_receive :disconnect_started
    refute_receive {:disconnect_finished, _result}, 100

    send(exchange_pid, :finish_exchange)
    assert html_response(Task.await(callback), 200) =~ "Connected"
    assert :ok = Task.await(disconnect)
    assert_received {:disconnect_finished, :ok}
    refute Providers.connected?(:whoop)
  end

  test "callback with a bad state is rejected and stores nothing", %{conn: conn} do
    conn = get(conn, "/oauth/whoop/callback?code=abc&state=nope")
    assert html_response(conn, 400) =~ "state mismatch"
    refute Providers.connected?(:whoop)
    assert all_enqueued(worker: Mcp.Health.Whoop.SyncWorker) == []
  end

  test "callback with a provider error is surfaced", %{conn: conn} do
    conn = get(conn, "/oauth/whoop/callback?error=access_denied")
    assert html_response(conn, 400) =~ "not granted"
  end

  defp token_response(access_token, refresh_token) do
    {:ok, 200,
     Jason.encode!(%{
       access_token: access_token,
       refresh_token: refresh_token,
       expires_in: 3600,
       scope: "offline read:recovery"
     })}
  end
end
