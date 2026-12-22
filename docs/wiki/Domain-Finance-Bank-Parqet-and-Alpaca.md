# Finance, Bank, Parqet, Alpaca, and Scalable Capital

Financial scopes deserve careful separation: local bookkeeping, read-only
federation, provider synchronization, and real brokerage effects are different
authority tiers.

Every scope in the financial provider namespaces covered here, plus the
aggregate <code>finance:*</code> namespace, is sensitive at grant time. Adding a
scope requires a fresh passkey; a scope already held when this classification is
tightened remains effective without retroactive re-approval. This grant boundary
does not turn Direct-tier reads or writes into per-action approvals. Tool policies
such as Alpaca trade approval remain a separate execution tier.

## Parqet

Scopes:

- <code>parqet:read</code> — sensitive grant
- <code>parqet:write</code> — sensitive grant

Persistence: <code>parqet.db</code>.

The local ledger is the system of record for:

- portfolios,
- holdings,
- activities,
- quotes/revaluations,
- rent schedules,
- liabilities/cash/real estate/commodities/custom assets,
- remote-view synchronization metadata.

Parqet Connect is optional. Without a client id, local ledger tools continue to
work while Connect-tier operations fail closed.

The OAuth integration is a public PKCE client with no client secret. Its callback
must match <code>&lt;PUBLIC_URL&gt;/oauth/parqet/callback</code>.
Token exchange, refresh, and disconnect share one provider-scoped mutation
lock. Refresh persistence also compares the refresh token it started with, so a
late response cannot overwrite a newer grant or recreate a binding after
disconnect. Rebinding is therefore an explicit disconnect followed by a fresh
authorization; the fresh grant clears obsolete keepalive health while retained
failure diagnostics remain available.

Background workers:

- token keepalive every six hours,
- due-rent synchronization every twelve hours.

Both self-gate when the integration is unavailable.

## Alpaca

Scopes:

- <code>alpaca:read</code> — sensitive grant
- <code>alpaca:trade</code> — sensitive grant and per-action approval

Read tools cover account, positions, order state, calendar/clock/assets,
watchlists, portfolio history, and market data.

The account response remains provider-shaped. It does not promise or locally
reconstruct the retired <code>pattern_day_trader</code>,
<code>daytrade_count</code>, or <code>daytrading_buying_power</code> fields.

Trade effects:

- place stock order,
- cancel order,
- close position.

Each effect enters the approval substrate. A delegated policy may auto-execute
only within its configured amount/target/expiry/daily limits.

For a position close, the amount policy conservatively resolves:

- the absolute current market value for a full close,
- absolute requested quantity times a conservative current price for
  <code>qty</code>,
- absolute current market value times <code>percentage / 100</code>.

A missing position, unparseable value, missing price, or other uncertainty makes
the amount unknown. Unknown always falls back to manual approval, including when
the delegated policy omits dollar caps. Quantity and percentage cannot be
combined; quantity must be positive, and percentage must be greater than zero
and no greater than 100. Omitting both still requests a full close. Clients must
not split a close to fit a per-action cap: that cap evaluates each action, not a
cumulative sequence. A server-enforced cumulative boundary requires an
appropriate daily notional cap.

Approval submission can either return a pending request id or finish through a
delegated policy without one. The exact initial and polling response shapes are
documented in [Approvals and Delegation](Approvals-and-Delegation). An approval
state of <code>executed</code> is published only after the Alpaca executor
returned with a recorded outcome, not as proof of a fill; inspect the returned
Alpaca order with <code>alpaca_get_order</code>. An in-flight or interrupted
single-use claim remains <code>approved</code> with no outcome and must not be
retried blindly.

### Trading-history limits

<code>alpaca_get_orders</code> with <code>status=closed</code> lists terminal
orders, not only fills. The result can also contain canceled, rejected, or expired
orders. Aggregated order rows and <code>alpaca_get_portfolio_history</code>'s
account-wide equity/profit-and-loss series do not provide complete
position-lifecycle, lot, fee, correction, and realized-profit-and-loss evidence.
Open-position reads also cease to carry the closed position's cost basis.

