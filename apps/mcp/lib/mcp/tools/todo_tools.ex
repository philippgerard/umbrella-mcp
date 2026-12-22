defmodule Mcp.Tools.TodoUtil do
  @moduledoc false
  alias Anubis.Server.Frame
  alias Anubis.Server.Response

  def owner_key(frame), do: Mcp.Auth.Connection.owner_key(Frame.authorization(frame))

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}

  def authorize_evidence_ref(target_ref, frame) do
    with {:ok, parsed} <- Mcp.Ref.parse(target_ref),
         true <- Mcp.Ref.supports?(parsed, :evidence),
         {:ok, scope} <- Mcp.Ref.required_scope(parsed) do
      authorize_required_scopes({:ok, [scope]}, frame)
    else
      _ -> {:error, "invalid or unsupported evidence target_ref"}
    end
  end

  def authorize_required_scopes({:ok, scopes}, frame) when is_list(scopes) do
    if Enum.all?(scopes, &Frame.has_scope?(frame, &1)),
      do: :ok,
      else: {:error, "insufficient scope for one or more evidence targets"}
  end

  def authorize_required_scopes({:error, message}, _frame), do: {:error, message}
end

defmodule Mcp.Tools.TodoList do
  @moduledoc "List local durable todos from todos.db. This does not call the CalDAV provider, so it remains available during provider outages. Filter by status, project, or tag; deleted/tombstoned rows are hidden unless include_deleted is true."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:read"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.list"
  @impl Mcp.Tool
  def scopes, do: ["todo:read"]

  schema do
    field :status, :string,
      required: false,
      description: "Optional status: proposed, open, in_progress, completed, or cancelled."

    field :project, :string, required: false, description: "Optional project filter."
    field :tag, :string, required: false, description: "Optional tag filter."

    field :include_deleted, :boolean,
      required: false,
      description: "Include soft-deleted/tombstoned todos."

    field :limit, :integer,
      required: false,
      description: "Maximum rows to return (default 50, max 200)."
  end

  @impl true
  def execute(params, frame), do: Mcp.Todos.list(params) |> reply(frame)
end

defmodule Mcp.Tools.TodoGet do
  @moduledoc "Get one local todo by its stable UUID id. Returns local metadata, sync state, and CalDAV VTODO identity (href/etag/sequence) when linked."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:read"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.get"
  @impl Mcp.Tool
  def scopes, do: ["todo:read"]

  schema do
    field :id, :string,
      required: true,
      description: "Todo UUID returned by todo.list or todo.create."
  end

  @impl true
  def execute(%{id: id}, frame), do: Mcp.Todos.get(id) |> reply(frame)
end

defmodule Mcp.Tools.TodoCreate do
  @moduledoc "Create a local durable todo. Explicit user tasks default to status open; pass proposed=true or status=proposed only for agent-inferred tasks awaiting owner review. This writes locally first and marks the row for later CalDAV VTODO sync."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.create"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  schema do
    field :title, :string, required: true, description: "Short todo title."
    field :description, :string, required: false, description: "Longer notes."

    field :status, :string,
      required: false,
      description: "Initial status. Defaults to open unless proposed=true."

    field :proposed, :boolean,
      required: false,
      description: "Set true only for agent-inferred tasks that need owner review."

    field :priority, :integer,
      required: false,
      description: "iCalendar priority 1..9 when useful; lower number means higher priority."

    field :defer_at, :string,
      required: false,
      description: "ISO 8601 time before which the task should not be shown."

    field :due_at, :string, required: false, description: "ISO 8601 due time."
    field :project, :string, required: false, description: "Project/list name."
    field :parent_id, :string, required: false, description: "Optional parent todo UUID."

    field :tags, {:list, :string},
      required: false,
      description: "Tags to store locally and mirror as VTODO CATEGORIES."

    field :recurrence, :string,
      required: false,
      description: "Optional raw RRULE, for example FREQ=WEEKLY;COUNT=4."
  end

  @impl true
  def execute(params, frame), do: Mcp.Todos.create(params) |> reply(frame)
end

