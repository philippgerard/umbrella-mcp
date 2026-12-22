defmodule McpWeb.OAuth.ScalableControllerTest do
  use McpWeb.ConnCase, async: false

  alias Mcp.Repos.Scalable, as: ScalableRepo
  alias Mcp.Scalable.{OAuth, OAuthState}

  @registration_url "https://mcp.scalable.capital/register"
  @token_url "https://mcp.scalable.capital/token"
  @public_url "https://mcp.example.test"
  @redirect_uri "http://127.0.0.1:49179/oauth/scalable/callback"

  setup do
    previous_public_url = Application.get_env(:mcp, :public_url)
    previous_requester = Application.get_env(:mcp, :scalable_oauth_requester)
    Application.put_env(:mcp, :public_url, @public_url)

    on_exit(fn ->
      restore_env(:public_url, previous_public_url)
      restore_env(:scalable_oauth_requester, previous_requester)
    end)

    :ok
  end

  test "start requires the short-lived owner connect key", %{conn: conn} do
    conn = get(conn, "/oauth/scalable/start?k=invalid")
    body = html_response(conn, 403)

    assert body =~ "connect link is invalid or has expired"
    refute body =~ "invalid</p><script"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
  end

  test "a valid start renders the no-store loopback handoff", %{
    conn: conn
  } do
    Application.put_env(:mcp, :scalable_oauth_requester, fn
      :json, @registration_url, _params ->
        {:ok, 201, Jason.encode!(%{"client_id" => "browser-client"})}
    end)

    key = OAuth.sign_connect_key()
    conn = get(conn, "/oauth/scalable/start?k=#{URI.encode_www_form(key)}")

    body = html_response(conn, 200)
    assert body =~ "Connect Scalable Capital"
    assert body =~ "https://mcp.scalable.capital/authorize?"
    assert body =~ "client_id=browser-client"
    assert body =~ "code_challenge_method=S256"
    assert body =~ "prompt=consent"
    assert body =~ ~s(target="_blank")
    assert body =~ ~s(rel="noreferrer noopener")
    assert body =~ ~s(action="/oauth/scalable/complete")
    assert body =~ ~s(name="_csrf_token")
    assert body =~ ~s(name="callback_url")
    assert body =~ ~s(autocomplete="off")
    assert body =~ "127.0.0.1"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
  end

  test "completion POST exchanges the one-use state and renders a credential-free success page",
       %{
         conn: conn
       } do
    test_pid = self()

    Application.put_env(:mcp, :scalable_oauth_requester, fn
      :json, @registration_url, _params ->
        {:ok, 201, Jason.encode!(%{"client_id" => "callback-client"})}

      :form, @token_url, params ->
        send(test_pid, {:token_params, params})

        {:ok, 200,
         Jason.encode!(%{
           "access_token" => "callback-access-token",
           "refresh_token" => "callback-refresh-token",
           "expires_in" => 3_600
         })}
    end)

    key = OAuth.sign_connect_key()
    start_conn = get(conn, "/oauth/scalable/start?k=#{URI.encode_www_form(key)}")
    start_body = html_response(start_conn, 200)
    csrf = html_capture!(start_body, ~r/name="_csrf_token" value="([^"]+)"/)
    [%OAuthState{state: state}] = ScalableRepo.all(OAuthState)

    callback_url =
      @redirect_uri <>
        "?" <>
        URI.encode_query(%{
          "code" => "authorization-code",
          "iss" => "https://mcp.scalable.capital/",
          "state" => state
        })

    conn =
      start_conn
      |> recycle()
      |> enforce_csrf()
      |> post("/oauth/scalable/complete", %{
        "_csrf_token" => csrf,
        "callback_url" => callback_url
      })

    body = html_response(conn, 200)
    assert body =~ "Connected Scalable Capital"
    assert body =~ "scalable.list_capabilities"
    refute body =~ "callback-access-token"
    refute body =~ "callback-refresh-token"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    assert OAuth.connected?()

    assert_receive {:token_params, token_params}
    assert token_params["redirect_uri"] == @redirect_uri
    assert token_params["code"] == "authorization-code"
  end

  test "completion POST enforces CSRF", %{conn: conn} do
    Application.put_env(:mcp, :scalable_oauth_requester, fn
      :json, @registration_url, _params ->
        {:ok, 201, Jason.encode!(%{"client_id" => "csrf-client"})}
    end)

    key = OAuth.sign_connect_key()
    start_conn = get(conn, "/oauth/scalable/start?k=#{URI.encode_www_form(key)}")
    assert html_response(start_conn, 200) =~ ~s(name="_csrf_token")

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      start_conn
      |> recycle()
      |> enforce_csrf()
      |> post("/oauth/scalable/complete", %{"callback_url" => @redirect_uri})
    end
  end

  test "completion denial consumes state once without reflecting provider details", %{conn: conn} do
    private_error = "owner@example.test token=PRIVATE <script>alert(1)</script>"
    {start_conn, csrf, state} = start_handoff(conn, "denial-client")

    callback_url =
      @redirect_uri <>
        "?" <>
        URI.encode_query(%{
          "error" => "access_denied",
          "error_description" => private_error,
          "state" => state
        })

    denied = post_completion(start_conn, csrf, callback_url)
    denied_body = html_response(denied, 400)

    assert denied_body =~ "Authorization was not granted"
    refute denied_body =~ "owner@example.test"
    refute denied_body =~ "PRIVATE"
    refute denied_body =~ "<script>"
    refute ScalableRepo.get(OAuthState, state)

    replayed = post_completion(denied, csrf, callback_url)
    replayed_body = html_response(replayed, 400)
    assert replayed_body =~ "malformed, unknown, or expired"
    refute replayed_body =~ "owner@example.test"
  end

  test "completion rejects a foreign callback without consuming an active state", %{conn: conn} do
    {start_conn, csrf, state} = start_handoff(conn, "foreign-client")

    foreign_url =
      "https://attacker.example/callback?" <>
        URI.encode_query(%{"code" => "private-code", "state" => state})

    rejected = post_completion(start_conn, csrf, foreign_url)
    body = html_response(rejected, 400)

    assert body =~ "malformed, unknown, or expired"
    refute body =~ "private-code"
    refute body =~ state
    assert ScalableRepo.get(OAuthState, state)
  end

  test "legacy hosted callback refuses without consuming or reflecting query secrets", %{
    conn: conn
  } do
    state = build_callback_state()

    refused =
      get(
        conn,
        "/oauth/scalable/callback?code=private-code&state=#{URI.encode_www_form(state)}"
      )

    body = html_response(refused, 410)
    assert body =~ "Hosted Scalable callbacks are no longer accepted"
    refute body =~ "private-code"
    refute body =~ state
    assert ScalableRepo.get(OAuthState, state)
    assert get_resp_header(refused, "cache-control") == ["private, no-store"]
    assert get_resp_header(refused, "referrer-policy") == ["no-referrer"]
  end

  test "Scalable callback routes disable parameter logging" do
    routes = McpWeb.Router.__routes__()

    for {verb, path} <- [
          {:get, "/oauth/scalable/start"},
          {:get, "/oauth/scalable/callback"},
          {:post, "/oauth/scalable/complete"}
        ] do
      route = Enum.find(routes, &(&1.verb == verb and &1.path == path))
      assert route.metadata.log == false
    end
  end

  defp build_callback_state do
    Application.put_env(:mcp, :scalable_oauth_requester, fn
      :json, @registration_url, _params ->
        {:ok, 201, Jason.encode!(%{"client_id" => "denial-callback-client"})}
    end)

    assert {:ok, authorize_url} = OAuth.build_authorize_url()

    authorize_url
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
    |> Map.fetch!("state")
  end

  defp start_handoff(conn, client_id) do
    Application.put_env(:mcp, :scalable_oauth_requester, fn
      :json, @registration_url, _params ->
        {:ok, 201, Jason.encode!(%{"client_id" => client_id})}
    end)

    key = OAuth.sign_connect_key()
    start_conn = get(conn, "/oauth/scalable/start?k=#{URI.encode_www_form(key)}")
    body = html_response(start_conn, 200)
    csrf = html_capture!(body, ~r/name="_csrf_token" value="([^"]+)"/)
    [%OAuthState{state: state}] = ScalableRepo.all(OAuthState)
    {start_conn, csrf, state}
  end

  defp post_completion(conn, csrf, callback_url) do
    conn
    |> recycle()
    |> enforce_csrf()
    |> post("/oauth/scalable/complete", %{
      "_csrf_token" => csrf,
      "callback_url" => callback_url
    })
  end

  defp html_capture!(html, regex) do
    case Regex.run(regex, html, capture: :all_but_first) do
      [value] -> value
      _ -> flunk("expected #{inspect(regex)} to match response HTML")
    end
  end

  defp enforce_csrf(conn),
    do: %{conn | private: Map.delete(conn.private, :plug_skip_csrf_protection)}

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
