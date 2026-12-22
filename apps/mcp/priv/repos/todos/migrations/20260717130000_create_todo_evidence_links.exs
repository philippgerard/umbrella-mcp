defmodule Mcp.Repos.Todos.Migrations.CreateTodoEvidenceLinks do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS todo_evidence_links (
      public_id TEXT PRIMARY KEY NOT NULL,
      todo_public_id TEXT NOT NULL,
      target_ref TEXT NOT NULL CHECK (length(target_ref) <= 512),
      relation TEXT NOT NULL DEFAULT 'evidence'
        CHECK (relation IN ('evidence','source','context')),
      state TEXT NOT NULL DEFAULT 'confirmed'
        CHECK (state IN ('confirmed','proposed')),
      confidence REAL CHECK (confidence IS NULL OR (confidence >= 0 AND confidence <= 1)),
      note TEXT CHECK (note IS NULL OR length(note) <= 500),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      UNIQUE (todo_public_id, target_ref, relation)
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS idx_todo_evidence_links_todo ON todo_evidence_links(todo_public_id)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS idx_todo_evidence_links_target ON todo_evidence_links(target_ref)"
    )
  end

  def down do
    execute("DROP TABLE IF EXISTS todo_evidence_links")
  end
end
