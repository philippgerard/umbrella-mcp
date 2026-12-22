defmodule Mcp.Auth.AuthorizationRequests do
  @moduledoc """
  Stages OAuth authorization requests on the public origin and consumes them
  only after a fresh authentication ceremony on the private Console origin.

  Request contents never round-trip through browser fields after staging. A
  passkey requirement is monotonic for the lifetime of a request: if a passkey
  exists at staging or at any later review, that request can never fall back to
  the owner password.
  """
  import Ecto.Query

  alias Mcp.Auth
  alias Mcp.Auth.AuthorizationRequest
  alias Mcp.Auth.Config
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Webauthn

  @request_ttl_seconds 600
  @challenge_ttl_seconds 120
  @max_active_requests 1_024
  @max_code_challenge_bytes 128
  @max_scope_bytes 2_048
  @max_state_bytes 2_048

  @active_statuses ["pending", "prepared"]

  @doc "Validate and persist an opaque, short-lived authorization request."
  def stage(params) when is_map(params) do
    with {:ok, attrs} <- validate(params) do
      Repo.transaction(
        fn ->
          now = Auth.now()
          _ = delete_expired(now)

          with :ok <- revalidate_client(attrs),
               :ok <- ensure_capacity(now) do
            %AuthorizationRequest{}
            |> Ecto.Changeset.change(
              Map.merge(attrs, %{
                id: token(),
                status: "pending",
                passkey_required: Webauthn.enrolled?(),
                expires_at: now + request_ttl_seconds()
              })
            )
            |> Repo.insert!()
          end
        end,
        mode: :immediate
      )
      |> unwrap_transaction()
    end
  end

  def stage(_), do: {:error, :bad_request, "invalid authorization request"}

  @doc "Fetch a live, unresolved request without changing it."
  def get(id) when is_binary(id) do
    if valid_id?(id) do
      case Repo.get(AuthorizationRequest, id) do
        %AuthorizationRequest{status: status, expires_at: expires_at} = row
        when status in @active_statuses and expires_at > 0 ->
          if expires_at > Auth.now(), do: {:ok, row}, else: {:error, :expired}

        %AuthorizationRequest{} ->
          {:error, :resolved}

        nil ->
          {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  def get(_), do: {:error, :not_found}

  @doc "Whether this request must use a passkey at its next approval step."
  def passkey_required?(%AuthorizationRequest{passkey_required: true}), do: true

  def passkey_required?(%AuthorizationRequest{id: id}) do
    # Observing an enrolled passkey is itself a one-way policy transition for
    # this request. The IMMEDIATE lock serializes that observation against
    # concurrent credential removal, closing the enroll-observe-remove-password
    # downgrade race.
    case Repo.transaction(
           fn ->
             case active_row(id, Auth.now()) do
               {:ok, %AuthorizationRequest{passkey_required: true}} ->
                 true

               {:ok, row} ->
                 if Webauthn.enrolled?() do
                   row
                   |> Ecto.Changeset.change(%{passkey_required: true})
                   |> Repo.update!()

                   true
                 else
                   false
                 end

               {:error, _reason} ->
                 true
             end
           end,
           mode: :immediate
         ) do
      {:ok, required?} -> required?
      {:error, _reason} -> true
    end
  end

  @doc "Bind the selected scopes and mint a fresh WebAuthn challenge."
  def prepare_passkey(id, selected_scopes) when is_binary(id) do
    transact_active(id, fn row, now ->
      cond do
        not Webauthn.enrolled?() ->
          {:error, :passkey_unavailable}

        true ->
          challenge = :crypto.strong_rand_bytes(32)

          row
          |> Ecto.Changeset.change(%{
            selected_scope: canonicalize_scopes(selected_scopes, :passkey),
            status: "prepared",
            passkey_required: true,
            challenge: challenge,
            challenge_expires_at: min(row.expires_at, now + challenge_ttl_seconds())
          })
          |> Repo.update!()
      end
    end)
  end

  def prepare_passkey(_, _), do: {:error, :not_found}

  @doc "Verify a row-bound passkey assertion and atomically issue one auth code."
  def confirm_passkey(id, assertion) when is_binary(id) and is_map(assertion) do
    transact_active(id, fn row, now ->
      cond do
        row.status != "prepared" or not is_binary(row.challenge) ->
          {:error, :not_prepared}

        is_nil(row.challenge_expires_at) or row.challenge_expires_at <= now ->
          reset_preparation(row)
          {:error, :challenge_expired}

        not row.passkey_required or not Webauthn.enrolled?() ->
          reset_preparation(row)
          {:error, :passkey_unavailable}

        not valid_client?(row) ->
          reject_invalid_client(row, now)

        true ->
          challenge = Webauthn.authentication_challenge(row.challenge)

          case Webauthn.verify_assertion(assertion, challenge) do
            {:ok, verified} ->
              finalize(row, now, "passkey", verified.credential_id)

            {:error, _reason} ->
              reset_preparation(row)
              {:error, :invalid_assertion}
          end
      end
    end)
  end

  def confirm_passkey(_, _), do: {:error, :invalid_assertion}

  @doc "Use the owner password only while the request has never required a passkey."
  def confirm_password(id, password, selected_scopes) when is_binary(id) do
    transact_active(id, fn row, now ->
      cond do
        row.passkey_required or Webauthn.enrolled?() ->
          {:error, :passkey_required}

        not valid_client?(row) ->
          reject_invalid_client(row, now)

        not Auth.verify_owner(password) ->
          {:error, :invalid_password}

        true ->
          row =
            row
            |> Ecto.Changeset.change(%{
              selected_scope: canonicalize_scopes(selected_scopes, :owner_password)
            })
            |> Repo.update!()

          finalize(row, now, "owner_password", nil)
      end
    end)
  end

  def confirm_password(_, _, _), do: {:error, :invalid_password}

  @doc "Resolve a request as denied without issuing a code."
  def deny(id) when is_binary(id) do
    transact_active(id, fn row, now ->
      row
      |> Ecto.Changeset.change(%{
        status: "denied",
        challenge: nil,
        challenge_expires_at: nil,
        consumed_at: now
      })
      |> Repo.update!()
    end)
  end

  def deny(_), do: {:error, :not_found}

  defp canonicalize_scopes(selected_scopes, factor) do
    selected =
      selected_scopes
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    scopes =
      Config.scopes_supported()
      |> Enum.filter(&MapSet.member?(selected, &1))

    scopes =
      case factor do
        :passkey -> scopes
        :owner_password -> Enum.reject(scopes, &Config.sensitive_scope?/1)
      end

    Enum.join(scopes, " ")
  end

  @doc false
  def delete_expired(now \\ Auth.now()) do
    from(r in AuthorizationRequest, where: r.expires_at <= ^now)
    |> Repo.delete_all()
  end

  defp validate(params) do
    client = Auth.get_client(params["client_id"])
    redirect_uri = params["redirect_uri"]
    state = safe_optional(params["state"], @max_state_bytes)

    cond do
      is_nil(client) ->
        {:error, :bad_request, "unknown client_id"}

      not is_binary(redirect_uri) or not Auth.valid_redirect_uri?(client, redirect_uri) ->
        {:error, :bad_request, "invalid or unregistered redirect_uri"}

      params["response_type"] != "code" ->
        {:error, :redirect, redirect_uri, "unsupported_response_type", state}

      not valid_pkce?(params) ->
        {:error, :redirect, redirect_uri, "invalid_request", state}

      not optional_within?(params["scope"], @max_scope_bytes) or
          not optional_within?(params["state"], @max_state_bytes) ->
        {:error, :redirect, redirect_uri, "invalid_request", nil}

      not valid_resource?(params["resource"]) ->
        {:error, :redirect, redirect_uri, "invalid_target", state}

      true ->
        {:ok,
         %{
           client_id: client.client_id,
           client_name: client.client_name,
           redirect_uri: redirect_uri,
           code_challenge: params["code_challenge"],
           code_challenge_method: "S256",
           requested_scope: params["scope"],
           resource: Config.resource(),
           state: state
         }}
    end
  end

  defp valid_pkce?(params) do
    challenge = params["code_challenge"]

    is_binary(challenge) and challenge != "" and
      byte_size(challenge) <= @max_code_challenge_bytes and
      params["code_challenge_method"] in [nil, "S256"]
  end

  defp valid_resource?(nil), do: true

  defp valid_resource?(resource) when is_binary(resource),
    do: resource in Config.acceptable_audiences()

  defp valid_resource?(_), do: false

  defp optional_within?(nil, _max), do: true
  defp optional_within?(value, max) when is_binary(value), do: byte_size(value) <= max
  defp optional_within?(_, _max), do: false

  defp safe_optional(value, max) when is_binary(value) and byte_size(value) <= max, do: value
  defp safe_optional(_, _max), do: nil

  defp revalidate_client(attrs) do
    case Auth.get_client(attrs.client_id) do
      nil ->
        {:error, :bad_request, "unknown client_id"}

      client ->
        if Auth.valid_redirect_uri?(client, attrs.redirect_uri),
          do: :ok,
          else: {:error, :bad_request, "invalid or unregistered redirect_uri"}
    end
  end

  defp ensure_capacity(now) do
    active =
      from(r in AuthorizationRequest,
        where: r.status in @active_statuses and r.expires_at > ^now,
        select: count(r.id)
      )
      |> Repo.one()

    if active < max_active_requests(), do: :ok, else: {:error, :capacity}
  end

  defp transact_active(id, fun) do
    if valid_id?(id) do
      Repo.transaction(
        fn ->
          now = Auth.now()

          case active_row(id, now) do
            {:ok, row} -> fun.(row, now)
            {:error, reason} -> {:error, reason}
          end
        end,
        mode: :immediate
      )
      |> unwrap_transaction()
    else
      {:error, :not_found}
    end
  end

  defp active_row(id, now) do
    case Repo.get(AuthorizationRequest, id) do
      %AuthorizationRequest{status: status} = row when status in @active_statuses ->
        if row.expires_at > now do
          {:ok, row}
        else
          Repo.delete!(row)
          {:error, :expired}
        end

      %AuthorizationRequest{} ->
        {:error, :resolved}

      nil ->
        {:error, :not_found}
    end
  end

  defp finalize(row, now, method, credential_id) do
    case Auth.get_client(row.client_id) do
      nil ->
        reject_invalid_client(row, now)

      client ->
        if Auth.valid_redirect_uri?(client, row.redirect_uri) do
          code =
            Auth.create_auth_code(%{
              client_id: row.client_id,
              redirect_uri: row.redirect_uri,
              code_challenge: row.code_challenge,
              code_challenge_method: row.code_challenge_method,
              scope: row.selected_scope || "",
              resource: row.resource,
              sub: Config.owner_username()
            })

          consumed =
            row
            |> Ecto.Changeset.change(%{
              status: "consumed",
              challenge: nil,
              challenge_expires_at: nil,
              authentication_method: method,
              credential_id: credential_id,
              consumed_at: now
            })
            |> Repo.update!()

          {:ok, %{code: code, request: consumed, credential_id: credential_id}}
        else
          reject_invalid_client(row, now)
        end
    end
  end

  defp reject_invalid_client(row, now) do
    row
    |> Ecto.Changeset.change(%{
      status: "denied",
      challenge: nil,
      challenge_expires_at: nil,
      consumed_at: now
    })
    |> Repo.update!()

    {:error, :invalid_client}
  end

  defp valid_client?(row) do
    case Auth.get_client(row.client_id) do
      nil -> false
      client -> Auth.valid_redirect_uri?(client, row.redirect_uri)
    end
  end

  defp reset_preparation(row) do
    row
    |> Ecto.Changeset.change(%{
      status: "pending",
      challenge: nil,
      challenge_expires_at: nil
    })
    |> Repo.update!()
  end

  defp request_ttl_seconds,
    do: Application.get_env(:mcp, :oauth_authorization_request_ttl_seconds, @request_ttl_seconds)

  defp challenge_ttl_seconds,
    do:
      Application.get_env(
        :mcp,
        :oauth_authorization_challenge_ttl_seconds,
        @challenge_ttl_seconds
      )

  defp max_active_requests,
    do: Application.get_env(:mcp, :oauth_authorization_max_active, @max_active_requests)

  defp token, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp valid_id?(id) when byte_size(id) == 43 do
    case Base.url_decode64(id, padding: false) do
      {:ok, bytes} -> byte_size(bytes) == 32
      :error -> false
    end
  end

  defp valid_id?(_), do: false

  defp unwrap_transaction({:ok, result})
       when is_tuple(result) and tuple_size(result) >= 2 and elem(result, 0) in [:ok, :error],
       do: result

  defp unwrap_transaction({:ok, result}), do: {:ok, result}
  defp unwrap_transaction({:error, reason}), do: {:error, reason}
end
