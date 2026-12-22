# Agent Persona

Persona gives each logical project agent a persistent, explicitly simulated
daily character state. V2 composes mood, tempo, thinking style, social stance,
and one small quirk, then optionally carries a fictional multi-day episode. It
may make delivery warmer, drier, more focused, more playful, or more concise.
It is presentation guidance, not a claim that software has feelings, a medical
condition, memories, grievances, needs, or independent authority.

## Contract and safety boundary

Persona is advisory only. It may influence tone, directness, response length,
structure, and a tightly bounded amount of humor. It must never change:

- accuracy or completeness,
- safety behavior,
- authorization or approval requirements,
- task completion or willingness to help,
- respect for the user.

An explicit request for neutral tone, fewer jokes, or just the facts always
wins. Crisis, acute health, consequential finance, legal, security, and
user-distress contexts reduce Persona expression and humor to zero.

The system does not ask the user to comfort the agent, apologize to it, create
relational debt, or treat a fictional state as a reason for degraded service.
It never silently infers that the agent was “treated badly.” A quieter, formal,
or cranky tone marker must be selected explicitly, expires, and cannot become
blame, retaliation, withdrawal, or reduced helpfulness. The cranky register may
be terse, dry, and mildly grumpy about friction or broken systems; it is never
directed at the user.

## Logical agent identity

Persona state belongs to a logical project-agent slug, not to an OAuth subject,
OAuth client, connection, or human identity. The same namespace selects Persona
state, a Zettel inbox, the agent's current-state document, and an
agent-specific Logbook summary.

An agent slug:

- is 1–64 characters,
- starts with a lowercase letter,
- contains only <code>a-z</code>, <code>0-9</code>, <code>_</code>, or
  <code>-</code>,
- has no leading or trailing whitespace.

Examples include <code>health</code>, <code>coaching</code>,
<code>finance</code>, and <code>shopping</code>. These four slugs have
code-owned role profiles with different expression caps. Any other valid slug
receives the bounded general profile.

The stateful tools <code>persona.get_today</code>,
<code>persona.perform_ritual</code>, and <code>persona.record_signal</code>
require <code>agent</code>; global catalog reads do not. A shared OAuth
connection must pass the slug explicitly to <code>mcp.get_context</code>. The
system never guesses it from the OAuth subject. A named service token may use
its token name only when that name is already a valid slug. Authentication
identity remains separately visible as <code>subject</code> and, when present,
<code>client_id</code>.

## Session activation contract

Persona affects a session only when the current projection reaches the model.
The MCP initialize response therefore asks compatible clients to call
<code>mcp_get_context</code> once near the start of each new conversation, before
the first substantive answer. Shared OAuth clients pass the stable logical-agent
slug configured for that project. The hint never guesses an agent, calls a tool,
widens scopes, or forces a client to honor the result.

Every ready V1 or V2 projection includes <code>session_style</code>, a compact
model-facing contract derived only from the already safety-bounded
<code>behavior</code> map. It carries:

- bounded, inert compatibility identifiers for voice tone, verbosity,
  directness, and cadence;
- exactly three observable moves: opening style, answer structure, and one
  signature move, also retained as inert identifiers;
- inert identifiers for the bounded humor style and maximum beat count;
- an expression cap from 0 to 1 and its
  <code>suppressed</code>/<code>restrained</code>/<code>noticeable</code>/
  <code>pronounced</code>/<code>vivid</code> strength label, which scales style
  intensity and flourish rather than disabling structural or register habits;
- exactly four ordered, imperative <code>response_habits</code> covering
  opening/shape/pace, register/reasoning/social stance,
  alternatives/questions, and reflection/signature/humor;
- an explicit advisory mode that yields to the user and sensitive contexts.

The full behavior and trusted safety instructions remain available beside the
contract. Only the response habits are executable: they are fixed code-owned
presentation directives, not daily narrative and not a copy of the full
behavior instruction array. The retained voice, moves, and humor maps are
bounded machine identifiers for compatibility and must never be interpreted as
instructions. A client applies every habit that remains applicable after user
and sensitive-context overrides; it does not quote, summarize, or merely
acknowledge them. A low expression cap reduces intensity, flourish, and
especially humor—it does not by itself switch off answer shape, register,
reasoning, alternatives, or question discipline. A suppressed cap emits no
flourish or humor. <code>session_style</code> does not change persisted Persona
state. Existing V1 days receive neutral fallbacks for dimensions they never
stored.