defmodule Mcp.Tools.TodoUpdate do
  @moduledoc "Patch a local todo. Omitted fields keep their current value; supplied nil/empty nullable fields clear. The row is marked dirty and a later todo.sync pushes the VTODO with If-Match when already linked."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.update"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  schema do
    field :id, :string, required: true, description: "Todo UUID."
    field :title, :string, required: false, description: "New title."

    field :description, :string,
      required: false,
      description: "New notes, or empty string to clear."

    field :status, :string,
      required: false,
      description: "New status: proposed, open, in_progress, completed, or cancelled."

    field :priority, :integer, required: false, description: "New priority."

    field :defer_at, :string,
      required: false,
      description: "New ISO 8601 defer time, or empty string to clear."

    field :due_at, :string,
      required: false,
      description: "New ISO 8601 due time, or empty string to clear."

    field :completed_at, :string,
      required: false,
      description: "New ISO 8601 completion time, or empty string to clear."

    field :project, :string,
      required: false,
      description: "New project/list name, or empty string to clear."

    field :parent_id, :string,
      required: false,
      description: "New parent UUID, or empty string to clear."

    field :tags, {:list, :string}, required: false, description: "Replacement tags."

    field :recurrence, :string,
      required: false,
      description: "Replacement raw RRULE, or empty string to clear."
  end

  @impl true
  def execute(%{id: id} = params, frame),
    do: Mcp.Todos.update(id, Map.delete(params, :id)) |> reply(frame)
end

defmodule Mcp.Tools.TodoComplete do
  @moduledoc "Mark a todo completed locally and set completed_at to now if it was empty. This is reversible with todo.update status=open; remote CalDAV is updated on the next todo.sync."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.complete"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  schema do
    field :id, :string, required: true, description: "Todo UUID."
  end

  @impl true
  def execute(%{id: id}, frame), do: Mcp.Todos.complete(id) |> reply(frame)
end

defmodule Mcp.Tools.TodoDelete do
  @moduledoc "Soft-delete a todo locally. This creates a tombstone and marks linked VTODOs for remote deletion on the next todo.sync using If-Match. Tombstone data is retained, but deleted todos reject further update/complete calls so they cannot be accidentally resurrected remotely."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.delete"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  schema do
    field :id, :string, required: true, description: "Todo UUID."
    field :reason, :string, required: false, description: "Optional deletion reason."
  end

  @impl true
  def execute(%{id: id} = params, frame),
    do: Mcp.Todos.delete(id, Map.get(params, :reason)) |> reply(frame)
end

defmodule Mcp.Tools.TodoSync do
  @moduledoc "Queue a sync of local todos with CalDAV VTODOs using todo:write. Returns an accepted job_id. Poll todo_status with that job_id from the same connection using todo:read. Sync requires a complete remote read before reconciling and pushing revision- and ETag-checked creates, updates, and deletions. New local-only todos need a calendar argument or configured :todos_default_calendar."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.sync"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  @impl true
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => true, "idempotentHint" => false}

  schema do
    field :calendar, :string,
      required: false,
      description:
        "Optional target calendar name or URL. Reads can cover all VTODO-capable calendars; creating new remote VTODOs requires this or configured :todos_default_calendar."
  end

  @impl true
  def execute(params, frame),
    do: params |> Mcp.Todos.SyncWorker.enqueue(owner_key(frame)) |> reply(frame)
end

defmodule Mcp.Tools.TodoCheckApprovalStatus do
  @moduledoc "Poll a historical todo.sync approval by its request_id. This is for existing approval receipts. For current sync jobs, use todo_status with job_id."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:read"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["todo:read"]

  schema do
    field :request_id, :string,
      required: true,
      description: "request_id from a legacy pending_approval receipt."
  end

  @impl true
  def execute(%{request_id: id}, frame) do
    case Mcp.Approvals.public_status_for_connection(
           id,
           Mcp.Tools.Conn.id(frame),
           ["todo.sync"]
         ) do
      nil -> reply({:error, "No such request_id: #{id}"}, frame)
      status -> reply({:ok, status}, frame)
    end
  end
end

