defmodule Mcp.Repos.Approvals.Migrations.CreateApprovals do
  use Ecto.Migration

  # §13.5.5 data model. Epoch-second integers for all timestamps (matches the
  # codebase's System.system_time(:second) convention). Status transitions are
  # atomic single-row UPDATEs with a `WHERE status=…` precondition. IF NOT EXISTS
  # so a future redeploy never fights an existing volume.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS pending_actions (
      id                   TEXT PRIMARY KEY,
      tool                 TEXT NOT NULL,
      payload_json         TEXT NOT NULL,   -- the RESOLVED effect, not raw args
      payload_sha256       TEXT NOT NULL,   -- covers everything that determines the side effect
      nonce                TEXT NOT NULL,
      status               TEXT NOT NULL DEFAULT 'pending',  -- pending|approved|denied|expired|executed
      origin_connection_id TEXT,
      requested_at         INTEGER NOT NULL,
      expires_at           INTEGER NOT NULL,
      approved_at          INTEGER,
      approved_by          TEXT,            -- webauthn:<cred_id>
      executed_at          INTEGER,
      outcome_json         TEXT
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_pending_status ON pending_actions(status, expires_at)"
    )

    # Hash-chained, append-only. `prev_hash` links to the previous row's `hash`;
    # the head is periodically shipped out-of-node so tampering is detectable
    # even under a Console RCE (§13.5.8). Never UPDATEd.
    execute("""
    CREATE TABLE IF NOT EXISTS approval_audit (
      id             INTEGER PRIMARY KEY AUTOINCREMENT,
      pending_id     TEXT,
      event          TEXT NOT NULL,   -- staged|approved|denied|expired|executed|execute_failed|token_replay|speed_block
      principal      TEXT,            -- webauthn:<cred_id> for approvals; system|agent otherwise
      payload_sha256 TEXT,
      matched        INTEGER,         -- 1/0: did the recomputed challenge / sha match
      connection_id  TEXT,
      at             INTEGER NOT NULL,
      prev_hash      TEXT,
      hash           TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_approval_audit_pending ON approval_audit(pending_id)")

    # The Console mutation audit (13a) — same chaining, separate chain.
    execute("""
    CREATE TABLE IF NOT EXISTS console_audit (
      id        INTEGER PRIMARY KEY AUTOINCREMENT,
      actor     TEXT,
      action    TEXT NOT NULL,
      target    TEXT,
      at        INTEGER NOT NULL,
      prev_hash TEXT,
      hash      TEXT NOT NULL
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS console_audit")
    execute("DROP TABLE IF EXISTS approval_audit")
    execute("DROP TABLE IF EXISTS pending_actions")
  end
end
