defmodule McpWeb.OAuth.ProviderController do
  @moduledoc """
  Public OAuth handshake for the health data-source providers (Whoop / Withings).
  `/oauth/:provider/start` redirects to the provider after verifying an owner-minted
  connect-key (so only the owner can initiate); `/oauth/:provider/callback` validates
  the single-use CSRF state, exchanges the code, and stores the token set.
  """
  use McpWeb, :controller

  alias Mcp.DataSources.Events
  alias Mcp.Health.{OAuth, PostConnect, Providers}

  @providers %{"whoop" => :whoop, "withings" => :withings}

  def start(conn, %{"provider" => p} = params) do
    with {:ok, provider} <- parse_provider(p),
         :configured <- configured(provider),
         :ok <- OAuth.verify_connect_key(provider, params["k"] || "") do
      state = Providers.create_state(provider)
      redirect(conn, external: OAuth.authorize_url(provider, state))
    else
      :unknown_provider ->
        send_page(conn, 404, "Unknown data-source provider.")

      :not_configured ->
        send_page(conn, 503, "#{esc(p)} is not configured on this server yet.")

      :error ->
        send_page(
          conn,
          403,
          "This connect link is invalid or has expired. Open the Data Sources page in the Console and click Connect again."
        )
    end
  end

  def callback(conn, %{"provider" => p, "error" => err}) do
    with {:ok, _provider} <- parse_provider(p) do
      send_page(conn, 400, "Authorization was not granted (#{esc(err)}).")
    else
      _ -> send_page(conn, 404, "Unknown data-source provider.")
    end
  end

  def callback(conn, %{"provider" => p} = params) do
    with {:ok, provider} <- parse_provider(p),
         {:ok, code} <- fetch_code(params),
         {:ok, handoff} <- complete_callback(provider, code, params["state"] || "") do
      send_page(conn, 200, success_body(provider, handoff))
    else
      :unknown_provider ->
        send_page(conn, 404, "Unknown data-source provider.")

      :no_code ->
        send_page(conn, 400, "No authorization code was returned.")

      :bad_state ->
        send_page(
          conn,
          400,
          "OAuth state mismatch (expired link or possible CSRF). Please retry from Data Sources."
        )

      {:error, msg} when is_binary(msg) ->
        send_page(conn, 502, "Could not complete authorization: #{esc(msg)}")

      _ ->
        send_page(conn, 400, "Could not complete authorization.")
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp parse_provider(p) do
    case Map.get(@providers, p) do
      nil -> :unknown_provider
      provider -> {:ok, provider}
    end
  end

  defp configured(provider),
    do: if(OAuth.configured?(provider), do: :configured, else: :not_configured)

  defp complete_callback(provider, code, state) do
    result =
      Providers.with_sync_lock(provider, fn ->
        Providers.with_token_lock(provider, fn ->
          with true <- Providers.consume_state(provider, state) || :bad_state,
               {:ok, tokens} <- OAuth.exchange_code(provider, code),
               {:ok, saved} <- Providers.save_authorization_tokens(provider, tokens) do
            {:ok, saved.authorization_version}
          end
        end)
      end)

    case result do
      :aborted ->
        {:error, "provider authorization lock could not be acquired"}

      {:ok, authorization_version} ->
        handoff =
          Application.get_env(
            :mcp,
            :health_post_connect_enqueue,
            &PostConnect.enqueue/2
          ).(provider, authorization_version)

        Events.broadcast("health", to_string(provider))
        {:ok, handoff}

      result ->
        result
    end
  end

  defp fetch_code(%{"code" => code}) when is_binary(code) and code != "", do: {:ok, code}
  defp fetch_code(_), do: :no_code

  defp send_page(conn, status, message), do: send_page(conn, status, message, status == 200)

  defp send_page(conn, status, body_or_msg, is_html) do
    html = if is_html, do: page(body_or_msg), else: page(~s(<p class="msg">#{body_or_msg}</p>))

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, html)
  end

  defp success_body(provider, handoff) do
    ~s"""
    <h1>Connected #{provider}</h1>
    <p class="msg ok">Your #{provider} account is now linked.</p>
    <p class="msg">#{handoff_message(handoff)}</p>
    <p class="muted">You can close this tab and return to the Console &rarr; Data Sources; its status updates automatically.</p>
    """
  end

  defp handoff_message(:queued), do: "A fresh health-data sync is queued now."

  defp handoff_message(:disabled),
    do: "Automatic sync is disabled on this server. The connection is saved."

  defp handoff_message(:deferred),
    do:
      "The immediate sync could not be queued. The saved connection will be retried by its normal schedule."

  defp handoff_message(_),
    do: "The saved connection will be checked by its normal sync schedule."

  defp esc(v), do: v |> to_string() |> Plug.HTML.html_escape()

  defp page(inner) do
    """
    <!DOCTYPE html>
    <html lang="en"><head>
      <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
      <title>MCP &middot; data source</title>
      <style>
        body{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;background:#eceae1;color:#23261f;
             max-width:34rem;margin:14vh auto;padding:0 1.25rem;line-height:1.55}
        .card{background:#fbfaf5;border:1.5px solid #23261f;border-radius:8px;box-shadow:6px 6px 0 #d4cfc1;padding:1.6rem 1.8rem}
        h1{font-size:1.2rem;margin:0 0 .6rem;text-transform:capitalize}
        .msg{margin:.4rem 0}.ok{color:#1f7a3d;font-weight:700}.muted{color:#797d72;font-size:.86rem}
      </style>
    </head><body><div class="card">#{inner}</div></body></html>
    """
  end
end
