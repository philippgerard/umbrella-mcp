# Timeline, Environment, and Location

## Timeline

Scope: <code>timeline:read</code> — sensitive grant.

Timeline is a derived local-day view over Health, Mood, Food, Bank, Logbook,
Zettel, Calendar, CRM, Vault metadata, and Environment.

It owns no database. Every source is called independently through its public API.
A failing source produces a <code>sources_skipped</code> entry while healthy
sources remain available. Rows are compact summaries without provider payloads.
A Logbook row that a later entry corrected carries a <code>corrected</code>
marker and remains in the day view.

The range tool accepts at most 31 days. Dates use <code>LOCAL_TZ</code>.
One calendar discovery covers the range, followed by one event query per
calendar. If a query exceeds a provider or response-size limit, only that
calendar retries with smaller windows. Each complete retry supersedes the earlier
partial snapshot for its days. A failed calendar read marks only the affected
days in <code>sources_skipped</code> and retains available calendar rows. Timed events appear on each local day
they overlap. All-day events
use their calendar dates. The row limit applies separately to each day.

The scope is sensitive because it exposes Mood and Bank summaries without
requiring those scopes individually.

## Environment

Scope: <code>environment:read</code>.

Persistence: <code>environment.db</code>.

Environment stores one canonical location timeline assembled from:

- calendar-derived location continuity,
- token-gated live location observations,
- manual location corrections,
- carry-forward and configured home fallback.

It uses that stored timeline for:

- weather,
- sunshine/daylight,
- air quality,
- pollen.

Open-Meteo/CAMS provides the environmental data for personal/non-commercial use
without an API key. Two independent workers run every six hours: the location
forecast reconciles past and near-future CalDAV evidence into SQLite, then Weather
reads the stored location hours for completed local days through yesterday.
Weather never calls CalDAV and does not retain future weather forecasts. A
calendar outage therefore leaves prior/manual/live location rows available and
does not change Weather's status; its failure is reported under Location forecast.
Read tools and Timeline query SQLite only.

A third six-hourly worker fills the timeline over older calendar evidence, and
it does nothing unless <code>:environment_location_backfill_floor</code> is set,
which is a typed Console setting under Environment rather than a redeploy.
The forecast only looks a few days back, so every instant before this
installation first ran it resolves to the home place — the answer that is wrong
exactly for travel. Accommodation bookings, flights, and events carrying a
physical address are ordinary calendar entries the reconciliation already
understands, so the backfill points it at older windows, one chunk at a time,
from the configured floor up to where the forecast takes over.

It runs oldest-first, because each window is seeded from the last automatic hour
before it: a stay that began earlier is carried into later chunks only if the
earlier chunk was written first. Its position is an explicit cursor on
<code>environment_sync_state</code> rather than derived from the data, since
every hour it writes is indistinguishable from a scheduled one. A window whose
calendar failed for a transient reason holds the cursor and is retried rather
than being left permanently home-assumed. A window whose calendar failed
permanently is advanced past but counted, because those hours carry the
previous place forward rather than resolving their own, and that must not read
as a resolved month. Its cursor, floor, unresolved-window count, and last error
appear on the Location forecast card in Console → Data Sources. Historical
chunks never record their outcome under Location forecast, so a backfill error
cannot be read as a current forecast failure. Only <code>calendar</code>,
<code>carry_forward</code>, and <code>home</code> rows are ever replaced —
manual corrections and live observations are untouched in every window.

Weather treats stored provider payloads as a cache. It requests only hours missing
weather or air-quality data, preserves a successful provider when the other one
fails, and retries only the missing provider portion on the next run. Complete
historical hours are aggregated again when needed but are not fetched again. Any
previously stored environmental rows for today or later are removed; the separate
future location timeline remains available for planning and later reconciliation.

Each Open-Meteo request retries transport failures, HTTP 408/429, and 5xx responses
up to three attempts with bounded exponential delay; a valid <code>Retry-After</code>
value raises that delay within the one-minute ceiling. Validation failures,
malformed responses, and ordinary 4xx responses are not retried. If retryable gaps
remain after those request attempts, the Weather job retries up to three executions
(30 seconds, then 120 seconds). Already stored provider/place results remain cached,
so a later attempt requests only the still-missing portions and retains exact
OwnTracks place identities. A permanent partial result is retained in diagnostics
but does not repeat before the next scheduled or manual refresh.

Location Forecast uses the same bounded job backoff for classified CalDAV or
geocoder transport failures and HTTP 408/429/5xx responses. Semantic location
misses, malformed responses, configuration errors, and ordinary 4xx responses do
not retry. Each attempt preserves existing location assignments, so a transient
provider failure cannot replace a previously inferred trip with home.

## Location precedence

Assignment precedence is:

