# Insights and Pattern Discovery

Insights supports bounded correlation questions and a persistent, auditable
pattern-discovery ledger across Health, Mood, Music, Food, Location, and
Weather.

Everything is observational. A reported association is not a causal claim,
diagnosis, or recommendation.

## Authorization and privacy

Read tools require <code>insights:read</code>. Queuing discovery requires
<code>insights:write</code>. Both are sensitive grants because this federated
aggregate surface can include Mood-derived evidence.

The discovery pipeline works with daily aggregate features. It does not receive
or persist:

- raw mood notes or raw symptom wording,
- track or artist names,
- place labels,
- exact coordinates,
- full provider payloads.

Raw records remain in their owning bounded context. Run inspection exposes
bounded aggregate coverage, source state, rejection counts, dates, and
statistics rather than the underlying daily series.

## Two distinct uses of Insights

Direct factor/correlation tools answer one bounded question synchronously.
Pattern discovery evaluates the code-declared hypothesis family in the
background and records both the run and its decisions.

Direct correlation does not apply the complete discovery trust model. Use it to
inspect a specific question; do not treat its result as a replicated Pattern.

## Direct daily-factor reads

<code>insights_daily_factors</code> joins available local-day factors with
single-source biometric outcomes.

Direct factors:

- caffeine mg
- kcal
- active kcal
- weight kg
- regimen presence for a named medication or supplement

Direct outcomes:

- sleep minutes
- sleep efficiency
- HRV RMSSD
- resting heart rate
- recovery score
- strain

The maximum request window is 366 days.

### Biometric source selection

Whoop, Withings, and manual measurements can coexist for the same date. Devices
are not field-merged. For each outcome metric:

- an explicit <code>source</code> pins the series, or
- the dominant source is selected by the number of non-null days,
- ties resolve alphabetically.

Different metrics may select different dominant providers, but one metric's
series remains single-source. Conflicting measurements can be surfaced as
provenance rather than silently averaged.

Biometric source identifiers are preserved exactly and must be 1–80 bytes, start
with a lower-case ASCII letter or digit, and then use only lower-case letters,
digits, underscore, period, colon, or hyphen. Invalid source
pins are rejected before a scan receipt is created. A legacy biometric row that
does not satisfy this boundary makes the biometric feature slice unavailable for
that run; its identifier is not copied into discovery metadata. The statistical
scanner independently accepts only code-safe provenance identifiers up to 128
bytes and drops invalid provenance before coverage or evidence is assembled.

### Wake-day alignment

Biometric sleep rows are wake-day dated. A factor on calendar day D often affects
the sleep outcome stored on D+1. For sleep questions,
<code>lag_days: 1</code> is commonly the semantically correct direct correlation.

## Direct correlation

<code>insights_correlate</code> pairs a factor on D with an outcome on D + lag.

The result may include:

- paired sample size,
- Pearson correlation,
- Fisher-z 95% confidence interval,
- an effect label,
- selected outcome source and coverage,
- paired series,
- for binary factors, on/off group statistics, mean difference, and Cohen's d.

The tool reports insufficient data rather than manufacturing a number. Zero
variance yields an undefined correlation. Truncation flags mean a capped source
read may have under-counted the request.

## Discovery feature matrix

Persistent discovery uses versioned, code-declared features.

### Factors

| Domain | Features |
|---|---|
| Food | kcal, caffeine mg |
| Health/body | active kcal, weight, strain |
| Music | scrobbles, unique artists, unique tracks |
| Weather | sunshine, daylight, mean/max temperature, precipitation, European AQI, PM2.5, grass pollen |
| Location | home hours, travel-day flag, distinct-place count |

### Outcomes

| Domain | Features |
|---|---|
| Health/body | weight, sleep duration, sleep efficiency, HRV, resting heart rate, recovery, strain |
| Mood | average valence, arousal, stress, energy |
| Symptoms | accepted observation count, present count, type count, average/max severity |

Mood-entry count and location-coverage hours are coverage controls rather than
ordinary factor/outcome candidates.

Definitions carry domain, kind, factor/outcome/coverage role, display metadata,
calendar-day or wake-day alignment, allowed lags, and explicit missing-value
semantics.

The scanner tests only a declared factor against a different declared outcome at
a declared non-negative lag. It does not search arbitrary reverse directions,
long lag grids, or unlabeled raw columns. Missing observations stay absent; they
are never converted to zero.

## Canonical and diagnostic lanes

The canonical scan is the unfiltered 365 completed local days ending yesterday.
It is the only lane that can update the owner-facing candidate projection.

