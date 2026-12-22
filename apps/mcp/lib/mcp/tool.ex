defmodule Mcp.Tool do
  @moduledoc """
  Behaviour + tiny mixin every MCP tool uses alongside `Anubis.Server.Component`.

  Two responsibilities:

  1. Registry/observability metadata (`name/0`, `scopes/0`, optional `policy/0`).
     Phase 2 wires the declared `scopes/0` into the fail-closed per-connection
     scope gate (§10.0).

  2. A derived, human-readable `title/0` for every tool (issue: claude.ai showed
     the raw machine name). `use Mcp.Tool` injects `title/0` from the tool's
     canonical id via a `@before_compile` hook, unless the tool defines its own.

  ## Two name spaces (deliberate)

  The **canonical id** (`name/0`) is dotted — `"alpaca.cancel_order"` — and is the
  source of truth everywhere internally: registry, the approval/auto-policy
  engine, the executor, the Console. The **wire name** anubis advertises to MCP
  clients must satisfy claude.ai's `^[a-zA-Z0-9_-]{1,64}$`, which forbids the dot,
  so `Mcp.Server` registers each tool under the dot-free `wire_name/1` form
  (`"alpaca_cancel_order"`). anubis routes calls and scopes by module, so the two
  never need to agree at runtime; `wire_name/1` is the single sanitizer.
  """
  @callback name() :: String.t()
  @callback scopes() :: [String.t()]

  @doc """
  Optional: a tool's approval/auto-execution profile (§13.5/§13.6). Sensitive
  tools implement this so the gate's sensitive set, the auto-policy engine's
  amount/target interpretation, and the Console's grant form are all DERIVED from
  the registry rather than hardcoded. Tools that omit it are non-sensitive.
  """
  @callback policy() :: Mcp.Approvals.ToolPolicy.t()

  @doc """
  Optional: a short, self-contained summary telling one staged request of this
  tool apart from another, for the agent-facing recovery listing
  (`Mcp.Approvals.list_for_connection/4`).

  This is NOT the delegation policy's `target_fn` and does not replace it. A
  target is the allow/deny dimension a grant matches on, so it is deliberately
  coarse — a ticker. That coarseness is exactly what makes a listing ambiguous:
  two pending buys of the same symbol share tool, target, status, and
  epoch-second timestamp, and a caller recovering a lost `request_id` cannot
  tell them apart. Implementing this callback adds the distinguishing detail
  (side and size, close mode, the order id) without widening the delegation
  contract, which adding a `target_fn` would.

  Must return only values the calling connection itself supplied or may already
  read back, and stay short. It is NOT a licence to surface the staged payload.
  """
  @callback listing_descriptor(effect :: map()) :: String.t() | nil

  @optional_callbacks policy: 0, listing_descriptor: 1

  # Friendlier labels than a bare capitalize for the context segment of a title.
  @context_labels %{
    "alpaca" => "Alpaca",
    "bank" => "Bank",
    "cal" => "Calendar",
    "crm" => "CRM",
    "cron" => "Cron",
    "diagnostics" => "Diagnostics",
    "email" => "Email",
    "foodlog" => "Food",
    "health" => "Health",
    "kagi" => "Kagi",
    "logbook" => "Logbook",
    "mcp" => "MCP",
    "music" => "Music",
    "parqet" => "Parqet",
    "scalable" => "Scalable",
    "time" => "Time",
    "trigger" => "Trigger",
    "vault" => "Vault",
    "zettel" => "Zettelkasten"
  }

  defmacro __using__(_opts) do
    quote do
      @behaviour Mcp.Tool
      @before_compile Mcp.Tool
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    # (1) Give every tool a derived, human-readable title unless it sets its own.
    # `title/0` is an optional callback of Anubis.Server.Component.Tool (declared
    # by `use Anubis.Server.Component`), so anubis advertises it in tools/list.
    title =
      unless Module.defines?(env.module, {:title, 0}) do
        quote do
          @impl Anubis.Server.Component.Tool
          def title, do: Mcp.Tool.humanize(name())
        end
      end

    # (2) Wrap `execute/2` so every tools/call is recorded in the request log
    # (§observability) at the one seam every tool shares. The wrapper calls the
    # tool's own `execute` (now `super`), records, and returns its result
    # unchanged; `record/5` only casts and never raises into the call. Guarded by
    # `defines?` because a few `use Mcp.Tool` modules have no `execute/2`.
    logged =
      if Module.defines?(env.module, {:execute, 2}) do
        quote do
          defoverridable execute: 2

          def execute(params, frame) do
            started = System.monotonic_time(:millisecond)

            result =
              case frame do
                %{context: %{request_state: state}} when not is_nil(state) ->
                  Mcp.Tools.ApprovalReply.resume(state, frame)

                _ ->
                  super(params, frame)
              end

            Mcp.RequestLog.record(name(), params, frame, started, result)
            result
          end
        end
      end

    # (3) Derive MCP tool annotations (readOnly/destructive/idempotent hints) from
    # the tool's scopes + sensitivity, unless it sets its own. anubis emits a
    # module's `annotations/0` in tools/list (server.ex), and clients (claude.ai)
    # GROUP tools by these hints — without them every tool lands in "Other tools".
    annotations =
      unless Module.defines?(env.module, {:annotations, 0}) do
        quote do
          @impl Anubis.Server.Component.Tool
          def annotations, do: Mcp.Tool.derive_annotations(name(), scopes(), __MODULE__)
        end
      end

    quote do
      unquote(title)
      unquote(logged)
      unquote(annotations)
    end
  end

  # Verbs that make a write DESTRUCTIVE (overwrite/remove), beyond the sensitivity
  # signal. create/update/upsert/add/set/log are additive writes, not destructive.
  @destructive_verbs ~w(delete discard cancel close archive void remove)

  @doc """
  MCP tool annotations derived from a tool's canonical id + scopes + sensitivity,
  so clients can group tools (read-only vs write/delete) instead of lumping every
  tool into "Other".

  - `readOnlyHint` — every required scope is a `:read` scope (the tool only reads).
  - `destructiveHint` — a write whose verb deletes/cancels/closes/etc., OR an
    approval-gated (sensitive) tool (trade / email send / calendar update+delete).
  - `idempotentHint` — upserts / `set_*` (re-running yields the same state).
  """
  @spec derive_annotations(String.t(), [String.t()], module()) :: map()
  def derive_annotations(name, scopes, module) do
    read_only = scopes != [] and Enum.all?(scopes, &String.ends_with?(&1, ":read"))
    verb = name |> String.split(".") |> List.last() |> String.split("_") |> List.first()

    %{
      "readOnlyHint" => read_only,
      "destructiveHint" => not read_only and (verb in @destructive_verbs or sensitive?(module)),
      "idempotentHint" => String.contains?(name, "upsert") or verb == "set"
    }
  end

  defp sensitive?(module) do
    Code.ensure_loaded(module)
    function_exported?(module, :policy, 0) and module.policy().sensitive == true
  rescue
    _ -> false
  end

  @doc """
  The dot-free wire name advertised to MCP clients, derived from a canonical id.

      iex> Mcp.Tool.wire_name("alpaca.cancel_order")
      "alpaca_cancel_order"
  """
  @spec wire_name(String.t()) :: String.t()
  def wire_name(canonical), do: String.replace(canonical, ".", "_")

  @doc """
  A human-readable title for a canonical tool id, e.g.

      iex> Mcp.Tool.humanize("alpaca.cancel_order")
      "Alpaca: Cancel Order"
      iex> Mcp.Tool.humanize("time.get_current_time")
      "Time: Get Current Time"
  """
  @spec humanize(String.t()) :: String.t()
  def humanize(canonical) do
    case String.split(canonical, ".", parts: 2) do
      [context, rest] -> "#{context_label(context)}: #{titleize(rest)}"
      [only] -> titleize(only)
    end
  end

  defp context_label(context), do: Map.get(@context_labels, context, titleize(context))

  defp titleize(segment) do
    segment
    |> String.split("_", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end
end
