defmodule Mcp.WebauthnAssertionTest do
  use ExUnit.Case, async: false

  alias Mcp.Webauthn
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Auth.WebauthnCredential

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)

    {pub, priv} = :crypto.generate_key(:ecdh, :prime256v1)
    <<0x04, x::binary-size(32), y::binary-size(32)>> = pub
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}
    raw_id = :crypto.strong_rand_bytes(16)
    cid = Base.url_encode64(raw_id, padding: false)
    {:ok, cred} = enroll(cid, cose, 1)

    %{priv: priv, raw_id: raw_id, cid: cid, cred: cred}
  end

  test "accepts a genuinely-signed assertion and bumps sign_count", ctx do
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    a = build_assertion(c, ctx.raw_id, ctx.priv, 2)

    assert {:ok, %{credential_id: cid, client_data_json: cdj}} = Webauthn.verify_assertion(a, c)
    assert cid == ctx.cid
    assert is_binary(cdj)
    assert Webauthn.get_by_credential_id(ctx.cid).sign_count == 2
  end

  test "rejects a cloned authenticator (non-increasing sign_count)", ctx do
    c1 = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    assert {:ok, _} = Webauthn.verify_assertion(build_assertion(c1, ctx.raw_id, ctx.priv, 5), c1)
    assert Webauthn.get_by_credential_id(ctx.cid).sign_count == 5

    c2 = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))

    assert {:error, :sign_count_regression} =
             Webauthn.verify_assertion(build_assertion(c2, ctx.raw_id, ctx.priv, 5), c2)

    assert Webauthn.get_by_credential_id(ctx.cid).sign_count == 5
  end

  test "rejects a tampered signature", ctx do
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    a = build_assertion(c, ctx.raw_id, ctx.priv, 2)
    bad = %{a | signature: Base.url_encode64(:crypto.strong_rand_bytes(70), padding: false)}
    assert {:error, _} = Webauthn.verify_assertion(bad, c)
  end

  test "rejects a wrong-origin clientDataJSON", ctx do
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    a = build_assertion(c, ctx.raw_id, ctx.priv, 2, origin: "https://evil.test")
    assert {:error, _} = Webauthn.verify_assertion(a, c)
  end

  test "rejects an assertion signed against a different challenge", ctx do
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    other = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    a = build_assertion(other, ctx.raw_id, ctx.priv, 2)
    assert {:error, _} = Webauthn.verify_assertion(a, c)
  end

  test "reports unknown_credential when the row vanishes after the challenge", ctx do
    c = Webauthn.authentication_challenge(:crypto.strong_rand_bytes(32))
    a = build_assertion(c, ctx.raw_id, ctx.priv, 2)
    {:ok, _} = Webauthn.delete(ctx.cred.id)
    assert {:error, :unknown_credential} = Webauthn.verify_assertion(a, c)
  end

  defp enroll(cid, cose, sign_count) do
    %WebauthnCredential{}
    |> Ecto.Changeset.change(%{
      credential_id: cid,
      public_key: :erlang.term_to_binary(cose),
      aaguid: "00000000",
      sign_count: sign_count,
      created_at: System.system_time(:second)
    })
    |> Repo.insert()
  end

  defp build_assertion(challenge, raw_id, priv, sign_count, opts \\ []) do
    origin = opts[:origin] || challenge.origin
    rp_id = opts[:rp_id] || challenge.rp_id

    client_data =
      Jason.encode!(%{
        type: "webauthn.get",
        challenge: Base.url_encode64(challenge.bytes, padding: false),
        origin: origin
      })

    auth_data =
      :crypto.hash(:sha256, rp_id) <> <<0x05>> <> <<sign_count::unsigned-big-integer-size(32)>>

    msg = auth_data <> :crypto.hash(:sha256, client_data)
    sig = :crypto.sign(:ecdsa, :sha256, msg, [priv, :prime256v1])

    %{
      credential_id: Base.url_encode64(raw_id, padding: false),
      authenticator_data: Base.url_encode64(auth_data, padding: false),
      signature: Base.url_encode64(sig, padding: false),
      client_data_json: Base.url_encode64(client_data, padding: false)
    }
  end
end
