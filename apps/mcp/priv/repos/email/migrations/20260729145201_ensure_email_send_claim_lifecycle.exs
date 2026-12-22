defmodule Mcp.Repos.Email.Migrations.EnsureEmailSendClaimLifecycle do
  use Ecto.Migration

  # The claim table was introduced in the same uncommitted security change, but
  # developer/test databases may already have applied an intermediate shape.
  # SQLite has no `ADD COLUMN IF NOT EXISTS`, so inspect the live table and add
  # only missing columns. Existing intermediate claims predate this BEAM
  # lifetime and therefore default to outcome_unknown, never in_flight.
  def up do
    execute(fn ->
      %{rows: rows} =
        repo().query!("PRAGMA table_info(email_send_claims)", [], log: false)

      columns = MapSet.new(rows, fn [_cid, name | _rest] -> name end)

      add_column_unless_present(
        columns,
        "state",
        """
        ALTER TABLE email_send_claims
        ADD COLUMN state TEXT NOT NULL DEFAULT 'outcome_unknown'
          CHECK (state IN ('in_flight','outcome_unknown'))
        """
      )

      add_column_unless_present(
        columns,
        "attempt_owner",
        """
        ALTER TABLE email_send_claims
        ADD COLUMN attempt_owner BLOB NOT NULL DEFAULT X''
        """
      )

      add_column_unless_present(
        columns,
        "from_addr",
        "ALTER TABLE email_send_claims ADD COLUMN from_addr TEXT NOT NULL DEFAULT ''"
      )

      add_column_unless_present(
        columns,
        "to_json",
        "ALTER TABLE email_send_claims ADD COLUMN to_json TEXT NOT NULL DEFAULT '[]'"
      )

      add_column_unless_present(
        columns,
        "cc_json",
        "ALTER TABLE email_send_claims ADD COLUMN cc_json TEXT NOT NULL DEFAULT '[]'"
      )

      add_column_unless_present(
        columns,
        "recipients_json",
        "ALTER TABLE email_send_claims ADD COLUMN recipients_json TEXT NOT NULL DEFAULT '[]'"
      )

      add_column_unless_present(
        columns,
        "subject",
        "ALTER TABLE email_send_claims ADD COLUMN subject TEXT"
      )

      add_column_unless_present(
        columns,
        "message_id",
        "ALTER TABLE email_send_claims ADD COLUMN message_id TEXT NOT NULL DEFAULT ''"
      )
    end)
  end

  # Additive compatibility migration: SQLite cannot safely drop individual
  # columns across all supported versions without rebuilding owner data.
  def down, do: :ok

  defp add_column_unless_present(columns, name, sql) do
    unless MapSet.member?(columns, name) do
      repo().query!(sql, [], log: false)
    end
  end
end
