defmodule Mcp.WebauthnTest do
  use ExUnit.Case, async: false

  alias Mcp.Webauthn
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Auth.WebauthnCredential

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "origin + rp_id derive from the console origin" do
    assert Webauthn.origin() == "https://console.test"
    assert Webauthn.rp_id() == "console.test"
  end

  test "registration_challenge carries the derived origin + rp_id" do
    c = Webauthn.registration_challenge()
    assert c.origin == "https://console.test"
    assert c.rp_id == "console.test"
    assert is_binary(c.bytes) and byte_size(c.bytes) >= 16
  end

  test "creation_options has the right WebAuthn shape" do
    opts = Webauthn.creation_options(Webauthn.registration_challenge(), "owner")
    assert opts.rp.id == "console.test"
    assert opts.user.name == "owner"
    assert is_binary(opts.challenge)
    assert %{type: "public-key", alg: -7} in opts.pubKeyCredParams
    assert opts.excludeCredentials == []
  end

  test "storage round-trips a credential, allow_credentials decodes it, delete clears it" do
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => "xcoord", -3 => "ycoord"}
    {:ok, cred} = insert_cred("cred-abc", cose)

    assert Webauthn.count() == 1
    assert Webauthn.enrolled?()
    assert Webauthn.get_by_credential_id("cred-abc").id == cred.id
    assert Webauthn.load_cose(cred) == cose

    [{raw_id, loaded_cose}] = Webauthn.allow_credentials()
    assert Base.url_encode64(raw_id, padding: false) == "cred-abc"
    assert loaded_cose == cose

    # a second enrollment would exclude the already-registered authenticator
    opts = Webauthn.creation_options(Webauthn.registration_challenge(), "owner")
    assert opts.excludeCredentials == ["cred-abc"]

    assert {:ok, _} = Webauthn.delete(cred.id)
    assert Webauthn.count() == 0
  end

  test "authentication_challenge carries the SUPPLIED bytes (row-derived) + origin/rp_id" do
    bytes = :crypto.strong_rand_bytes(32)
    c = Webauthn.authentication_challenge(bytes)
    assert c.bytes == bytes
    assert c.origin == "https://console.test"
    assert c.rp_id == "console.test"
    assert c.user_verification == "required"
  end

  test "assertion_options shape reflects enrolled credentials" do
    {:ok, _} = insert_cred("cred-xyz", %{1 => 2})
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    opts = Webauthn.assertion_options(c)
    assert opts.rpId == "console.test"
    assert opts.userVerification == "required"
    assert opts.allowCredentials == [%{type: "public-key", id: "cred-xyz"}]
  end

  test "verify_assertion rejects bad input without crashing" do
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    a = %{credential_id: "x", authenticator_data: "y", signature: "z", client_data_json: "w"}
    assert {:error, _} = Webauthn.verify_assertion(a, c)
  end

  test "verify_and_store_registration rejects bad input without crashing" do
    c = Webauthn.registration_challenge()

    assert {:error, :missing_registration_mode} =
             Webauthn.verify_and_store_registration("ignored", "ignored", c, nil)

    assert {:error, _} =
             Webauthn.verify_and_store_registration(
               "!!not-base64!!",
               "x",
               c,
               nil,
               :bootstrap
             )

    assert {:error, _} =
             Webauthn.verify_and_store_registration(
               Base.url_encode64("not-cbor", padding: false),
               Base.url_encode64("{}", padding: false),
               c,
               nil,
               :bootstrap
             )
  end

  test "a stale bootstrap registration cannot add a second passkey without step-up" do
    first_challenge = Webauthn.registration_challenge()
    second_challenge = Webauthn.registration_challenge()
    {first_attestation, first_client_data} = registration_response(first_challenge, "first")
    {second_attestation, second_client_data} = registration_response(second_challenge, "second")

    assert {:ok, _credential} =
             Webauthn.verify_and_store_registration(
               first_attestation,
               first_client_data,
               first_challenge,
               "first",
               :bootstrap
             )

    assert {:error, :bootstrap_closed} =
             Webauthn.verify_and_store_registration(
               second_attestation,
               second_client_data,
               second_challenge,
               "second",
               :bootstrap
             )

    assert Webauthn.count() == 1
  end

  test "concurrent bootstrap registrations admit exactly one credential" do
    registrations =
      for label <- ["one", "two"] do
        challenge = Webauthn.registration_challenge()
        {attestation, client_data} = registration_response(challenge, label)
        {attestation, client_data, challenge, label}
      end

    results =
      registrations
      |> Enum.map(fn {attestation, client_data, challenge, label} ->
        Task.async(fn ->
          Webauthn.verify_and_store_registration(
            attestation,
            client_data,
            challenge,
            label,
            :bootstrap
          )
        end)
      end)
      |> Enum.map(&Task.await(&1, 1_000))

    assert Enum.count(results, &match?({:ok, %WebauthnCredential{}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :bootstrap_closed})) == 1
    assert Webauthn.count() == 1
  end

  test "the enrollment boundary serializes authority-dependent operations" do
    parent = self()

    first =
      Task.async(fn ->
        Webauthn.with_enrollment_lock(fn ->
          send(parent, :first_entered)

          receive do
            :release_first -> :ok
          end
        end)
      end)

    assert_receive :first_entered

    second =
      Task.async(fn ->
        send(parent, :second_attempting)

        Webauthn.with_enrollment_lock(fn ->
          send(parent, :second_entered)
          :ok
        end)
      end)

    assert_receive :second_attempting
    refute_receive :second_entered, 50

    send(first.pid, :release_first)
    assert :ok = Task.await(first)
    assert :ok = Task.await(second)
    assert_receive :second_entered
  end

  defp insert_cred(cid, cose) do
    %WebauthnCredential{}
    |> Ecto.Changeset.change(%{
      credential_id: cid,
      public_key: :erlang.term_to_binary(cose),
      aaguid: "00000000",
      sign_count: 0,
      created_at: System.system_time(:second)
    })
    |> Repo.insert()
  end

  defp registration_response(challenge, label) do
    {public_key, _private_key} = :crypto.generate_key(:ecdh, :prime256v1)
    <<0x04, x::binary-size(32), y::binary-size(32)>> = public_key
    credential_id = "credential-#{label}"

    cose_key =
      CBOR.encode(%{
        1 => 2,
        3 => -7,
        -1 => 1,
        -2 => %CBOR.Tag{tag: :bytes, value: x},
        -3 => %CBOR.Tag{tag: :bytes, value: y}
      })

    authenticator_data =
      :crypto.hash(:sha256, challenge.rp_id) <>
        <<0x41, 0::unsigned-big-integer-size(32), 0::128,
          byte_size(credential_id)::unsigned-big-integer-size(16)>> <>
        credential_id <> cose_key

    attestation =
      CBOR.encode(%{
        "fmt" => "none",
        "authData" => %CBOR.Tag{tag: :bytes, value: authenticator_data},
        "attStmt" => %{}
      })

    client_data =
      Jason.encode!(%{
        type: "webauthn.create",
        challenge: Base.url_encode64(challenge.bytes, padding: false),
        origin: challenge.origin
      })

    {
      Base.url_encode64(attestation, padding: false),
      Base.url_encode64(client_data, padding: false)
    }
  end
end