Pending approval requests have not yet become Alpaca orders and therefore never
appear in <code>alpaca_get_orders</code>, so their absence there is not evidence
that nothing was staged. <code>alpaca_check_approval_status</code> polls only an
already known <code>request_id</code>; it does not list requests.

<code>alpaca_list_approval_requests</code> covers the case where the
<code>request_id</code> was never received — a staging call whose response was
lost to a timeout or a dropped connection. It returns the approval-gated Alpaca
requests staged by the calling connection, newest first, hard-filtered to that
connection and without the staged payload; each entry carries
<code>request_id</code>, tool, target, descriptor, status, timestamps, and any
recorded outcome.

<code>target</code> and <code>descriptor</code> answer different questions.
<code>target</code> is the delegation policy's allow/deny dimension, so it means
exactly what a grant matches on — a ticker, and nothing for a cancellation.
That coarseness is what makes a listing ambiguous, since two pending buys of one
symbol share tool, target, status, and epoch-second timestamp.
<code>descriptor</code> is the short self-contained summary that separates them:
<code>buy 2 AAPL limit day @150</code>, <code>buy $500 AAPL market gtc</code>,
<code>close 50% EWJ</code>, <code>cancel &lt;order_id&gt;</code>. It covers every
field of the tool's own input schema — side, size, type, time in force, limit
and stop price, extended hours, close mode, order id — so no intent-defining
field is silently omitted and two requests differing in any of them never
collide. It is built only from what the calling connection itself staged; the
server-minted <code>client_order_id</code> is not included, and the whole string
is truncated so one oversized field cannot bloat a page. Match recovered
requests on <code>descriptor</code>.

Terminal requests are included so an already-executed order is distinguishable
from one that was never staged — and because they are retained, a busy
connection accumulates history, so <code>offset</code> pages further back. Not
appearing on the first page is not proof a request does not exist.

This matters because staging is deliberately not deduplicated: every submission
inserts an independent request, so a blind retry of a lost staging call produces
a second request that can be approved separately from the first. A client that
did not see a staging response must list before it re-stages.

Consequently, the current read surface cannot reliably prove a client-side
loss-streak rule, such as a limit on the number of net-loss positions closed
within a period. A client that requires such a circuit breaker must block new
entries when history or coverage is incomplete. The smallest safe follow-up is
a persistent, idempotently reconciled
realized-profit-and-loss ledger sourced from authoritative broker fill/activity
data, with an explicit coverage marker and a narrow read-only closed-position
endpoint. If the broker supplies an authoritative realized-profit-and-loss
endpoint, exposing that read-only result with equivalent completeness metadata is
the smaller alternative. Terminal orders or aggregate equity alone must not be
treated as a substitute, and this documentation does not define a speculative
lot-assignment engine.

<code>ALPACA_PAPER</code> defaults to paper trading. Setting it to
<code>false</code> changes the trading API to live; treat that deployment setting
as a material operational decision.

## Scalable Capital

Scopes:

- <code>scalable:read</code> — sensitive grant
- <code>scalable:write</code> — sensitive grant

Scalable is a read-only local gateway to Scalable Capital's hosted Streamable
HTTP MCP endpoint at <code>https://mcp.scalable.capital/mcp</code>. It does not
reuse the Alpaca namespace, scopes, credentials, or trading tools; every existing
<code>alpaca.*</code> identifier remains unchanged.

The connection is established with Scalable's fixed first-party authorization,
token, and dynamic-client-registration endpoints. The server registers a public
native client on demand with the fixed
<code>http://127.0.0.1:49179/oauth/scalable/callback</code> redirect, then uses
Authorization Code with S256 PKCE and requests
<code>openid profile offline_access</code>. No operator-provided Scalable client
secret or endpoint override is required. A native redirect is necessary because
Scalable allowlists hosted HTTPS callbacks.

This integration is unofficial. The project is not affiliated with Scalable
Capital, and the connection depends on the provider continuing to accept a
dynamically registered native client, so it can stop working without notice.
Read the provider's current terms before connecting an account.

