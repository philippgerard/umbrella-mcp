defmodule Mcp.Approvals.ToolPolicy do
  @moduledoc """
  A tool's self-declared approval/auto-execution profile — the single source of
  truth the gate, the auto-policy engine, and the Console derive from (instead of
  hardcoded per-tool lists). A sensitive tool returns one of these from the
  optional `Mcp.Tool.policy/0` callback; everything else gets the inert default.

  Fields:
    * `sensitive`      — requires the §13.5 approval gate (a fresh passkey, unless
                         a delegated auto-policy authorizes it).
    * `auto_grantable` — may carry a delegated auto-execution policy (appears in the
                         Console's Automation grant form).
    * `target_label`   — human name of the allow/deny dimension ("symbol",
                         "recipient", …) for the form; nil ⇒ no such dimension.
    * `target_placeholder` — optional, non-authoritative example rendered by the
                         Console for that target dimension.
    * `target_help`    — optional Console guidance describing the exact value
                         matched by allow/deny entries.
    * `amount_fn`      — `(effect_map) -> {:ok, number} | :unknown`, the risk
                         "amount" (e.g. order notional). `:unknown` always
                         prevents auto-execution. nil means the tool has no
                         notional dimension, so dollar caps do not apply.
    * `target_fn`      — `(effect_map) -> binary | [binary] | nil`, the allow/deny
                         target(s) (e.g. ticker, or an automation identity plus
                         action binding). Every returned target must be allowed
                         and no returned target may be denied. nil ⇒ allow/deny
                         lists don't apply.
    * `target_match`   — `:case_insensitive` for human identifiers such as
                         symbols/recipients (the default), `:case_sensitive` for
                         opaque provider identifiers such as vCard UIDs, or
                         `:exact` for canonical authority tokens such as
                         automation bindings. Exact targets must use the versioned
                         `Mcp.Approvals.Target` form; invalid/legacy list entries
                         fail closed to manual approval.
    * `approval_ttl`   — seconds an ETag-bound manual request stays approvable,
                         or nil for the gate default (ten minutes). Requests
                         without a single version ETag and delegated reservations
                         use the default.
  """
  defstruct sensitive: false,
            auto_grantable: false,
            target_label: nil,
            target_placeholder: nil,
            target_help: nil,
            amount_fn: nil,
            target_fn: nil,
            target_match: :case_insensitive,
            approval_ttl: nil

  @type t :: %__MODULE__{
          sensitive: boolean(),
          auto_grantable: boolean(),
          target_label: String.t() | nil,
          target_placeholder: String.t() | nil,
          target_help: String.t() | nil,
          amount_fn: (map() -> {:ok, number()} | :unknown) | nil,
          target_fn: (map() -> String.t() | [String.t()] | nil) | nil,
          target_match: :case_insensitive | :case_sensitive | :exact,
          approval_ttl: pos_integer() | nil
        }
end
