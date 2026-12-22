defmodule Mcp.Finance.AccountSource do
  @moduledoc """
  A financial account source presented as a peer adapter so `Mcp.Finance` can show
  providers side by side. These are PEERS, not a hierarchy — a brokerage is not
  "under" a bank.

  Deliberately NO cross-source aggregation in the contract: each source reports its
  own value keyed by ITS currency. The umbrella never sums across sources or
  currencies, because sources can overlap (Parqet already aggregates broker-synced
  accounts, which may include the Alpaca/bank assets) and no FX rate is fabricated.

  Returns use a three-way status so the aggregator can render honestly:
  `{:ok, data}` | `{:unavailable, reason}` (not configured / nothing synced) |
  `{:error, message}` (configured but the call failed).
  """

  @typedoc "Per-currency amounts in that currency's major unit (e.g. %{\"EUR\" => 1_000.0})."
  @type currencies :: %{optional(String.t()) => number()}

  @type net_worth_ok :: %{
          required(:currencies) => currencies(),
          optional(:detail) => map(),
          optional(:note) => String.t()
        }

  @type result(t) :: {:ok, t} | {:unavailable, String.t()} | {:error, String.t()}

  @doc "Stable source id (for example, \"parqet\", \"alpaca\", or \"bank\")."
  @callback source_id() :: String.t()

  @doc """
  Per-source read scope whose data is included by the aggregate `finance:read`
  scope. New sources should declare this explicitly when their scope does not
  follow the legacy `<source_id>:read` convention.
  """
  @callback read_scope() :: String.t()

  @doc "Human label for the source."
  @callback label() :: String.t()

  @doc "True iff the source is configured and could return data (cheap; no network)."
  @callback available?() :: boolean()

  @doc "The source's own net worth, keyed by its currency. `opts[:currency]` is a hint sources may ignore."
  @callback net_worth(opts :: keyword()) :: result(net_worth_ok())

  @doc "Cash / account balances for the source."
  @callback balances() :: result([map()])

  @doc "Position-level holdings for the source (brokerages / portfolios; not all sources have these)."
  @callback holdings() :: result([map()])

  @optional_callbacks read_scope: 0, balances: 0, holdings: 0
end