Supplying <code>from</code>, <code>to</code>, or <code>source</code> creates a
diagnostic scan, with a maximum window of 366 days. Diagnostic runs are useful
for investigation, but their evidence remains isolated: it cannot create,
promote, weaken, reverse, or notify a canonical candidate and cannot change an
owner preference. Only one diagnostic may be queued, running, or retrying at a
time. An exact retry of its normalized parameters reuses the active receipt;
different parameters are rejected until it becomes terminal. Console and MCP
requests share one durable six-admission rolling-hour budget across canonical and
diagnostic lanes. Exact active retries do not consume another admission, failed
queue insertions are excluded, and trusted scheduled canonical work keeps its
independent cadence.

A canonical run is authoritative only when all of these are true:

- it uses the default window with no filter or source pin,
- no source was skipped or truncated,
- the v2 readiness status is <code>ready</code>.

A completed but non-ready canonical run, a partial run, and a diagnostic run may
retain immutable aggregate evidence. None may move the canonical candidate
projection. A truncated read records a failed run and no hypothesis evidence.

## Statistical trust model

Pattern discovery v2 separates the oldest days into training and holds out the
newest 91 days. A candidate is first selected in training, then independently
checked in the later temporal segment.

Before inference, continuous series are winsorized and rank-residualized against
linear and quadratic trend, annual seasonality, and weekday. Travel is included
when sufficiently observed and is not itself the factor. Continuous factor and
outcome residuals are AR(1)-prewhitened. Raw Pearson and Spearman values remain
available as context, but lifecycle decisions use the adjusted evidence.
Top-level candidate direction, summary, and association fields describe the
training segment that selected the candidate; the nested training and holdout
evidence retain each segment's independently evaluated statistics.

The shared statistical consumer accepts only factor, outcome, and optional
travel magnitudes at or below <code>1.0e12</code>. This bound leaves ample
headroom for supported daily aggregates while keeping every current 366-day
model intermediate safely inside the float range. An out-of-bound current,
provider, or adopted legacy value makes only its hypothesis
<code>not_evaluable</code> with reason <code>unsafe_observation</code>; it does not
fail the scan family or count as evidence against a pattern.

The null distribution uses deterministic circular shifts, preserving serial
ordering while breaking factor/outcome alignment. The maximum statistic across
the declared scan family supplies family-wise error control at
<code>p &lt;= 0.05</code>. This is deliberately stricter than treating every
hypothesis as an independent test.

### Readiness gates

A hypothesis must meet all default gates before it can be evaluated:

- at least 92 full-window pairs and 25% paired coverage,
- at least 60 training pairs and 24 holdout pairs,
- observations in at least nine months, with at least five pairs in each counted
  month,
- at least 30 pairs in each chronological half,
- for continuous values, at least eight unique values and no value occupying more
  than 90% of observations,
- for binary factors, at least 20 observations in each group overall, 14 in each
  training group, and six in each holdout group,
- a complete, nonblank, single source identity for the factor and outcome across
  the evaluated window.

A missing or changing source identity is not a failed replication. It is
<code>not_evaluable</code> and therefore neutral.

### Training and temporal confirmation

Training must have an absolute adjusted association of at least 0.20, agree in
direction with the raw rank association, and pass the scan-family null. A
training pass is surfaced as <code>tentative</code> when the holdout does not also
confirm it.

The holdout must preserve direction, have an absolute adjusted association of at
least 0.15, and pass its signed scan-family null. A passing holdout produces a
<code>recurring</code> observation. The first v2 observation is never labelled
<code>robust</code>.

Each terminal run records readiness, feature coverage, source aggregates,
warnings, and a rejection funnel. The funnel counts where declared hypotheses
were excluded or rejected; it explains why a run can evaluate many declared
hypotheses but surface few or no candidates. Eligibility rejection counts name
only the first failed requirement for each comparison, not every requirement it
failed. Passing eligibility allows statistical evaluation; it does not guarantee
a candidate or a confirmed association.
A partial run keeps these counts, but the Console first states that skipped
sources made the scan incomplete. Its counts describe only the available data and
do not establish missing history; restore the skipped sources and refresh before
drawing conclusions or importing more history.

New evaluated runs also retain the readiness thresholds used for that run and
aggregate readiness measurements for rejected comparisons: paired days and coverage,
training and holdout counts, qualifying months, and observations in each
chronological half. These diagnostics contain counts rather than raw daily
observations. Inspection uses the saved thresholds and values; it does not apply
current thresholds to older evidence. Older runs that lack a measurement or
threshold display it as unavailable. Runs that fail before evaluation do not
invent measurements or thresholds.