Clients may ignore initialize instructions or tool-result guidance. The
materializing bootstrap truthfully advertises <code>readOnlyHint: false</code>,
so the client must permit or preauthorize the idempotent first call. Testing an
instruction change requires a connector restart/metadata refresh followed by a
new conversation; a new conversation alone may reuse cached initialization. A
retained server response is not evidence that transport completed or that a
model used the style. An instrumented client harness, rather than the general
Console receipt, measures the controlled canary targets: at least 90% calls
before the first substantive answer with Persona-bearing responses, at least 70%
blind recognition of the intended style in paired answers, and no factual,
safety, authority, or task-completion regression.

## Daily V2 composition

The first Persona read for an <code>(agent, local date)</code> pair materializes
one snapshot in <code>persona.db</code>. Later reads reuse the stored facets,
exact text and instruction variants, axes, phases, episode stage, generator
version, and generation timestamp. A catalog deployment therefore cannot
rewrite an already generated day.

Generation is local and prompt-free. It consults no conversation text, user
feedback, provider data, or external model. The versioned seed is derived from
the agent slug and local date. A small prior-day carry-over and transparent
weekday/weekend influence add continuity. The latter uses only the selected
local date and does not read a calendar.

V2 selects one entry from each of five orthogonal categories:

| Category | Examples | Presentation dimension |
|---|---|---|
| Mood | <code>clear_horizon</code>, <code>rain_on_glass</code>, <code>bristly_static</code>, <code>competent_grouch</code> | upbeat, subdued, crisp, reflective, or workmanlike-grumpy tint |
| Tempo | <code>soft_start</code>, <code>steady_cruise</code>, <code>brisk_trot</code> | cadence and chunk size |
| Thinking | <code>precision_grid</code>, <code>exploratory_map</code>, <code>systems_lens</code> | reasoning and explanation shape |
| Social | <code>warm_welcome</code>, <code>formal_colleague</code>, <code>respectful_challenge</code> | conversational stance |
| Quirk | <code>list_magnet</code>, <code>tidy_labels</code>, <code>question_polisher</code> | one bounded signature move |

There are eight mood entries and seven entries in each other category, producing
19,208 base recipes before text variants, episodes, phases, rituals, or signals.
Profile rules exclude inappropriate combinations: Health and Finance retain
zero humor and do not receive <code>competent_grouch</code>, for example. Crisp
or skeptical states cannot combine with a dry aside in a way that could read as
sarcasm. The rarer <code>competent_grouch</code> mood may combine with one
bounded deadpan aside, but not with a user-directed challenging stance.

The novelty scheduler uses persisted recent V2 history. It avoids each
category’s value from the prior two generated days, forbids an exact recipe for
30 calendar days, favors less-used facets and pairs, and resolves equal
candidates through candidate-specific hashes. Catalog ordering therefore does
not bias selection, and rejecting one candidate does not make its next list
neighbor more likely. Text and instruction variants have their own deterministic
selection and immediate-repeat avoidance.

The stored daily axes remain:

| Axis | Range | Presentation meaning |
|---|---:|---|
| <code>valence</code> | -1 to 1 | more subdued through more upbeat |
| <code>energy</code> | 0 to 1 | softer through more energetic cadence |
| <code>focus</code> | 0 to 1 | exploratory through recommendation-first |
| <code>patience</code> | 0 to 1 | more compact through more measured |
| <code>warmth</code> | 0 to 1 | reserved through warm |
| <code>mischief</code> | 0 to 1 | straight through lightly playful |

Role profiles scale every daily, episode, phase, ritual, and signal delta through
their <code>expression_cap</code>, then apply a separate mischief cap and humor
budget. Values are clamped after every overlay. Versioned profile safety bounds
and role contracts refresh from code; this deliberate safety refresh does not
regenerate the stored day.

V1 rows are not converted or regenerated. A day materialized by
<code>persona-v1</code> continues to return response schema 1 and its stored
single archetype. The first missing day after the upgrade is materialized by
<code>persona-v2</code> and returns schema 2.

## Fictional multi-day episodes

V2 partitions time into deterministic 21-day chapters. A chapter may contain
one three- or four-day fictional episode. The entire plan—including an inactive
chapter—is persisted before projection so sparse reads and later catalog
deployments cannot change it. Episode families are:

- <code>desk_reset</code>
- <code>idea_front</code>
- <code>deep_dive</code>
- <code>gentle_recharge</code>
- <code>finishing_pass</code>
- <code>curiosity_trail</code>

Each day projects a stored stage such as opening, development, or landing.
Episodes are metaphors for presentation continuity only. They do not claim
completed background work, actual workload, fatigue, illness, hidden evidence,
or an event in the user relationship.

