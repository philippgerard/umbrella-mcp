defmodule Mcp.Health.Whoop.Client do
  @moduledoc """
  Minimal Whoop v2 API client (ported from the earlier TypeScript server): bearer auth with
  serialized expiry refresh + a one-shot refresh-and-retry on 401, and cursor
  pagination over a collection. The basic profile read anchors normalized
  evidence to a stable account identity. HTTP reads are injectable for tests;
  refresh runs through `Mcp.Health.OAuth` (also injectable).
  """
  require Logger

  alias Mcp.Health.{Providers, OAuth}

  @api_base "https://api.prod.whoop.com/developer/v2"

  @doc """
  Fetch ALL records of a collection across pages. `resource` is the path
  (e.g. "/cycle", "/activity/workout"); `params` carries `start`/`end` ISO + limit.
  Returns `{:ok, [record_maps]}` | `{:error, error_map}`.
  """
  def list_all(resource, params), do: paginate(resource, params, [], nil)

  @doc false
  def get_basic_profile do
    case Application.get_env(:mcp, :whoop_profile_get) do
      getter when is_function(getter, 0) -> getter.()
      _ -> get(@api_base <> "/user/profile/basic")
    end
  end

  @doc false
  def prepare_access_token do
    if Providers.refresh_blocked?(:whoop) do
      reauthorization_state_error(Providers.refresh_state(:whoop))
    else
      case Providers.load_tokens(:whoop) do
        nil ->
          error(
            :configuration,
            "Whoop is not connected. Link it on the Data Sources page.",
            retryable: false
          )

        tokens ->
          if unexpired?(tokens) do
            {:ok, tokens.access_token}
          else
            refresh_access_token()
          end
      end
    end
  end

  defp paginate(resource, params, acc, next_token) do
    case get(@api_base <> resource <> build_query(params, next_token)) do
      {:ok, %{"records" => records} = page} ->
        acc = acc ++ List.wrap(records)

        case page["next_token"] do
          nt when is_binary(nt) and nt != "" -> paginate(resource, params, acc, nt)
          _ -> {:ok, acc}
        end

      {:ok, _other} ->
        {:ok, acc}

      {:error, _} = err ->
        err
    end
  end

  # GET with bearer auth; one serialized refresh-and-retry on 401.
  defp get(url, retry_on_401 \\ true) do
    with {:ok, token} <- prepare_access_token() do
      case api_get(url, token) do
        {:ok, 401, _body} when retry_on_401 ->
          case refresh_access_token(token) do
            {:ok, _t} -> get(url, false)
            {:error, _} = err -> err
          end

        {:ok, 204, _body} ->
          {:ok, %{"records" => []}}

        {:ok, status, body} when status in 200..299 ->
          case Jason.decode(body) do
            {:ok, json} ->
              {:ok, json}

            _ ->
              error(:decode, "WHOOP returned malformed JSON",
                retryable: false,
                status: status
              )
          end

        {:ok, status, _body} when status in [401, 403] ->
          error(
            :authentication,
            "WHOOP authentication failed (HTTP #{status}). Re-link Whoop on Data Sources.",
            retryable: false,
            status: status
          )

        {:ok, status, _body} ->
          error(:http, "WHOOP request returned HTTP #{status}",
            retryable: retryable_http_status?(status),
            status: status
          )

        {:error, _reason} ->
          error(:transport, "WHOOP request transport failed", retryable: true)

        _other ->
          error(:transport, "WHOOP request returned an invalid transport response",
            retryable: true
          )
      end
    end
  end

  defp refresh_access_token(rejected_access_token \\ nil) do
    case Providers.with_token_lock(:whoop, fn -> refresh_locked(rejected_access_token) end) do
      :aborted ->
        error(:refresh_lock, "Whoop token refresh lock could not be acquired", retryable: true)

      result ->
        result
    end
  end

  defp refresh_locked(rejected_access_token) do
    case Providers.load_tokens(:whoop) do
      nil ->
        error(:configuration, "Whoop is not connected.", retryable: false)

      tokens ->
        cond do
          reusable_after_lock?(tokens, rejected_access_token) ->
            {:ok, tokens.access_token}

          tokens.refresh_token in [nil, ""] ->
            error(
              :authentication,
              "Whoop has no refresh token. Re-link Whoop on Data Sources.",
              retryable: false
            )

          true ->
            perform_refresh(tokens.refresh_token)
        end
    end
  end

  defp perform_refresh(refresh_token) do
    case Providers.begin_refresh_attempt(:whoop, refresh_token) do
      {:ok, attempt_id} ->
        perform_started_refresh(refresh_token, attempt_id)

      {:error, :stale} ->
        use_newer_stored_token(refresh_token, nil)

      {:error, :in_progress} ->
        error(
          :refresh_lock,
          "Another Whoop token refresh is still in progress",
          retryable: true
        )

      {:error, {:reauthorization_required, reason}} ->
        # An abandoned in-flight attempt whose lease expired is quarantined here
        # rather than in finish_refresh_failure/3, and it is exactly the
        # crash-or-deploy-overlap case, so it needs the same warning.
        log_quarantine(reason)
        reauthorization_state_error(reason)

      {:error, _reason} ->
        error(
          :storage,
          "Whoop token refresh could not establish durable replay protection",
          retryable: true
        )
    end
  end

  defp perform_started_refresh(refresh_token, attempt_id) do
    case OAuth.refresh(:whoop, refresh_token) do
      {:ok, newset} ->
        persist_rotated_tokens(refresh_token, attempt_id, newset)

      {:error, %{kind: _kind} = oauth_error} ->
        handle_oauth_refresh_error(refresh_token, attempt_id, oauth_error)

      {:error, message} when is_binary(message) ->
        handle_oauth_refresh_error(refresh_token, attempt_id, message)
    end
  end

  defp persist_rotated_tokens(refresh_token, attempt_id, newset) do
    if valid_rotated_token_set?(refresh_token, newset) do
      rotator =
        Application.get_env(:mcp, :whoop_token_rotator, &Providers.complete_refresh/4)

      case rotator.(:whoop, refresh_token, attempt_id, newset) do
        {:ok, _stored} ->
          {:ok, newset.access_token}

        {:error, :stale} ->
          use_newer_stored_token(refresh_token, attempt_id)

        {:error, _reason} ->
          terminal_storage_error(refresh_token, attempt_id)
      end
    else
      finish_refresh_failure(
        refresh_token,
        attempt_id,
        %{kind: :oauth_response, status: 200}
      )
    end
  end

  defp handle_oauth_refresh_error(refresh_token, attempt_id, oauth_error) do
    case newer_stored_token(refresh_token) do
      {:ok, access_token} ->
        Providers.clear_refresh_attempt(:whoop, refresh_token, attempt_id)
        {:ok, access_token}

      :none ->
        finish_refresh_failure(refresh_token, attempt_id, oauth_error)
    end
  end

  defp finish_refresh_failure(refresh_token, attempt_id, oauth_error) do
    client_error = oauth_refresh_error(oauth_error)

    case refresh_failure_disposition(oauth_error) do
      :retry ->
        case Providers.clear_refresh_attempt(:whoop, refresh_token, attempt_id) do
          :ok -> {:error, Map.put(client_error, :retryable, true)}
          _ -> terminal_storage_error(refresh_token, attempt_id)
        end

      {:reauthorize, reason} ->
        case Providers.require_reauthorization(:whoop, refresh_token, attempt_id, reason) do
          :stale ->
            use_newer_stored_token(refresh_token, attempt_id)

          _ ->
            log_quarantine(reason)
            {:error, require_reauthorization_error(client_error, reason)}
        end

      :terminal ->
        case Providers.clear_refresh_attempt(:whoop, refresh_token, attempt_id) do
          :ok -> {:error, Map.put(client_error, :retryable, false)}
          _ -> terminal_storage_error(refresh_token, attempt_id)
        end
    end
  end

  defp terminal_storage_error(refresh_token, attempt_id) do
    Providers.require_reauthorization(
      :whoop,
      refresh_token,
      attempt_id,
      :rotation_persistence_failed
    )

    log_quarantine(:rotation_persistence_failed)

    error(
      :storage,
      "Whoop may have rotated its token, but the new token state could not be committed. Re-link Whoop on Data Sources.",
      retryable: false,
      code: "rotation_persistence_failed"
    )
  end

  defp use_newer_stored_token(refresh_token, attempt_id) do
    case newer_stored_token(refresh_token) do
      {:ok, access_token} ->
        if is_binary(attempt_id) do
          Providers.clear_refresh_attempt(:whoop, refresh_token, attempt_id)
        end

        {:ok, access_token}

      :none ->
        case Providers.load_tokens(:whoop) do
          nil ->
            error(:configuration, "Whoop was disconnected while refreshing its token",
              retryable: false
            )

          _tokens ->
            error(
              :storage,
              "Whoop token state changed while persisting a refresh. Re-link Whoop on Data Sources.",
              retryable: false
            )
        end
    end
  end

  defp newer_stored_token(refresh_token) do
    case Providers.load_tokens(:whoop) do
      %{refresh_token: stored_refresh_token} = tokens
      when stored_refresh_token != refresh_token ->
        if unexpired?(tokens), do: {:ok, tokens.access_token}, else: :none

      _ ->
        :none
    end
  end

  defp unexpired?(tokens) do
    is_binary(tokens.access_token) and tokens.access_token != "" and
      is_integer(tokens.expires_at) and tokens.expires_at > Providers.now_ms()
  end

  defp valid_rotated_token_set?(
         old_refresh_token,
         %{access_token: access_token, refresh_token: refresh_token, expires_at: expires_at}
       ) do
    is_binary(access_token) and access_token != "" and
      is_binary(refresh_token) and refresh_token != "" and refresh_token != old_refresh_token and
      is_integer(expires_at) and expires_at > Providers.now_ms()
  end

  defp valid_rotated_token_set?(_old_refresh_token, _newset), do: false

  defp reusable_after_lock?(tokens, nil), do: unexpired?(tokens)

  defp reusable_after_lock?(tokens, rejected_access_token),
    do: tokens.access_token != rejected_access_token and unexpired?(tokens)

  defp refresh_failure_disposition(%{kind: :oauth_transport}),
    do: {:reauthorize, :rotation_outcome_unknown}

  defp refresh_failure_disposition(%{kind: :oauth_response}),
    do: {:reauthorize, :rotation_outcome_unknown}

  defp refresh_failure_disposition(%{kind: :oauth_http} = oauth_error) do
    code = Map.get(oauth_error, :oauth_error) || Map.get(oauth_error, :code)
    status = Map.get(oauth_error, :status)

    cond do
      code in [:server_error, :temporarily_unavailable, "server_error", "temporarily_unavailable"] ->
        :retry

      code in [:invalid_request, :invalid_grant, "invalid_request", "invalid_grant"] ->
        {:reauthorize, :refresh_rejected}

      # Preserve availability for explicit request-timeout and rate-limit
      # responses. The next bounded worker attempt either recovers or reaches the
      # provider's authoritative rejection path below.
      status in [408, 429] ->
        :retry

      # The token endpoint itself answered, having received the request, and may
      # have rotated before failing. This is the genuine ambiguity the quarantine
      # exists for, so it stays.
      status == 500 ->
        {:reauthorize, :rotation_outcome_unknown}

      # A non-500 5xx is still ambiguous: an intermediary can lose the response
      # after WHOOP has rotated the token. Bounded retry preserves recovery when
      # the request was not applied; if it was, the provider rejects the burned
      # token on the next attempt and the connection enters reauthorization.
      is_integer(status) and status in 500..599 ->
        :retry

      true ->
        :terminal
    end
  end

  defp refresh_failure_disposition(message) when is_binary(message),
    do: message |> oauth_refresh_error() |> refresh_failure_disposition()

  defp refresh_failure_disposition(_oauth_error), do: :terminal

  defp require_reauthorization_error(client_error, :refresh_rejected) do
    message =
      case client_error.code do
        "invalid_grant" ->
          "Whoop rejected the refresh token. Re-link Whoop on Data Sources."

        _ ->
          "Whoop rejected the stored refresh state. Re-link Whoop on Data Sources."
      end

    client_error
    |> Map.put(:message, message)
    |> Map.put(:retryable, false)
    |> Map.put_new(:code, "refresh_rejected")
  end

  defp require_reauthorization_error(client_error, :rotation_outcome_unknown) do
    client_error
    |> Map.put(
      :message,
      "Whoop may have rotated its one-use token, but the response was not safely committed. Re-link Whoop on Data Sources."
    )
    |> Map.put(:retryable, false)
    |> Map.put(:code, "rotation_outcome_unknown")
  end

  defp require_reauthorization_error(client_error, :rotation_persistence_failed) do
    client_error
    |> Map.put(
      :message,
      "Whoop may have rotated its token, but the new token state could not be committed. Re-link Whoop on Data Sources."
    )
    |> Map.put(:retryable, false)
    |> Map.put(:code, "rotation_persistence_failed")
  end

  # Logged where a quarantine is established, not where one is observed: the
  # scheduled worker self-gates on refresh_blocked?/1 from that point on and
  # stops recording runs entirely, so without this the only remaining symptom is
  # a last_run_at that quietly stops moving while the schedule still claims a
  # 15-minute cadence.
  defp log_quarantine(reason) do
    Logger.warning(
      "Whoop refresh quarantined (#{refresh_state_reason(reason)}); scheduled sync is " <>
        "gated until Whoop is re-linked on Data Sources"
    )
  end

  defp reauthorization_state_error(state_or_reason) do
    reason = refresh_state_reason(state_or_reason)

    message =
      case reason do
        :refresh_rejected ->
          "Whoop cannot renew this connection with the stored refresh token. Re-link Whoop on Data Sources."

        :rotation_persistence_failed ->
          "Whoop token rotation could not be committed safely. Re-link Whoop on Data Sources."

        :rotation_outcome_unknown ->
          "A prior Whoop token rotation has an unknown outcome. Re-link Whoop on Data Sources."
      end

    error(:authentication, message,
      retryable: false,
      code: Atom.to_string(reason)
    )
  end

  defp refresh_state_reason(%{reason: reason}), do: refresh_state_reason(reason)
  defp refresh_state_reason(:refresh_rejected), do: :refresh_rejected
  defp refresh_state_reason("refresh_rejected"), do: :refresh_rejected
  defp refresh_state_reason(:rotation_persistence_failed), do: :rotation_persistence_failed
  defp refresh_state_reason("rotation_persistence_failed"), do: :rotation_persistence_failed
  defp refresh_state_reason(_reason), do: :rotation_outcome_unknown

  defp oauth_refresh_error(%{
         kind: :oauth_http,
         status: status,
         oauth_error: oauth_error
       }) do
    retryable =
      cond do
        oauth_error in [:temporarily_unavailable, :server_error] ->
          true

        oauth_error in [
          :invalid_request,
          :invalid_client,
          :invalid_grant,
          :unauthorized_client,
          :unsupported_grant_type,
          :invalid_scope
        ] ->
          false

        true ->
          false
      end

    %{
      kind: :oauth_http,
      message: oauth_http_message(status, oauth_error),
      retryable: retryable,
      status: status,
      code: oauth_error && Atom.to_string(oauth_error)
    }
  end

  defp oauth_refresh_error(%{kind: :oauth_transport}) do
    %{
      kind: :oauth_transport,
      message: "Whoop OAuth token refresh request failed",
      retryable: false,
      status: nil,
      code: nil
    }
  end

  defp oauth_refresh_error(%{kind: :oauth_response, status: status}) do
    %{
      kind: :oauth_response,
      message: "Whoop OAuth token refresh returned an invalid response",
      retryable: false,
      status: status,
      code: nil
    }
  end

  defp oauth_refresh_error(message) do
    status = http_status(message)

    cond do
      is_integer(status) ->
        %{
          kind: :oauth_http,
          message: "Whoop OAuth token refresh returned HTTP #{status}",
          retryable: false,
          status: status,
          code: nil
        }

      String.contains?(message, "endpoint failed") ->
        %{
          kind: :oauth_transport,
          message: "Whoop OAuth token refresh request failed",
          retryable: false,
          status: nil,
          code: nil
        }

      true ->
        %{
          kind: :oauth_response,
          message:
            "Whoop OAuth token refresh returned an invalid token response. Re-link Whoop on Data Sources.",
          retryable: false,
          status: nil,
          code: nil
        }
    end
  end

  defp oauth_http_message(_status, :invalid_grant),
    do: "Whoop rejected the refresh token. Re-link Whoop on Data Sources."

  defp oauth_http_message(_status, :invalid_client),
    do: "Whoop rejected the configured OAuth client credentials"

  defp oauth_http_message(_status, oauth_error)
       when oauth_error in [
              :invalid_request,
              :invalid_scope,
              :unauthorized_client,
              :unsupported_grant_type
            ],
       do: "Whoop rejected the OAuth refresh request"

  defp oauth_http_message(status, _oauth_error) when is_integer(status),
    do: "Whoop OAuth token refresh returned HTTP #{status}"

  defp oauth_http_message(_status, _oauth_error),
    do: "Whoop OAuth token refresh request failed"

  defp retryable_http_status?(status),
    do: status in [408, 429] or status in 500..599

  defp http_status(message) do
    case Regex.run(~r/HTTP\s+(\d{3})/, message) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp error(kind, message, opts) do
    {:error,
     %{
       kind: kind,
       message: message,
       retryable: Keyword.fetch!(opts, :retryable),
       status: Keyword.get(opts, :status),
       code: Keyword.get(opts, :code)
     }}
  end

  defp build_query(params, next_token) do
    q = %{
      "start" => params.start,
      "end" => params.end,
      "limit" => to_string(params[:limit] || 25)
    }

    q = if next_token, do: Map.put(q, "nextToken", next_token), else: q
    "?" <> URI.encode_query(q)
  end

  # ── injectable HTTP ─────────────────────────────────────────────────────────────

  defp api_get(url, token) do
    getter = Application.get_env(:mcp, :whoop_api_get, &__MODULE__.default_get/2)
    getter.(url, token)
  end

  @doc false
  def default_get(url, token) do
    req = Finch.build(:get, url, [{"authorization", "Bearer " <> token}])

    case Finch.request(req, Mcp.Finch, receive_timeout: 20_000) do
      {:ok, %Finch.Response{status: s, body: b}} -> {:ok, s, b}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end
end