An expected source read that succeeds with zero observations is retained as
<code>no_history</code>; skipped and truncated reads keep their own unavailable
states instead of disappearing or being mistaken for empty history.

## Immutable evidence and the projected ledger

<code>insights.db</code> separates:

- durable scan requests and their delivery state,
- terminal runs and aggregate run diagnostics,
- immutable per-run hypothesis decisions,
- the current canonical candidate projection.

The projection is a convenience view over authoritative evidence, not the only
record of what happened. Each decision is one of:

| Decision | Meaning | Candidate effect |
|---|---|---|
| <code>hit</code> | The hypothesis passed the applicable statistical stage | May create, confirm, or restore a candidate |
| <code>comparable_miss</code> | The same-source hypothesis was fully evaluable at comparable coverage but did not pass | Counts cautiously toward weakening |
| <code>contradiction</code> | Comparable evidence passed in the opposite direction | Requires confirmation before direction changes |
| <code>not_evaluable</code> | Readiness, source identity, or comparability was insufficient | Neutral; does not weaken or reverse |

Comparability requires the same known factor and outcome sources, at least the
ordinary v2 pair/coverage minimums, at least 80% of the prior paired sample, and
coverage no more than ten percentage points below the prior observation.

## Evidence lifecycle

Machine-owned evidence states are:

- <code>tentative</code>: training evidence exists, but temporal confirmation is
  absent;
- <code>recurring</code>: the held-out segment confirmed the direction;
- <code>robust</code>: a later recurring observation confirmed the pattern in a
  sufficiently advanced canonical window;
- <code>weakened</code>: two comparable misses supported a cautious downgrade.

Promotion from recurring to robust requires another same-direction recurring
observation whose canonical window ends at least 91 days later. Re-running an
overlapping window does not manufacture replication.

A candidate weakens only after two explicit comparable misses whose window ends
are at least 28 days apart, with no intervening hit. A training-only hit clears
the miss streak and does not demote already confirmed evidence.

One opposite-direction contradiction is retained as pending. A second
same-direction contradiction at least 28 window-days later flips direction in
place and restarts the candidate at recurring. Source changes and other
non-evaluable results remain neutral.

Stable semantic identity is based on factor, outcome, and lag, while run evidence
also retains source identity. Changing effect size or window does not create a
new semantic candidate.

### Legacy adoption

Existing v1 rows are preserved as legacy, unverified evidence. When v2 sees one
unambiguous row with the same factor, outcome, and lag, it adopts that row in
place, preserving its id and owner preference while replacing its projected
identity, provenance, and qualification with v2 evidence. If multiple legacy
rows could match, adoption fails closed rather than guessing. Historical v1
metrics remain context only until authoritative v2 evidence evaluates the
candidate.

## Owner preference

Owner workflow state is independent of machine evidence:

- <code>new</code>
- <code>following</code>
- <code>dismissed</code>

Following or dismissing never promotes, weakens, or edits evidence. Preference
updates use optimistic concurrency so a stale Console tab cannot silently
overwrite a newer choice. A dismissed candidate can continue accumulating
evidence, but owner notifications are suppressed.

## Notifications and triggers

The bounded <code>insights.pattern.changed</code> event can report a first
confirmed candidate and, for followed candidates, strengthening, weakening,
recovery, a pending contradiction, a confirmed direction flip, or a source
change. Its payload contains candidate identity and scalar aggregate evidence,
not raw daily records. Dismissed candidates do not emit owner notifications.

## Queued discovery and run inspection

<code>insights_discover_patterns</code> validates the request, creates a durable
receipt, queues background work, and returns immediately. Its receipt includes a
stable <code>scan_id</code>, request state, lane, request time, and whether an
active request was reused. Canonical refreshes are deduplicated while queued,
running, or retrying. Diagnostics use the separate one-active boundary, while
both request-triggered lanes share the six-per-hour admission budget described
above; a failed queue insertion does not consume that rolling budget.

Request states are <code>queued</code>, <code>running</code>,
<code>retrying</code>, <code>completed</code>, <code>partial</code>, or
<code>failed</code>. Retries keep the same scan id. Enqueue and execution failures
use bounded, privacy-safe codes and summaries rather than provider payloads.

Use <code>insights_get_pattern_scan</code> to poll the receipt. A terminal receipt
links to a run id. Use <code>insights_get_pattern_run</code> for that run's
readiness, authority, source aggregates, rejection funnel, and bounded immutable
evidence. <code>insights_list_pattern_runs</code> lists bounded terminal history
and can select the canonical or diagnostic lane.