defmodule Mcp.Tools.TodoStatus do
  @moduledoc "Show local todo sync health, pending local changes and the last sync run. With job_id from todo_sync, return that job's status for the same connection: queued, running, completed, failed, or cancelled. Status reads never call CalDAV."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:read"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.status"
  @impl Mcp.Tool
  def scopes, do: ["todo:read"]

  schema do
    field :job_id, :integer,
      required: false,
      description: "Job id returned by todo_sync. Omit for general sync health."
  end

  @impl true
  def execute(%{job_id: job_id}, frame),
    do: Mcp.Todos.SyncWorker.status(job_id, owner_key(frame)) |> reply(frame)

  def execute(_params, frame), do: Mcp.Todos.status() |> reply(frame)
end

defmodule Mcp.Tools.TodoLinkEvidence do
  @moduledoc "Attach a stable evidence-capable life:// ref to one todo. This stores only the typed ref in todos.db—never a cross-database row id or target content. The caller must hold todo:write and the registered target's own read scope (for example vault:read for a vault document). Use proposed=true for an agent-inferred link awaiting owner review; explicit owner-directed links default to confirmed. The target must currently exist, but later deletion is represented as dangling/deleted rather than cascading across databases."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.link_evidence"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  schema do
    field :id, :string, required: true, description: "Todo UUID."

    field :target_ref, :string,
      required: true,
      description:
        "Stable life:// ref whose registered target supports evidence links. The target's read scope is enforced dynamically."

    field :relation, :string,
      required: false,
      description: "Typed relation: evidence (default), source, or context."

    field :proposed, :boolean,
      required: false,
      description: "True for an inferred link that still needs owner review."

    field :confidence, {:either, {:float, :integer}},
      required: false,
      description: "Optional 0..1 confidence for a proposed link."

    field :note, :string,
      required: false,
      description: "Optional short explanation (max 500 characters)."
  end

  @impl true
  def execute(%{id: id, target_ref: target_ref} = params, frame) do
    attrs = Map.drop(params, [:id, :target_ref])

    with :ok <- authorize_evidence_ref(target_ref, frame) do
      Mcp.Todos.link_evidence(id, target_ref, attrs) |> reply(frame)
    else
      {:error, message} -> reply({:error, message}, frame)
    end
  end
end

defmodule Mcp.Tools.TodoListEvidence do
  @moduledoc "List a todo's typed evidence links. Requires todo:read plus every linked target's registered read scope, checked before any target summary is returned, so a todo-only connection cannot infer private target existence. Target summaries contain status and non-content metadata only."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:read"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.list_evidence"
  @impl Mcp.Tool
  def scopes, do: ["todo:read"]

  schema do
    field :id, :string, required: true, description: "Todo UUID."
  end

  @impl true
  def execute(%{id: id}, frame) do
    with {:ok, snapshot} <- Mcp.Todos.evidence_snapshot(id),
         :ok <- authorize_required_scopes({:ok, snapshot.required_scopes}, frame) do
      snapshot
      |> Mcp.Todos.render_evidence_snapshot()
      |> then(&reply({:ok, &1}, frame))
    else
      {:error, message} -> reply({:error, message}, frame)
    end
  end
end

defmodule Mcp.Tools.TodoUnlinkEvidence do
  @moduledoc "Remove one evidence edge by the link UUID returned by todo.list_evidence. Neither endpoint is deleted. Requires todo:write plus the linked target's registered read scope, checked before unlinking, so the operation cannot probe hidden relationships."
  use Anubis.Server.Component, type: :tool, scopes: ["todo:write"]
  use Mcp.Tool
  import Mcp.Tools.TodoUtil
  @impl Mcp.Tool
  def name, do: "todo.unlink_evidence"
  @impl Mcp.Tool
  def scopes, do: ["todo:write"]

  schema do
    field :id, :string, required: true, description: "Todo UUID."
    field :link_id, :string, required: true, description: "Evidence-link UUID."
  end

  @impl true
  def execute(%{id: id, link_id: link_id}, frame) do
    with :ok <-
           authorize_required_scopes(
             Mcp.Todos.evidence_link_required_scopes(id, link_id),
             frame
           ) do
      Mcp.Todos.unlink_evidence(id, link_id) |> reply(frame)
    else
      {:error, message} -> reply({:error, message}, frame)
    end
  end
end