1. Manual correction
2. Live location observation
3. Calendar forecast/inference
4. Carry-forward
5. Configured home

Travel calendar names boost evidence; travel-like events can be recognized in
other calendars too.

A complete calendar view may replace only calendar/carry-forward/home rows. A
partial or failed CalDAV read preserves the existing forecast and extends gaps
from the last stored automatic location or home. Manual and live-observation rows
remain authoritative regardless of calendar availability.

A configured travel-calendar name is the weakest accepted signal. When an
otherwise ordinary event in that calendar has calendar coordinates, a bounded
digit-bearing <code>LOCATION</code> that is too long for an ordinary place query
may still be reduced from a structurally recognized postal address to a
country-scoped postcode and checked against those coordinates. The full address,
comma-delimited labels, and generic event summary are never substituted as
provider queries. If no safe reduction remains, or the reduced weak signal has no
unique nearby city match, the event is ignored as non-actionable evidence.
Explicit route, transport, stay, and trip signals remain actionable. Provider
failures and invalid provider responses remain strict.

Each reconciliation requires a complete calendar reread covering the
active/future materialization window plus a 90-day evidence lookback. Within
that authoritative view, the events that can affect active or future rows and
the necessary pre-window continuity frontier remain all-or-nothing. Historical
candidates are resolved newest-first. Once a valid anchor's hourly activation
covers the first materialized row, it establishes the starting location; older
candidates cannot affect the output and are not sent to the geocoder or city
normalizer.

The complete reread also preserves deletion correctness within its authoritative
90-day lookback. If a previously used event inside that range disappears, its
stored automatic row is not accepted as current proof; the frontier is
recomputed from the events still present. An automatic anchor older than the
lookback may remain the continuity seed until newer calendar evidence replaces
it. A partial or failed calendar read never makes a deletion decision and
instead preserves the existing forecast. Invalid or unknowable event times,
provider failures, and invalid provider responses remain strict whenever the
event is still relevant. A historical failure is non-blocking only when a
strictly later valid anchor from the same complete reread already covers the
first materialized row.

A relevant failure abandons the whole reconciliation and falls back to the same
preserve-and-extend path, because using only the surviving relevant anchors could
strand the timeline in the last city that did resolve. Such a run is retained as
a <code>failed</code> or <code>partial</code> diagnostic, according to fallback
writes, under the <code>location_resolution</code> phase. It names the cause —
for example a route destination that could not be reduced to a city — and the
resolver's one-way event fingerprint. A failed fallback reports only hours
actually written, not the retained coverage window: zero writes is a failed run,
while successfully filled gaps make it partial. Calendar content itself never
reaches the diagnostics store.

An airport code is reduced to its served city by the city normalizer. A curated
IATA table answers the common codes locally, ahead of both the cache and the LLM
gateway, and needs no cache row because it is recomputed for free. Only codes
outside that table reach the gateway. There, a low-confidence or unavailable
proposal is deliberately not cached, so such a code fails again on every following
run until the proposal succeeds — which is why the table exists and why extending
it is the cheaper fix when a recurring code stalls reconciliation.

The normalizer's proposal is accepted only within 120 km of the airport itself.
Those airport coordinates come from a bundled OurAirports table
(<code>apps/mcp/priv/data/iata_airports.tsv</code>, public domain, about 9,400
codes). Open-Meteo is asked only for codes absent from that table, because its
name search never returns some airports: BER yields Berlin, Bergen and Bern, and
the closed TXL and SXF yield nothing. The table keeps a closed airport's code when
exactly one closed airport lists it and no open airport holds it. Regenerate it
with <code>scripts/update-iata-airports</code>. Windows the history backfill
already skipped stay unresolved until the backfill floor is moved earlier, which
restarts the walk.

## Home configuration

The persisted home place in <code>environment.db</code> is authoritative. Configure
it in Console → Settings by resolving a city or place, reviewing the bounded
canonical candidates, and explicitly selecting the intended result. Previewing
is read-only; selection stores the canonical provider identity, coordinates,
timezone, and home marker. The place timezone is location metadata; selecting or
changing Home does not overwrite the separate global <code>LOCAL_TZ</code>
setting.

Preview and environment bootstrap are not local-only operations: the default
resolver sends the normalized place query and optional country code to
Open-Meteo's geocoding API. Treat the query and returned candidates as location
data. Exact values remain private operational data and must not be copied into
public documentation or logs.

<code>ENVIRONMENT_HOME_LOCATION</code> is only a first-boot or headless bootstrap
query. Background synchronization consults it when no persisted home exists,
selects the first deterministic canonical match, and persists that result.
Once a home row exists, later environment-variable changes do not move it. The
bootstrap persistence path re-checks under an Environment database write lock,
so a slow first-boot geocoder response cannot overwrite a home selected in
Console while that lookup was in flight.

