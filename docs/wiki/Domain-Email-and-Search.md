# Email and Search

## Email

Scopes:

- <code>email:read</code>
- <code>email:write</code>
- <code>email:send</code> — sensitive grant and per-action approval

Persistence: <code>email.db</code> for domain state such as swept-message
idempotence. Mail remains on the IMAP/SMTP provider.

### IMAP reads

Read tools:

- list mailboxes,
- list messages,
- search,
- get a message.

Inbound OTP/2FA secrets and authentication links are redacted before return.

Every read opens a mailbox through one domain chokepoint. No tool should call
IMAP EXAMINE directly.

<code>email_get_message</code> reads MIME metadata first and fetches only one
bounded non-attachment text representation, preferring plain text and falling
back to HTML. It retains the legacy <code>body</code> field and reports
<code>body_content_type</code>, <code>content_complete</code>, explicit
<code>omissions</code>, and attachment metadata. Attachment bytes are never
inlined into model context; oversized text yields a bounded preview marked
incomplete, while an oversized attachment cannot prevent the normal body from
being read. An invalid, provider-rejected, or over-limit MIME structure returns
the available headers with incomplete metadata rather than silently falling
back to a whole-message fetch. The caller does not need to guess a smaller byte
window: it receives the bounded preview and explicit omission reasons.

### Optional read sandbox

Set <code>EMAIL_READ_MAILBOX</code> to confine all agent reads to one folder and
its descendants.

- Configure the name exactly as <code>email_list_mailboxes</code> returns it.
- The domain verifies the folder against the server's own LIST output.
- A missing/mistyped folder fails closed.
- Clearing the setting restores full-mailbox read authority.
- The control narrows visible mail; OTP/link redaction still applies separately.

The setting is intentionally an ordinary Console setting because enabling it
narrows access. Changes are audited.

### Drafts

<code>email_save_draft</code> writes to the configured drafts mailbox under
<code>email:write</code>. It does not send the message. Reply quoting uses the
same MIME-aware bounded text-part selection as message reads and never fetches
attachment bytes. If the original cannot be quoted safely, no draft is appended;
the caller can retry with <code>quote_original=false</code> to preserve threading
without a quote.

### Send policy and approval

<code>email_send</code> stages a content-bound SMTP effect.

Policy controls include:

- a global recipient boundary of exact addresses or whole
  <code>@example.com</code> domains,
- unrestricted global delivery when that list is missing or empty,
- per-connection daily send cap,
- delegated allow/deny target lists,
- policy expiry and usage accounting.

The global boundary and delegated policy are separate layers. A non-empty global
list is enforced over the complete To+Cc union both when the effect is staged and
again immediately before SMTP transmission. An empty global list permits every
syntactically valid recipient. Bcc remains forbidden. If the global list narrows
between staging and execution, the send fails with drift and must be staged
again.

A delegated Automation policy decides whether a globally valid send may
auto-execute or must wait for manual approval. Its empty allowlist means no
additional target restriction; a non-empty delegated allowlist must contain
every To+Cc recipient. It can only narrow the global boundary and cannot make a
globally blocked recipient sendable.

Immediately before SMTP, one short SQLite transaction rechecks the live global
recipient boundary and atomically claims both the staged
<code>client_request_id</code> and one current-day capacity slot. Outstanding
claims count alongside successful sends, so delayed or concurrent approvals
cannot exceed the cap. A definite SMTP failure releases its capacity slot but
remains recorded and is not silently retried. If the process loses the SMTP
outcome, the caller and owner notification say <code>outcome unknown</code>
rather than <code>failed</code>, and the durable unresolved claim fails closed
against retries of those approved bytes.

The SMTP call runs in a dedicated one-shot attempt process. While that exact
process is alive, its <code>in_flight</code> claim is not exposed for evidence
checks or manual classification. If the process dies or the BEAM restarts
without a definite result, the claim becomes <code>outcome_unknown</code>;
recovery never retransmits it.

### Unknown SMTP outcomes

Console → Data Sources shows a needs-review card only while unresolved SMTP
claims exist. Its contextual Email delivery page lists bounded, privacy-safe
claim metadata without message bodies. There are two deliberately separate
resolution paths:

