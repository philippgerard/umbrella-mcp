# Finance tools — a read-only view ACROSS the peer account sources (Parqet,
# Alpaca, Scalable Capital, Bank) behind `Mcp.Finance.AccountSource`. Honest by design: every figure
# is per-source and per-currency; the umbrella computes no cross-source or
# cross-currency grand total (sources can overlap and no FX is fabricated). The
# sensitive per-source actions (alpaca trade, bank auth, parqet writes) stay in
# their own contexts behind their own scopes.

defmodule Mcp.Finance.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
end

defmodule Mcp.Tools.FinanceNetWorth do
  @moduledoc "Net worth across every financial source (Parqet portfolios incl. broker-synced, Alpaca and Scalable brokerages, bank accounts), shown PER SOURCE and PER CURRENCY. No single grand total is computed: sources can overlap (Parqet already aggregates broker accounts) and no FX rate is fabricated — trust each source's own currency-keyed value. Read-only. Unconfigured, unsynced, or not-yet-normalized sources are flagged `unavailable`, not errored."
  use Anubis.Server.Component, type: :tool, scopes: ["finance:read"]
  use Mcp.Tool
  import Mcp.Finance.ToolUtil
  @impl Mcp.Tool
  def name, do: "finance.net_worth"
  @impl Mcp.Tool
  def scopes, do: ["finance:read"]

  schema do
    field :currency, :string,
      required: false,
      description:
        "ISO 4217 hint for sources that FX-convert (Parqet → this currency; default EUR). Alpaca/bank report their own native currency regardless."
  end

  @impl true
  def execute(p, frame) do
    opts =
      case Map.get(p, :currency) do
        c when is_binary(c) and c != "" -> [currency: c]
        _ -> []
      end

    {:reply, json(Mcp.Finance.net_worth(opts)), frame}
  end
end

defmodule Mcp.Tools.FinanceBalances do
  @moduledoc "Cash / account balances across every financial source (Parqet local cash accounts, Alpaca cash + buying power, Scalable when its runtime contract is normalized, and bank account balances), per source and currency. Read-only."
  use Anubis.Server.Component, type: :tool, scopes: ["finance:read"]
  use Mcp.Tool
  import Mcp.Finance.ToolUtil
  @impl Mcp.Tool
  def name, do: "finance.balances"
  @impl Mcp.Tool
  def scopes, do: ["finance:read"]

  schema do
  end

  @impl true
  def execute(_p, frame), do: {:reply, json(Mcp.Finance.balances()), frame}
end

defmodule Mcp.Tools.FinanceHoldings do
  @moduledoc "Position-level holdings across the financial sources that have them (Parqet portfolios, Alpaca positions, and Scalable once its runtime contract is normalized). Bank accounts have no positions. Read-only."
  use Anubis.Server.Component, type: :tool, scopes: ["finance:read"]
  use Mcp.Tool
  import Mcp.Finance.ToolUtil
  @impl Mcp.Tool
  def name, do: "finance.holdings"
  @impl Mcp.Tool
  def scopes, do: ["finance:read"]

  schema do
  end

  @impl true
  def execute(_p, frame), do: {:reply, json(Mcp.Finance.holdings()), frame}
end
