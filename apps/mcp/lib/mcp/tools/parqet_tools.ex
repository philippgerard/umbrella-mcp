# Parqet tools (local system-of-record + Parqet Connect push/read tier). Scope
# split: parqet:read (lists/gets/equity/status/help + net_worth/
# get_remote_portfolio) vs parqet:write (create/update/archive/void/revalue/rent +
# sync_to_parqet/rebuild_parqet_view + connect_url, since connecting enables
# writes). The Connect tier (outbound OAuth) lives in Mcp.Parqet.{Oauth,Client,Sync};
# it activates once PARQET_CLIENT_ID is set and the owner authorizes once via
# parqet.connect_url (first-time only — rebinding needs a Console disconnect).

defmodule Mcp.Parqet.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  # Atom-keyed peri params -> string-keyed map the context expects.
  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
end

# ── Diagnostics / help ──────────────────────────────────────────────────────────

defmodule Mcp.Tools.ParqetHelp do
  @moduledoc "Usage guide: the local-source-of-truth model and typical flows."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.help"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  @help """
  parqet — local system-of-record for portfolios/holdings/activities/quotes/rent,
  PLUS a Parqet Connect tier (live account reads + push-sync).

  The LOCAL database is the source of truth for everything this MCP manages. The
  Parqet Connect tier mirrors that UP to your Parqet account and reads the WHOLE
  account back (including broker-synced/app-added portfolios with no local mirror).
  Connect once: call connect_url and open it in a browser to authorize.

  For "what am I worth"/overview questions use net_worth (live, whole-account) — NOT
  the local list tools, which only cover what this MCP wrote.

  Typical flows:
  - Overview: net_worth (one call, every account portfolio, live values).
  - Drill into a Parqet-hosted portfolio (incl. no local mirror): get_remote_portfolio.
  - New brokerage history: create_portfolio -> add_activities -> sync_to_parqet.
  - Metals: add_commodity (gold/silver/platinum/palladium) -> add_activity(type:"buy") -> revalue_holding -> sync_to_parqet.
  - Real estate: add_real_estate -> create_rent_schedule (auto-backfills) and revalue_holding -> sync_to_parqet.
  - Mortgage/loan: add_liability(linked_holding_id:<property>) -> holding_equity shows per-object equity & LTV.
  - Fixing a mistake: update_activity / delete_activity / update_holding -> rebuild_parqet_view (the Connect API is create-only).
  """

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(%{"help" => @help}), frame}
end

defmodule Mcp.Tools.ParqetStatus do
  @moduledoc "Local row counts (portfolios/holdings/activities) PLUS the Parqet Connect connection status (connected/scope/token expiry/keep-alive health). Read-only diagnostics."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.status"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    {:reply,
     json(%{
       "version" => "0.2.0",
       "counts" => Mcp.Parqet.counts(),
       "parqet_connect" => Mcp.Parqet.Oauth.connection_status(),
       "_hint" =>
         "counts are LOCAL rows (what this MCP manages — a subset of the Parqet account). For live, whole-account figures use net_worth. If parqet_connect.connected is false, call connect_url to authorize."
     }), frame}
  end
end

# ── Portfolios ──────────────────────────────────────────────────────────────────

defmodule Mcp.Tools.ParqetCreatePortfolio do
  @moduledoc "Create a new local portfolio (the local source of truth). MUTATES and returns the created portfolio including its id, which you then pass to the add_* / list_holdings / get_portfolio tools."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.create_portfolio"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :name, :string, required: true
    field :base_currency, :string, required: false, description: "ISO 4217 (default EUR)."
  end

  @impl true
  def execute(p, frame),
    do:
      {:reply, json(Mcp.Parqet.create_portfolio(p.name, Map.get(p, :base_currency, "EUR"))),
       frame}
end

defmodule Mcp.Tools.ParqetListPortfolios do
  @moduledoc "List the local portfolios this integration manages. Read-only; soft-archived portfolios are excluded unless include_archived:true."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.list_portfolios"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :include_archived, :boolean,
      required: false,
      description: "Include soft-archived portfolios (default false)."
  end

  @impl true
  def execute(p, frame),
    do:
      {:reply,
       json(%{"portfolios" => Mcp.Parqet.list_portfolios(Map.get(p, :include_archived, false))}),
       frame}
end

defmodule Mcp.Tools.ParqetGetPortfolio do
  @moduledoc "Get one portfolio by id, with its holdings annotated with outstanding_balance / market_value. Read-only; use list_portfolios to discover ids, and this when you need a single portfolio plus its holdings."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.get_portfolio"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :portfolio_id, :string, required: true
  end

  @impl true
  def execute(%{portfolio_id: pid}, frame) do
    case Mcp.Parqet.get_portfolio(pid) do
      nil ->
        {:reply, err("Unknown portfolio: #{pid}"), frame}

      pf ->
        holdings = Mcp.Parqet.list_holdings(pid) |> Enum.map(&Mcp.Parqet.annotate_holding/1)
        {:reply, json(Map.put(pf, "holdings", holdings)), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetArchivePortfolio do
  @moduledoc "Soft-archive a local portfolio (hides it from default lists). MUTATES only when confirm:true; otherwise returns a {preview} dry-run."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.archive_portfolio"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    case Mcp.Parqet.get_portfolio(pid) do
      nil ->
        {:reply, err("Unknown portfolio: #{pid}"), frame}

      pf ->
        if Map.get(p, :confirm, false) do
          Mcp.Parqet.archive_portfolio(pid)
          {:reply, json(%{"archived" => pid}), frame}
        else
          {:reply, json(%{"preview" => pf, "hint" => "Pass confirm:true to archive."}), frame}
        end
    end
  end
end

# ── Holdings ────────────────────────────────────────────────────────────────────

defmodule Mcp.Tools.ParqetAddCommodity do
  @moduledoc "Create a precious-metal holding (gold/silver/platinum/palladium) in a portfolio. MUTATES; returns the new holding. Then record the purchase with add_activity(type:\"buy\", holding_id:<this>) and update its value with revalue_holding."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_commodity"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
    field :metal, :string, required: true, description: "gold|silver|platinum|palladium"

    field :amount, {:either, {:float, :integer}},
      required: true,
      description: "Quantity in the given unit."

    field :unit, :string, required: false, description: "oz.tr.|g (default g)"

    field :purity, {:either, {:float, :integer}},
      required: false,
      description: "Fineness, e.g. 999.9 (default 999.9)."

    field :name, :string, required: false
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    if Mcp.Parqet.get_portfolio(pid) == nil do
      {:reply, err("Unknown portfolio: #{pid}"), frame}
    else
      metal = p.metal
      amount = p.amount
      unit = Map.get(p, :unit, "g")
      name = Map.get(p, :name) || "#{String.capitalize(metal)} #{amount}#{unit}"

      holding =
        Mcp.Parqet.create_holding(%{
          "portfolio_id" => pid,
          "kind" => "commodity",
          "name" => name,
          "metal" => metal,
          "commodity_amount" => amount,
          "commodity_unit" => unit,
          "commodity_purity" => Map.get(p, :purity, 999.9)
        })

      {:reply, json(holding), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetAddRealEstate do
  @moduledoc "Create a real-estate holding; when purchase_value is given, also seeds the purchase as a buy activity. MUTATES; returns {holding, purchase}. Pair with create_rent_schedule for rent and revalue_holding for periodic valuations."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_real_estate"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
    field :name, :string, required: true

    field :purchase_value, {:either, {:float, :integer}},
      required: false,
      description:
        "Acquisition price; when set, purchase_date is required and a buy activity is recorded."

    field :purchase_date, :string,
      required: false,
      description: "ISO date; required if purchase_value is set."

    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."
    field :address, :string, required: false
    field :notes, :string, required: false
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    cond do
      Mcp.Parqet.get_portfolio(pid) == nil ->
        {:reply, err("Unknown portfolio: #{pid}"), frame}

      Map.get(p, :purchase_value) != nil and Map.get(p, :purchase_date) == nil ->
        {:reply, err("purchase_date is required when purchase_value is set."), frame}

      true ->
        currency = Map.get(p, :currency, "EUR")

        holding =
          Mcp.Parqet.create_holding(%{
            "portfolio_id" => pid,
            "kind" => "real_estate",
            "name" => p.name,
            "currency" => currency,
            "metadata" => %{"address" => Map.get(p, :address), "notes" => Map.get(p, :notes)}
          })

        purchase =
          if Map.get(p, :purchase_value) != nil do
            Mcp.Parqet.create_activity(%{
              "portfolio_id" => pid,
              "holding_id" => holding["id"],
              "type" => "buy",
              "datetime" => p.purchase_date,
              "shares" => 1,
              "price" => p.purchase_value,
              "currency" => currency,
              "description" => "Acquisition"
            })
          end

        {:reply, json(%{"holding" => holding, "purchase" => purchase}), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetAddCustom do
  @moduledoc "Create a custom/other-asset holding (private_equity/p2p/insurance/material_asset/other). MUTATES; returns {holding, quote} — when initial_value is given, an initial valuation quote is recorded. Re-value later with revalue_holding."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_custom"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
    field :name, :string, required: true

    field :asset_product, :string,
      required: false,
      description: "private_equity|p2p|insurance|material_asset|other (default other)"

    field :initial_value, {:either, {:float, :integer}},
      required: false,
      description: "Initial valuation; when set, recorded as the holding's first quote."

    field :date, :string,
      required: false,
      description: "ISO date (YYYY-MM-DD) for the initial_value quote (default today)."

    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    if Mcp.Parqet.get_portfolio(pid) == nil do
      {:reply, err("Unknown portfolio: #{pid}"), frame}
    else
      currency = Map.get(p, :currency, "EUR")

      holding =
        Mcp.Parqet.create_holding(%{
          "portfolio_id" => pid,
          "kind" => "custom",
          "name" => p.name,
          "asset_product" => Map.get(p, :asset_product, "other"),
          "currency" => currency
        })

      quote =
        if Map.get(p, :initial_value) != nil do
          Mcp.Parqet.create_quote(%{
            "holding_id" => holding["id"],
            "datetime" => Map.get(p, :date) || Date.utc_today() |> Date.to_iso8601(),
            "price" => p.initial_value,
            "currency" => currency
          })
        end

      {:reply, json(%{"holding" => holding, "quote" => quote}), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetAddCash do
  @moduledoc "Create a cash holding in a portfolio. MUTATES; returns the new holding. For debts/mortgages use add_liability instead (it stores a negative cash balance)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_cash"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
    field :name, :string, required: true
    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    if Mcp.Parqet.get_portfolio(pid) == nil do
      {:reply, err("Unknown portfolio: #{pid}"), frame}
    else
      holding =
        Mcp.Parqet.create_holding(%{
          "portfolio_id" => pid,
          "kind" => "cash",
          "name" => p.name,
          "currency" => Map.get(p, :currency, "EUR")
        })

      {:reply, json(holding), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetAddLiability do
  @moduledoc "Create a liability/mortgage as a cash holding carrying a negative balance, optionally coupled to the asset it finances. MUTATES; returns {holding, balance}. Pay it down with add_activity(type:\"deposit\", holding_id:<this>, price:1); see holding_equity for net equity/LTV."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_liability"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
    field :name, :string, required: true

    field :linked_holding_id, :string,
      required: false,
      description: "Local id of the asset this debt is secured against."

    field :principal, {:either, {:float, :integer}},
      required: true,
      description: "Outstanding balance today (positive; stored as a negative cash balance)."

    field :rate, {:either, {:float, :integer}},
      required: false,
      description: "Annual interest rate %, reporting only."

    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."

    field :as_of_date, :string,
      required: false,
      description: "ISO date the balance is effective (default now)."
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    link = Map.get(p, :linked_holding_id)

    with :ok <- check_portfolio(pid),
         :ok <- check_link(link, pid) do
      currency = Map.get(p, :currency, "EUR")

      holding =
        Mcp.Parqet.create_holding(%{
          "portfolio_id" => pid,
          "kind" => "cash",
          "name" => p.name,
          "currency" => currency,
          "linked_holding_id" => link,
          "rate" => Map.get(p, :rate),
          "principal" => p.principal
        })

      balance =
        Mcp.Parqet.create_activity(%{
          "portfolio_id" => pid,
          "holding_id" => holding["id"],
          "type" => "withdrawal",
          "datetime" => Map.get(p, :as_of_date) || DateTime.utc_now() |> DateTime.to_iso8601(),
          "shares" => p.principal,
          "price" => 1,
          "currency" => currency,
          "description" => "Outstanding balance"
        })

      {:reply,
       json(%{
         "holding" => holding,
         "balance" => balance,
         "hint" =>
           "Reduce the balance over time with add_activity(type:\"deposit\", holding_id:<this>, shares:<amount paid>, price:1). See holding_equity for net equity/LTV."
       }), frame}
    else
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end

  defp check_portfolio(pid),
    do: if(Mcp.Parqet.get_portfolio(pid), do: :ok, else: {:error, "Unknown portfolio: #{pid}"})

  defp check_link(nil, _pid), do: :ok

  defp check_link(link, pid) do
    case Mcp.Parqet.get_holding(link) do
      nil -> {:error, "Unknown linked_holding_id: #{link}"}
      a -> validate_asset_link(a, pid)
    end
  end

  defp validate_asset_link(asset, pid) do
    cond do
      asset["portfolio_id"] != pid ->
        {:error, "linked_holding_id belongs to a different portfolio."}

      Mcp.Parqet.is_liability?(asset) ->
        {:error, "linked_holding_id is itself a liability."}

      true ->
        :ok
    end
  end
end

defmodule Mcp.Tools.ParqetListHoldings do
  @moduledoc "List holdings of a portfolio (annotated with outstanding_balance / market_value)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.list_holdings"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :portfolio_id, :string, required: true
  end

  @impl true
  def execute(%{portfolio_id: pid}, frame) do
    holdings = Mcp.Parqet.list_holdings(pid) |> Enum.map(&Mcp.Parqet.annotate_holding/1)
    {:reply, json(%{"holdings" => holdings}), frame}
  end
end

defmodule Mcp.Tools.ParqetUpdateHolding do
  @moduledoc "Edit a holding's own metadata (rename, address/notes, commodity amount/purity/unit, liability rate/principal/link) by id. MUTATES. Does NOT change market valuation — use revalue_holding for that and add_activity to record transactions."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.update_holding"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :id, :string, required: true
    field :name, :string, required: false
    field :currency, :string, required: false

    field :address, :string,
      required: false,
      description: "Real-estate address; stored in metadata."

    field :notes, :string, required: false, description: "Free-form notes; stored in metadata."
    field :commodity_amount, {:either, {:float, :integer}}, required: false
    field :commodity_purity, {:either, {:float, :integer}}, required: false
    field :commodity_unit, :string, required: false, description: "oz.tr.|g"
    field :asset_product, :string, required: false
    field :rate, {:either, {:float, :integer}}, required: false
    field :principal, {:either, {:float, :integer}}, required: false
    field :linked_holding_id, :string, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    case Mcp.Parqet.get_holding(id) do
      nil ->
        {:reply, err("Unknown holding: #{id}"), frame}

      existing ->
        link = Map.get(p, :linked_holding_id)

        case validate_link(link, existing, id) do
          {:error, msg} ->
            {:reply, err(msg), frame}

          :ok ->
            patch = build_patch(p, existing)
            updated = Mcp.Parqet.update_holding(id, patch)

            {:reply,
             json(%{
               "updated" => updated,
               "hint" =>
                 "Cosmetic/metadata edits are local-only until the Parqet push layer is wired."
             }), frame}
        end
    end
  end

  defp validate_link(nil, _existing, _id), do: :ok

  defp validate_link(link, existing, id) do
    case Mcp.Parqet.get_holding(link) do
      nil ->
        {:error, "Unknown linked_holding_id: #{link}"}

      asset ->
        cond do
          asset["portfolio_id"] != existing["portfolio_id"] ->
            {:error, "linked_holding_id belongs to a different portfolio."}

          asset["id"] == id ->
            {:error, "A holding cannot be linked to itself."}

          true ->
            :ok
        end
    end
  end

  @passthrough ~w(name currency commodity_amount commodity_purity commodity_unit asset_product rate principal)a

  defp build_patch(p, existing) do
    base =
      @passthrough
      |> Enum.reduce(%{}, fn k, acc ->
        if Map.has_key?(p, k), do: Map.put(acc, to_string(k), Map.get(p, k)), else: acc
      end)

    base =
      if Map.has_key?(p, :linked_holding_id),
        do: Map.put(base, "linked_holding_id", p.linked_holding_id),
        else: base

    if Map.has_key?(p, :address) or Map.has_key?(p, :notes) do
      meta = if existing["metadata"], do: Jason.decode!(existing["metadata"]), else: %{}
      meta = if Map.has_key?(p, :address), do: Map.put(meta, "address", p.address), else: meta
      meta = if Map.has_key?(p, :notes), do: Map.put(meta, "notes", p.notes), else: meta
      Map.put(base, "metadata", Jason.encode!(meta))
    else
      base
    end
  end
end

defmodule Mcp.Tools.ParqetArchiveHolding do
  @moduledoc "Archive a holding (soft). Dry-run unless confirm:true. Warns if it secures liabilities."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.archive_holding"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :id, :string, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    case Mcp.Parqet.get_holding(id) do
      nil ->
        {:reply, err("Unknown holding: #{id}"), frame}

      h ->
        secured = Mcp.Parqet.linked_liabilities(id)

        warnings =
          if secured != [] do
            names = secured |> Enum.map(& &1["name"]) |> Enum.join(", ")

            [
              "This asset secures #{length(secured)} liability(ies) (#{names}); its net-equity report will lose this asset. Archive or relink the liability if appropriate."
            ]
          else
            []
          end

        if Map.get(p, :confirm, false) do
          Mcp.Parqet.archive_holding(id)
          {:reply, json(%{"archived" => id, "warnings" => warnings}), frame}
        else
          {:reply,
           json(%{
             "preview" => h,
             "warnings" => warnings,
             "hint" => "Pass confirm:true to archive."
           }), frame}
        end
    end
  end
end

defmodule Mcp.Tools.ParqetHoldingEquity do
  @moduledoc "Per-object net equity and LTV for ONE portfolio, from LOCAL holdings only."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.holding_equity"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :portfolio_id, :string, required: true
  end

  @impl true
  def execute(%{portfolio_id: pid}, frame) do
    if Mcp.Parqet.get_portfolio(pid) == nil do
      {:reply, err("Unknown portfolio: #{pid}"), frame}
    else
      {:reply, json(Mcp.Parqet.compute_holding_equity(pid)), frame}
    end
  end
end

# ── Activities ──────────────────────────────────────────────────────────────────

defmodule Mcp.Tools.ParqetAddActivity do
  @moduledoc "Record one transaction (buy/sell/dividend/interest/transfer/fee/deposit/withdrawal) in a portfolio. MUTATES; returns the created activity. Identify the asset by isin, symbol, or holding_id; use add_activities to load many at once."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_activity"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true

    field :type, :string,
      required: true,
      description:
        "buy|sell|dividend|interest|transfer_in|transfer_out|fees_taxes|deposit|withdrawal"

    field :datetime, :string, required: true, description: "ISO 8601."
    field :shares, {:either, {:float, :integer}}, required: false, description: "default 1"
    field :price, {:either, {:float, :integer}}, required: false, description: "default 0"
    field :fee, {:either, {:float, :integer}}, required: false
    field :tax, {:either, {:float, :integer}}, required: false
    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."
    field :description, :string, required: false
    field :broker, :string, required: false
    field :isin, :string, required: false
    field :symbol, :string, required: false

    field :holding_id, :string,
      required: false,
      description: "Target a commodity/custom/real_estate/cash holding by local id."
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    if Mcp.Parqet.get_portfolio(pid) == nil do
      {:reply, err("Unknown portfolio: #{pid}"), frame}
    else
      {:reply, json(Mcp.Parqet.create_activity(s(p))), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetAddActivities do
  @moduledoc "Bulk-record many transactions in one portfolio in a single call. MUTATES; idempotent per row — a row exactly matching an existing activity is skipped (deduplicated by content). Returns {count, activities}."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.add_activities"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true

    field :activities, {:list, :map},
      required: true,
      description: "Array of activity objects (same shape as add_activity, without portfolio_id)."
  end

  @impl true
  def execute(%{portfolio_id: pid, activities: activities}, frame) do
    cond do
      Mcp.Parqet.get_portfolio(pid) == nil ->
        {:reply, err("Unknown portfolio: #{pid}"), frame}

      activities == [] ->
        {:reply, err("activities must be a non-empty array."), frame}

      true ->
        created =
          Enum.map(activities, fn a ->
            a
            |> Map.new(fn {k, v} -> {to_string(k), v} end)
            |> Map.put("portfolio_id", pid)
            |> Mcp.Parqet.create_activity()
          end)

        {:reply, json(%{"count" => length(created), "activities" => created}), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetLogRentalIncome do
  @moduledoc "Record a one-off rental-income receipt on a real-estate/custom holding (booked as a dividend by default). MUTATES; returns the activity. For recurring monthly rent use create_rent_schedule instead."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.log_rental_income"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :holding_id, :string, required: true
    field :amount, {:either, {:float, :integer}}, required: true
    field :datetime, :string, required: true, description: "ISO date the rent was received."
    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."
    field :description, :string, required: false, description: "default 'Rental income'"

    field :income_type, :string,
      required: false,
      description: "dividend|interest (default dividend)"
  end

  @impl true
  def execute(%{holding_id: hid} = p, frame) do
    case Mcp.Parqet.get_holding(hid) do
      nil ->
        {:reply, err("Unknown holding: #{hid}"), frame}

      h ->
        activity =
          Mcp.Parqet.create_activity(%{
            "portfolio_id" => h["portfolio_id"],
            "holding_id" => h["id"],
            "type" => Map.get(p, :income_type, "dividend"),
            "datetime" => p.datetime,
            "shares" => 1,
            "price" => p.amount,
            "currency" => Map.get(p, :currency, "EUR"),
            "description" => Map.get(p, :description, "Rental income")
          })

        {:reply, json(activity), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetListActivities do
  @moduledoc "List activities in a portfolio (read-only), with optional filters by holding, type, date range, and voided status."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.list_activities"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :portfolio_id, :string, required: true
    field :holding_id, :string, required: false, description: "Filter to one holding."

    field :type, :string,
      required: false,
      description:
        "Filter by type (buy|sell|dividend|interest|transfer_in|transfer_out|fees_taxes|deposit|withdrawal)."

    field :from, :string,
      required: false,
      description: "Only activities on/after this ISO date (YYYY-MM-DD)."

    field :to, :string,
      required: false,
      description: "Only activities on/before this ISO date (YYYY-MM-DD)."

    field :include_voided, :boolean,
      required: false,
      description: "Include soft-deleted (voided) activities (default false)."
  end

  @impl true
  def execute(p, frame),
    do: {:reply, json(%{"activities" => Mcp.Parqet.list_activities(s(p))}), frame}
end

defmodule Mcp.Tools.ParqetUpdateActivity do
  @moduledoc "Edit fields of one existing activity (type/datetime/shares/price/fee/tax/currency/description/broker) by id. MUTATES; returns {updated}. To remove an activity use delete_activity (void)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.update_activity"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :id, :string, required: true
    field :type, :string, required: false
    field :datetime, :string, required: false
    field :shares, {:either, {:float, :integer}}, required: false
    field :price, {:either, {:float, :integer}}, required: false
    field :fee, {:either, {:float, :integer}}, required: false
    field :tax, {:either, {:float, :integer}}, required: false
    field :currency, :string, required: false
    field :description, :string, required: false
    field :broker, :string, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    patch = p |> Map.delete(:id) |> s()

    case Mcp.Parqet.update_activity(id, patch) do
      nil -> {:reply, err("Unknown activity: #{id}"), frame}
      updated -> {:reply, json(%{"updated" => updated}), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetDeleteActivity do
  @moduledoc "Soft-delete (void) a local activity. Dry-run unless confirm:true."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.delete_activity"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :id, :string, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    case Mcp.Parqet.get_activity(id) do
      nil ->
        {:reply, err("Unknown activity: #{id}"), frame}

      a ->
        if Map.get(p, :confirm, false) do
          Mcp.Parqet.void_activity(id)
          {:reply, json(%{"voided" => id}), frame}
        else
          {:reply, json(%{"preview" => a, "hint" => "Pass confirm:true to void."}), frame}
        end
    end
  end
end

# ── Quotes / revaluation ────────────────────────────────────────────────────────

defmodule Mcp.Tools.ParqetRevalueHolding do
  @moduledoc "Record a new valuation (quote) for a real-estate/custom/commodity holding, effective at a date. MUTATES; returns the new quote. Only these three kinds are revaluable — stocks/ETFs derive value from buy/sell activities instead."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.revalue_holding"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :holding_id, :string, required: true
    field :value, {:either, {:float, :integer}}, required: true
    field :datetime, :string, required: true, description: "ISO date the valuation is effective."
    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."
  end

  @impl true
  def execute(%{holding_id: hid} = p, frame) do
    case Mcp.Parqet.get_holding(hid) do
      nil ->
        {:reply, err("Unknown holding: #{hid}"), frame}

      h ->
        if h["kind"] in ["real_estate", "custom", "commodity"] do
          quote =
            Mcp.Parqet.create_quote(%{
              "holding_id" => hid,
              "datetime" => p.datetime,
              "price" => p.value,
              "currency" => Map.get(p, :currency, "EUR")
            })

          {:reply, json(quote), frame}
        else
          {:reply,
           err(
             "revalue_holding only applies to real_estate/custom/commodity holdings (got #{h["kind"]})."
           ), frame}
        end
    end
  end
end

defmodule Mcp.Tools.ParqetListQuotes do
  @moduledoc "List valuation history for a holding."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.list_quotes"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :holding_id, :string, required: true
  end

  @impl true
  def execute(%{holding_id: hid}, frame),
    do: {:reply, json(%{"quotes" => Mcp.Parqet.list_quotes(hid)}), frame}
end

defmodule Mcp.Tools.ParqetVoidQuote do
  @moduledoc "Soft-delete (void) a local valuation quote. Dry-run unless confirm:true."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.void_quote"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :id, :string, required: true
    field :confirm, :boolean, required: false
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    case Mcp.Parqet.get_quote(id) do
      nil ->
        {:reply, err("Unknown quote: #{id}"), frame}

      q ->
        if Map.get(p, :confirm, false) do
          Mcp.Parqet.void_quote(id)
          {:reply, json(%{"voided" => id}), frame}
        else
          {:reply, json(%{"preview" => q, "hint" => "Pass confirm:true to void."}), frame}
        end
    end
  end
end

# ── Recurring rent ──────────────────────────────────────────────────────────────

defmodule Mcp.Tools.ParqetCreateRentSchedule do
  @moduledoc "Create a recurring GROSS monthly-rent rule on a real-estate/custom holding. MUTATES; back-rent from start_date through today is posted immediately and returned as backfilled_periods (shape {schedule, backfilled_periods}). For a single payment use log_rental_income instead."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.create_rent_schedule"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :holding_id, :string, required: true

    field :amount, {:either, {:float, :integer}},
      required: true,
      description: "Gross rent per month."

    field :currency, :string, required: false, description: "ISO 4217 (default EUR)."

    field :day_of_month, :integer,
      required: false,
      description: "Day rent is due 1-28 (default 1)."

    field :start_date, :string, required: true, description: "ISO date of the first rent period."

    field :end_date, :string,
      required: false,
      description: "ISO date of the last rent month (omit for open-ended)."

    field :description, :string, required: false, description: "default 'Rent'"

    field :income_type, :string,
      required: false,
      description: "dividend|interest (default dividend)"
  end

  @impl true
  def execute(%{holding_id: hid} = p, frame) do
    case Mcp.Parqet.get_holding(hid) do
      nil ->
        {:reply, err("Unknown holding: #{hid}"), frame}

      h ->
        if h["kind"] in ["real_estate", "custom"] do
          sched =
            Mcp.Parqet.create_rent_schedule(%{
              "portfolio_id" => h["portfolio_id"],
              "holding_id" => h["id"],
              "amount" => p.amount,
              "currency" => Map.get(p, :currency, "EUR"),
              "day_of_month" => Map.get(p, :day_of_month, 1),
              "start_date" => p.start_date,
              "end_date" => Map.get(p, :end_date),
              "income_type" => Map.get(p, :income_type, "dividend"),
              "description" => Map.get(p, :description, "Rent")
            })

          mat = Mcp.Parqet.materialize_schedule(sched, DateTime.utc_now())

          {:reply, json(%{"schedule" => sched, "backfilled_periods" => mat["posted"]}), frame}
        else
          {:reply, err("Rent schedules apply to real_estate/custom holdings (got #{h["kind"]})."),
           frame}
        end
    end
  end
end

defmodule Mcp.Tools.ParqetListRentSchedules do
  @moduledoc "List rent schedules (active only by default)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.list_rent_schedules"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :holding_id, :string, required: false, description: "Filter to one holding's schedules."

    field :include_inactive, :boolean,
      required: false,
      description: "Include paused/ended schedules (default false)."
  end

  @impl true
  def execute(p, frame),
    do: {:reply, json(%{"schedules" => Mcp.Parqet.list_rent_schedules(s(p))}), frame}
end

defmodule Mcp.Tools.ParqetUpdateRentSchedule do
  @moduledoc "Update a rent rule (amount, day_of_month, end_date, description, income_type, or status to pause/end it) by id. MUTATES; already-posted months are left untouched. Returns {updated}."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.update_rent_schedule"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :id, :string, required: true
    field :amount, {:either, {:float, :integer}}, required: false
    field :day_of_month, :integer, required: false
    field :end_date, :string, required: false
    field :description, :string, required: false
    field :income_type, :string, required: false
    field :status, :string, required: false, description: "active|paused|ended"
  end

  @impl true
  def execute(%{id: id} = p, frame) do
    patch = p |> Map.delete(:id) |> s()

    case Mcp.Parqet.update_rent_schedule(id, patch) do
      nil -> {:reply, err("Unknown rent schedule: #{id}"), frame}
      updated -> {:reply, json(%{"updated" => updated}), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetMaterializeRent do
  @moduledoc "Post any rent due up to today across all active schedules (idempotent catch-up). Local-only: this call does not push to Parqet."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.materialize_rent"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(Mcp.Parqet.materialize_all_rent()), frame}
end

# ── Sync log / orphan worklist (local) ──────────────────────────────────────────

defmodule Mcp.Tools.ParqetGetSyncStatus do
  @moduledoc "Recent sync/rebuild log for a portfolio (or all)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.get_sync_status"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :portfolio_id, :string, required: false
    field :limit, :integer, required: false, description: "Max rows (default 20)."
  end

  @impl true
  def execute(p, frame),
    do:
      {:reply,
       json(%{
         "log" => Mcp.Parqet.recent_sync_log(Map.get(p, :portfolio_id), Map.get(p, :limit, 20))
       }), frame}
end

defmodule Mcp.Tools.ParqetListStaleViews do
  @moduledoc "List superseded (orphaned) Parqet portfolios left behind by rebuilds."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.list_stale_parqet_views"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    stale = Mcp.Parqet.list_stale_parqet_views()
    {:reply, json(%{"count" => length(stale), "stale" => stale}), frame}
  end
end

defmodule Mcp.Tools.ParqetMarkViewDeleted do
  @moduledoc "Mark a superseded Parqet portfolio as deleted in the local tracking table, after you have removed it in the Parqet app. MUTATES local bookkeeping only; take parqet_portfolio_id from list_stale_parqet_views."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.mark_parqet_view_deleted"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :parqet_portfolio_id, :string, required: true
  end

  @impl true
  def execute(%{parqet_portfolio_id: pid}, frame) do
    if Mcp.Parqet.mark_parqet_view_deleted(pid) do
      {:reply, json(%{"marked" => pid}), frame}
    else
      {:reply, err("No tracked Parqet view with id: #{pid}"), frame}
    end
  end
end

# ── Parqet Connect tier (live account reads + push-sync) ─────────────────────────

defmodule Mcp.Tools.ParqetConnectUrl do
  @moduledoc "Return the one-time browser URL to authorize the Parqet Connect integration (OAuth) for a FIRST-TIME connection only. Open it once, approve on Parqet, and the live reads (net_worth/get_remote_portfolio) + push-sync (sync_to_parqet) start working. The link is owner-signed and short-lived, and is minted only when Parqet is not already connected — rebinding to a different account requires the owner to disconnect in the Console (passkey) first. Requires parqet:write (connecting enables writes)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.connect_url"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    cond do
      not Mcp.Parqet.Oauth.configured?() ->
        {:reply,
         err(
           "PARQET_CLIENT_ID is not configured. Set it in the Console settings (or the PARQET_CLIENT_ID env), then call connect_url again."
         ), frame}

      Mcp.Parqet.Oauth.connected?() ->
        {:reply,
         err(
           "Parqet is already connected. Disconnect from the Console (owner + passkey) before re-linking."
         ), frame}

      true ->
        {:reply,
         json(%{
           "url" => Mcp.Parqet.Oauth.connect_url(),
           "note" =>
             "Open in a browser and approve on Parqet. Tokens are stored server-side; the link expires in ~10 minutes — call this again for a fresh one."
         }), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetNetWorth do
  @moduledoc "Holistic, fully-valued net worth in ONE call — the right tool for \"what am I worth\". Pulls LIVE valuations from Parqet for EVERY portfolio in the account (incl. read-only broker-synced ones and app-added holdings this MCP never created), FX-converted to one currency, with a grand total. Read-only. If Parqet is unreachable it falls back to the local store and says so via `source`."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.net_worth"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :currency, :string,
      required: false,
      description: "ISO 4217 to FX-convert the totals into (default EUR)."

    field :include_holdings, :boolean,
      required: false,
      description: "Include per-holding rows per portfolio (default true)."

    field :include_archived, :boolean,
      required: false,
      description:
        "Include locally-archived portfolios in the managed_here tagging (default false)."
  end

  @impl true
  def execute(p, frame) do
    {:ok, result} =
      Mcp.Parqet.Sync.net_worth(
        Map.get(p, :currency, "EUR"),
        Map.get(p, :include_holdings, true),
        Map.get(p, :include_archived, false)
      )

    {:reply, json(result), frame}
  end
end

defmodule Mcp.Tools.ParqetGetRemotePortfolio do
  @moduledoc "Read ONE account portfolio by its Parqet id — including read-only/broker-synced ones and app-added holdings this MCP never created, which have NO local mirror. Returns live-valued holdings (share counts, current market values) plus an FX-converted net total. Read-only. Get the parqet_portfolio_id from net_worth; use net_worth for the whole account."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:read"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.get_remote_portfolio"
  @impl Mcp.Tool
  def scopes, do: ["parqet:read"]

  schema do
    field :parqet_portfolio_id, :string,
      required: true,
      description: "The Parqet account portfolio id (from net_worth)."

    field :currency, :string,
      required: false,
      description: "ISO 4217 to FX-convert the net total into (default EUR)."
  end

  @impl true
  def execute(%{parqet_portfolio_id: pid} = p, frame) do
    case Mcp.Parqet.Sync.remote_portfolio(pid, Map.get(p, :currency, "EUR")) do
      {:ok, result} -> {:reply, json(result), frame}
      {:error, :not_connected} -> {:reply, err(not_connected()), frame}
      {:error, msg} -> {:reply, err(to_string(msg)), frame}
    end
  end

  defp not_connected,
    do: "Parqet is not connected — authorize once via parqet.connect_url, then retry."
end

defmodule Mcp.Tools.ParqetSyncToParqet do
  @moduledoc "Push new local holdings/activities/quotes for a portfolio UP to Parqet (incremental + idempotent — only rows not yet pushed are sent; Parqet dedups regardless). Creates the integration-owned Parqet portfolio on first run. MUTATES the external Parqet account. Use after add_* edits for a local-first portfolio (real estate, metals)."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.sync_to_parqet"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true
  end

  @impl true
  def execute(%{portfolio_id: pid}, frame) do
    case Mcp.Parqet.Sync.sync_portfolio(pid) do
      {:ok, result} -> {:reply, json(result), frame}
      {:error, msg} -> {:reply, err(to_string(msg)), frame}
    end
  end
end

defmodule Mcp.Tools.ParqetRebuildView do
  @moduledoc "Regenerate the ENTIRE Parqet view for a portfolio from local data into a FRESH Parqet portfolio. Use after edits/deletions (the Connect API is create-only, so in-place edits cannot reach Parqet). Dry-run by default; pass confirm:true to proceed. Returns the OLD Parqet portfolio id, which you must delete manually in the Parqet app. MUTATES the external Parqet account."
  use Anubis.Server.Component, type: :tool, scopes: ["parqet:write"]
  use Mcp.Tool
  import Mcp.Parqet.ToolUtil
  @impl Mcp.Tool
  def name, do: "parqet.rebuild_parqet_view"
  @impl Mcp.Tool
  def scopes, do: ["parqet:write"]

  schema do
    field :portfolio_id, :string, required: true

    field :confirm, :boolean,
      required: false,
      description: "Pass true to proceed; otherwise returns a dry-run preview."

    field :new_name, :string,
      required: false,
      description: "Optionally rename the portfolio as part of the rebuild."
  end

  @impl true
  def execute(%{portfolio_id: pid} = p, frame) do
    case Mcp.Parqet.get_portfolio(pid) do
      nil ->
        {:reply, err("Unknown portfolio: #{pid}"), frame}

      pf ->
        if Map.get(p, :confirm, false) do
          case Mcp.Parqet.Sync.rebuild_portfolio(pid, Map.get(p, :new_name)) do
            {:ok, result} -> {:reply, json(result), frame}
            {:error, msg} -> {:reply, err(to_string(msg)), frame}
          end
        else
          {:reply,
           json(%{
             "preview" => %{
               "portfolio" => pf["name"],
               "current_parqet_id" => pf["parqet_portfolio_id"]
             },
             "warning" =>
               "This creates a NEW Parqet portfolio and leaves the old one for you to delete in the app. Pass confirm:true to proceed."
           }), frame}
        end
    end
  end
end
