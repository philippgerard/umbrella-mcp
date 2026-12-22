defmodule Mcp.Webauthn do
  @moduledoc """
  Owner passkey (WebAuthn) enrollment + storage (§13.2). Wraps the `Wax` library
  for registration verification and persists credentials in the Auth repo
  (oauth.db). Single owner ⇒ a constant user handle; the unique key is the
  credential id. The origin/`rp_id` derive from the Console origin
  (`console.<tailnet>.ts.net`), so passkeys are bound to that stable name.

  Registration (this module) is the prerequisite for the §13.5 approval ceremony;
  the assertion path reuses `allow_credentials/0` + the row-derived challenge
  (`Wax.new_authentication_challenge(bytes: ...)`).
  """
  import Ecto.Query
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Auth.WebauthnCredential, as: Cred

  @pub_key_cred_params [
    %{type: "public-key", alg: -7},
    %{type: "public-key", alg: -257}
  ]

  # ── origin / rp_id (bound to the Console name) ───────────────────────────────

  def origin, do: Mcp.Approvals.console_origin()
  def rp_id, do: URI.parse(origin()).host || "localhost"

  @doc "Stable per-owner user handle (single user) — 32 bytes."
  def user_handle, do: :crypto.hash(:sha256, "mcp-console-owner")

  # ── enrolled credentials ─────────────────────────────────────────────────────

  def list, do: Repo.all(from(c in Cred, order_by: [asc: c.id]))
  def count, do: Repo.aggregate(Cred, :count, :id)
  def enrolled?, do: count() > 0
  def get(id), do: Repo.get(Cred, id)
  def get_by_credential_id(cid), do: Repo.get_by(Cred, credential_id: cid)

  @doc """
  Serializes the final passkey-enrollment write with operations whose authority
  depends on whether any passkey is enrolled.

  Callers must perform the enrollment-state check and the corresponding
  bootstrap mutation or staged action inside this function. That makes the
  first enrolled passkey the exact boundary after which step-up is required.
  """
  def with_enrollment_lock(fun) when is_function(fun, 0) do
    :global.trans({{__MODULE__, :enrollment_transition}, self()}, fun)
  end

  def delete(id) do
    case Repo.get(Cred, id) do
      nil -> {:error, :not_found}
      cred -> Repo.delete(cred)
    end
  end

  @doc "Delete EVERY enrolled credential (break-glass recovery, `Mcp.Recovery`). Returns the count."
  def delete_all do
    {n, _} = Repo.delete_all(Cred)
    n
  end

  @doc "[{raw_credential_id, cose_key}] for Wax.new_authentication_challenge/authenticate."
  def allow_credentials do
    Enum.map(list(), fn c -> {b64_decode(c.credential_id), load_cose(c)} end)
  end

  def load_cose(%Cred{public_key: bin}), do: :erlang.binary_to_term(bin, [:safe])

  # ── registration ceremony ────────────────────────────────────────────────────

  @doc "A fresh registration `%Wax.Challenge{}`; keep it in the LiveView assigns."
  def registration_challenge do
    Wax.new_registration_challenge(
      origin: origin(),
      rp_id: rp_id(),
      attestation: "none",
      trusted_attestation_types: [:none, :basic, :self, :uncertain],
      user_verification: "preferred",
      timeout: 120_000
    )
  end

  @doc """
  The `publicKey` options the browser's navigator.credentials.create() needs.
  `:attachment` ("platform" | "cross-platform") pins the authenticator kind —
  "cross-platform" drives the roaming-security-key / other-device flow directly
  (so a platform passkey provider doesn't intercept the ceremony).
  """
  def creation_options(%Wax.Challenge{} = challenge, owner_name, opts \\ []) do
    selection =
      %{userVerification: "preferred", residentKey: "preferred"}
      |> maybe_put_attachment(opts[:attachment])

    %{
      challenge: b64_encode(challenge.bytes),
      rp: %{id: rp_id(), name: "MCP Console"},
      user: %{
        id: b64_encode(user_handle()),
        name: owner_name,
        displayName: owner_name
      },
      pubKeyCredParams: @pub_key_cred_params,
      timeout: 120_000,
      attestation: "none",
      authenticatorSelection: selection,
      excludeCredentials: Enum.map(list(), & &1.credential_id)
    }
  end

  defp maybe_put_attachment(sel, a) when a in ["platform", "cross-platform"],
    do: Map.put(sel, :authenticatorAttachment, a)

  defp maybe_put_attachment(sel, _), do: sel

  @doc """
  Verify a registration response (base64url attestationObject + clientDataJSON)
  against the staged challenge, then store the credential under the explicitly
  bound registration mode. A bootstrap completion is rejected if another
  passkey won the enrollment race before this final write.

  Returns `{:ok, cred}` | `{:error, reason}`.
  """
  def verify_and_store_registration(
        attestation_b64,
        client_data_b64,
        %Wax.Challenge{} = challenge,
        label,
        mode
      )
      when mode in [:bootstrap, :step_up] do
    with {:ok, attestation} <- b64_decode_safe(attestation_b64),
         {:ok, client_data} <- b64_decode_safe(client_data_b64),
         {:ok, {auth_data, _result}} <- safe_register(attestation, client_data, challenge) do
      acd = auth_data.attested_credential_data
      cid = b64_encode(acd.credential_id)

      with_enrollment_lock(fn ->
        cond do
          mode == :bootstrap and enrolled?() ->
            {:error, :bootstrap_closed}

          get_by_credential_id(cid) ->
            {:error, :already_registered}

          true ->
            %Cred{}
            |> Ecto.Changeset.change(%{
              credential_id: cid,
              public_key: :erlang.term_to_binary(acd.credential_public_key),
              aaguid: Base.encode16(acd.aaguid || <<>>, case: :lower),
              sign_count: auth_data.sign_count || 0,
              label: clean_label(label),
              transports: nil,
              created_at: System.system_time(:second)
            })
            |> Repo.insert()
        end
      end)
    else
      {:error, %_{} = e} -> {:error, Exception.message(e)}
      {:error, reason} -> {:error, reason}
    end
  end

  def verify_and_store_registration(
        _attestation_b64,
        _client_data_b64,
        %Wax.Challenge{},
        _label,
        _mode
      ),
      do: {:error, :invalid_registration_mode}

  def verify_and_store_registration(_attestation, _client_data, %Wax.Challenge{}, _label),
    do: {:error, :missing_registration_mode}

  @doc "Persist a bumped sign_count + last-used (call after a successful assertion)."
  def touch(%Cred{} = cred, new_sign_count) do
    cred
    |> Ecto.Changeset.change(%{
      sign_count: new_sign_count,
      last_used_at: System.system_time(:second)
    })
    |> Repo.update()
  end

  # ── assertion ceremony (§13.5 approval gate) ─────────────────────────────────

  @doc """
  A `%Wax.Challenge{}` for an approval assertion whose challenge bytes are SUPPLIED
  (the §13.5.1 row-derived `HMAC(secret, id‖sha‖nonce)`), not random — so the
  authenticator signs exactly the staged action's challenge. UV required.
  """
  def authentication_challenge(challenge_bytes) when is_binary(challenge_bytes) do
    Wax.new_authentication_challenge(
      origin: origin(),
      rp_id: rp_id(),
      user_verification: "required",
      allow_credentials: allow_credentials(),
      bytes: challenge_bytes
    )
  end

  @doc "The `publicKey` options for navigator.credentials.get()."
  def assertion_options(%Wax.Challenge{} = challenge) do
    %{
      challenge: b64_encode(challenge.bytes),
      rpId: rp_id(),
      userVerification: "required",
      timeout: 120_000,
      allowCredentials: Enum.map(list(), &%{type: "public-key", id: &1.credential_id})
    }
  end

  @doc """
  Verify a navigator.credentials.get() assertion (base64url fields) against the
  challenge. Runs Wax.authenticate (signature + UV + challenge/origin/rp_id), then
  bumps the stored sign_count. Returns `{:ok, %{credential_id, client_data_json}}`
  — the shape `Mcp.Approvals.confirm/2` re-checks independently.
  """
  def verify_assertion(%{} = a, %Wax.Challenge{} = challenge) do
    with {:ok, cred_id} <- b64_decode_safe(a[:credential_id]),
         {:ok, auth_data} <- b64_decode_safe(a[:authenticator_data]),
         {:ok, sig} <- b64_decode_safe(a[:signature]),
         {:ok, client_data} <- b64_decode_safe(a[:client_data_json]),
         {:ok, ad} <- safe_authenticate(cred_id, auth_data, sig, client_data, challenge) do
      cid = b64_encode(cred_id)

      case get_by_credential_id(cid) do
        nil ->
          {:error, :unknown_credential}

        cred ->
          case sign_count_ok?(cred.sign_count, ad.sign_count) do
            :ok ->
              touch(cred, ad.sign_count) &&
                {:ok, %{credential_id: cid, client_data_json: client_data}}

            :regression ->
              {:error, :sign_count_regression}
          end
      end
    end
  end

  # Cloned-authenticator detection (WebAuthn SHOULD): the signature counter must
  # strictly increase across uses. Authenticators that do not implement a counter
  # (e.g. synced platform passkeys) report 0 every time — accept that 0/0 case;
  # otherwise a non-increasing counter signals a clone/replay and is rejected.
  defp sign_count_ok?(stored, new) do
    cond do
      new == 0 and stored == 0 -> :ok
      new > stored -> :ok
      true -> :regression
    end
  end

  defp safe_authenticate(cred_id, auth_data, sig, client_data, challenge) do
    Wax.authenticate(cred_id, auth_data, sig, client_data, challenge, allow_credentials())
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, val -> {:error, {kind, val}}
  end

  # ── helpers ──────────────────────────────────────────────────────────────────

  # Wax can raise (not just return {:error, _}) on malformed client data /
  # attestation — never let browser/garbage input crash the caller.
  defp safe_register(attestation, client_data, challenge) do
    Wax.register(attestation, client_data, challenge)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, val -> {:error, {kind, val}}
  end

  defp clean_label(nil), do: nil

  defp clean_label(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      t -> String.slice(t, 0, 80)
    end
  end

  defp b64_encode(bin), do: Base.url_encode64(bin, padding: false)
  defp b64_decode(s), do: Base.url_decode64!(s, padding: false)

  defp b64_decode_safe(s) do
    case Base.url_decode64(s, padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :bad_base64}
    end
  end
end
