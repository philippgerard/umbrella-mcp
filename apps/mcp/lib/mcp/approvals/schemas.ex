defmodule Mcp.Approvals.PendingAction do
  @moduledoc """
  A staged, content-bound side effect awaiting human out-of-band confirmation
  (§13.5.1). `payload_json` is the FULLY-RESOLVED effect (recipients + allow-list
  verdict / href + ETag / SCA session), never the raw tool args; `payload_sha256`
  covers everything that determines the side effect. The executor reads bytes from
  this row (never re-parsed from the approval click) and re-validates drift at
  execute. Epoch-second integer timestamps throughout.
  """
  use Ecto.Schema

  @statuses ~w(pending approved denied expired executed)

  @primary_key {:id, :string, autogenerate: false}
  schema "pending_actions" do
    field :tool, :string
    field :payload_json, :string
    field :payload_sha256, :string
    field :nonce, :string
    field :status, :string, default: "pending"
    field :origin_connection_id, :string
    field :requested_at, :integer
    field :expires_at, :integer
    field :approved_at, :integer
    field :approved_by, :string
    field :executed_at, :integer
    field :outcome_json, :string
    # L5: the resolved USD notional captured at reservation time (auto path only),
    # summed by Policy.today_usage for a stable daily-notional cap. nil when N/A.
    field :notional_usd, :float
  end

  def statuses, do: @statuses
end

defmodule Mcp.Approvals.AuditEntry do
  @moduledoc "A hash-chained, append-only approval-audit row (§13.5.5/§13.5.8)."
  use Ecto.Schema

  schema "approval_audit" do
    field :pending_id, :string
    field :event, :string
    field :principal, :string
    field :payload_sha256, :string
    field :matched, :boolean
    field :connection_id, :string
    field :at, :integer
    field :prev_hash, :string
    field :hash, :string
  end
end

defmodule Mcp.Approvals.ConsoleAuditEntry do
  @moduledoc "The Console-mutation audit (13a) — same hash chaining, separate chain."
  use Ecto.Schema

  schema "console_audit" do
    field :actor, :string
    field :action, :string
    field :target, :string
    field :at, :integer
    field :prev_hash, :string
    field :hash, :string
  end
end

defmodule Mcp.Approvals.AutoPolicy do
  @moduledoc """
  A delegated auto-execution policy: connection `connection_id` may run `tool`
  without per-action approval, within `constraints` (per_action_cap /
  daily_count_cap / daily_notional_cap / allowlist / denylist — all optional and
  tool-capability-dependent) and the optional `expires_at`. Owner-granted behind
  a passkey; instantly revocable.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "auto_policies" do
    field :connection_id, :string
    field :tool, :string
    field :enabled, :boolean, default: true
    field :constraints_json, :string
    field :expires_at, :integer
    field :created_at, :integer
    field :created_by, :string
    field :revoked, :boolean, default: false
    field :revoked_at, :integer
  end
end