When an MCP 2026-07-28 caller declares <code>io.modelcontextprotocol/tasks</code>
and holds both Insights scopes, discovery returns a durable task handle.
<code>tasks/get</code> returns progress or the terminal tool result with the scan
and run references. Use the run tool for the detailed evidence. A caller that
has only the write grant receives the usual scan receipt.
Handles expire 24 hours after creation and are private to their originating
connection. Cancelling stops that caller following the scan. Other callers and
scheduled work can still receive their results. Scans request no interactive input.

The weekly worker creates the same visible canonical receipt used by Console and
MCP requests. Oban owns delivery; the Insights repository owns the user-visible
receipt and terminal evidence.

## Console Trust Ledger

Console → Patterns is an owner-facing Trust Ledger rather than a leaderboard of
correlations.

It shows the latest canonical run and its authority separately from the candidate
list. Refresh queues a canonical scan, disables duplicate refresh while it is
active, and reports queued, running, retrying, partial, completed, and failed
states without hiding the last persisted evidence. Diagnostic runs are
intentionally inspected through the MCP run tools rather than mixed into this
canonical Console view.

The latest-scan card separates source availability from comparison eligibility.
“Sources supplied data” means those sources returned observations; it does not
mean their observations overlap enough to evaluate a comparison. The card shows
how many declared comparisons were eligible, groups first eligibility blockers
in plain language, and offers guidance matched to those blockers. Depending on
the reason, the next step is to inspect source history and supported backfill in
Data Sources, continue collecting observations, or review source consistency.
Refreshing unchanged data is not presented as a remedy for missing history.

A completed scan with zero eligible comparisons is labelled “scan completed · no
comparisons eligible”. Other completed scans that could not update the ledger
are labelled “scan completed · evidence unchanged”. Both explicitly preserve
existing patterns. The statistical gates and canonical-update rules are unchanged.

“Inspect run” exposes source coverage, the full rejection funnel, and immutable
per-comparison evidence in pages of 25. Evidence is loaded only when inspection
is opened. Each comparison names its first blocker and shows recorded observed
values against that run's required paired days, paired coverage, training and
holdout observations, qualifying months, and chronological-half observations.
Missing historical values remain visibly unavailable. Median source-day coverage
stays in these advanced facts because it is not a measure of overlapping days
for a factor/outcome pair. Source coverage is a measurement-level aggregate using
the maximum feature coverage and may combine provider history; it does not prove
that a comparison has stable source identity.

The page keeps two axes separate:

- **Evidence**: developing, replicated, strongest, or not seen;
- **Review**: needs review, following, or dismissed.

The default view is needs-review candidates, strongest first, with dismissed
rows hidden. Evidence/review filters, coverage/sample-size/newest sorts, and
bounded revision-aware pagination support inspection without loading the entire
ledger.

Selecting a row shows factor/outcome semantics, the latest canonical evaluation,
paired coverage, qualification checks, recent evidence history, advanced
aggregate statistics and provenance, and an explicit “observational — not
causal” boundary. Legacy, stale, non-evaluable, comparable-miss, and contradiction
states have distinct explanations. Follow/dismiss changes support undo and never
change statistical evidence.

Loading failure, no run, zero candidates, no filter matches, partial/non-ready
runs, and failed refreshes are distinct states. The UI never infers a successful
or empty scan when the ledger could not be read.

## MCP tools

Read tools use <code>insights:read</code>:

- <code>insights_daily_factors</code>
- <code>insights_correlate</code>
- <code>insights_list_patterns</code>
- <code>insights_get_pattern</code>
- <code>insights_get_pattern_scan</code>
- <code>insights_list_pattern_runs</code>
- <code>insights_get_pattern_run</code>

The queued discovery tool uses <code>insights:write</code>:

- <code>insights_discover_patterns</code>

Wire names are dot-free; the dotted canonical names remain Registry authority.

## Reading a pattern responsibly

Ask:

1. Was the run canonical, ready, source-complete, and authoritative?
2. How many paired days and covered months exist in training and holdout?
3. Did source identity remain complete and stable?
4. Did adjusted training evidence pass the scan-family null?
5. Did the later temporal holdout confirm the same direction?
6. Is this a new observation, a later non-overlapping confirmation, a comparable
   miss, a contradiction, or a non-evaluable check?
7. Is the lag semantically plausible?
8. Could illness, travel, season, behavior change, or a measurement-device change
   explain the association?

Use a candidate to form a hypothesis or decide what to inspect next. Do not
present it as an intervention effect.