First activate MCP access in the Scalable app under Profile → Security, then
select <strong>connect</strong> in Console → Data Sources. After the owner grants
access, the browser redirects to the fixed loopback address and normally shows
that the page cannot be reached; the umbrella does not listen there. The signed
Connect link opens a public-origin, owner-gated, no-store handoff page that stays
open. Copy the full address from the provider tab, return to that original
handoff page, paste it into <strong>Scalable callback URL</strong>, and select
<strong>Complete connection</strong>. The completion POST is CSRF-protected and
request logging is disabled. It accepts only the exact loopback scheme, host,
port, and path plus one unique query value per field. Neither callback URL,
authorization code, nor state is written to umbrella application request logs.
The paste is not reflected and does not persist the callback URL, authorization
code, or provider query values. Only the OAuth state row created before
redirect—an opaque lookup key, encrypted PKCE verifier, and expiry—exists until
it is consumed once or expires after 15 minutes.

Access tokens refresh shortly before expiry, and rebinding requires an explicit
disconnect first. Callback state is consumed before token exchange. If that
exchange fails, the old browser URL cannot be retried: select
<strong>connect</strong> again to request a fresh handoff link, restart
authorization, and paste the new loopback URL.
OAuth requests have a 15-second total timeout and 256 KiB response limit; a token
response without a positive lifetime fails closed rather than becoming an
effectively permanent credential.
Each hosted operation uses one ephemeral MCP session. Capability pages remain in
that same session; requests to the fixed provider URL do not follow redirects,
the full operation is capped at 60 seconds, and response streaming stops at 10
MiB. OAuth credentials, bearer headers, tool arguments, and financial responses
use a telemetry-private HTTP/1 checkout from the named <code>Mcp.Finch</code>
pool and never enter ordinary Finch request telemetry. Safe connection lifecycle
telemetry and pool metrics remain available. The transport and pool each admit
at most 16 concurrent requests so retries cannot grow tasks or sockets without
bound.

Persistence: <code>scalable.db</code>. It contains the one-deployment dynamic
client registration, OAuth token set, and short-lived PKCE states. Access and
refresh tokens and PKCE code verifiers are encrypted at rest; the public client
registration metadata and opaque state lookup key remain ordinary bounded
metadata. The manually pasted callback URL and provider authorization code are
never stored. Disconnect removes the token set and outstanding callback states
while retaining the reusable fixed-loopback registration.

The local tools are deliberately small:

- <code>scalable_status</code> reports privacy-safe connection, expiry, scope,
  and refresh-error state.
- <code>scalable_connect_url</code> creates the short-lived owner browser URL.
  Its <code>scalable:write</code> scope authorizes only this connection helper; it
  does not authorize any upstream portfolio mutation or order.
- <code>scalable_list_capabilities</code> fetches live tool schemas after the
  account is authenticated and returns only code-allowlisted reads.
- <code>scalable_read</code> invokes one of those fixed read operations using the
  live input schema returned for that account and rollout.

Scalable publishes operation names but not a stable unauthenticated JSON-schema
catalog. The gateway therefore discovers schemas only at runtime after OAuth,
while keeping authority in code. The fixed 18-operation read allowlist is:

- <code>get_account_profile</code>
- <code>list_accessible_portfolios</code>
- <code>get_portfolio_overview</code>
- <code>get_portfolio_holdings</code>
- <code>get_portfolio_cash_breakdown</code>
- <code>get_portfolio_performance</code>
- <code>list_portfolio_transactions</code>
- <code>get_transaction_details</code>
- <code>get_overnight_summary</code>
- <code>search_securities</code>
- <code>search_derivatives</code>
- <code>get_security_quote</code>
- <code>get_security_chart</code>
- <code>get_security_news</code>
- <code>list_watchlist_items</code>
- <code>list_price_alerts</code>
- <code>list_savings_plans</code>
- <code>get_savings_plan_config</code>

Remote annotations and newly advertised operations cannot widen that allowlist.
These 11 published mutation/order operations are explicitly withheld:

- <code>add_watchlist_item</code>
- <code>remove_watchlist_item</code>
- <code>create_price_alert</code>
- <code>remove_price_alert</code>
- <code>upsert_savings_plan</code>
- <code>remove_savings_plan</code>
- <code>preview_buy_order</code>
- <code>submit_buy_order</code>
- <code>preview_sell_order</code>
- <code>submit_sell_order</code>
- <code>cancel_order</code>