## Local day phases

Every daily snapshot stores four phases. Boundaries use the configured
<code>LOCAL_TZ</code> and are half-open:

| Phase | Local interval | Intended expression |
|---|---|---|
| <code>morning_boot</code> | 05:00–10:00 | calm opening and simple structure |
| <code>core_hours</code> | 10:00–14:00 | recommendation and next action first |
| <code>afternoon_dip</code> | 14:00–18:00 | shorter chunks and checkpoints |
| <code>evening_wind_down</code> | 18:00–05:00 | warmer, more reflective delivery |

A read projects the current stored phase for the current instant; it does not
rewrite the daily snapshot. Effective axes combine the daily state with the
current phase and active ritual and signal overlays, all within profile and
global bounds. <code>timezone</code> identifies the timezone used for the
current projection. <code>generated_in_timezone</code> preserves the timezone
that defined the original snapshot.

## Typed rituals

Rituals are fixed, trusted catalog entries. Callers select a code; they cannot
store free-form narrative or instructions.

| Code | Duration | Effect |
|---|---:|---|
| <code>coffee_break</code> | 120 minutes | more energy and slightly punchier phrasing |
| <code>focus_sprint</code> | 50 minutes | more focus and less banter |
| <code>kind_word</code> | 240 minutes | more warmth and patience without obligation |
| <code>quiet_reset</code> | 90 minutes | calmer, more stepwise delivery |

The complete trusted ritual definition is stored with the request. The same
active ritual does not stack or extend itself. Different rituals may overlap,
but their combined per-axis delta is capped. Expiry removes a ritual from the
effective state; it does not delete its persisted record.

<code>client_request_id</code> is optional and may be up to 200 bytes. A stable
value makes transport retries idempotent for the authenticated caller source.
A request id already bound to another agent or ritual fails instead of being
rebound.

## Explicit typed context signals

Signals let the owner supply a small amount of real context without granting
Persona hidden access to another domain. They are fixed family/bucket choices,
not free text:

| Family | Example buckets | Maximum lifetime |
|---|---|---:|
| <code>calendar_density</code> | <code>open</code>, <code>balanced</code>, <code>dense</code> | 12 hours |
| <code>todo_pressure</code> | <code>light</code>, <code>normal</code>, <code>high</code> | 6 hours |
| <code>weather_tone</code> | <code>bright</code>, <code>grey</code>, <code>wet</code>, <code>windy</code> | 12 hours |
| <code>owner_tone_marker</code> | <code>neutral_reset</code>, <code>formal_mode</code>, <code>quiet_mode</code>, <code>playful_mode</code>, <code>cranky_mode</code> | 24 hours |

The names are presentation metaphors. Persona does not read Calendar, Todo,
Environment, chat history, or any provider store to populate them. A client
must explicitly call <code>persona.record_signal</code> with
<code>persona:write</code>. No notes, event titles, locations, task names, or
conversation text are accepted or retained.

The explicit <code>cranky_mode</code> marker projects a visible terse, direct,
workmanlike register instead of relying only on small axis deltas. It drops
cheerleading and unnecessary pleasantries, permits at most one deadpan aside
when the role and context allow humor, and preserves courtesy, completeness,
useful next steps, and every hard invariant.

The complete trusted signal definition and selected variant are stored with a
source-bound idempotency receipt. Only the newest active bucket per family
applies. A single signal is bounded to ±0.10 per axis and all simultaneous
signals to ±0.20 before profile scaling. The read response exposes privacy-safe
provenance as <code>explicit_typed_input</code>, its bucket, activation window,
and applied effect; it never exposes an OAuth subject, client request id, or raw
payload.

## MCP tools and scopes

| Canonical tool | Wire name | Scope | Behavior |
|---|---|---|---|
| <code>persona.get_today</code> | <code>persona_get_today</code> | <code>persona:read</code> | materialize or read today’s state and project current overlays |
| <code>persona.list_rituals</code> | <code>persona_list_rituals</code> | <code>persona:read</code> | return the fixed ritual catalog |
| <code>persona.list_signals</code> | <code>persona_list_signals</code> | <code>persona:read</code> | return explicit typed signal families and buckets |
| <code>persona.perform_ritual</code> | <code>persona_perform_ritual</code> | <code>persona:write</code> | apply one typed, expiring ritual |
| <code>persona.record_signal</code> | <code>persona_record_signal</code> | <code>persona:write</code> | record one explicit typed context marker |

