# Configuration

Configuration has two layers:

1. Process environment loaded by <code>config/runtime.exs</code> and the
   development endpoint configuration.
2. Encrypted Console Settings rows that override selected application keys live.

Never put real values in documentation, commits, issue comments, or copied logs.

## Precedence

For a cataloged setting, precedence is:

1. A stored Console override, when present.
2. The validated process-environment value.
3. The catalog's privacy-preserving default.

Optional provider and integration environment fallbacks are loaded in
development and production, but not in test, so a developer's shell cannot
silently make tests non-hermetic. Production database paths, owner bootstrap
secret, encryption keys, release endpoint settings, and clustering remain
production-only configuration.

At runtime, <code>config/runtime.exs</code> first loads the environment fallback.
<code>Mcp.Secrets.load_into_env/0</code> then decrypts any stored override and
replaces the same flat application key that the owning context reads.

On boot, all repositories and migrations complete before a supervised Settings
barrier decrypts and applies these overrides. Only after that barrier succeeds
may outbound processes, Oban automation, or the MCP server start. A store read
or decryption failure, an unknown stored key, or a malformed typed value aborts
startup rather than allowing consumers to run with stale or type-confused
configuration.

Setting a value in Console writes the encrypted row and updates the running
application immediately. Clearing the row restores the environment-backed value.
When no explicit environment value exists, clearing a typed setting restores its
catalog default. Neither operation requires a redeploy.

Secret values are write-only by default. The sole exception is the encrypted-
store <code>beeper.ingest_token</code>, which has a fresh-passkey, one-copy
recovery path for provisioning another Mac. Its plaintext is never rendered by
LiveView or HTML. Owner-visible typed settings are decrypted only for the
authenticated private Console and are rendered with type-specific controls.

## Core runtime

