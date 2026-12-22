defmodule Mcp.Health.OAuthTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.OAuth

  setup do
    orig_url = Application.get_env(:mcp, :public_url)
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :withings_client_id, "vc")
    Application.put_env(:mcp, :withings_client_secret, "vs")
    Application.put_env(:mcp, :public_url, "https://mcp.example.test")

    on_exit(fn ->
      for k <- [
            :whoop_client_id,
            :whoop_client_secret,
            :withings_client_id,
            :withings_client_secret
          ],
          do: Application.delete_env(:mcp, k)

      Application.delete_env(:mcp, :health_oauth_poster)
      Application.delete_env(:mcp, :http_request)
      # restore (don't delete) — other test files read :public_url as the OAuth issuer
      Application.put_env(:mcp, :public_url, orig_url)
    end)

    :ok
  end

  test "configured?/1 reflects the client credentials" do
    assert OAuth.configured?(:whoop)
    Application.put_env(:mcp, :whoop_client_id, nil)
    Application.put_env(:mcp, :whoop_client_secret, nil)
    refute OAuth.configured?(:whoop)
  end

  test "authorize_url embeds client_id, the derived redirect_uri, scope and state" do
    url = OAuth.authorize_url(:whoop, "st8")
    assert String.starts_with?(url, "https://api.prod.whoop.com/oauth/oauth2/auth?")

    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert query == %{
             "client_id" => "wc",
             "redirect_uri" => "https://mcp.example.test/oauth/whoop/callback",
             "response_type" => "code",
             "scope" =>
               "read:recovery read:cycles read:workout read:sleep read:profile read:body_measurement offline",
             "state" => "st8"
           }
  end

  test "withings authorize_url uses its own endpoint + comma-separated scopes" do
    url = OAuth.authorize_url(:withings, "s")
    assert String.starts_with?(url, "https://account.withings.com/oauth2_user/authorize2?")
    assert url =~ URI.encode_www_form("user.metrics,user.activity,user.sleepevents")
  end

  test "connect-key round-trips, is provider-bound, and rejects garbage" do
    k = OAuth.sign_connect_key(:whoop)
    assert OAuth.verify_connect_key(:whoop, k) == :ok
    assert OAuth.verify_connect_key(:withings, k) == :error
    assert OAuth.verify_connect_key(:whoop, "garbage") == :error
  end

  test "exchange_code parses a Whoop token response (stubbed HTTP)" do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
      assert params["grant_type"] == "authorization_code"

      {:ok, 200,
       Jason.encode!(%{
         access_token: "AT",
         refresh_token: "RT",
         expires_in: 3600,
         scope: "read:recovery"
       })}
    end)

    assert {:ok, t} = OAuth.exchange_code(:whoop, "code123")
    assert t.access_token == "AT" and t.refresh_token == "RT" and t.scope == "read:recovery"
    assert t.expires_at > Mcp.Health.Providers.now_ms()
  end

  test "Whoop refresh posts the documented offline-only form" do
    Application.put_env(:mcp, :health_oauth_poster, fn url, params ->
      assert url == "https://api.prod.whoop.com/oauth/oauth2/token"

      assert params == %{
               "client_id" => "wc",
               "client_secret" => "ws",
               "grant_type" => "refresh_token",
               "refresh_token" => "rotating-rt",
               "scope" => "offline"
             }

      {:ok, 200,
       Jason.encode!(%{
         access_token: "AT2",
         refresh_token: "RT2",
         expires_in: 3600,
         scope: "offline"
       })}
    end)

    assert {:ok, token} = OAuth.refresh(:whoop, "rotating-rt")
    assert token.access_token == "AT2"
    assert token.refresh_token == "RT2"
  end

  test "Whoop rejects unusable fields in a nominally successful token response" do
    for response <- [
          %{access_token: "", refresh_token: "RT2", expires_in: 3600},
          %{access_token: "AT2", refresh_token: "", expires_in: 3600},
          %{access_token: "AT2", refresh_token: "RT2", expires_in: 0},
          %{access_token: "AT2", refresh_token: "RT2", expires_in: "not-a-number"}
        ] do
      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 200, Jason.encode!(response)}
      end)

      assert {:error, %{kind: :oauth_response, status: 200}} =
               OAuth.refresh(:whoop, "rotating-rt")
    end
  end

  test "Whoop token calls use the extended one-use rotation response timeout" do
    Application.put_env(:mcp, :http_request, fn url, params, timeout ->
      assert url == "https://api.prod.whoop.com/oauth/oauth2/token"
      assert params == %{"grant_type" => "refresh_token"}
      assert timeout == 60_000
      {:ok, 200, "{}"}
    end)

    assert OAuth.default_post(
             "https://api.prod.whoop.com/oauth/oauth2/token",
             %{"grant_type" => "refresh_token"}
           ) == {:ok, 200, "{}"}
  end

  test "Whoop HTTP errors retain only status and an allowlisted OAuth error code" do
    private_description = "owner@example.test token=SECRET"

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 400,
       Jason.encode!(%{
         error: "invalid_scope",
         error_description: private_description,
         refresh_token: "private-refresh-token"
       })}
    end)

    assert {:error, error} = OAuth.refresh(:whoop, "rotating-rt")

    assert error == %{
             kind: :oauth_http,
             message: "Whoop OAuth token endpoint returned HTTP 400",
             status: 400,
             oauth_error: :invalid_scope
           }

    refute inspect(error) =~ private_description
    refute inspect(error) =~ "private-refresh-token"
    refute inspect(error) =~ "rotating-rt"
  end

  test "Whoop rejects unknown OAuth codes and raw transport details from its error interface" do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 400,
       Jason.encode!(%{
         error: "provider_private_error",
         error_description: "owner@example.test token=SECRET"
       })}
    end)

    assert OAuth.refresh(:whoop, "rotating-rt") ==
             {:error,
              %{
                kind: :oauth_http,
                message: "Whoop OAuth token endpoint returned HTTP 400",
                status: 400,
                oauth_error: nil
              }}

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:error, "owner@example.test token=SECRET"}
    end)

    assert OAuth.refresh(:whoop, "rotating-rt") ==
             {:error,
              %{
                kind: :oauth_transport,
                message: "Whoop OAuth token endpoint request failed",
                status: nil,
                oauth_error: nil
              }}
  end

  test "Whoop preserves allowlisted transient OAuth error codes" do
    for {wire_code, expected_code} <- [
          {"server_error", :server_error},
          {"temporarily_unavailable", :temporarily_unavailable}
        ] do
      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 503, Jason.encode!(%{error: wire_code, error_description: "private"})}
      end)

      assert {:error, error} = OAuth.refresh(:whoop, "rotating-rt")
      assert error.status == 503
      assert error.oauth_error == expected_code
      refute inspect(error) =~ "private"
    end
  end

  test "Whoop exchange errors remain privacy-safe strings for the provider callback" do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 400,
       Jason.encode!(%{
         error: "invalid_grant",
         error_description: "owner@example.test token=SECRET"
       })}
    end)

    assert OAuth.exchange_code(:whoop, "private-code") ==
             {:error, "whoop token endpoint -> HTTP 400"}
  end

  test "exchange_code parses the Withings {status, body} envelope and surfaces errors" do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
      assert params["action"] == "requesttoken"

      {:ok, 200,
       Jason.encode!(%{
         status: 0,
         body: %{userid: 363, access_token: "A", refresh_token: "R", expires_in: 10_800}
       })}
    end)

    assert {:ok, t} = OAuth.exchange_code(:withings, "c")
    assert t.access_token == "A"
    assert Mcp.Health.Withings.SourceIdentity.valid_connection_id?(t.connection_id)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _ ->
      {:ok, 200, Jason.encode!(%{status: 503, error: "invalid_grant"})}
    end)

    assert {:error, msg} = OAuth.exchange_code(:withings, "c")
    assert msg =~ "status=503"
    assert msg =~ "error=invalid_grant"
  end

  test "Withings exchange and refresh reject a missing or invalid userid" do
    for operation <- [:exchange, :refresh], userid <- [nil, 0, -1, "not-an-id"] do
      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        body = %{
          access_token: "A",
          refresh_token: "R",
          expires_in: 10_800
        }

        body = if is_nil(userid), do: body, else: Map.put(body, :userid, userid)
        {:ok, 200, Jason.encode!(%{status: 0, body: body})}
      end)

      result =
        case operation do
          :exchange -> OAuth.exchange_code(:withings, "code")
          :refresh -> OAuth.refresh(:withings, "refresh")
        end

      assert result == {:error, "withings token response missing required fields"}
    end
  end

  test "Withings refresh returns the same account identity contract as exchange" do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
      assert params["grant_type"] == "refresh_token"

      {:ok, 200,
       Jason.encode!(%{
         status: 0,
         body: %{
           userid: "363",
           access_token: "A2",
           refresh_token: "R2",
           expires_in: 10_800
         }
       })}
    end)

    assert {:ok, refreshed} = OAuth.refresh(:withings, "old-refresh")
    assert refreshed.access_token == "A2"

    assert {:ok, expected_connection} =
             Mcp.Health.Withings.SourceIdentity.from_oauth(%{"userid" => 363})

    assert refreshed.connection_id == expected_connection
  end

  test "Withings keeps string errors without retaining a non-success response body" do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 400, ~s({"error":"invalid_grant","refresh_token":"private"})}
    end)

    assert OAuth.refresh(:withings, "rotating-rt") ==
             {:error, "withings token endpoint -> HTTP 400"}
  end
end
