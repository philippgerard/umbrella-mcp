defmodule Mcp.Health.WithingsIdentityTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.Providers
  alias Mcp.Health.Withings.{Client, SourceIdentity}
  alias Mcp.Repos.Health, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    Application.put_env(:mcp, :withings_client_id, "client")
    Application.put_env(:mcp, :withings_client_secret, "secret")

    on_exit(fn ->
      Application.delete_env(:mcp, :withings_client_id)
      Application.delete_env(:mcp, :withings_client_secret)
      Application.delete_env(:mcp, :withings_api_post)
      Application.delete_env(:mcp, :health_oauth_poster)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "OAuth userid becomes a stable provider-separated pseudonymous connection id" do
    assert {:ok, integer_id} = SourceIdentity.from_oauth(%{"userid" => 36_300})
    assert {:ok, string_id} = SourceIdentity.from_oauth(%{"userid" => "36300"})

    assert integer_id == string_id
    assert SourceIdentity.valid_connection_id?(integer_id)
    assert String.starts_with?(integer_id, "account:")
    refute String.contains?(integer_id, "36300")

    for invalid <- [nil, 0, -1, 1.5, "", "0", "-1", "36300x", %{}] do
      assert {:error, "invalid_source_identity"} =
               SourceIdentity.from_oauth(%{"userid" => invalid})
    end
  end

  test "fresh Withings authorization requires identity and preserves an existing account binding" do
    first_connection = connection_id(101)
    other_connection = connection_id(202)

    assert {:error, :missing_source_identity} =
             Providers.save_authorization_tokens(:withings, token())

    refute Providers.connected?(:withings)
    assert Providers.authorization_connection_id(:withings) == nil

    assert {:ok, _legacy_tokens} =
             Providers.save_tokens(
               :withings,
               token(%{access_token: "legacy-access", refresh_token: "legacy-refresh"})
             )

    assert {:error, :missing_source_identity} =
             Providers.save_authorization_tokens(
               :withings,
               token(%{access_token: "unbound-new-access", refresh_token: "unbound-new-refresh"})
             )

    assert Providers.load_tokens(:withings).access_token == "legacy-access"
    assert Providers.load_tokens(:withings).refresh_token == "legacy-refresh"
    assert Providers.authorization_connection_id(:withings) == nil

    assert {:ok, first} =
             Providers.save_authorization_tokens(
               :withings,
               token(%{
                 access_token: "first-access",
                 refresh_token: "first-refresh",
                 connection_id: first_connection
               })
             )

    assert first.connection_id == first_connection
    assert Providers.authorization_connection_id(:withings) == first_connection

    assert {:error, :provider_account_mismatch} =
             Providers.save_authorization_tokens(
               :withings,
               token(%{
                 access_token: "other-access",
                 refresh_token: "other-refresh",
                 connection_id: other_connection
               })
             )

    assert Providers.load_tokens(:withings).access_token == "first-access"
    assert Providers.load_tokens(:withings).refresh_token == "first-refresh"
    assert Providers.authorization_version(:withings) == first.authorization_version
    assert Providers.authorization_connection_id(:withings) == first_connection

    assert {:error, :provider_account_mismatch} =
             Providers.rotate_tokens(
               :withings,
               "first-refresh",
               token(%{
                 access_token: "wrong-refresh-access",
                 refresh_token: "wrong-refresh-token",
                 connection_id: other_connection
               })
             )

    assert Providers.load_tokens(:withings).access_token == "first-access"
    assert Providers.load_tokens(:withings).refresh_token == "first-refresh"

    assert {:ok, second} =
             Providers.save_authorization_tokens(
               :withings,
               token(%{
                 access_token: "same-account-access",
                 refresh_token: "same-account-refresh",
                 connection_id: first_connection
               })
             )

    assert second.authorization_version == first.authorization_version + 1
    assert Providers.load_tokens(:withings).access_token == "same-account-access"
  end

  test "legacy token rows cannot call Withings resources until the owner reconnects" do
    assert {:ok, _} = Providers.save_tokens(:withings, token())

    assert {:error, preflight_message} = Client.prepare_source_identity()
    assert preflight_message =~ "source identity is missing"

    Application.put_env(:mcp, :withings_api_post, fn _url, _form, _token ->
      flunk("resource HTTP must not run without a bound source identity")
    end)

    assert {:error, message} = Client.get_measures(0, 1)
    assert message =~ "source identity is missing"
    assert message =~ "Re-link Withings"
  end

  test "refresh identity mismatch cannot rotate tokens or call the resource API" do
    stored_connection = connection_id(101)

    assert {:ok, _} =
             Providers.save_authorization_tokens(
               :withings,
               token(%{
                 access_token: "old-access",
                 refresh_token: "old-refresh",
                 expires_at: Providers.now_ms() - 1,
                 connection_id: stored_connection
               })
             )

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      withings_token_response(202, "new-access", "new-refresh")
    end)

    Application.put_env(:mcp, :withings_api_post, fn _url, _form, _token ->
      flunk("resource HTTP must not run after a refresh identity mismatch")
    end)

    assert {:error, message} = Client.get_measures(0, 1)
    assert message =~ "account identity changed"
    assert Providers.load_tokens(:withings).access_token == "old-access"
    assert Providers.load_tokens(:withings).refresh_token == "old-refresh"
    assert Providers.authorization_connection_id(:withings) == stored_connection
    assert {:ok, ^stored_connection} = Client.prepare_source_identity()
  end

  test "matching refresh identity rotates credentials and permits the resource request" do
    stored_connection = connection_id(101)

    assert {:ok, _} =
             Providers.save_authorization_tokens(
               :withings,
               token(%{
                 access_token: "old-access",
                 refresh_token: "old-refresh",
                 expires_at: Providers.now_ms() - 1,
                 connection_id: stored_connection
               })
             )

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      withings_token_response(101, "new-access", "new-refresh")
    end)

    Application.put_env(:mcp, :withings_api_post, fn url, form, token ->
      assert String.ends_with?(url, "/measure")
      assert form["action"] == "getmeas"
      assert token == "new-access"

      {:ok, 200, Jason.encode!(%{"status" => 0, "body" => %{"measuregrps" => [], "more" => 0}})}
    end)

    assert {:ok, []} = Client.get_measures(0, 1)
    assert Providers.load_tokens(:withings).access_token == "new-access"
    assert Providers.load_tokens(:withings).refresh_token == "new-refresh"
    assert Providers.authorization_connection_id(:withings) == stored_connection
  end

  defp token(overrides \\ %{}) do
    Map.merge(
      %{
        access_token: "access",
        refresh_token: "refresh",
        expires_at: Providers.now_ms() + 3_600_000,
        scope: "user.metrics"
      },
      overrides
    )
  end

  defp connection_id(user_id) do
    {:ok, connection_id} = SourceIdentity.from_oauth(%{"userid" => user_id})
    connection_id
  end

  defp withings_token_response(user_id, access_token, refresh_token) do
    {:ok, 200,
     Jason.encode!(%{
       "status" => 0,
       "body" => %{
         "userid" => user_id,
         "access_token" => access_token,
         "refresh_token" => refresh_token,
         "expires_in" => 10_800
       }
     })}
  end
end