- **Check Sent** is read-only. When <code>EMAIL_SENT_MAILBOX</code> names an
  exact server-listed folder, the domain searches for the staged Message-ID and
  verifies the returned header. Positive evidence marks the original send
  delivered. No match is only “not proven”: the claim remains unresolved.
- **Record delivered** and **record not delivered** are owner decisions. Each stages
  the exact claim revision and resolution for a fresh passkey. Execution fails
  on drift, records the chosen terminal outcome, and consumes the claim. Approve
  later leaves the same staged row in the global Approvals inbox.

Neither path retransmits the old message. The original
<code>client_request_id</code> remains terminal after reconciliation; an
intentional resend must be composed and approved as a new action with a new ID.
This prefers a missed message over an invisible duplicate when provider evidence
is unavailable or ambiguous.

The SMTP message is encoded only after the approved effect; MIME parameter maps
must use the shape expected by the mail library.

### Email-to-Vault

<code>EMAIL_VAULT_INGEST_MAILBOX</code> enables a ten-minute read-only sweep of
document attachments into the encrypted Vault. It is independent from the
agent's optional read sandbox and uses durable swept-message/content dedup.

### Configuration

SMTP:

- <code>EMAIL_FROM</code>
- <code>EMAIL_SMTP_RELAY</code>
- <code>EMAIL_SMTP_PORT</code>
- <code>EMAIL_SMTP_USERNAME</code>
- <code>EMAIL_SMTP_PASSWORD</code>
- <code>EMAIL_SMTP_TLS_VERIFY</code>
- <code>EMAIL_ALLOWED_RECIPIENTS</code>
- <code>EMAIL_DAILY_SEND_CAP</code>

<code>EMAIL_ALLOWED_RECIPIENTS</code> accepts comma-separated exact addresses or
whole domains beginning with <code>@</code>. Values are trimmed, lowercased, and
deduplicated. Missing or empty means unrestricted global recipients; malformed
non-empty configuration fails closed. Console → Settings exposes the same typed
list. After passkey enrollment, saving it, clearing its override, or importing
its environment fallback requires content-bound step-up approval.

IMAP:

- <code>EMAIL_IMAP_HOST</code>
- <code>EMAIL_IMAP_PORT</code>
- <code>EMAIL_IMAP_USERNAME</code>
- <code>EMAIL_IMAP_PASSWORD</code>
- <code>EMAIL_IMAP_TLS_VERIFY</code>
- <code>EMAIL_IMAP_MAX_LINE_BYTES</code>
- <code>EMAIL_IMAP_MAX_RESPONSE_BYTES</code>
- <code>EMAIL_IMAP_MAX_RESPONSE_LINES</code>
- <code>EMAIL_DRAFTS_MAILBOX</code>
- <code>EMAIL_READ_MAILBOX</code>
- <code>EMAIL_SENT_MAILBOX</code>
- <code>EMAIL_VAULT_INGEST_MAILBOX</code>

IMAP username/password fall back to SMTP credentials when omitted.
The Sent folder is optional and has no guessed default because provider and
localized folder names differ. Configure it exactly as the IMAP server lists it;
without it, unknown outcomes remain available for passkey-protected manual
reconciliation. After a passkey exists, changing or clearing this evidence
source requires content-bound step-up approval.
Line, aggregate-byte, and aggregate-line ceilings fail closed on structurally
excessive server responses before framing can retain unbounded data. A rejected
response closes the IMAP socket directly, so cleanup cannot consume the refused
bytes under a broader command limit.

SMTP relay and IMAP host changes require a passkey step-up because they determine
where stored credentials are transmitted.

## Kagi

Scope: <code>kagi:read</code>.

Tools:

- <code>kagi_search</code>
- <code>kagi_extract</code>

The tools require <code>KAGI_API_KEY</code> and fail closed with a clear
configuration error when absent.

<code>kagi_extract</code> converts a URL into Markdown through the Kagi provider.
Treat extracted content as untrusted input.

## Knowledge web search

<code>knowledge_search</code> can optionally include a Kagi web corpus when the
key is configured. Results remain grouped separately from internal Zettel,
Logbook, CRM, and Vault corpora; the system does not create a false shared
ranking.
