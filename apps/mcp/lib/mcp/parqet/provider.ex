defmodule Mcp.Parqet.Provider do
  @moduledoc """
  Parqet Connect as a `Mcp.Provider` data-source adapter. Parqet has no data-sync
  ledger, so the "last sync" line is its token keep-alive (last check / last
  successful refresh). Storage + OAuth live in `Mcp.Parqet.Oauth`.
  """
  @behaviour Mcp.Provider
  alias Mcp.Provider

  @blurb "Live portfolio valuations + net worth; mirrors local-first holdings up."

  @impl true
  def group, do: Provider.group(:finance)

  @impl true
  def mcp, do: "parqet"

  @impl true
  def id, do: "parqet"

  @impl true
  def source do
    st = Mcp.Parqet.Oauth.connection_status()
    ka = st.keepalive

    %{
      mcp: "parqet",
      id: "parqet",
      name: "Parqet",
      blurb: @blurb,
      source_type: :oauth,
      configured: st.client_configured,
      schedule: "keepalive every 6h · rent push every 12h",
      direction: :outbound,
      status_tracked: true,
      connected: st.connected,
      token_expired: st.token_expired,
      token_expires_at: Provider.iso_to_s(st.expires_at),
      scope: st.scope,
      # Parqet has no data-sync ledger; surface the token keep-alive as the "sync"
      # line (last check / last successful refresh, falling back to connected-since).
      last_run_at: Provider.iso_to_s(ka.last_keepalive_at),
      last_success_at: Provider.iso_to_s(ka.last_refresh_at || st.obtained_at),
      last_error: if(ka.last_status == "error", do: ka.last_detail),
      details: [%{label: "rent push", value: "outcome not tracked"}],
      manage_url: Mcp.Parqet.Oauth.connect_url(),
      status_label: "token keepalive",
      reauthorize_supported: false
    }
  end

  @impl true
  def disconnect do
    Mcp.Parqet.Oauth.clear_tokens()
    :ok
  end
end
