defmodule Mcp.Health.Withings.Client do
  @moduledoc """
  Minimal Withings API client (ported from the earlier TypeScript server): form POSTs with bearer
  auth, the Withings `{status, body}` envelope (status 0 = ok; 401/601 ⇒ refresh
  and retry once), and offset pagination for getmeas + sleep getsummary. HTTP POST
  is injectable (`:withings_api_post`) for tests. Every resource call requires a
  durable OAuth-account binding, and refresh may rotate tokens only for that same
  identity.
  """
  alias Mcp.Health.{Providers, OAuth}
  alias Mcp.Health.Withings.SourceIdentity

  @api_base "https://wbsapi.withings.net"
  @refresh_skew_ms 60_000

  # The meastypes we request from getmeas. Anything else still lands in
  # vital_measurements kind='other' via the sync's bucket step.
  @requested_meastypes [1, 6, 5, 8, 76, 77, 88, 9, 10, 11, 12, 71, 73, 54]
  @sleep_fields "total_sleep_time,asleepduration,total_timeinbed,sleep_efficiency,sleep_score,hr_average,durationtosleep,wakeupcount,out_of_bed_count,deepsleepduration,lightsleepduration,remsleepduration"

  @doc "All measure groups over [startdate_s, enddate_s] (epoch seconds). {:ok, [grp]} | {:error, msg}."
  def get_measures(startdate_s, enddate_s) do
    form = %{
      "action" => "getmeas",
      "meastypes" => Enum.join(@requested_meastypes, ","),
      "category" => "1",
      "startdate" => to_string(startdate_s),
      "enddate" => to_string(enddate_s)
    }

    paginate("/measure", form, "measuregrps", [], nil)
  end

  @doc "All measure groups created or modified after `lastupdate_s`."
  def get_measures_since(lastupdate_s) when is_integer(lastupdate_s) and lastupdate_s >= 0 do
    form = %{
      "action" => "getmeas",
      "meastypes" => Enum.join(@requested_meastypes, ","),
      "category" => "1",
      "lastupdate" => to_string(lastupdate_s)
    }

    paginate("/measure", form, "measuregrps", [], nil)
  end

  @doc "All sleep summaries over [start_ymd, end_ymd] (YYYY-MM-DD). {:ok, [summary]} | {:error, msg}."
  def get_sleep_summaries(start_ymd, end_ymd) do
    form = %{
      "action" => "getsummary",
      "startdateymd" => start_ymd,
      "enddateymd" => end_ymd,
      "data_fields" => @sleep_fields
    }

    paginate("/v2/sleep", form, "series", [], nil)
  end

  @doc "All sleep summaries created or modified after `lastupdate_s`."
  def get_sleep_summaries_since(lastupdate_s)
      when is_integer(lastupdate_s) and lastupdate_s >= 0 do
    form = %{
      "action" => "getsummary",
      "lastupdate" => to_string(lastupdate_s),
      "data_fields" => @sleep_fields
    }

    paginate("/v2/sleep", form, "series", [], nil)
  end

  @doc false
  def prepare_source_identity do
    case Providers.load_tokens(:withings) do
      nil ->
        {:error, "Withings is not connected — link it on the Data Sources page."}

      _tokens ->
        case Providers.authorization_connection_id(:withings) do
          connection_id when is_binary(connection_id) ->
            if SourceIdentity.valid_connection_id?(connection_id),
              do: {:ok, connection_id},
              else: missing_source_identity()

          _ ->
            missing_source_identity()
        end
    end
  end

  defp paginate(path, form, key, acc, offset),
    do: paginate(path, form, key, acc, offset, MapSet.new())

  defp paginate(path, form, key, acc, offset, seen_offsets) do
    form = if offset, do: Map.put(form, "offset", to_string(offset)), else: form

    case post(path, form) do
      {:ok, body} when is_map(body) ->
        acc = acc ++ page_items(body, key)

        case next_page_offset(body, offset, seen_offsets) do
          :done ->
            {:ok, acc}

          {:next, next_offset} ->
            paginate(
              path,
              form,
              key,
              acc,
              next_offset,
              MapSet.put(seen_offsets, next_offset)
            )

          {:error, reason} ->
            {:error, "Withings #{path} pagination failed: #{reason}"}
        end

      {:error, _} = err ->
        err
    end
  end

  defp next_page_offset(%{"more" => more}, _current, _seen)
       when more in [0, false],
       do: :done

  defp next_page_offset(%{"more" => more} = body, current, seen)
       when more in [1, true] do
    case body["offset"] do
      next when is_integer(next) and next >= 0 ->
        cond do
          MapSet.member?(seen, next) -> {:error, "repeated offset"}
          is_integer(current) and next <= current -> {:error, "non-advancing offset"}
          true -> {:next, next}
        end

      _ ->
        {:error, "missing or invalid offset"}
    end
  end

  defp next_page_offset(body, _current, _seen) do
    if is_nil(body["more"]), do: :done, else: {:error, "invalid more flag"}
  end

  defp page_items(body, key) do
    timezone = body["timezone"]

    body[key]
    |> List.wrap()
    |> Enum.map(fn
      item when is_map(item) and is_binary(timezone) and timezone != "" ->
        Map.put_new(item, "timezone", timezone)

      item ->
        item
    end)
  end

  # POST form; unwrap the {status, body} envelope; refresh+retry once on 401/601.
  defp post(path, form, retry_on_token \\ true) do
    with {:ok, _connection_id} <- prepare_source_identity(),
         {:ok, token} <- valid_access_token() do
      case api_post(@api_base <> path, form, token) do
        {:ok, 200, raw} ->
          case Jason.decode(raw) do
            {:ok, %{"status" => 0, "body" => body}} ->
              {:ok, body}

            {:ok, %{"status" => s}} when s in [401, 601] and retry_on_token ->
              case force_refresh(token) do
                {:ok, _t} -> post(path, form, false)
                {:error, _} = err -> err
              end

            {:ok, %{"status" => s} = m} ->
              {:error, "Withings #{path} status=#{s} #{m["error"]}"}

            _ ->
              {:error, "Withings #{path} returned malformed JSON"}
          end

        {:ok, status, raw} ->
          {:error, "Withings #{path} -> HTTP #{status}: #{String.slice(to_string(raw), 0, 200)}"}

        {:error, reason} ->
          {:error, "Withings #{path} failed: #{inspect(reason)}"}
      end
    end
  end

  defp valid_access_token do
    case Providers.load_tokens(:withings) do
      nil ->
        {:error, "Withings is not connected — link it on the Data Sources page."}

      t ->
        if is_integer(t.expires_at) and t.expires_at > Providers.now_ms() + @refresh_skew_ms do
          {:ok, t.access_token}
        else
          force_refresh()
        end
    end
  end

  defp force_refresh(rejected_access_token \\ nil) do
    case Providers.with_token_lock(
           :withings,
           fn -> refresh_locked(rejected_access_token) end
         ) do
      :aborted -> {:error, "Withings token refresh lock could not be acquired."}
      result -> result
    end
  end

  defp refresh_locked(rejected_access_token) do
    case Providers.load_tokens(:withings) do
      nil ->
        {:error, "Withings is not connected."}

      t ->
        if reusable_after_lock?(t, rejected_access_token) do
          {:ok, t.access_token}
        else
          refresh_and_rotate(t)
        end
    end
  end

  defp refresh_and_rotate(tokens) do
    case OAuth.refresh(:withings, tokens.refresh_token) do
      {:ok, newset} ->
        with :ok <- validate_refresh_source_identity(newset) do
          case Providers.rotate_tokens(:withings, tokens.refresh_token, newset) do
            {:ok, stored} ->
              {:ok, stored.access_token}

            {:error, :stale} ->
              case Providers.load_tokens(:withings) do
                %{access_token: access_token} = newer
                when access_token != tokens.access_token ->
                  if unexpired?(newer),
                    do: {:ok, access_token},
                    else: {:error, "Withings token state changed while refreshing."}

                _ ->
                  {:error, "Withings token state changed while refreshing."}
              end

            {:error, _reason} ->
              {:error, "Withings refreshed its token but the new token could not be stored."}
          end
        end

      {:error, msg} ->
        {:error, "Withings token refresh failed (re-link on Data Sources): #{msg}"}
    end
  end

  defp reusable_after_lock?(tokens, nil), do: fresh_for_sync?(tokens)

  defp reusable_after_lock?(tokens, rejected_access_token),
    do: tokens.access_token != rejected_access_token and unexpired?(tokens)

  defp fresh_for_sync?(tokens),
    do: unexpired_after?(tokens, Providers.now_ms() + @refresh_skew_ms)

  defp unexpired?(tokens), do: unexpired_after?(tokens, Providers.now_ms())

  defp unexpired_after?(tokens, cutoff),
    do:
      is_binary(tokens.access_token) and tokens.access_token != "" and
        is_integer(tokens.expires_at) and tokens.expires_at > cutoff

  defp validate_refresh_source_identity(%{connection_id: connection_id}) do
    case Providers.authorization_connection_id(:withings) do
      ^connection_id when is_binary(connection_id) -> :ok
      stored when is_binary(stored) -> account_identity_mismatch()
      _ -> missing_source_identity()
    end
  end

  defp validate_refresh_source_identity(_newset), do: missing_source_identity()

  defp missing_source_identity,
    do:
      {:error,
       "Withings source identity is missing. Re-link Withings on the Data Sources page before syncing."}

  defp account_identity_mismatch,
    do:
      {:error,
       "Withings account identity changed during token refresh. Re-link Withings on the Data Sources page."}

  # ── injectable HTTP ─────────────────────────────────────────────────────────────

  defp api_post(url, form, token) do
    poster = Application.get_env(:mcp, :withings_api_post, &__MODULE__.default_post/3)
    poster.(url, form, token)
  end

  @doc false
  def default_post(url, form, token) do
    body = URI.encode_query(form)

    req =
      Finch.build(
        :post,
        url,
        [
          {"content-type", "application/x-www-form-urlencoded"},
          {"authorization", "Bearer " <> token}
        ],
        body
      )

    case Finch.request(req, Mcp.Finch, receive_timeout: 20_000) do
      {:ok, %Finch.Response{status: s, body: b}} -> {:ok, s, b}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end
end
