defmodule Mcp.Tools.HealthGetIntakeStatus do
  @moduledoc "Report the versioned Health import and coverage status per source connection, so accepted, projected, evidence-only, and MCP-visible data can be told apart. server_authoritative blocks are exact counts derived from the ingest tables: batches by accepted/projected/failed with privacy-safe failure codes, objects still awaiting projection, current/superseded/tombstoned revisions, unmapped evidence, Apple quantity-series counts by staging state, earliest and latest observed date per supported type and metric, and how many observations, sessions, segments, assessments, and daily projections are actually readable. Any device_scan block is an unverified client claim, is labelled as such, never contributes to a server count, and is dropped with truncated=true rather than failing the document when many installations have reported. projection.state is the only field that asserts completion, and complete there means solely that no accepted batch is still pending and none failed; it is never a statement about HealthKit contents. Elsewhere the word appears only as a quantity-series staging status and as the client's own catch_up_complete flag, neither of which is a completeness claim. healthkit_producers names every app that wrote evidence through Apple Health, with the bundle id read from stored evidence and whether it is declared as a mirror of a connector this installation also syncs directly; an undeclared entry is exactly what to declare in configuration to stop a provider appearing twice. timezone_unknown_objects counts objects with no canonical capture timezone, and timezone_unknown_with_raw_zone is the subset whose producer did supply a value that was not a known IANA identifier; the original string is retained as evidence for those, while the remainder carried no timezone at all and only a guess could date them. history_coverage is permanently not_provable because HealthKit makes a denied read indistinguishable from missing data, its deletion records are temporary, and the limited-history API is unavailable on the supported client target. Every date range is an observed range only. Counts are omitted with counts_state=too_large rather than approximated when stored volume exceeds the scan budget."
  use Anubis.Server.Component, type: :tool, scopes: ["health:read"]
  use Mcp.Tool

  alias Mcp.Health.IntakeStatus
  import Mcp.Health.ToolUtil, only: [resolver_response: 1]

  @impl Mcp.Tool
  def name, do: "health.get_intake_status"

  @impl Mcp.Tool
  def scopes, do: ["health:read"]

  schema do
    field :connector, :string,
      required: false,
      description:
        "Exact transport connector slug, for example apple_health. Omit for every connection."

    field :include_client_claims, :boolean,
      required: false,
      description: "Include the unverified device_scan block (default true)."
  end

  @impl true
  def execute(params, frame) do
    {:reply, resolver_response(IntakeStatus.summary(params)), frame}
  end
end