| Variable | Required | Purpose |
|---|---:|---|
| <code>PHX_SERVER</code> | Production | Starts both Phoenix endpoints |
| <code>DATA_DIR</code> | Production | Root for per-context SQLite files and local stores |
| <code>POOL_SIZE</code> | No | SQLite repo pool size, default 5 |
| <code>PORT</code> | No | Public endpoint port |
| <code>CONSOLE_PORT</code> | Production | Loopback Console port; development is fixed at <code>4001</code> |
| <code>PHX_HOST</code> | Exposed development or production | Public host; a nonblank development value enables exposed-development mode and is the HTTPS issuer fallback when <code>PUBLIC_URL</code> is absent |
| <code>PUBLIC_URL</code> | Recommended in exposed development and production | Exact OAuth issuer/public origin, including scheme |
| <code>TRUST_X_FORWARDED_FOR</code> | No | Trust the right-most forwarded client address for rate limiting; default <code>false</code> |
| <code>CONSOLE_HOST</code> | Production | Stable Console TLS host and WebAuthn RP origin |
| <code>OWNER_USERNAME</code> | No | Console owner name, default <code>owner</code> |
| <code>OWNER_PASSWORD</code> | Production | Owner login and first-passkey bootstrap; development and test use the tracked default described in [Getting Started](Getting-Started#manual-localhost-development) |
| <code>CONSOLE_LOGIN_CHALLENGE_CAPACITY</code> | No | Concurrent unauthenticated passkey-login challenges, default 4,096; password login remains available when full |
| <code>SECRET_KEY_BASE</code> | Exposed development or production | Phoenix crypto and fallback key derivation; AgentBox generates the development value |
| <code>SECRETS_KEY</code> | Recommended | Base64 32-byte encrypted-settings key |
| <code>DOCUMENTS_CIPHER_KEY</code> | Recommended | Base64 32-byte Vault-original key |
| <code>LOCAL_TZ</code> | No | Stable IANA timezone used for local-day computations; defaults to <code>Etc/UTC</code> and is not changed automatically by Home, calendar travel, or live location |
| <code>DNS_CLUSTER_QUERY</code> | No | DNSCluster query; deployment normally runs one node |

OAuth issuer equality is exact. If a client reaches
<code>https://mcp.example</code>, configure that exact scheme/host in
<code>PUBLIC_URL</code>.
In production, <code>PHX_HOST</code> configures the Phoenix endpoint URL.
When <code>PUBLIC_URL</code> is set explicitly, keep its HTTPS authority aligned
with <code>PHX_HOST</code>.

For ordinary manual development, leave <code>PHX_HOST</code> and
<code>PUBLIC_URL</code> unset; both endpoints then remain on loopback. A
nonblank <code>PHX_HOST</code> in development selects the deliberately narrower
exposed-development mode and requires a secret of at least 64 bytes in
<code>SECRET_KEY_BASE</code>. For example, use
<code>PHX_HOST=mcp.example</code> with
<code>PUBLIC_URL=https://mcp.example</code>. The exact
<code>PUBLIC_URL</code> is used when present; otherwise the issuer uses the
HTTPS origin formed from <code>PHX_HOST</code>.
The sole HTTP exception is AgentBox on OrbStack, where the generated local
origin is provider-advertised; arbitrary HTTP origins fail startup.
Only <code>McpWeb.Endpoint</code> binds to <code>0.0.0.0</code>; debug error pages,
HEEx source annotations, code reloading, asset watchers, and development-only
routes are disabled.
<code>McpWeb.ConsoleEndpoint</code> remains on loopback.

Keep <code>TRUST_X_FORWARDED_FOR=false</code> unless exactly one trusted reverse
proxy is the only network path to the application port and it replaces
untrusted forwarding metadata. The fail-closed default keys rate limits by the
socket peer; enabling forwarded addresses behind an exposed application port
would let a direct client spoof its rate-limit identity.

## Private-Network Access and Compose

A deployment places an access layer in front of the loopback Console so it is
reachable only from a private network. The tracked Compose file, which is the
maintainer's own deployment, uses a Tailscale sidecar enrolled with
<code>TS_AUTHKEY</code>; [Deployment](Deployment#compose-topology) lists what is
specific to that setup and what another access layer must provide. Never put
enrollment keys, node identifiers, or control-plane configuration into tracked
files or documentation. Persist access-layer state when stable node identity is
required.

That Compose file wraps the access-layer process with a watchdog. Defaults
are deliberately conservative and may be tuned through deployment environment:

| Variable | Default | Purpose |
|---|---:|---|
| <code>MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS</code> | 60 | Delay before active health probing begins |
| <code>MCP_TS_WATCHDOG_INTERVAL_SECONDS</code> | 30 | Delay between active health probes |
| <code>MCP_TS_WATCHDOG_FAILURE_THRESHOLD</code> | 3 | Consecutive failed health/Serve/Console probes before restart |
| <code>MCP_TS_WATCHDOG_WINDOW_SECONDS</code> | 180 | Window for correlating flaky peer and endpoint-timeout logs |
| <code>MCP_TS_WATCHDOG_DERP_THRESHOLD</code> | 12 | Missing-peer relay errors required before one Console timeout is actionable |
| <code>MCP_TS_WATCHDOG_ENDPOINT_TIMEOUT_THRESHOLD</code> | 3 | Console endpoint timeouts that are independently actionable |

The provider state directory remains persistent, so watchdog recovery preserves
the node identity and reapplies the declarative Serve configuration.

## Console Settings catalog

The following values can be overridden live in Console → Settings:

| Context | Settings |
|---|---|
| Email | from, global allowed send recipients, SMTP server/user/password, IMAP host/user/password, read folder, Vault ingest folder |
| CalDAV | server URL, username, password |
| Todos | canonical default CalDAV VTODO write target |
| CardDAV | server URL, username, password |
| Location | ingest token |
| Apple Health | companion ingest token |
| Beeper | bridge ingest token |
| Kagi | API key |
| Last.fm | username, API key |
| Alpaca | API key, secret key |
| LLM | OpenRouter API key |
| Documents | Mistral API key |
| External automation wake endpoint | API URL, API token |
| Food | USDA API key |
| Whoop | client id, client secret |
| Withings | client id, client secret |
| Parqet | client id |
| Environment | local timezone, Environment data synchronization, travel calendars, historical location backfill floor |

Endpoint/host fields that determine where credentials are sent require passkey
approval before changing:

- SMTP relay
- IMAP host
- CalDAV base URL
- CardDAV base URL
- External automation wake endpoint URL

The historical location backfill floor also requires step-up. It is not a
credential destination, but it sets the range of an unattended worker that
reconciles years of older calendar evidence into the stored location timeline,
so a stolen Console session could otherwise start or stop a rewrite of derived
location history that Timeline, Insights, and Apple sleep dating all read from.
Only derived rows are ever replaced, and re-walking rebuilds them from the same
evidence, which is why the gate is on the range rather than on the data.

The global Email allowed-recipient setting also requires step-up because
removing its restrictions widens send authority. Its Console control accepts a
comma-separated list of exact addresses such as
<code>owner&#64;example.com</code> and whole domains such as
<code>@example.com</code>. An empty list means every syntactically valid
recipient is allowed by the global boundary. This boundary is separate from an
Automation policy's recipient allowlist: the delegated list controls
auto-execution and may narrow the global boundary, but it cannot expand it.

This prevents a stolen Console session from redirecting stored credentials to an
attacker-controlled host. Passwords are not staged because pending actions must
not contain plaintext credentials.

Changing the global local timezone is also staged for fresh passkey approval
once any passkey is enrolled. Before the first passkey exists it may be set
during bootstrap. This protects day-bound domain behavior from a stolen Console
session. Delegated-approval daily count and notional caps are different: their
accounting boundary is always the UTC calendar day and cannot be moved by
changing <code>LOCAL_TZ</code>.

The gate covers every mutation path for a step-up setting: saving, clearing, and
<code>import from env</code>. A staged mutation binds the setting revision that
was reviewed. A clear also binds the exact normalized environment/default
fallback that would take effect. If either the stored row or fallback changes
before approval, execution fails closed and the owner must review a fresh
request; conflicting older set/clear approvals cannot silently overwrite newer
state. After passkey enrollment, every Settings-originated step-up mutation opens
the shared inline approval modal for that exact staged row. The setting remains
effective at its old value until execution; <code>Approve later</code> preserves
the same row in Approvals.

For Email allowed recipients, saving a new list, clearing a stored override, and
importing <code>EMAIL_ALLOWED_RECIPIENTS</code> all use this gate after passkey
enrollment. The review spells out when the resulting list is unrestricted and
keeps the exact persisted list behind progressive disclosure.

The Todos default-calendar control discovers VTODO-capable CalDAV collections,
shows their display names, and stores the selected canonical collection URL.
The value selects where a Todo sync creates remote VTODOs for new local-only
todos. It does not restrict ordinary reads: without an explicit per-sync target,
Todo synchronization reads across the available VTODO-capable calendars and
retains the provider identity of already-linked items.

The Environment settings are typed and validated before storage:

- <code>LOCAL_TZ</code> must be a valid IANA timezone and defaults to
  <code>Etc/UTC</code>. It remains the stable primary day timezone until the
  owner explicitly changes it; Home, travel-calendar evidence, and live
  location do not rewrite it.
- <code>ENVIRONMENT_SYNC_ENABLED</code> is a native boolean and defaults to
  disabled. It permits the independent six-hourly Location Forecast and Weather
  jobs to run when their prerequisites are configured; saving it does not enqueue
  an immediate refresh. It controls Environment domain data, not deployment
  environment-variable synchronization.
- <code>ENVIRONMENT_TRAVEL_CALENDARS</code> is a list of calendar names. The
  Console can discover available names from CalDAV and presents them as an
  explicit checkbox picker; saving stores the checked list, not a
  comma-delimited string.

Home is intentionally not a raw Settings value. Console → Settings resolves a
city or place without mutating state, lets the owner choose a bounded canonical
candidate, and persists that candidate as the sole home row in
<code>environment.db</code>. The persisted row includes the canonical provider
identity, coordinates, and timezone needed by Environment. This prevents an
ambiguous free-form edit from silently moving home.

## Out-of-band ingestion

| Variable | Behavior when absent |
|---|---|
| <code>DOC_UPLOAD_TOKEN</code> | <code>POST /upload-document</code> returns 503 |
| <code>IMAGE_UPLOAD_TOKEN</code> | <code>POST /food-photo</code> returns 503; the route may create Food entries and queue analysis |
| <code>LOCATION_INGEST_TOKEN</code> | <code>POST /location</code> returns 503 |
| <code>APPLE_HEALTH_INGEST_TOKEN</code> | <code>POST /health/apple/batches</code>, <code>PUT /health/apple/series/chunks</code>, and <code>POST /health/apple/scan-status</code> return 503 |
| <code>BEEPER_INGEST_TOKEN</code> | <code>POST /crm/chat-activity/batches</code>, <code>POST /crm/chat-activity/preflight</code>, and <code>POST /crm/chat-activity/writer-lease</code> return 503 and Chat activity stays disabled in Data Sources |

Use independent high-entropy tokens. The Apple Health and Beeper bearers must
each be at least 32 bytes and use the RFC 6750 bearer-token character set;
generate them randomly rather than satisfying the length check with a memorable
value. <code>BEEPER_INGEST_TOKEN</code> authenticates only the server batch,
preflight, and writer-lease routes and must be independent from the Beeper Desktop local-read
credential. The macOS bridge stores those as separate Keychain values. Do not
reuse OAuth/service tokens.

For a controlled bridge setup, generate the CRM ingest bearer without a trailing
line feed and save that exact value in both Console → Settings → Beeper → Bridge
ingest token and the app's <strong>CRM ingest token</strong> field:

<pre><code>openssl rand -hex 32 | tr -d '\n' | pbcopy
</code></pre>

Do not use <code>openssl rand -hex 32 | pbcopy</code>. OpenSSL terminates its
hex output with a line feed, and the app rejects that byte rather than silently
changing the credential. Create a separate Beeper Desktop Approved Connection
and paste the value copied by Beeper into <strong>Beeper bearer token</strong>.
Revoke and replace either credential if it is exposed outside its intended
endpoints.

To configure another Mac without rotating the shared CRM bearer, open Console →
Settings → Beeper and choose <strong>copy stored token · passkey</strong>. This
control exists only when <code>beeper.ingest_token</code> has an encrypted stored
override. If the effective source is the deployment environment, first choose
the existing <strong>import from env</strong> action; it copies the exact effective
value into encrypted storage and does not generate or rotate a token.

Each copy attempt stages a value-free
<code>console.reveal_secret</code> PendingAction containing only the catalog
identity, display label, vault-keyed exact expected revision, and Console
provenance. A fresh user-verified passkey authorizes one delivery bound to that
revision and the current Console session. Only the original connected Settings
LiveView may atomically claim the 256-bit capability needed to redeem it.
<strong>Approve later</strong> is therefore useful only while that tab remains
open: open Approvals in a new tab in the same Console session. Approval history
and the Approvals page never show or copy the token.

After approval, the original tab receives that capability only over its LiveView
socket and submits it with the request id in one CSRF-protected,
route-logging-disabled POST. Its no-store response enters JavaScript memory under
a 30-second copy deadline that is checked before copy and whenever the page
resumes, and is placed on the clipboard only after the owner chooses
<strong>copy now</strong>. Plaintext never enters the PendingAction, outcome,
audit, URL, LiveView state or event, rendered HTML, DOM attributes, or browser
storage. Expiry, replay, revision drift, logout, tab disconnect, navigation, or
server restart fails closed and requires a new passkey attempt.

Paste promptly after copying. The hook wipes bytes on active-page expiry,
dismissal, copy, navigation, and destruction; erasure while a browser is
suspended remains best effort. The operating-system clipboard, Universal
Clipboard, and clipboard managers are outside the Console boundary and may
retain or synchronize the owner-authorized transfer.

This copies the current server credential; it does not rotate it or change any
other Mac. Paste it only into the new app's empty <strong>CRM ingest
token</strong> field. Each Mac still needs its own Beeper Desktop Approved
Connection token in the separate <strong>Beeper bearer token</strong> field; that
per-Mac credential and both native-app Keychain values remain write-only. If
exposure or compromise is suspected, rotate the shared CRM bearer and update all
Macs instead of using recovery.

The macOS 14+ Xcode menu-bar app keeps the Beeper and CRM tokens write-only.
When aggregate <code>status.configured</code> is true, both credential rows show
the same fixed-length mask and <strong>Stored</strong> label for the configured
pair. The indicator derives only from that aggregate host status: it does not
query individual Keychain slots, cannot assert either slot's state separately,
and reveals no token bytes, fragments, or length. <strong>Replace
Credentials…</strong> progressively discloses two empty secure fields for a new
pair. A failed save retains both drafts for correction only while Settings
remains open. A successful save or closing Settings clears them and resets the
fresh loopback-risk acknowledgement. Saving or clearing credentials quiesces and
disables the host; credential replacement verifies both readbacks and restores
the prior pair if
either value cannot be written or verified. Its Beeper origin is
fixed to Beeper Desktop's documented plain-HTTP IPv4 loopback address on port
23373; it cannot be redirected to a remote host. Client construction requires
the explicit <code>.acceptUnauthenticatedLoopbackSource</code> trust assumption.
That opt-in records rather than removes the risk: a same-user process that wins
or swaps the port can receive the Beeper bearer because the listener is not
cryptographically authenticated. Its CRM origin parser accepts only a bare
HTTPS origin: no user info, path other than <code>/</code>, query, or fragment.
The configured origin is plain selectable text rather than a link; destination
editing is hidden until the owner chooses the explicit change action.
Transport uses an ephemeral session with caches, cookies, credential storage,
proxy inheritance, and redirects disabled. The app persists the canonical CRM
origin, activation acceptance, configuration revision, a random durable writer
grant and last owned epoch, and desired
launch-at-login state inside encrypted local state. Changing the origin requires
a destructive confirmed reset and fails while the exact-byte outbox is nonempty.
Fresh configuration stays disabled. The primary Bridge Enabled switch mirrors
<code>status.enabled</code>. While it is off, one subordinate checkbox requires
fresh acknowledgement of the loopback threat before every enable. Server
active/standby coordination is mandatory: multiple updated installations may
stay enabled, but only the current five-minute writer-lease holder reads Beeper
or uploads new batches. Other installations show <strong>Standby</strong>, poll
using the server-provided interval, and synchronize automatically after
acquiring an expired or released lease. A failed activation leaves the switch
off, and turning it off disables the bridge. Settings has no duplicate Activate or Disable buttons, and
Runtime retains only <strong>Sync Now</strong>. Saving credentials never
activates the bridge; enabling starts the default 365-day initial metadata scan. The
release workflow can produce a Developer-ID-signed and notarized draft,
but that is not publication or production authority. The production token
remains unset until the signed-build privacy review and controlled canary pass.

## External Automation, Cron, and Notifications

| Variable | Purpose |
|---|---|
| <code>LETHE_API_URL</code> | Base URL of the optional external agent wake endpoint, the target of the built-in <code>prompt</code> action |
| <code>LETHE_API_TOKEN</code> | Bearer token for the wake endpoint |
| <code>ACTIONS</code> | Optional JSON allowlist for operator-owned command/webhook actions |
| <code>NOTIFY_WEBHOOK_URL</code> | Owner notifications for delegated actions/audit problems |

Both wake endpoint values must exist before the built-in prompt action is
available. They can also be managed through Console Settings, where they appear
in the <code>lethe</code> group. An absent notification webhook falls back to
logging; it does not disable audit.

"Lethe" is the maintainer's separate agent. It is not part of this repository,
and the application uses it only through this optional endpoint. The
<code>LETHE_*</code> variables and the <code>lethe</code> Settings context with
its <code>api_url</code> and <code>api_token</code> keys keep the name because
they are persisted identifiers: a stored Settings row that no longer matches the
catalog stops the application from starting. Elsewhere the Console and the tool
descriptions call it the external agent. Any HTTP service that implements the
contract below can serve as the wake endpoint.

The action sends <code>POST /wake</code>, relative to the configured base URL,
with the bearer token and a JSON body that holds the prompt as
<code>message</code> and, for a scheduled job, the job name as
<code>task_name</code>. The request stays open for up to five minutes while the
agent turn runs. A 2xx response counts as success unless its JSON body reports
<code>success: false</code>, <code>turn_completed: false</code>, or a non-empty
<code>error</code> value; a body without those fields keeps plain HTTP-status
semantics. When present, <code>success</code> and <code>turn_completed</code>
must be booleans, and a response that sends another type is rejected. Run history retains the optional response fields
<code>run_id</code> (a UUID), <code>failure_kind</code>, and
<code>imessage_status</code> only when they match code-owned allowlists. The
last field name is historical: it reports the status of the wake service's own
notification queue. The response body is never stored.

## Search and model providers

| Variable | Purpose |
|---|---|
| <code>KAGI_API_KEY</code> | Kagi search/extract |
| <code>OPENROUTER_API_KEY</code> | Internal general LLM gateway |
| <code>OPENROUTER_MODEL</code> | Default OpenRouter route override |
| <code>OPENROUTER_TIMEOUT_MS</code> | Request timeout |
| <code>MISTRAL_API_KEY</code> | Vault OCR and first-party classification |

The model picker is allowlisted in application config. Free-string remote model
selection is rejected. Vault routes remain pinned to Mistral and ignore
OpenRouter model overrides.

## Health providers

Whoop:

- <code>WHOOP_CLIENT_ID</code>
- <code>WHOOP_CLIENT_SECRET</code>
- <code>WHOOP_ADAPTER_ENABLED</code>
- <code>WHOOP_LOOKBACK_DAYS</code>
- <code>WHOOP_BACKFILL_DAYS</code>
- <code>WHOOP_SYNC_CRON</code>

Withings:

- <code>WITHINGS_CLIENT_ID</code>
- <code>WITHINGS_CLIENT_SECRET</code>
- <code>WITHINGS_ADAPTER_ENABLED</code>
- <code>WITHINGS_LOOKBACK_DAYS</code>
- <code>WITHINGS_BACKFILL_DAYS</code>
- <code>WITHINGS_SYNC_CRON</code>

Credentials make a provider configurable; adapter enable and owner OAuth linkage
determine whether scheduled sync actually runs.

Provider authority over HealthKit mirrors (both application keys, both optional):

- <code>:apple_health_mirror_origins</code> declares exact HealthKit bundle ids
  that belong to a connector this installation also syncs directly, for example
  a scale app whose measurements arrive both from its own cloud and through Apple
  Health. Each entry maps a bundle id to a connector slug. This is an owner
  declaration: the ingest path never infers a provider identity from a bundle id,
  and an undeclared app stays an opaque producer.
- <code>:environment_location_backfill_floor</code> is unset by default, which
  means the historical location backfill never runs. It is a typed Console
  setting under Environment, so it can be set and cleared in Console → Settings
  without a redeploy, and also accepts an
  <code>ENVIRONMENT_LOCATION_BACKFILL_FLOOR</code> deployment fallback. The date
  is validated when saved: an unparseable value is refused with an error rather
  than accepted and discovered later. Because it is a typed setting, a malformed
  <code>ENVIRONMENT_LOCATION_BACKFILL_FLOOR</code> now aborts startup instead of
  leaving a backfill that quietly never runs — but only when no Console override
  is stored, since a stored row is applied in place of the deployment fallback
  and is never normalized against it. Clearing the Console row
  restores the deployment value or the unset default. After a passkey is
  enrolled, saving and clearing both stage an exact row for passkey review and
  apply only once approved; before enrollment they apply inline like any other
  bootstrap change. Applying never starts a run immediately — the next
  scheduled tick picks it up. Set to an ISO date to have
  it fill the hourly location timeline over calendar evidence in monthly chunks,
  starting at that date and working forwards until it reaches the window the
  scheduled reconciliation already covers. Its cursor, floor, unresolved-window
  count, and last error appear on the Location forecast card in Console → Data
  Sources; <code>health.get_intake_status</code> covers the separate sleep
  backfill, not this one.

  Oldest-first is load-bearing: each window is seeded from the last automatic
  hour before it, so a stay that began earlier is carried into later chunks only
  if the earlier chunk was written first. Moving the floor to an earlier date
  restarts the walk from the new floor, since the newly included years have
  never been reconciled. Moving it later never rewinds: the walk keeps its
  position, and only skips ahead if the new floor is already past it.

  Catching up is not the same as stopping. The handover boundary is the
  forecast's own lookback window, which moves with the calendar, so once the
  cursor arrives it keeps pace with one trailing day per day — one extra CalDAV
  read per day against a range the scheduled sync already reads four times
  daily. That is deliberate and is the only thing that repairs a gap after an
  outage longer than <code>ENVIRONMENT_RECONCILE_DAYS_BACK</code>: hours that
  neither worker covers stay permanently home-assumed, which is wrong exactly
  for travel.

  It exists because the scheduled reconciliation only looks a few days back, so
  every instant before this installation first ran it resolves to the home place
  — the answer that is wrong exactly for travel. Accommodation bookings,
  flights, and events carrying a physical address are already understood by the
  reconciliation, so pointing it at older windows turns those hours into
  evidence instead of an assumption.

  Setting it starts reading CalDAV over the configured range, up to three chunks
  per scheduled run, plus geocoding for the events found. Each chunk is one
  CalDAV read, so a six-hourly tick costs up to three of them on top of the
  Location Forecast's own. Choose the floor deliberately: there is
  no value in walking behind the earliest data any consumer asks about, and no
  value in walking behind what the calendar server still retains. Only derived
  rows (<code>calendar</code>, <code>carry_forward</code>, <code>home</code>) are
  ever replaced — a manual pin and a recorded GPS observation are untouched in
  every window, so nothing you recorded can be overwritten by something inferred.
- <code>:health_assume_home_timezone</code> falls back to <code>false</code>
  in the module when unset, and the repository's tracked
  <code>config/config.exs</code> sets it to <code>true</code>, so every checkout
  runs with <code>true</code> unless it changes that file. It governs only the
  weakest of the derived
  sleep dating bases: when no contributing sample carried a capture timezone
  <em>and</em> the hourly location timeline does not reach that instant, the
  declared home place's zone is assumed and the session is recorded as
  <code>dating_state=assumed_home_zone</code>. That is a guess, and it is wrong
  exactly for a night spent in another zone. It is never applied silently — the
  basis is always named, and the two stronger bases (<code>wake_day</code>,
  <code>inferred_from_location</code>) are unaffected by this key.

  Turning it off is not the only way to refuse the guess, and usually not the
  quickest: <code>health.get_sleep_sessions</code> takes a
  <code>dating_state</code> filter that excludes any basis immediately, with
  nothing rebuilt. Setting this to <code>false</code> returns those sessions to
  <code>timezone_unknown</code> on the next recomposition. Either way
  <code>health_source_objects</code> is untouched, so the underlying evidence is
  unchanged and the decision stays reversible.
- <code>:health_prefer_direct_origin</code> falls back to <code>false</code>
  in the module when unset, and the repository's tracked
  <code>config/config.exs</code> sets it to <code>true</code>, so every checkout
  runs with <code>true</code> unless it changes that file. When enabled, a
  declared mirror pair resolves
  to the direct record instead of a conflict, and the mirror is returned under
  <code>suppressed_candidates</code>. The same choice can be made per request
  through <code>prefer_direct_origin</code>, in both directions:
  <code>false</code> restores the raw conflict. It never suppresses Apple's own
  producer, so an Apple Watch measurement is unaffected.

  Because the tracked default is on, a new installation that wants to see the
  raw conflicts first sets it to <code>false</code> in
  <code>config/config.exs</code>, or passes
  <code>prefer_direct_origin: false</code> to
  <code>health.get_metric_series</code> or
  <code>health.get_resolved_day</code>, until the mirror producers listed by
  <code>health.get_intake_status</code> and the conflicts returned by
  <code>health.get_metric_series</code> look as expected. Make that check
  against the installation's own data: read a mirrored metric with the policy
  off and again with <code>prefer_direct_origin: true</code>, and confirm
  that the days which change are exactly the declared pairs, that the direct
  record wins each one, and that any conflict between two of a provider's own
  devices still survives as <code>multiple_candidates</code>.

Apple Health companion intake:

- <code>APPLE_HEALTH_INGEST_TOKEN</code> is an independent write-only bearer for
  bounded version-1, version-2, and version-3 device-push batches, the static
  version-3 <code>PUT /health/apple/series/chunks</code> route, and the bounded
  <code>POST /health/apple/scan-status</code> side channel. The scan-status route
  carries no Health values and retains only an explicitly unverified per-lane
  progress claim. The native iOS 17+ companion emits version 3; persisted
  version-1/version-2 outbox batches remain transportable unchanged.
- The caller also supplies its stable installation UUID in
  <code>X-Apple-Health-Installation-ID</code>. It becomes a pseudonymous
  installation transport reference on each batch, not source, producer, or
  device identity and not a second credential.
- The iOS companion owns HealthKit authorization, opaque captured and
  acknowledged anchors persisted separately for each exact query lane, a durable
  local outbox, the server predecessor handshake for workout composites, and
  delivery to the intake route. Fresh and legacy state defaults to synchronization
  disabled. Saving the Keychain credential does not activate capture/upload. A
  credential-free local authorization check neither requests background delivery
  nor captures data. Only the explicit activation action requests authorization,
  enables background delivery, persists activation, and begins the initial
  nil-anchor import. Observer, foreground, and retry paths require both durable
  activation and a credential. The canary deliberately requests neither Active
  Energy nor Distance read permission, leaves optional workout totals absent, and
  declares <code>statistics_source=not_collected</code>. Enabling totals requires
  additional anchored quantity lanes and explicit reconciliation because their
  samples can change without advancing the workout anchor. Wire versions 2 and 3 keep
  the bounded original HealthKit timezone as <code>raw_time_zone</code> evidence;
  only canonical <code>time_zone</code> controls projection.
- A version-3 condensed quantity carries
  <code>series_ref.protocol=chunked-v1</code>. The companion spools every point in
  protected local storage and sends ordered chunks of at most 2,000 points and
  512,000 normalized bytes before the parent batch. There is no invented
  HealthKit point-count policy. The protected client spool instead has explicit
  fail-closed resource bounds: 240 MB or 19,000 chunks per series, 480 MB total,
  and 100 stored or active series. A local capacity failure advances neither the
  HealthKit anchor nor the outbox. The server's incomplete-staging safeguards are
  operational byte/chunk/capacity limits: hard ceilings are 20,000 chunks or
  256 MB per series and 100 open series or 512 MB per Apple source. A first PUT
  reserves the complete effective per-series byte ceiling, so the default byte
  limits admit at most two simultaneously incomplete series even though the
  independent count ceiling is 100. A valid final chunk hashes/validates and
  releases that reservation before returning success; the parent POST later
  binds the source object and batch receipt. Sequential parent pages can therefore
  progress without holding one staging slot per completed upload. The
  <code>:apple_health_series_staging_limits</code> application setting may only
  lower those ceilings. A per-series breach returns 413; aggregate source
  pressure returns retryable 429 with <code>Retry-After</code>.
- A daily bounded worker removes only unbound staging or validated evidence with
  no progress for seven days; a new chunk runs the same bounded cleanup before
  applying capacity and retries admission once when committed cleanup frees room.
  Accepted/completed and tombstoned series evidence is outside that cleanup
  selector. A pruned prefix produces an
  explicit 409 reset signal so the companion can replay its protected spool.
- Pausing synchronization persists the disabled state while retaining the
  credential, anchors, mutable-composite server revisions and terminal objects,
  and pending outbox. The explicit activation action resumes that state. A
  successful allowed observer drains all pages currently available for its lane
  into durable local state before calling HealthKit completion; network upload
  follows separately.
- Each accepted or tombstoned series creates a durable local cleanup intent
  before its parent leaves the outbox. The app retries UUID-scoped spool cleanup
  after relaunch and also cleans orphaned series evidence after an explicit
  quantity deletion. A destination reset requires empty outboxes and no pending
  cleanup intent, then removes all remaining local staging/completed series; any
  cleanup failure preserves the old binding and state.
- The first saved endpoint binds protected synchronization state to an opaque
  canonical-destination fingerprint. Replacing the bearer rotates only the token
  for that endpoint and preserves synchronization state. A destination mismatch
  fails closed. Changing destination requires reset, and reset is refused until
  every lane outbox is empty, so it cannot discard pending or quarantined data.
- A technically permanent batch remains quarantined at its FIFO position. After
  the cause is corrected, the explicit technical requeue action preserves its
  exact batch id, payload, and order while clearing only the permanent retry
  state. It cannot release a composite conflict. That separate action rereads
  HealthKit, requires unchanged local content plus the expected base and user
  confirmation, and requires another confirmation after any further 409.
- The current credential is one shared static bearer. There is no pairing,
  installation-specific revocation, or receipt polling, so it is suitable only
  for a manual controlled canary. Keep the production token unset until the
  signed exact release build passes a real on-device fixture and controlled
  non-production canary. The first nil-anchor query after explicit activation
  can export the complete accessible history.

## Last.fm

- <code>LASTFM_USERNAME</code>
- <code>LASTFM_API_KEY</code>
- <code>LASTFM_ADAPTER_ENABLED</code>
- <code>LASTFM_SYNC_OVERLAP_HOURS</code>
- <code>LASTFM_SYNC_MAX_PAGES</code>
- <code>LASTFM_BACKFILL_PAGES_PER_JOB</code>
- <code>LASTFM_REQUEST_DELAY_MS</code>

Synchronization self-disables until username and API key are usable.

## CalDAV, Todos, and Environment

CalDAV:

- <code>CALDAV_BASE_URL</code>
- <code>CALDAV_USERNAME</code>
- <code>CALDAV_PASSWORD</code>
- <code>CALDAV_REQUEST_TIMEOUT_MS</code>
- <code>CALDAV_MAX_RESPONSE_BYTES</code> (default 25 MiB per HTTP response)
- <code>CALDAV_XML_MAX_TEXT_BYTES</code> (default 256 KiB per extracted DAV value and per attribute/comment/processing-instruction event)
- <code>CALDAV_XML_MAX_HEAP_WORDS</code> (default 4,000,000 words, about 32 MiB on a 64-bit BEAM)
- <code>CALDAV_XML_PARSE_TIMEOUT_MS</code> (default 5,000)

Todos:

- <code>TODOS_DEFAULT_CALENDAR</code> — a task-calendar name or URL used as the
  remote create target for local-only todos when a sync does not provide an
  explicit target. Console discovery displays only VTODO-capable calendars and
  saves the selected canonical URL. Reads still span VTODO-capable calendars;
  the default is not a read filter.

Environment:

- <code>ENVIRONMENT_SYNC_ENABLED</code> (opt-in; unset and empty values are disabled)
- <code>ENVIRONMENT_HOME_LOCATION</code> (optional first-boot/headless bootstrap query)
- <code>ENVIRONMENT_TRAVEL_CALENDARS</code> (empty by default)
- <code>ENVIRONMENT_RECONCILE_DAYS_BACK</code>
- <code>ENVIRONMENT_RECONCILE_DAYS_FORWARD</code>

Open-Meteo/CAMS does not require an API key for the intended
personal/non-commercial use. CalDAV credentials are used only by the independent
Location forecast job. The Weather job reads the stored location timeline and
continues to work when CalDAV is unavailable. The forward reconciliation window
applies only to Location; Weather ends at yesterday and fetches only missing
provider portions of historical hours. Scheduled Environment work self-gates:
Weather requires the opt-in flag and a configured home location; Location also
requires complete CalDAV credentials. Enabling the flag changes this gate live
but waits for the next six-hourly schedules; it does not enqueue an immediate
run. The flag refers to Environment domain synchronization, not synchronization
of deployment environment variables. Manual forced runs still return explicit
configuration errors for operator diagnosis.

<code>ENVIRONMENT_HOME_LOCATION</code> is consulted only when no persisted home
row exists. The first successful background bootstrap resolves the query and
persists one canonical candidate; from then on the database row is authoritative,
and changing the environment variable cannot silently relocate home. Prefer the
reviewable Console preview flow. Keep the variable only for first boot or
headless operation.

## CardDAV

- <code>CARDDAV_BASE_URL</code>
- <code>CARDDAV_USERNAME</code>
- <code>CARDDAV_PASSWORD</code>
- <code>CARDDAV_REQUEST_TIMEOUT_MS</code>
- <code>CARDDAV_MAX_RESPONSE_BYTES</code> (default 25 MiB per HTTP response)
- <code>CARDDAV_XML_MAX_TEXT_BYTES</code> (default 256 KiB per extracted DAV value and per attribute/comment/processing-instruction event)
- <code>CARDDAV_XML_MAX_HEAP_WORDS</code> (default 4,000,000 words, about 32 MiB on a 64-bit BEAM)
- <code>CARDDAV_XML_PARSE_TIMEOUT_MS</code> (default 5,000)
- <code>CARDDAV_MULTIGET_BATCH</code>
- <code>CARDDAV_CACHE_TTL_MS</code>

CalDAV and CardDAV stop reading a response once its byte ceiling is exceeded.
DAV XML is then extracted with SAX rather than an in-memory XML tree. Parsing
accepts UTF-8 only, rejects DTD/entity declarations, and enforces depth, event,
individual-value, and isolated parser-heap ceilings. The parser worker is
unlinked: exhausting its heap returns a provider error instead of taking down
the caller.

CardDAV multiget requests ask compliant providers for only the vCard fields used
by list/search reads, so inline <code>PHOTO</code> data is normally omitted; the
raw single-card GET used for updates remains complete. A provider that ignores
the property filter is still contained by the response and parser ceilings. If
a trusted provider has a legitimate NOTE,
DESCRIPTION, or other single value above 256 KiB, raise its XML text limit and
heap-word limit together, conservatively. Lowering the CardDAV multiget batch is
the preferred recovery for a response containing many ordinary cards. Raise the
25 MiB response ceiling only when the whole bounded query legitimately exceeds
it.

## Alpaca, Parqet, and Scalable Capital

Alpaca:

- <code>ALPACA_API_KEY</code>
- <code>ALPACA_SECRET_KEY</code>
- <code>ALPACA_PAPER</code> (paper unless exactly <code>false</code>)

Parqet:

- <code>PARQET_CLIENT_ID</code>
- <code>PARQET_SCOPE</code>
- optional authorize/token/API-base overrides

Scalable Capital has no credential or endpoint environment variable. The
integration is pinned to the official hosted MCP endpoint
<code>https://mcp.scalable.capital/mcp</code> and its first-party OAuth
authorization, token, and dynamic-registration endpoints. Use Console → Data
Sources to connect or disconnect it. Before connecting, activate MCP access in
the Scalable app under Profile → Security. Dynamic registration, bearer/refresh
tokens, and callback state are stored in <code>scalable.db</code>; secret-bearing
fields are encrypted at rest.

Scalable's hosted-HTTPS callback allowlist means the integration registers a
native public client with one code-owned redirect:
<code>http://127.0.0.1:49179/oauth/scalable/callback</code>. There is no setting
for its host, port, or path, and changing <code>PUBLIC_URL</code> does not change
or invalidate the Scalable registration. The umbrella does not bind a listener
on that browser-local port. After provider authorization, copy the full loopback
address from the browser and paste it back into the owner-gated handoff page
opened by the Console's signed Scalable Connect link. That page and its
responses are no-store, its completion POST is CSRF-protected, and the Scalable
routes disable request logging. The pasted value is never reflected. Neither
callback URL, authorization code, nor state is written to umbrella application
request logs; the callback URL, code, and provider query are not persisted. The
only prior callback state is the bounded one-use row with an opaque lookup key,
encrypted PKCE verifier, and
15-minute expiry. If the token exchange fails after submission, request a fresh
Connect link and restart authorization; neither deployment configuration nor a
retry of the consumed callback URL can recover that attempt.

## Food and object storage

Food providers/tuning:

- <code>USDA_API_KEY</code>
- <code>OFF_USER_AGENT</code>
- <code>OFF_LANG</code>
- <code>FOOD_EATBACK_CAP_KCAL</code>

Optional S3-compatible photo archival:

- <code>S3_ENDPOINT</code>
- <code>S3_REGION</code>
- <code>S3_BUCKET</code>
- <code>S3_ACCESS_KEY_ID</code>
- <code>S3_SECRET_ACCESS_KEY</code>
- <code>ARCHIVE_AFTER_DAYS</code>

If S3 is incomplete, archival self-disables; local orphan cleanup still runs.

## Email

SMTP:

- <code>EMAIL_FROM</code>
- <code>EMAIL_SMTP_RELAY</code>
- <code>EMAIL_SMTP_PORT</code>
- <code>EMAIL_SMTP_USERNAME</code>
- <code>EMAIL_SMTP_PASSWORD</code>
- <code>EMAIL_SMTP_TLS_VERIFY</code>
- <code>EMAIL_ALLOWED_RECIPIENTS</code>
- <code>EMAIL_DAILY_SEND_CAP</code>

<code>EMAIL_ALLOWED_RECIPIENTS</code> is a comma-separated list of exact
addresses or whole domains beginning with <code>@</code>. Missing or empty means
all syntactically valid recipients are globally allowed; a non-empty value is a
hard boundary over the To+Cc union. Malformed non-empty values fail closed.
Console Settings stores the normalized lowercase list as an encrypted typed
override. After passkey enrollment, save, clear, and env import require a
content-bound step-up.

IMAP:

- <code>EMAIL_IMAP_HOST</code>
- <code>EMAIL_IMAP_PORT</code>
- <code>EMAIL_IMAP_USERNAME</code>
- <code>EMAIL_IMAP_PASSWORD</code>
- <code>EMAIL_IMAP_TLS_VERIFY</code>
- <code>EMAIL_IMAP_MAX_LINE_BYTES</code> (default 64 KiB)
- <code>EMAIL_IMAP_MAX_RESPONSE_BYTES</code> (default 80 MiB per command)
- <code>EMAIL_IMAP_MAX_RESPONSE_LINES</code> (default 100,000 per command)
- <code>EMAIL_DRAFTS_MAILBOX</code>
- <code>EMAIL_READ_MAILBOX</code>
- <code>EMAIL_SENT_MAILBOX</code>
- <code>EMAIL_VAULT_INGEST_MAILBOX</code>

<code>EMAIL_SENT_MAILBOX</code> is optional and intentionally has no default.
Set it to the exact provider folder name shown by IMAP discovery to enable
positive Message-ID evidence checks for SMTP attempts with unknown outcomes.
A missing folder, provider error, or no match retains the unresolved claim; it
never proves non-delivery and never triggers a resend. Because this setting
selects evidence that can close a claim, save, clear, and environment import use
content-bound passkey step-up after enrollment.

The IMAP response ceilings include framing lines and literals across one
command. The separate line-count ceiling bounds parser/list overhead even when a
peer sends millions of tiny lines. The byte default leaves headroom for
transfer-encoded attachments at the 50 MiB document-ingest ceiling; raise it
only when a trusted mailbox contains a larger supported message.

Integer variables must treat an empty Compose value as absent. Runtime uses a
dedicated parser because <code>${VAR:-}</code> becomes an empty but truthy Elixir
string.

Runtime configuration can support settings that a particular Compose manifest
does not forward. Audit the manifest and add explicit forwarding for every
deployment-environment value the container must receive.

## Configuration checklist

- Public issuer exactly matches the connector URL.
- Console hostname is stable before passkey enrollment.
- Data and private-network sidecar state volumes are persistent.
- Encryption keys are backed up separately from ciphertext.
- Endpoint/host changes are reviewed through passkey step-up.
- Unused integrations remain unset rather than populated with placeholders.
- Live brokerage mode is intentional.
- Email recipient boundaries and the daily cap match the intended authority.
- Location/upload tokens are unique.
- Empty optional integer values do not reach <code>String.to_integer/1</code>.
