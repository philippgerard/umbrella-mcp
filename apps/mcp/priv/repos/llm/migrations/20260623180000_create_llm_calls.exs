defmodule Mcp.Repos.Llm.Migrations.CreateLlmCalls do
  use Ecto.Migration

  # §11 cost/usage ledger — METADATA ONLY (no prompt/response bodies; only a
  # redacted prompt sha). One row per completion. IF NOT EXISTS for adopt-in-place.
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS llm_calls (
      id                INTEGER PRIMARY KEY AUTOINCREMENT,
      at                INTEGER NOT NULL,
      provider          TEXT,
      model             TEXT,
      context           TEXT,
      task              TEXT,
      connection_id     TEXT,
      prompt_tokens     INTEGER,
      completion_tokens INTEGER,
      total_tokens      INTEGER,
      cost_usd          REAL,
      latency_ms        INTEGER,
      status            TEXT,    -- ok | error
      error             TEXT,
      prompt_sha        TEXT
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_llm_calls_at ON llm_calls(at DESC)")
    execute("CREATE INDEX IF NOT EXISTS idx_llm_calls_ctx ON llm_calls(context, task)")
  end

  def down do
    execute("DROP TABLE IF EXISTS llm_calls")
  end
end
