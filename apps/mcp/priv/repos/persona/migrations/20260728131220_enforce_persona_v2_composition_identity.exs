defmodule Mcp.Repos.Persona.Migrations.EnforcePersonaV2CompositionIdentity do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TRIGGER IF NOT EXISTS persona_daily_compositions_identity_insert
    BEFORE INSERT ON persona_daily_compositions
    FOR EACH ROW
    WHEN NOT EXISTS (
      SELECT 1
      FROM agent_daily_states
      WHERE id = NEW.daily_state_id
        AND agent_id = NEW.agent_id
        AND local_date = NEW.local_date
    )
    BEGIN
      SELECT RAISE(ABORT, 'persona daily composition identity mismatch');
    END
    """)

    execute("""
    CREATE TRIGGER IF NOT EXISTS persona_daily_compositions_identity_update
    BEFORE UPDATE OF daily_state_id, agent_id, local_date
    ON persona_daily_compositions
    FOR EACH ROW
    WHEN NOT EXISTS (
      SELECT 1
      FROM agent_daily_states
      WHERE id = NEW.daily_state_id
        AND agent_id = NEW.agent_id
        AND local_date = NEW.local_date
    )
    BEGIN
      SELECT RAISE(ABORT, 'persona daily composition identity mismatch');
    END
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS persona_daily_compositions_identity_update")
    execute("DROP TRIGGER IF EXISTS persona_daily_compositions_identity_insert")
  end
end
