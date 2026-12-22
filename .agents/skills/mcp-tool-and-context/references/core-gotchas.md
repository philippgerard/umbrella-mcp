# Core implementation gotchas

## Contents

- [MCP transport deadlines](#mcp-transport-deadlines)
- [Persistence and jobs](#persistence-and-jobs)
- [Dates and provider rows](#dates-and-provider-rows)
- [Mail and XML](#mail-and-xml)
- [Shell processes](#shell-processes)
- [Anubis upgrades](#anubis-upgrades)

## MCP transport deadlines

A tool that can outlive the MCP request deadline must return a receipt, not a
result. Anubis wraps `tools/call` in a `GenServer.call`; timeout returns HTTP 400
with JSON-RPC `-32603` while the tool keeps running and can still commit. A client
can therefore retry a successful write into a duplicate.

Queue long work and return `accepted`, a stable entry or request ID, and analysis
state. Anubis also serializes ordinary requests per session, so a slow tool
head-of-line blocks later calls. Raising the timeout only moves the failure wall.

## Persistence and jobs

- A literal `(` collides with `~s(...)`; use a plain escaped string or another
  sigil delimiter.
- An unset Compose `${VAR:-}` reaches `runtime.exs` as `""`, which is truthy.
  Route optional integers through the shared reader that maps blank to `nil`.
- Cloak encryption is bypassed by Ecto `on_conflict`. Upsert encrypted fields with
  a get followed by changeset insert or update.
- `ecto_sqlite3` synthesizes unique constraint names from column names:
  `<table>_<c1>_<c2>_index`.
- Oban uniqueness state lists must include `:suspended`.
- Numeric tool fields that accept JSON integers and floats use
  `{:either, {:float, :integer}}`.
- Accept both bare `YYYY-MM-DD` and full ISO timestamps where the tool contract
  permits dates; `DateTime.from_iso8601/1` rejects a bare date.
- Food timestamps are Unix milliseconds and `local_date` uses `LOCAL_TZ`.

## Dates and provider rows

Whoop `biometric_daily` rows are wake-day dated. Resolve sleep end, then cycle
end, then cycle start, applying the noon rule. A Whoop cycle begins at sleep
onset, so dating by cycle start moves pre-midnight nights to the previous day and
causes gaps or duplicates around post-midnight bedtimes. Withings sleep rows
already carry the provider's wake-day date.

## Mail and XML

- Keep byte-bounded DAV XML as a raw UTF-8 binary and parse it through
  `Mcp.Dav.Xml`. Never convert the document to a character list or build an
  in-memory xmerl tree before that isolated SAX boundary.
- The fourth element of `:mimemail.encode/1` tuples is a map, not a proplist.
- Every IMAP read must route through `Mcp.Email.open_mailbox/2`. It is the read
  sandbox chokepoint and the only allowed `Imap.examine` call site.
- The optional mailbox restriction performs a same-session LIST and fails closed.
  Configure the exact mailbox name returned by listing; non-ASCII names may be
  UTF-7 encoded.
- `email.read_mailbox` is intentionally a non-passkey setting: setting it narrows
  access, while clearing restores full reads. Settings remains authenticated and
  all changes are audited.

## Shell processes

Install a trap before forking an interruptible background sleep and detach the
sleep's stdout and stderr. A TERM between fork and trap can orphan the sleep; if
it inherits stdout, readers waiting for EOF can block for the full sleep duration
after the script exits. Verify the sleep's file descriptor is not a pipe.

## Anubis upgrades

- Anubis no longer starts `Anubis.Finch`. The server path does not need it, but
  client transports and built-in JWT or introspection validators do. Start a Finch
  pool and pass `finch_name` before adopting those paths.
- `Mcp.LogSanitizer` matches the upstream literal `"MCP transport details:"`.
  Re-check the string on every Anubis bump or credential redaction can silently
  stop.
- The supported MCP version list is a client-visible contract. Pin every supported
  version in the OAuth flow tests, including the absence of a `tasks` capability
  while all tools forbid tasks.
- Re-check that the transport still honors the configured request timeout on every
  upgrade.
