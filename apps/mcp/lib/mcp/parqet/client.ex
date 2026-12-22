defmodule Mcp.Parqet.Client do
  @moduledoc """
  Parqet Connect API client (ported from the earlier TypeScript server's `parqet/client.ts`): bearer
  auth via `Mcp.Parqet.Oauth.get_valid_access_token/0` (which lazily refreshes),
  with read endpoints (`GET /portfolios`, `POST /performance`, `GET
  /portfolios/:id/holdings`) and create-only write endpoints. The HTTP call is
  injectable (`:parqet_api_request`) for tests.

  Every call returns `{:ok, value}` or `{:error, reason}`. The reason is the atom
  `:not_connected` when no token exists or Parqet returns 401/403 (re-authorize at
  `/oauth/parqet/start`); otherwise a human-readable string.
  """
  alias Mcp.Parqet.Oauth

  @default_api_base "https://connect.parqet.com"

  defp api_base, do: Application.get_env(:mcp, :parqet_api_base) || @default_api_base

  # ── Read ──────────────────────────────────────────────────────────────────────

  @doc "All account portfolios (incl. read-only/broker-synced) as `%{\"items\" => [...]}`."
  def list_portfolios, do: request(:get, "/portfolios")

  @doc "Per-portfolio access grants for the connected integration."
  def get_permissions do
    case request(:get, "/user") do
      {:ok, %{"permissions" => p}} when is_list(p) -> {:ok, p}
      {:ok, _} -> {:ok, []}
      err -> err
    end
  end

  @doc "Composition (no valuations) of a portfolio's holdings by its Parqet id."
  def list_remote_holdings(parqet_portfolio_id),
    do: request(:get, "/portfolios/#{parqet_portfolio_id}/holdings")

  @doc """
  Authoritative valuation via `POST /performance` for ANY portfolio (incl.
  read-only/broker-synced + app-added holdings): current values, share counts, and
  an FX-converted net total. `currency` triggers server-side FX of the net total.
  """
  def get_performance(parqet_portfolio_ids, opts \\ %{}) do
    request(:post, "/performance", %{
      "portfolioIds" => parqet_portfolio_ids,
      "currency" => opts[:currency] || "EUR",
      "interval" => opts[:interval] || %{"type" => "relative", "value" => "1d"}
    })
  end

  # ── Write (create-only — the Connect API has no update/delete) ──────────────────

  def create_portfolio(name) do
    with {:ok, res} <- request(:post, "/portfolios", %{"name" => name}) do
      case res["id"] || res["portfolioId"] do
        id when is_binary(id) -> {:ok, id}
        _ -> {:error, "create portfolio returned no id: #{inspect(res)}"}
      end
    end
  end

  def create_activities(portfolio_id, activities),
    do: request(:post, "/portfolios/#{portfolio_id}/activities", %{"activities" => activities})

  def create_commodity_holding(portfolio_id, body),
    do: holding_id(request(:post, "/portfolios/#{portfolio_id}/holdings/commodity", body))

  def create_real_estate_holding(portfolio_id, body),
    do: holding_id(request(:post, "/portfolios/#{portfolio_id}/holdings/real-estate", body))

  def create_custom_holding(portfolio_id, body),
    do: holding_id(request(:post, "/portfolios/#{portfolio_id}/holdings/custom", body))

  def create_cash_holding(portfolio_id, body),
    do: holding_id(request(:post, "/portfolios/#{portfolio_id}/holdings/cash", body))

  def create_user_managed_quotes(portfolio_id, holding_id, quotes) do
    request(:post, "/portfolios/#{portfolio_id}/quotes/user-managed", %{
      "identifier" => %{"type" => "holdingId", "value" => holding_id},
      "quotes" => quotes
    })
  end

  defp holding_id({:ok, res}) do
    case res["id"] || res["holdingId"] || res["holding_id"] do
      id when is_binary(id) -> {:ok, id}
      _ -> {:error, "create holding returned no id: #{inspect(res)}"}
    end
  end

  defp holding_id({:error, _} = err), do: err

  # ── core request ────────────────────────────────────────────────────────────────

  def request(method, path, body \\ nil) do
    case Oauth.get_valid_access_token() do
      nil ->
        {:error, :not_connected}

      token ->
        case do_request(method, api_base() <> path, token, body) do
          {:ok, status, _b} when status in [401, 403] ->
            {:error, :not_connected}

          {:ok, 204, _b} ->
            {:ok, nil}

          {:ok, status, b} when status in 200..299 ->
            case b do
              "" -> {:ok, nil}
              _ -> decode(b, path)
            end

          {:ok, status, b} ->
            {:error, "Parqet API #{status} for #{path}: #{String.slice(to_string(b), 0, 300)}"}

          {:error, reason} ->
            {:error, "Parqet API request to #{path} failed: #{inspect(reason)}"}
        end
    end
  end

  defp decode(body, path) do
    case Jason.decode(body) do
      {:ok, json} -> {:ok, json}
      _ -> {:error, "Parqet returned non-JSON for #{path}"}
    end
  end

  # ── injectable HTTP ─────────────────────────────────────────────────────────────

  defp do_request(method, url, token, body) do
    fun = Application.get_env(:mcp, :parqet_api_request, &__MODULE__.default_request/4)
    fun.(method, url, token, body)
  end

  @doc false
  def default_request(method, url, token, body) do
    headers = [
      {"authorization", "Bearer " <> token},
      {"accept", "application/json"}
    ]

    {headers, payload} =
      case body do
        nil -> {headers, nil}
        _ -> {[{"content-type", "application/json"} | headers], Jason.encode!(body)}
      end

    req = Finch.build(method, url, headers, payload)

    case Finch.request(req, Mcp.Finch, receive_timeout: 20_000) do
      {:ok, %Finch.Response{status: s, body: b}} -> {:ok, s, b}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end
end
