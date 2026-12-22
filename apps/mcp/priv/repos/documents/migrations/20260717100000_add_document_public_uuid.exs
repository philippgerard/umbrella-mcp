defmodule Mcp.Repos.Documents.Migrations.AddDocumentPublicUuid do
  use Ecto.Migration

  # Additive public identity for stable refs. Existing rows receive a random,
  # persisted UUID the first time Mcp.Documents reads them. The lazy write only
  # fills this column and deliberately leaves the document's semantic
  # `updated_at` timestamp untouched.
  def up do
    alter table(:documents) do
      add :public_uuid, :text
    end

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS documents_public_uuid_index
    ON documents(public_uuid)
    WHERE public_uuid IS NOT NULL
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS documents_public_uuid_index")
  end
end