There is intentionally no <code>scalable:trade</code> scope and no generic
upstream-call escape hatch. Scalable trading remains unavailable until its live
schemas and fresh upstream confirmation semantics can be validated and wrapped
as fixed, content-bound local effects with fresh owner approval. Runtime tool
annotations alone are not trusted authority and cannot satisfy that contract.

## Bank

Scopes:

- <code>bank:read</code> — sensitive grant
- <code>bank:write</code> — sensitive grant

Persistence: <code>bank.db</code>. A store that predates this project can be
adopted in place, with an Ecto-specific migration ledger.

No bank connection ships in this repository. The context is a read and curation
surface over an externally populated cache: nothing in the published code
performs Enable Banking authorization or synchronization, and no setting
configures it. On a fresh installation the account, balance, and transaction
reads return nothing and <code>bank_health</code> reports zero sessions,
accounts, and transactions.

The context holds a PSD2/Enable-Banking cache and local interpretation:

- sessions/accounts/balances/transactions,
- reports by month/counterparty/category,
- recurring analysis,
- categories and rules,
- merchant aliases,
- nudges and acknowledgements.

Bank writes change local categorization and labels. They are sensitive at scope
grant time but do not use a fresh per-action passkey.

## Federated Finance

Scope: <code>finance:read</code> — sensitive aggregate grant.

Sources:

- Parqet
- Alpaca
- Scalable Capital
- Bank

Scalable is registered as a peer source and therefore appears in all three
aggregate responses. Before connection it reports <code>unavailable</code>. Once
connected it continues to report <code>unavailable</code> with an explicit
pending-contract reason until authenticated runtime schemas and representative
payload shapes have been reviewed and can be normalized without guessing. Use
<code>scalable_list_capabilities</code> and <code>scalable_read</code> for direct
allowlisted reads in the meantime; the aggregate never silently fabricates a
Scalable balance, holding, or net-worth shape.

Tools return:

- net worth by source/currency,
- balances by source,
- holdings by source.

The aggregator never computes one grand total because:

- sources can overlap,
- currencies can differ,
- no FX source is assumed.

Each provider is isolated as <code>ok</code>, <code>unavailable</code>, or
<code>error</code>. Healthy sources survive another source's failure.

The grant is intentionally forward-compatible: <code>finance:read</code> derives
and includes the read scope of every configured Finance account-source adapter,
without requiring a second consent when a new adapter is configured later. The
single owner has accepted that silent expansion. Scalable's registered adapter
therefore makes <code>scalable:read</code> part of the current aggregate grant,
even while its normalized rows remain unavailable. Treat the grant as continuing
authority over the configured Finance source set, not as a frozen list of the
four defaults above.

## Security guidance

- Require fresh passkey review when adding any Parqet, Scalable, Alpaca, Bank,
  or aggregate Finance scope; do not confuse that grant ceremony with later
  Direct-tier calls.
- Grant <code>finance:read</code> only when the client should see Bank-derived summaries.
- Keep <code>alpaca:trade</code> absent from read-only analytical clients.
- Keep Scalable mutations and orders unavailable until they have fixed local
  schemas and an approval-safe upstream-confirmation contract.
- Prefer paper trading until the complete approval path and limits are verified.
- Configure narrow delegated target/amount/daily limits.
- Review auto-execution notifications and approval audit history.
- Never sum source values unless the account topology and currency conversion
  have been reviewed outside the tool.

## Configuration

Parqet:

- <code>PARQET_CLIENT_ID</code>
- optional scope/authorize/token/base overrides

Alpaca:

- <code>ALPACA_API_KEY</code>
- <code>ALPACA_SECRET_KEY</code>
- <code>ALPACA_PAPER</code>

Scalable requires no environment credential or configurable provider endpoint.
Connect and disconnect it from Console → Data Sources. Its registered native
callback is fixed at
<code>http://127.0.0.1:49179/oauth/scalable/callback</code> and is independent of
the deployment's public origin. The loopback redirect is a browser handoff, not
an application listener: copy the complete address and submit it only through
the owner-gated page opened by the Console's signed Scalable Connect link.

The bank context has no configuration in this repository. Adopting an existing
bank store is specific to a deployment, and its data must never be placed in the
Wiki.
