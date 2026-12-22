defmodule McpWeb.WebauthnSupport do
  @moduledoc false

  alias Mcp.Auth.WebauthnCredential
  alias Mcp.Repos.Auth, as: Repo

  def enroll_signing_key!(opts \\ []) do
    sign_count = Keyword.get(opts, :sign_count, 0)
    {public_key, private_key} = :crypto.generate_key(:ecdh, :prime256v1)
    <<0x04, x::binary-size(32), y::binary-size(32)>> = public_key
    cose = %{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}
    raw_id = :crypto.strong_rand_bytes(16)
    credential_id = Base.url_encode64(raw_id, padding: false)

    credential =
      Repo.insert!(%WebauthnCredential{
        credential_id: credential_id,
        public_key: :erlang.term_to_binary(cose),
        aaguid: "00000000",
        sign_count: sign_count,
        created_at: System.system_time(:second)
      })

    %{
      credential: credential,
      credential_id: credential_id,
      raw_id: raw_id,
      private_key: private_key
    }
  end

  def signed_assertion(challenge, raw_id, private_key, sign_count) do
    client_data =
      Jason.encode!(%{
        type: "webauthn.get",
        challenge: Base.url_encode64(challenge.bytes, padding: false),
        origin: challenge.origin
      })

    authenticator_data =
      :crypto.hash(:sha256, challenge.rp_id) <>
        <<0x05>> <> <<sign_count::unsigned-big-integer-size(32)>>

    signature =
      :crypto.sign(
        :ecdsa,
        :sha256,
        authenticator_data <> :crypto.hash(:sha256, client_data),
        [private_key, :prime256v1]
      )

    %{
      "credential_id" => Base.url_encode64(raw_id, padding: false),
      "authenticator_data" => Base.url_encode64(authenticator_data, padding: false),
      "signature" => Base.url_encode64(signature, padding: false),
      "client_data_json" => Base.url_encode64(client_data, padding: false)
    }
  end
end
