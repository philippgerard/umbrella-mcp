defmodule Mcp.Repos.Health.Migrations.AddHealthIntakeScanReports do
  use Ecto.Migration

  # The latest client-reported scan progress per (source instance, installation
  # transport, query lane).
  #
  # This table holds an UNVERIFIED claim. HealthKit cannot tell a client whether
  # a read permission was denied, and deletion records are temporary, so no
  # client can prove it saw a complete history. Everything the server can prove
  # is derived from the ingest tables instead; this row exists only so the status
  # surface can show what the device believes, clearly labelled as such and never
  # merged into a server-authoritative count.

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS health_intake_scan_reports (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_instance_id INTEGER NOT NULL REFERENCES health_source_instances(id),
      transport_ref TEXT NOT NULL CHECK (length(transport_ref) BETWEEN 1 AND 128),
      lane TEXT NOT NULL CHECK (length(lane) BETWEEN 1 AND 80),
      scan_state TEXT NOT NULL CHECK (scan_state IN ('scanning','paused','caught_up')),
      baseline_available INTEGER NOT NULL CHECK (baseline_available IN (0, 1)),
      discovered_record_count INTEGER NOT NULL CHECK (discovered_record_count >= 0),
      confirmed_record_count INTEGER NOT NULL CHECK (confirmed_record_count >= 0),
      open_record_count INTEGER NOT NULL CHECK (open_record_count >= 0),
      resolved_without_confirmation_count INTEGER NOT NULL
        CHECK (resolved_without_confirmation_count >= 0),
      catch_up_complete INTEGER NOT NULL CHECK (catch_up_complete IN (0, 1)),
      report_seq INTEGER NOT NULL CHECK (report_seq > 0),
      reported_at INTEGER NOT NULL,
      received_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER)),
      UNIQUE (source_instance_id, transport_ref, lane)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_health_intake_scan_reports_instance
    ON health_intake_scan_reports(source_instance_id, lane)
    """)
  end

  # Health intake history is forward-only. Rolling this migration back must not
  # turn an operational code rollback into deletion of retained state.
  def down, do: :ok
end
