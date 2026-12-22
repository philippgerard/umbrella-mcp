defmodule Mcp.Parqet.Sync do
  @moduledoc """
  Parqet Connect push/read engine (ported from the earlier TypeScript server's `sync.ts` +
  `remote-view.ts`). The local store is the source of truth:

    * `sync_portfolio/1` — incremental, idempotent push of new holdings /
      activities / quotes up to a Parqet account portfolio (created on first run).
    * `rebuild_portfolio/2` — regenerate the entire view into a FRESH Parqet
      portfolio (the Connect API is create-only, so edits/deletes need a rebuild).
    * `net_worth/3` and `remote_portfolio/2` — live, fully-valued READS pulled
      from Parqet (`POST /performance`), covering broker-synced + app-added
      portfolios that have no local mirror. `net_worth` falls back to the local
      store when Parqet is unreachable.
  """
  alias Mcp.Parqet
  alias Mcp.Parqet.Client

  # Local holding kind -> Connect API activity discriminator.
  @kind_discriminator %{
    "commodity" => "commodity",
    "real_estate" => "real_estate",
    "custom" => "custom_asset",
    "cash" => "cash"
  }

  @not_connected_msg "Parqet is not connected — authorize once via parqet.connect_url, then retry."

  # ── push ──────────────────────────────────────────────────────────────────────

  @doc "Incremental push for one local portfolio. {:ok, result_map} | {:error, reason}."
  def sync_portfolio(portfolio_id) do
    case Parqet.get_portfolio(portfolio_id) do
      nil ->
        {:error, "Unknown portfolio: #{portfolio_id}"}

      pf ->
        with {:ok, ppid, created} <- ensure_portfolio(pf) do
          {ensured, errs1} = push_holdings(ppid, portfolio_id)
          {acts, errs2} = push_activities(ppid, portfolio_id, ensured)
          {quotes, errs3} = push_quotes(ppid, ensured)

          errors = errs1 ++ errs2 ++ errs3

          result = %{
            portfolio_id: portfolio_id,
            parqet_portfolio_id: ppid,
            created_portfolio: created,
            holdings_ensured: map_size(ensured),
            activities_pushed: acts,
            quotes_pushed: quotes,
            errors: errors
          }

          Parqet.log_sync(%{
            "portfolio_id" => portfolio_id,
            "operation" => "sync",
            "status" => if(errors == [], do: "ok", else: "error"),
            "detail" => Jason.encode!(result)
          })

          {:ok, result}
        end
    end
  end

  defp ensure_portfolio(%{"parqet_portfolio_id" => ppid}) when is_binary(ppid) and ppid != "",
    do: {:ok, ppid, false}

  defp ensure_portfolio(pf) do
    case Client.create_portfolio(pf["name"]) do
      {:ok, ppid} ->
        Parqet.set_portfolio_parqet_id(pf["id"], ppid)
        Parqet.record_parqet_view(pf["id"], ppid)
        {:ok, ppid, true}

      {:error, :not_connected} ->
        {:error, @not_connected_msg}

      {:error, msg} ->
        {:error, msg}
    end
  end

  # Ensure a Parqet holding exists for every local non-security holding; returns
  # %{local_holding_id => parqet_holding_id | nil} plus any per-holding errors.
  defp push_holdings(ppid, portfolio_id) do
    Parqet.list_holdings(portfolio_id)
    |> Enum.reduce({%{}, []}, fn h, {acc, errs} ->
      case ensure_holding(ppid, h) do
        {:ok, pid} -> {Map.put(acc, h["id"], pid), errs}
        {:error, msg} -> {Map.put(acc, h["id"], nil), errs ++ ["holding #{h["name"]}: #{msg}"]}
      end
    end)
  end

  defp ensure_holding(_ppid, %{"parqet_holding_id" => pid}) when is_binary(pid) and pid != "",
    do: {:ok, pid}

  defp ensure_holding(ppid, h) do
    result =
      case h["kind"] do
        "commodity" ->
          Client.create_commodity_holding(ppid, %{
            "name" => h["name"],
            "identifier" => h["metal"],
            "definition" => %{
              "amount" => h["commodity_amount"] || 0,
              "purity" => h["commodity_purity"] || 999.9,
              "unit" => h["commodity_unit"] || "g"
            },
            "externalId" => h["external_id"]
          })

        "real_estate" ->
          Client.create_real_estate_holding(ppid, %{
            "name" => h["name"],
            "externalId" => h["external_id"]
          })

        "custom" ->
          Client.create_custom_holding(ppid, %{
            "name" => h["name"],
            "assetProduct" => h["asset_product"] || "other",
            "externalId" => h["external_id"]
          })

        "cash" ->
          Client.create_cash_holding(ppid, %{
            "name" => h["name"],
            "currency" => h["currency"],
            "externalId" => h["external_id"]
          })

        # Securities are created implicitly from the ISIN/symbol on their activities.
        _ ->
          {:ok, nil}
      end

    case result do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, pid} ->
        Parqet.set_holding_parqet_id(h["id"], pid)
        {:ok, pid}

      {:error, :not_connected} ->
        {:error, @not_connected_msg}

      {:error, msg} ->
        {:error, msg}
    end
  end

  # Activities are pushed in one batch per portfolio (the endpoint takes an array).
  defp push_activities(ppid, portfolio_id, holding_parqet_ids) do
    holdings_by_id = Parqet.list_holdings(portfolio_id) |> Map.new(&{&1["id"], &1})
    pending = Parqet.unpushed_activities(portfolio_id)

    case pending do
      [] ->
        {0, []}

      _ ->
        payload =
          Enum.map(pending, fn a ->
            holding = a["holding_id"] && Map.get(holdings_by_id, a["holding_id"])
            parqet_holding_id = a["holding_id"] && Map.get(holding_parqet_ids, a["holding_id"])
            to_api_activity(a, holding, parqet_holding_id)
          end)

        case Client.create_activities(ppid, payload) do
          {:ok, _} ->
            Enum.each(pending, &Parqet.mark_activity_pushed(&1["id"]))
            {length(pending), []}

          {:error, :not_connected} ->
            {0, ["activities: " <> @not_connected_msg]}

          {:error, msg} ->
            {0, ["activities: #{msg}"]}
        end
    end
  end

  defp push_quotes(ppid, holding_parqet_ids) do
    Enum.reduce(holding_parqet_ids, {0, []}, fn {local_id, parqet_holding_id}, {count, errs} ->
      h = Parqet.get_holding(local_id)

      cond do
        is_nil(parqet_holding_id) ->
          {count, errs}

        # Commodity quotes are a LOCAL valuation overlay; Parqet prices metals from
        # its own spot feed, so never push them (would fight Parqet's pricing).
        h && h["kind"] == "commodity" ->
          {count, errs}

        true ->
          case Parqet.unpushed_quotes(local_id) do
            [] ->
              {count, errs}

            pending ->
              quotes =
                Enum.map(pending, fn q ->
                  %{
                    "currency" => q["currency"],
                    "datetime" => q["datetime"],
                    "price" => q["price"]
                  }
                end)

              case Client.create_user_managed_quotes(ppid, parqet_holding_id, quotes) do
                {:ok, _} ->
                  Enum.each(pending, &Parqet.mark_quote_pushed(&1["id"]))
                  {count + length(pending), errs}

                {:error, :not_connected} ->
                  {count, errs ++ ["quotes #{h && h["name"]}: " <> @not_connected_msg]}

                {:error, msg} ->
                  {count, errs ++ ["quotes #{h && h["name"]}: #{msg}"]}
              end
          end
      end
    end)
  end

  defp to_api_activity(a, holding, parqet_holding_id) do
    base = %{
      "type" => a["type"],
      "datetime" => a["datetime"],
      "shares" => a["shares"],
      "price" => a["price"],
      "currency" => a["currency"],
      "tax" => a["tax"],
      "fee" => a["fee"],
      "description" => a["description"],
      "broker" => a["broker"],
      "externalId" => a["external_id"]
    }

    cond do
      present?(a["isin"]) ->
        Map.merge(base, %{"assetIdentifierType" => "isin", "isin" => a["isin"]})

      holding && holding["kind"] != "security" ->
        Map.merge(base, %{
          "assetIdentifierType" => Map.get(@kind_discriminator, holding["kind"]),
          "holding_id" => parqet_holding_id
        })

      present?(a["symbol"]) ->
        # A bare symbol is only valid for crypto on the Connect API.
        Map.merge(base, %{"assetIdentifierType" => "crypto_symbol", "symbol" => a["symbol"]})

      true ->
        Map.put(base, "assetIdentifierType", "isin")
    end
  end

  # ── rebuild ─────────────────────────────────────────────────────────────────────

  @doc """
  Regenerate the ENTIRE Parqet view from local data into a FRESH Parqet portfolio
  (the API has no activity update/delete). Leaves the old portfolio for manual
  deletion in the Parqet app. {:ok, result} | {:error, reason}.
  """
  def rebuild_portfolio(portfolio_id, new_name \\ nil) do
    case Parqet.get_portfolio(portfolio_id) do
      nil ->
        {:error, "Unknown portfolio: #{portfolio_id}"}

      pf ->
        old_ppid = pf["parqet_portfolio_id"]
        Parqet.reset_push_state(portfolio_id)
        if new_name, do: Parqet.rename_portfolio(portfolio_id, new_name)

        with {:ok, sync_result} <- sync_portfolio(portfolio_id) do
          # Supersede the old view only after the new one synced, so a failed
          # rebuild never orphan-flags a still-live portfolio.
          if old_ppid, do: Parqet.supersede_parqet_view(old_ppid)

          manual_step =
            if old_ppid,
              do:
                "Delete the now-stale Parqet portfolio #{old_ppid} in the Parqet app (Portfolio settings -> Delete portfolio). The API cannot delete it. (Tracked — see parqet.list_stale_parqet_views.)",
              else: "No previous Parqet portfolio existed; nothing to delete."

          result =
            sync_result
            |> Map.put(:old_parqet_portfolio_id, old_ppid)
            |> Map.put(:manual_step, manual_step)

          Parqet.log_sync(%{
            "portfolio_id" => portfolio_id,
            "operation" => "rebuild",
            "status" => if(result.errors == [], do: "ok", else: "error"),
            "detail" => Jason.encode!(result)
          })

          {:ok, result}
        end
    end
  end

  # ── reads (live Parqet valuations) ───────────────────────────────────────────────

  @doc """
  Whole-account net worth from Parqet's `POST /performance` (every portfolio incl.
  broker-synced + app-added), FX-converted to `currency`. Falls back to the local
  store (flagged via `source`) when Parqet is unreachable.
  """
  def net_worth(currency, include_holdings \\ true, include_archived \\ false) do
    local = Parqet.list_portfolios(include_archived)

    managed =
      local |> Enum.map(& &1["parqet_portfolio_id"]) |> Enum.reject(&is_nil/1) |> MapSet.new()

    case Client.list_portfolios() do
      {:ok, %{"items" => items}} when is_list(items) ->
        portfolios =
          Enum.map(items, fn r ->
            tag = %{
              parqet_portfolio_id: r["id"],
              name: r["name"],
              account_currency: r["currency"],
              brokers: r["distinctBrokers"] || [],
              managed_here: MapSet.member?(managed, r["id"])
            }

            case Client.get_performance([r["id"]], currency: currency) do
              {:ok, perf} ->
                holdings = shape_holdings(perf, false)
                nv = net_value(perf)

                if include_holdings,
                  do: Map.merge(tag, %{net_value: nv, holdings: holdings}),
                  else: Map.merge(tag, %{net_value: nv, holding_count: length(holdings)})

              {:error, reason} ->
                Map.merge(tag, %{net_value: nil, error: reason_msg(reason)})
            end
          end)

        grand_total = portfolios |> Enum.map(&(&1[:net_value] || 0)) |> Enum.sum()

        {:ok,
         %{
           source: "parqet_performance",
           currency: currency,
           grand_total: grand_total,
           portfolios: portfolios,
           _hint:
             "grand_total sums every portfolio's net_value, each FX-converted to `currency` by Parqet — this IS your Parqet net worth, from live prices + real share counts (not the local bookkeeping). Per-holding current_value is in its own value_currency; only net_value is converted. Drill into one portfolio with get_remote_portfolio. Brokerage in other MCPs (e.g. Alpaca) is separate."
         }}

      other ->
        {:ok, local_fallback(local, other)}
    end
  end

  defp local_fallback(local, upstream) do
    breakdown =
      Enum.map(local, fn pf ->
        eq = Parqet.compute_holding_equity(pf["id"])

        %{
          portfolio_id: pf["id"],
          name: pf["name"],
          base_currency: pf["base_currency"],
          net_equity: eq["portfolio_net_equity"]
        }
      end)

    by_currency =
      Enum.reduce(breakdown, %{}, fn p, acc ->
        Map.update(acc, p.base_currency, p.net_equity, &(&1 + p.net_equity))
      end)

    reason =
      case upstream do
        {:error, :not_connected} -> "not_connected"
        {:error, msg} -> "error:#{msg}"
        _ -> "unexpected_response"
      end

    %{
      source: "local_fallback",
      reason: reason,
      portfolios: breakdown,
      net_worth_by_currency: by_currency,
      _hint:
        "Parqet was unreachable, so this is the LOCAL store only — managed portfolios, and only holdings this MCP created (app/broker holdings missing => understates reality). Reconnect Parqet (parqet.connect_url) for the authoritative figure."
    }
  end

  @doc "One account portfolio by its Parqet id, live-valued. {:ok, map} | {:error, reason}."
  def remote_portfolio(parqet_portfolio_id, currency) do
    managed_here =
      Parqet.list_portfolios(true)
      |> Enum.map(& &1["parqet_portfolio_id"])
      |> Enum.member?(parqet_portfolio_id)

    with {:ok, %{"items" => items}} when is_list(items) <- Client.list_portfolios(),
         {:ok, perf} <- Client.get_performance([parqet_portfolio_id], currency: currency) do
      remote =
        case Client.list_remote_holdings(parqet_portfolio_id) do
          {:ok, %{"items" => list}} when is_list(list) -> list
          _ -> []
        end

      case Enum.find(items, &(&1["id"] == parqet_portfolio_id)) do
        nil ->
          {:error,
           "Unknown Parqet portfolio: #{parqet_portfolio_id}. Call net_worth to list account portfolio ids."}

        meta ->
          {:ok,
           shape_remote_portfolio(meta, perf, remote, managed_here, currency)
           |> Map.put(:source, "parqet_performance")
           |> Map.put(
             :_hint,
             "Live Parqet values for this one portfolio. Per-holding current_value is in its own value_currency (NOT converted); only net_value is FX-converted to `currency`. Zero-share holdings are sold and omitted. managed_here:false => broker-synced/app-added, read-only to this MCP."
           )}
      end
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, "Unexpected Parqet response: #{inspect(other)}"}
    end
  end

  @doc """
  Shape one account portfolio: merge the authoritative valuation (POST
  /performance — share counts + live values) with composition-only GET /holdings
  (unit/amount/purity/activityCount that performance omits). Pure (no I/O).
  """
  def shape_remote_portfolio(meta, perf, remote_holdings, managed_here, currency) do
    comp_by_id = Map.new(remote_holdings, &{&1["id"], &1})

    holdings =
      (perf["holdings"] || [])
      |> Enum.map(fn h ->
        c = Map.get(comp_by_id, h["id"], %{})
        asset = h["asset"] || %{}
        comp_asset = c["asset"] || %{}

        %{
          holding_id: h["id"],
          name: h["nickname"] || asset["name"] || asset["identifier"] || asset["type"],
          type: asset["type"],
          isin: asset["isin"],
          shares: get_in(h, ["position", "shares"]),
          current_value: get_in(h, ["position", "currentValue"]),
          value_currency: get_in(h, ["quote", "currency"]),
          unit: comp_asset["unit"],
          amount: comp_asset["amount"],
          purity: comp_asset["purity"],
          activity_count: c["activityCount"]
        }
      end)
      |> Enum.reject(&(zero?(&1.current_value) and zero?(&1.shares)))

    %{
      parqet_portfolio_id: meta["id"],
      name: meta["name"],
      account_currency: meta["currency"],
      brokers: meta["distinctBrokers"] || [],
      managed_here: managed_here,
      currency: currency,
      net_value: net_value(perf),
      holdings: holdings
    }
  end

  # Compact per-holding shape for net_worth (no composition enrichment).
  defp shape_holdings(perf, _enrich) do
    (perf["holdings"] || [])
    |> Enum.map(fn h ->
      asset = h["asset"] || %{}

      %{
        name: h["nickname"] || asset["name"] || asset["identifier"] || asset["type"],
        type: asset["type"],
        isin: asset["isin"],
        shares: get_in(h, ["position", "shares"]),
        current_value: get_in(h, ["position", "currentValue"]),
        value_currency: get_in(h, ["quote", "currency"])
      }
    end)
    |> Enum.reject(&(zero?(&1.current_value) and zero?(&1.shares)))
  end

  defp net_value(perf) do
    get_in(perf, ["netAllocations", "net"]) ||
      get_in(perf, ["performance", "valuation", "atIntervalEnd"])
  end

  defp reason_msg(:not_connected), do: @not_connected_msg
  defp reason_msg(msg), do: msg

  defp zero?(nil), do: true
  defp zero?(n) when is_number(n), do: n == 0
  defp zero?(_), do: false

  defp present?(v), do: is_binary(v) and v != ""
end