Saving a new home never enables synchronization. When synchronization is
disabled, the new home is retained without queueing work. When it is enabled,
a Weather refresh is queued; a fully configured CalDAV source also queues
Location reconciliation, with Weather scheduled briefly later to let that
reconciliation start first. A queue failure does not undo the home update and is
reported for operator follow-up.

## Public location ingest

The endpoint:

~~~text
POST https://<public-host>/location
~~~

requires <code>LOCATION_INGEST_TOKEN</code>. When unset, the route returns 503.
The token can be presented as a Bearer token or as the Basic-auth password.

The first adapter supports OwnTracks-compatible location and transition messages.
Encrypted OwnTracks envelopes must be decrypted before submission.

### Replay identity

Replay protection uses normalized topic/tid/timestamp and location fields.
Android's random <code>_id</code> correlation token is intentionally excluded so
the same observation remains idempotent.

### Stored data

The context retains:

- exact coordinates,
- typed common telemetry,
- deterministic replay identity,
- complete received JSON up to 64 KiB.

This is highly sensitive source data even though only a write token protects the
ingest route. Do not expose exact values in general logs, Wiki pages, or the
aggregate pattern ledger.

## Manual correction

Scope: <code>location:write</code>.

Tool: <code>location_set</code>.

A manual correction intentionally outranks all inferred/live inputs for the
relevant period. Use it to repair known classification errors, not as a generic
location event stream.

## Pattern features

Insights derives only aggregate environmental features:

- home hours,
- travel-day flag,
- distinct-place count,
- location coverage hours,
- sunshine/daylight,
- temperature,
- precipitation,
- AQI/PM2.5,
- grass pollen.

It excludes exact coordinates, place labels, calendar event text, and provider
payloads.

## Configuration

Important variables:

- <code>ENVIRONMENT_SYNC_ENABLED</code> (disabled by default)
- <code>ENVIRONMENT_HOME_LOCATION</code> (optional bootstrap query; unset by default)
- <code>ENVIRONMENT_TRAVEL_CALENDARS</code> (empty by default)
- <code>ENVIRONMENT_LOCATION_BACKFILL_FLOOR</code> (unset by default; the
  historical backfill never runs until it is set)
- <code>ENVIRONMENT_RECONCILE_DAYS_BACK</code>
- <code>ENVIRONMENT_RECONCILE_DAYS_FORWARD</code>
- <code>LOCATION_INGEST_TOKEN</code>
- CalDAV credentials for the independent calendar location forecast
- <code>LOCAL_TZ</code>

The location ingest token is also write-only in Console → Settings.
<code>LOCAL_TZ</code>, <code>ENVIRONMENT_SYNC_ENABLED</code>,
<code>ENVIRONMENT_TRAVEL_CALENDARS</code>, and
<code>ENVIRONMENT_LOCATION_BACKFILL_FLOOR</code> are typed encrypted Console
settings.
Calendar names can be discovered from CalDAV and saved with the bounded checkbox
picker.
Stored overrides apply live; clearing one restores its validated environment
fallback or safe default.

<code>ENVIRONMENT_SYNC_ENABLED</code> means Environment data synchronization,
not synchronization of deployment environment variables. When enabled and
configured, it permits the independent six-hourly Location Forecast and Weather
jobs described above to run: Location consumes CalDAV evidence, while Weather
fetches Open-Meteo data for the stored location timeline. Saving the flag applies
the gate live but does not enqueue an immediate refresh; the next scheduled jobs
perform the work. The separate Settings action <code>import from env</code>
migrates supported deployment values into the encrypted store. Disabling the
scheduled jobs does not delete already stored Environment rows.

Changing <code>LOCAL_TZ</code> requires fresh passkey approval once passkeys are
enrolled. A Settings-originated save, clear, or import opens the shared inline
approval modal for the exact staged row; <code>Approve later</code> preserves that
row in Approvals. Stale staged mutations fail if the reviewed setting revision
or fallback has changed. The setting controls local-day computations in this
domain, but approval-policy daily caps always use a fixed UTC calendar-day
boundary. It is deliberately stable: calendar travel evidence, Home changes,
and live location observations do not switch it automatically. A trip to a
different timezone therefore updates location evidence but keeps local-day
partitioning on the configured <code>LOCAL_TZ</code>.

<code>ENVIRONMENT_RECONCILE_DAYS_FORWARD</code> applies only to the Location
forecast. Weather always ends at yesterday. Scheduled Weather does no work until
sync is explicitly enabled and a home location exists; scheduled Location also
requires complete CalDAV configuration. The repository default timezone is
<code>Etc/UTC</code>; set <code>LOCAL_TZ</code> for local-day semantics.
