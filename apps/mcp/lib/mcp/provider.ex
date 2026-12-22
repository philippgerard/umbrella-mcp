defmodule Mcp.Provider do
  @moduledoc """
  The behaviour every external "data source" adapter implements so the umbrella can
  present OAuth connections, credential-backed scheduled syncs, and separately
  authenticated push intakes through one registry and one Console screen.

  An adapter is a thin source-plugin: it owns its provider's quirks (OAuth shape,
  storage representation, sync vs keep-alive) and exposes a capability-tagged view
  through these callbacks. `Mcp.DataSources` is the registry that buckets adapters
  into display groups and renders them; the canonical MCP context remains separate
  for stable card identity, actions, and auditing.

  Timestamps in the `source/0` map are unix-SECONDS (the Console's `rel_time`
  helpers consume seconds), even though the underlying stores use ms or ISO —
  adapters normalize via `ms_to_s/1` / `iso_to_s/1` here.

  Connection-only fields are optional because a scheduled sync or push intake
  must not pretend it has an OAuth token or a disconnect action. `source_type`
  tells the Console which capability-specific fields are present.
  """

  @groups %{
    health: %{
      id: "health",
      title: "Health",
      blurb: "Periodic wearable and body-metric imports."
    },
    finance: %{
      id: "finance",
      title: "Finance",
      blurb: "Financial connections, live reads, and synchronized account data."
    },
    other: %{
      id: "other",
      title: "Other",
      blurb: "Periodic remote imports, archives, and service metadata."
    }
  }

  @typedoc "The display group an adapter belongs to on the Data Sources screen."
  @type group :: %{id: String.t(), title: String.t(), blurb: String.t()}

  @typedoc """
  A normalized per-source status map. `DataSources` passes this straight to the
  Console, so the key set is the rendering contract — keep it stable.
  """
  @type source :: %{
          required(:mcp) => String.t(),
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:blurb) => String.t(),
          required(:source_type) => :oauth | :scheduled_sync | :push_intake,
          required(:configured) => boolean(),
          required(:schedule) => String.t(),
          required(:direction) => :inbound | :outbound | :bidirectional,
          required(:status_tracked) => boolean(),
          required(:last_run_at) => integer() | nil,
          required(:last_success_at) => integer() | nil,
          required(:last_error) => String.t() | nil,
          required(:manage_url) => String.t(),
          optional(:connected) => boolean(),
          optional(:sync_enabled) => boolean(),
          optional(:sync_pending) => boolean(),
          optional(:token_expired) => boolean(),
          optional(:token_expires_at) => integer() | nil,
          optional(:scope) => String.t() | nil,
          optional(:enabled) => boolean(),
          optional(:account) => String.t() | nil,
          optional(:sync) => map(),
          optional(:details) => [%{label: String.t(), value: String.t()}],
          optional(:manage_label) => String.t(),
          optional(:reauthorize_supported) => boolean(),
          optional(:status_label) => String.t(),
          optional(:last_outcome) => :ok | :partial | :failed | :unknown,
          optional(:failure_history) => %{count: non_neg_integer(), latest_at: integer() | nil}
        }

  @doc "The group this adapter belongs to. Adapters in the same group render together."
  @callback group() :: group()

  @doc "The adapter's canonical MCP context, independent of its display group."
  @callback mcp() :: String.t()

  @doc "The adapter's stable source id (e.g. \"whoop\"), used for cheap disconnect dispatch."
  @callback id() :: String.t()

  @doc "The live, normalized status map for this source (may hit the DB / network)."
  @callback source() :: source()

  @doc "Forget the stored tokens for a disconnectable source. `:ok | :error`."
  @callback disconnect() :: :ok | :error
  @optional_callbacks disconnect: 0

  @doc "One of the fixed Data Sources display groups."
  @spec group(:health | :finance | :other) :: group()
  def group(name), do: Map.fetch!(@groups, name)

  @doc "unix-ms → unix-seconds (nil-safe), for the Console's time helpers."
  @spec ms_to_s(integer() | nil) :: integer() | nil
  def ms_to_s(nil), do: nil
  def ms_to_s(ms) when is_integer(ms), do: div(ms, 1000)

  @doc "ISO-8601 string → unix-seconds (nil/parse-safe)."
  @spec iso_to_s(String.t() | nil) :: integer() | nil
  def iso_to_s(nil), do: nil

  def iso_to_s(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :second)
      _ -> nil
    end
  end

  def iso_to_s(_), do: nil
end