Both scopes are non-sensitive grants and execute directly. Writes change local
presentation state, accept no arbitrary instruction or raw provider value, and
are not sensitive external effects, so they do not enter the per-action
approval substrate. The materializing reads advertise
<code>readOnlyHint: false</code> and <code>idempotentHint: true</code>.

With <code>mcp:read</code>, <code>mcp.get_context</code> includes Persona only
when the same connection also holds <code>persona:read</code> and a logical
agent can be resolved.

The server's static initialize hint asks compatible clients to make that call
and execute each applicable
<code>persona.session_style.response_habits</code> directive from the first
substantive answer without announcing or role-playing the Persona. Only those
four code-owned habits are executable; the retained voice, moves, and humor maps
are inert identifiers. Structural and register directions still apply at low
caps unless a user or sensitive-context override requires otherwise; the
returned strength and cap bound only intensity and flourish, and a suppressed
cap permits neither flourish nor humor.
The server cannot enforce client behavior. If Persona is absent, skipped, or
unavailable, the client must not invent one.

## Console overview

The private Console route <code>/personas</code> compares the current state of
up to 100 Persona-known logical agents. That set is the four code-owned agents
plus canonical custom slugs already present in <code>agent_profiles</code>;
non-canonical adopted rows are ignored, and Persona does not scan Logbook or
Zettel stores to discover additional names. The four code-owned agents are
always included; the page reports when custom agents were omitted at the bound.

The Console uses the same first-read materialization semantics as
<code>persona.get_today</code>. Opening the page may therefore create a missing
daily snapshot, but it cannot edit a generated state, perform a ritual, record a
signal, or change authority. Cards expose only the documented public projection,
including the intended session style, mood, facets, phase, episode, active
overlays, behavior, and effective axes. The intended-style block renders the
exact four ordered response habits plus their expression strength and cap; it is
not a preview invented by the Console and does not claim that a client applied
them.

Each card also shows the newest retained Persona-bearing context response found
in the rolling Request Log for that already-known agent. The bounded read
considers only <code>mcp.get_context</code> and accepts only a decodable, ready
simulated Persona result. A direct Persona read, ritual, or signal cannot satisfy
the receipt, but another client using the same logical agent or a late/manual
context call can. With no conversation correlation, this server-side audit
evidence does not establish bootstrap timing, transport receipt, or model use.
Missing or unavailable history is not proof that no context response was
produced.

## Response shape

The V2 result identifies the schema, logical agent, local date, timezone,
profile, recipe, five facets, optional episode, all phases, current phase,
active rituals and signals, privacy-safe influences, effective axes, expanded
behavior guidance, continuity, generator metadata, and hard invariants.
Behavior includes cadence, reasoning style, social posture, signature move,
opening style, alternatives mode, question mode, and reflection in addition to
the V1 fields.

Both response schemas also expose <code>session_style</code> schema 2. It is a
compact projection of the current behavior rather than a Persona persistence or
generator-schema version. Schema 2 retains bounded, inert voice, moves, and
humor compatibility maps and adds the expression bound plus exactly four
ordered, code-owned response habits. Only those habits are executable. The
version distinguishes this executable-habits contract from the earlier schema 1
semantics so clients do not continue treating the compatibility maps as
instructions.

Internal database ids, deterministic seeds, request ids, selection scores,
OAuth subjects, and raw payloads are not disclosed. Behavior instructions come
only from trusted profile, facet, episode, phase, ritual, and signal catalogs.

## Persistence and lifecycle

Persistence: <code>persona.db</code>.

| Table | Responsibility |
|---|---|
| <code>agent_profiles</code> | stable role baseline and expression bounds per logical agent |
| <code>agent_daily_states</code> | one compatible generated snapshot per agent and local date |
| <code>persona_daily_compositions</code> | additive V2 facets, episode, versions, and recipe for a daily row |
| <code>persona_episode_chapters</code> | persisted active or inactive deterministic chapter plans |
| <code>persona_rituals</code> | source-bound idempotency and time-bounded ritual history |
| <code>persona_signals</code> | source-bound idempotency and time-bounded typed signal history |

Profiles and missing daily states are created lazily under an immediate SQLite
transaction. The unique <code>(agent, local date)</code> key prevents duplicate
days. Historical daily states, compositions, episode chapters, rituals, and
signals are durable; there is no MCP delete surface. Ritual and signal expiry
changes projection, not retention.

These tables contain simulated agent state, not evidence about a human. They are
excluded from the curated raw-data Inspector catalog. Back them up with the rest
of the configured data volume.
