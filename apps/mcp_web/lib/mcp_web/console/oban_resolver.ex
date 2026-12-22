defmodule McpWeb.Console.ObanResolver do
  @moduledoc """
  Access and redaction policy for the Console's job-queue page.

  Oban Web ships permissive defaults — every action allowed, every job argument
  rendered verbatim. Neither default fits this Console, for two independent
  reasons, so both are closed here rather than at the route.

  **Read-only.** Retry, cancel, and delete are Console-originated administrative
  effects: retrying a `Mcp.Cron.RunJob` re-runs its bound action, and retrying a
  `Mcp.Triggers.FireJob` re-fires a rendered payload. This project stages such
  effects through `Mcp.Approvals` with content-bound bytes and a passkey rather
  than executing them from an ordinary session, and a generic dashboard cannot
  stage anything. Allowing the buttons would have created a second, ungated path
  to effects the approval gate exists to own. It is also unnecessary: an orphaned
  job is now returned to `available` by `Oban.Plugins.Lifeline` on its own, so
  observing the queue does not require mutating it.

  **Arguments and meta are redacted.** Job args are not operational metadata
  here; they carry context-owned payloads — trigger event snapshots, rendered
  action payloads, vault filenames and titles. Rendering them would turn this
  page into a cross-context raw-record surface reachable from an ordinary Console
  session, bypassing the Inspector's separate fresh-passkey tier that exists for
  exactly that class of data. What the page is for — which worker, which queue,
  which state, how long, how many attempts — survives redaction intact.
  """

  @behaviour Oban.Web.Resolver

  @impl Oban.Web.Resolver
  def resolve_access(_user), do: :read_only

  @impl Oban.Web.Resolver
  def format_job_args(%Oban.Job{args: args}), do: redact(args, "args")

  @impl Oban.Web.Resolver
  def format_job_meta(%Oban.Job{meta: meta}), do: redact(meta, "meta")

  # Key names are structural, not payload, and knowing which keys a job carried
  # is genuinely useful when reading a queue. Values never appear.
  defp redact(map, label) when is_map(map) and map_size(map) > 0 do
    keys =
      map
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.sort()
      |> Enum.join(", ")

    "%{} #{map_size(map)} #{label} key(s) redacted: #{keys}"
  end

  defp redact(map, _label) when is_map(map), do: "%{}"
  defp redact(_other, label), do: "#{label} redacted"
end
