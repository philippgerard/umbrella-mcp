defmodule Mcp.Todos do
  @moduledoc """
  Durable local todo context with optional CalDAV VTODO sync.

  Local reads never depend on the CalDAV provider. Writes update `todos.db`
  first and mark the row dirty. `sync/1` first requires a complete remote
  read, reconciles clean rows with revision-bound compare-and-swap writes, and
  prepares a revision- and ETag-bound plan for remote writes. The sync worker
  holds the same lock across planning and execution.
  """

  alias Mcp.Caldav.ICal
  alias Mcp.Repos.Todos, as: Repo
  alias Mcp.Todos.Todo

  @default_limit 50
  @uuid_re ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @evidence_relations ~w(evidence source context)
  @evidence_states ~w(confirmed proposed)
  @verified_vtodo_fields ~w(uid title description status priority defer_at due_at completed_at recurrence)
  @interrupted_sync_error "Todo sync was interrupted; remote outcome may be partial and requires a fresh sync"

  # ── schema bootstrap for tests and migrations ───────────────────────────────

  @doc false
  def install_schema! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS todos (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      public_id TEXT NOT NULL UNIQUE,
      uid TEXT NOT NULL UNIQUE,
      title TEXT NOT NULL,
      description TEXT,
      status TEXT NOT NULL CHECK (status IN ('proposed','open','in_progress','completed','cancelled')),
      priority INTEGER,
      defer_at TEXT,
      due_at TEXT,
      completed_at TEXT,
      project TEXT,
      parent_id TEXT,
      tags_json TEXT NOT NULL DEFAULT '[]',
      recurrence TEXT,
      deleted_at TEXT,
      deletion_reason TEXT,
      local_revision INTEGER NOT NULL DEFAULT 1,
      sync_state TEXT NOT NULL DEFAULT 'local_only',
      sync_error TEXT,
      caldav_calendar TEXT,
      caldav_calendar_url TEXT,
      caldav_uid TEXT,
      caldav_href TEXT,
      caldav_etag TEXT,
      caldav_sequence INTEGER NOT NULL DEFAULT 0,
      last_synced_at TEXT,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
      updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
    )
    """)

    Repo.query!("CREATE INDEX IF NOT EXISTS idx_todos_status_due ON todos(status, due_at)")
    Repo.query!("CREATE INDEX IF NOT EXISTS idx_todos_sync_state ON todos(sync_state)")
    Repo.query!("CREATE INDEX IF NOT EXISTS idx_todos_caldav_href ON todos(caldav_href)")

    Repo.query!(
      "CREATE INDEX IF NOT EXISTS idx_todos_caldav_calendar_url ON todos(caldav_calendar_url)"
    )

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS todo_evidence_links (
      public_id TEXT PRIMARY KEY NOT NULL,
      todo_public_id TEXT NOT NULL,
      target_ref TEXT NOT NULL CHECK (length(target_ref) <= 512),
      relation TEXT NOT NULL DEFAULT 'evidence'
        CHECK (relation IN ('evidence','source','context')),
      state TEXT NOT NULL DEFAULT 'confirmed'
        CHECK (state IN ('confirmed','proposed')),
      confidence REAL CHECK (confidence IS NULL OR (confidence >= 0 AND confidence <= 1)),
      note TEXT CHECK (note IS NULL OR length(note) <= 500),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      UNIQUE (todo_public_id, target_ref, relation)
    )
    """)

    Repo.query!(
      "CREATE INDEX IF NOT EXISTS idx_todo_evidence_links_todo ON todo_evidence_links(todo_public_id)"
    )

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS todo_sync_runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      started_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
      finished_at TEXT,
      status TEXT NOT NULL,
      complete INTEGER NOT NULL DEFAULT 0,
      pushed_count INTEGER NOT NULL DEFAULT 0,
      pulled_count INTEGER NOT NULL DEFAULT 0,
      tombstone_count INTEGER NOT NULL DEFAULT 0,
      conflict_count INTEGER NOT NULL DEFAULT 0,
      error TEXT
    )
    """)

    :ok
  end

  # ── public reads ────────────────────────────────────────────────────────────

  @doc "Stable life:// ref for a todo UUID or public todo map."
  def ref(%{"id" => public_id}) when is_binary(public_id), do: ref(public_id)
  def ref(public_id) when is_binary(public_id), do: "life://todo/item/#{public_id}"

  @doc false
  def valid_public_id?(public_id) when is_binary(public_id), do: Regex.match?(@uuid_re, public_id)
  def valid_public_id?(_), do: false

  @doc false
  def resolve_ref(public_id) when is_binary(public_id) do
    case get_row(public_id) do
      nil ->
        {:error, :not_found}

      row ->
        {:ok,
         %{
           "ref" => ref(public_id),
           "target_type" => "todo.item",
           "public_id" => public_id,
           "status" => if(row["deleted_at"], do: "deleted", else: "active")
         }}
    end
  end

  @doc false
  def ref_summary(public_id) when is_binary(public_id) do
    case get_row(public_id) do
      nil ->
        {:ok,
         %{
           "ref" => ref(public_id),
           "target_type" => "todo.item",
           "public_id" => public_id,
           "status" => "missing"
         }}

      row ->
        {:ok,
         %{
           "ref" => ref(public_id),
           "target_type" => "todo.item",
           "public_id" => public_id,
           "status" => if(row["deleted_at"], do: "deleted", else: "active"),
           "todo_status" => row["status"],
           "due_at" => row["due_at"],
           "project" => row["project"]
         }
         |> drop_nils()}
    end
  end

  def list(opts \\ %{}) do
    include_deleted? = truthy?(opts["include_deleted"] || opts[:include_deleted])
    limit = opts["limit"] || opts[:limit] || @default_limit
    limit = limit |> to_int(@default_limit) |> min(200) |> max(1)

    clauses =
      []
      |> maybe_clause("status = ?", opts["status"] || opts[:status])
      |> maybe_clause("project = ?", opts["project"] || opts[:project])
      |> maybe_tag_clause(opts["tag"] || opts[:tag])

    clauses = if include_deleted?, do: clauses, else: [{"deleted_at IS NULL", []} | clauses]

    where =
      if clauses == [], do: "", else: " WHERE " <> Enum.map_join(clauses, " AND ", &elem(&1, 0))

    params = Enum.flat_map(clauses, &elem(&1, 1)) ++ [limit]

    {:ok,
     %{
       "todos" =>
         rows(
           Repo.query!(
             "SELECT * FROM todos#{where} ORDER BY due_at IS NULL, due_at ASC, updated_at DESC LIMIT ?",
             params
           )
         )
         |> Enum.map(&public/1)
     }}
  end

  def get(public_id) when is_binary(public_id) do
    case get_row(public_id) do
      nil -> {:error, "todo not found: #{public_id}"}
      row -> {:ok, %{"todo" => public(row)}}
    end
  end

  def status do
    counts =
      rows(Repo.query!("SELECT sync_state, COUNT(*) AS count FROM todos GROUP BY sync_state"))
      |> Map.new(fn r -> {r["sync_state"], r["count"]} end)

    last = one(Repo.query!("SELECT * FROM todo_sync_runs ORDER BY id DESC LIMIT 1"))

    {:ok,
     %{
       "counts_by_sync_state" => counts,
       "last_sync" => last,
       "pending" =>
         Map.get(counts, "local_only", 0) + Map.get(counts, "dirty", 0) +
           Map.get(counts, "deleted", 0)
     }}
  end

  @doc "Compact local-only summary for mcp.get_context."
  def context_summary do
    counts =
      rows(
        Repo.query!(
          "SELECT status, COUNT(*) AS count FROM todos WHERE deleted_at IS NULL GROUP BY status"
        )
      )
      |> Map.new(fn row -> {row["status"], row["count"]} end)

    now = now_iso()

    overdue =
      one(
        Repo.query!(
          """
          SELECT COUNT(*) AS count FROM todos
          WHERE deleted_at IS NULL
            AND status IN ('proposed','open','in_progress')
            AND due_at IS NOT NULL AND due_at < ?
          """,
          [now]
        )
      )["count"]

    upcoming =
      rows(
        Repo.query!(
          """
          SELECT public_id, title, status, due_at, project FROM todos
          WHERE deleted_at IS NULL
            AND status IN ('proposed','open','in_progress')
            AND due_at IS NOT NULL AND due_at >= ?
          ORDER BY due_at ASC LIMIT 3
          """,
          [now]
        )
      )
      |> Enum.map(fn row ->
        drop_nils(%{
          "ref" => ref(row["public_id"]),
          "title" => row["title"],
          "status" => row["status"],
          "due_at" => row["due_at"],
          "project" => row["project"]
        })
      end)

    %{"counts" => counts, "overdue" => overdue, "upcoming" => upcoming}
  end

  # ── typed cross-context evidence links ──────────────────────────────────────

  @doc "Link one active todo to a stable vault-document ref without a cross-DB foreign key."
  def link_evidence(todo_public_id, target_ref, attrs \\ %{})

  def link_evidence(todo_public_id, target_ref, attrs)
      when is_binary(todo_public_id) and is_binary(target_ref) do
    attrs = string_keys(attrs)
    relation = attrs["relation"] || "evidence"
    state = attrs["state"] || if(truthy?(attrs["proposed"]), do: "proposed", else: "confirmed")
    note = blank_to_nil(attrs["note"])

    with %{"deleted_at" => nil} <- get_row(todo_public_id),
         {:ok, parsed} <- Mcp.Ref.parse(target_ref),
         true <- Mcp.Ref.supports?(parsed, :evidence),
         true <- Mcp.Ref.exists?(parsed),
         true <- relation in @evidence_relations,
         true <- state in @evidence_states,
         {:ok, confidence} <- parse_confidence(attrs["confidence"]),
         true <- is_nil(note) or (is_binary(note) and String.length(note) <= 500) do
      now = now_iso()
      public_id = Ecto.UUID.generate()

      Repo.query!(
        """
        INSERT INTO todo_evidence_links
          (public_id, todo_public_id, target_ref, relation, state, confidence, note, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(todo_public_id, target_ref, relation) DO UPDATE SET
          state = excluded.state,
          confidence = excluded.confidence,
          note = excluded.note,
          updated_at = excluded.updated_at
        """,
        [public_id, todo_public_id, parsed.uri, relation, state, confidence, note, now, now]
      )

      link =
        one(
          Repo.query!(
            "SELECT * FROM todo_evidence_links WHERE todo_public_id = ? AND target_ref = ? AND relation = ?",
            [todo_public_id, parsed.uri, relation]
          )
        )

      {:ok, %{"link" => evidence_public(link)}}
    else
      nil -> {:error, "todo not found: #{todo_public_id}"}
      %{} -> {:error, "cannot link evidence to a deleted todo"}
      {:error, {:confidence, message}} -> {:error, message}
      {:error, reason} -> {:error, "invalid target_ref: #{reason}"}
      false -> {:error, "invalid or unavailable evidence link attributes"}
    end
  end

  def link_evidence(_, _, _), do: {:error, "todo id and target_ref must be strings"}

  @doc "List a todo's evidence links and content-free live target status."
  def list_evidence(todo_public_id) when is_binary(todo_public_id) do
    with {:ok, snapshot} <- evidence_snapshot(todo_public_id) do
      {:ok, render_evidence_snapshot(snapshot)}
    end
  end

  def list_evidence(_), do: {:error, "todo id must be a string"}

  @doc false
  def evidence_snapshot(todo_public_id) when is_binary(todo_public_id) do
    case get_row(todo_public_id) do
      nil ->
        {:error, "todo not found: #{todo_public_id}"}

      _row ->
        links =
          rows(
            Repo.query!(
              "SELECT * FROM todo_evidence_links WHERE todo_public_id = ? ORDER BY created_at, public_id",
              [todo_public_id]
            )
          )

        with {:ok, scopes} <- links |> Enum.map(& &1["target_ref"]) |> required_ref_scopes() do
          {:ok,
           %{
             todo_public_id: todo_public_id,
             links: links,
             required_scopes: scopes
           }}
        end
    end
  end

  def evidence_snapshot(_), do: {:error, "todo id must be a string"}

  @doc false
  def render_evidence_snapshot(%{
        todo_public_id: todo_public_id,
        links: links,
        required_scopes: _required_scopes
      }) do
    public_links = Enum.map(links, &evidence_public/1)

    %{
      "todo_ref" => ref(todo_public_id),
      "links" => public_links,
      "count" => length(public_links)
    }
  end

  @doc false
  def evidence_link_required_scopes(todo_public_id, link_public_id)
      when is_binary(todo_public_id) and is_binary(link_public_id) do
    case one(
           Repo.query!(
             "SELECT target_ref FROM todo_evidence_links WHERE public_id = ? AND todo_public_id = ? LIMIT 1",
             [link_public_id, todo_public_id]
           )
         ) do
      nil -> {:error, "evidence link not found: #{link_public_id}"}
      row -> required_ref_scopes([row["target_ref"]])
    end
  end

  def evidence_link_required_scopes(_, _),
    do: {:error, "todo id and link id must be strings"}

  @doc "Remove one evidence link by its stable link UUID, scoped to its todo."
  def unlink_evidence(todo_public_id, link_public_id)
      when is_binary(todo_public_id) and is_binary(link_public_id) do
    case Repo.query!(
           "DELETE FROM todo_evidence_links WHERE todo_public_id = ? AND public_id = ?",
           [todo_public_id, link_public_id]
         ) do
      %{num_rows: 1} -> {:ok, %{"unlinked" => true, "link_id" => link_public_id}}
      _ -> {:error, "evidence link not found"}
    end
  end

  def unlink_evidence(_, _), do: {:error, "todo id and link id must be strings"}

  # ── local writes ────────────────────────────────────────────────────────────

  def create(attrs) do
    attrs = string_keys(attrs)
    title = normalize_title(attrs["title"])
    status = attrs["status"] || if(truthy?(attrs["proposed"]), do: "proposed", else: "open")

    with {:title, true} <- {:title, is_binary(title)},
         :ok <- validate_status(status),
         :ok <- validate_priority(attrs["priority"]),
         {:ok, due_at} <- parse_opt_dt(attrs["due_at"] || attrs["due"]),
         {:ok, defer_at} <- parse_opt_dt(attrs["defer_at"] || attrs["defer"]),
         {:ok, completed_at} <- parse_opt_dt(attrs["completed_at"]),
         {:ok, tags_json} <- encode_tags(attrs["tags"]) do
      public_id = Ecto.UUID.generate()
      uid = attrs["uid"] || public_id <> "@mcp-umbrella"
      now = now_iso()

      Repo.query!(
        """
        INSERT INTO todos
          (public_id, uid, title, description, status, priority, defer_at, due_at, completed_at,
           project, parent_id, tags_json, recurrence, sync_state, caldav_uid, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'local_only', ?, ?, ?)
        """,
        [
          public_id,
          uid,
          title,
          blank_to_nil(attrs["description"]),
          status,
          maybe_int(attrs["priority"]),
          defer_at,
          due_at,
          completed_at,
          blank_to_nil(attrs["project"]),
          blank_to_nil(attrs["parent_id"]),
          tags_json,
          blank_to_nil(attrs["recurrence"]),
          uid,
          now,
          now
        ]
      )

      get(public_id)
    else
      {:title, false} -> {:error, "title is required"}
      {:error, _} = err -> err
    end
  rescue
    e in Exqlite.Error ->
      {:error, e.message}
  end

  def update(public_id, attrs) do
    attrs = string_keys(attrs)

    case get_row(public_id) do
      nil ->
        {:error, "todo not found: #{public_id}"}

      %{"deleted_at" => deleted_at} when not is_nil(deleted_at) ->
        {:error, "todo is deleted: #{public_id}"}

      row ->
        with :ok <- validate_title_patch(attrs),
             :ok <- validate_status(attrs["status"] || row["status"]),
             :ok <- validate_priority(attrs["priority"]),
             {:ok, due_at} <- parse_patch_dt(attrs, "due_at", row["due_at"]),
             {:ok, defer_at} <- parse_patch_dt(attrs, "defer_at", row["defer_at"]),
             {:ok, completed_at} <- parse_patch_dt(attrs, "completed_at", row["completed_at"]),
             {:ok, tags_json} <- patch_tags(attrs, row) do
          status = attrs["status"] || row["status"]

          title =
            if Map.has_key?(attrs, "title"),
              do: normalize_title(attrs["title"]),
              else: row["title"]

          completed_at =
            cond do
              status == "completed" and is_nil(completed_at) ->
                now_iso()

              Map.has_key?(attrs, "status") and status != "completed" and
                  not Map.has_key?(attrs, "completed_at") ->
                nil

              true ->
                completed_at
            end

          Repo.query!(
            """
            UPDATE todos SET
              title = ?, description = ?, status = ?, priority = ?, defer_at = ?, due_at = ?,
              completed_at = ?, project = ?, parent_id = ?, tags_json = ?, recurrence = ?,
              local_revision = local_revision + 1, sync_state = ?, sync_error = NULL,
              updated_at = ?
            WHERE public_id = ?
            """,
            [
              title,
              value_or_current(attrs, "description", row),
              status,
              if(Map.has_key?(attrs, "priority"),
                do: maybe_int(attrs["priority"]),
                else: row["priority"]
              ),
              defer_at,
              due_at,
              completed_at,
              value_or_current(attrs, "project", row),
              value_or_current(attrs, "parent_id", row),
              tags_json,
              value_or_current(attrs, "recurrence", row),
              dirty_state(row),
              now_iso(),
              public_id
            ]
          )

          get(public_id)
        end
    end
  end

  def complete(public_id),
    do: update(public_id, %{"status" => "completed", "completed_at" => now_iso()})

  def delete(public_id, reason \\ nil) do
    case get_row(public_id) do
      nil ->
        {:error, "todo not found: #{public_id}"}

      row ->
        Repo.query!(
          """
          UPDATE todos SET deleted_at = ?, deletion_reason = ?, sync_state = ?,
            local_revision = local_revision + 1, updated_at = ? WHERE public_id = ?
          """,
          [
            now_iso(),
            reason,
            if(row["caldav_href"], do: "deleted", else: "clean"),
            now_iso(),
            public_id
          ]
        )

        get(public_id)
    end
  end

  # ── sync ────────────────────────────────────────────────────────────────────

  @doc false
  def sync(opts) do
    with_sync_lock(fn ->
      case do_sync_plan(opts) do
        {:write_plan, payload} -> do_execute_sync_plan(payload)
        result -> result
      end
    end)
  end

  @doc false
  def sync_plan(opts \\ %{}), do: with_sync_lock(fn -> do_sync_plan(opts) end)

  defp with_sync_lock(fun) do
    # A global lock id is {shared_resource, requester}; callers share the first
    # element and use their pid as the distinct requester identity.
    lock_id = {{__MODULE__, :sync}, self()}

    case :global.trans(lock_id, fun) do
      :aborted -> {:error, "todo sync could not acquire its serialization lock"}
      result -> result
    end
  end

  defp do_sync_plan(opts) do
    calendar = string_keys(opts)["calendar"]

    case Mcp.Caldav.get_todos_detailed(%{calendar: calendar}) do
      {:ok, %{complete?: true} = remote} ->
        complete_calendars = complete_calendar_identities(remote.calendar_results)
        pulled = reconcile_remote(remote.todos, complete_calendars)

        if pulled.raced > 0 do
          pushed = %{pushed: 0, conflicts: 0}
          msg = "todo sync observed a concurrent local change; retry with a fresh remote read"
          run_id = insert_sync_run!("running")
          finish_sync_run!(run_id, "concurrent_change", false, pushed, pulled, msg)

          {:ok,
           %{
             "complete" => false,
             "pushed_count" => 0,
             "pulled_count" => pulled.pulled,
             "tombstone_count" => pulled.tombstoned,
             "conflict_count" => pulled.conflicts,
             "concurrent_change_count" => pulled.raced,
             "error" => msg,
             "calendar_results" => remote.calendar_results
           }}
        else
          case prepare_sync_actions(calendar, complete_calendars) do
            {:ok, [], pushed} ->
              run_id = insert_sync_run!("running")
              finish_sync_run!(run_id, "ok", true, pushed, pulled)

              {:ok,
               %{
                 "complete" => true,
                 "pushed_count" => pushed.pushed,
                 "pulled_count" => pulled.pulled,
                 "tombstone_count" => pulled.tombstoned,
                 "conflict_count" => pushed.conflicts + pulled.conflicts,
                 "calendar_results" => remote.calendar_results
               }}

            {:ok, actions, pushed} ->
              {:write_plan,
               %{
                 "calendar" => calendar,
                 "calendar_results" => remote.calendar_results,
                 "complete" => true,
                 "plan" => actions,
                 "prepared_at" => now_iso(),
                 "pushed_count" => pushed.pushed,
                 "pulled_count" => pulled.pulled,
                 "tombstone_count" => pulled.tombstoned,
                 "conflict_count" => pushed.conflicts + pulled.conflicts
               }}

            {:error, msg, pushed} ->
              run_id = insert_sync_run!("running")
              finish_sync_run!(run_id, "error", false, pushed, pulled, msg)
              {:error, msg}
          end
        end

      {:ok, remote} ->
        run_id = insert_sync_run!("running")
        pushed = %{pushed: 0, conflicts: 0}
        pulled = %{pulled: 0, tombstoned: 0, conflicts: 0}

        finish_sync_run!(
          run_id,
          "partial",
          false,
          pushed,
          pulled,
          "CalDAV VTODO read was partial"
        )

        {:ok,
         %{
           "complete" => false,
           "pushed_count" => 0,
           "conflict_count" => 0,
           "error" => "CalDAV VTODO read was partial",
           "calendar_results" => Map.get(remote, :calendar_results, [])
         }}

      {:error, msg} ->
        run_id = insert_sync_run!("running")

        finish_sync_run!(
          run_id,
          "error",
          false,
          %{pushed: 0, conflicts: 0},
          %{pulled: 0, tombstoned: 0, conflicts: 0},
          msg
        )

        {:error, msg}
    end
  end

  defp prepare_sync_actions(calendar, complete_calendars) do
    pending =
      rows(
        Repo.query!(
          "SELECT * FROM todos WHERE sync_state IN ('local_only','dirty','deleted') ORDER BY updated_at ASC"
        )
      )
      |> Enum.filter(&pushable_after_complete_read?(&1, complete_calendars))

    Enum.reduce_while(pending, {:ok, [], %{pushed: 0, conflicts: 0}}, fn row,
                                                                         {:ok, actions, acc} ->
      result =
        cond do
          row["sync_state"] == "deleted" ->
            prepare_delete(row)

          row["caldav_href"] in [nil, ""] ->
            prepare_create(row, calendar, complete_calendars.collections)

          true ->
            prepare_update(row)
        end

      case result do
        {:ok, nil} -> {:cont, {:ok, actions, %{acc | pushed: acc.pushed + 1}}}
        {:ok, action} -> {:cont, {:ok, [action | actions], acc}}
        :conflict -> {:cont, {:ok, actions, %{acc | conflicts: acc.conflicts + 1}}}
        {:error, msg} -> {:halt, {:error, msg, acc}}
      end
    end)
    |> case do
      {:ok, actions, pushed} -> {:ok, Enum.reverse(actions), pushed}
      other -> other
    end
  end

  @doc false
  def execute_sync_plan(%{"plan" => plan} = payload) when is_list(plan),
    do: with_sync_lock(fn -> do_execute_sync_plan(payload) end)

  def execute_sync_plan(_), do: {:error, "todo sync approval payload is invalid"}

  defp do_execute_sync_plan(%{"plan" => plan} = payload) when is_list(plan) do
    pulled = sync_payload_counts(payload)
    run_id = insert_sync_run!("running")

    try do
      with :ok <- validate_prepared_actions(plan) do
        Enum.reduce_while(plan, {:ok, %{pushed: 0, conflicts: 0}}, fn action, {:ok, acc} ->
          # The full batch was checked before the first effect. Check each row
          # again immediately before its own request as well: a local edit made
          # while an earlier CalDAV request was in flight must stop the later
          # stale action, even though an already-started action cannot be recalled.
          case validate_prepared_action(action) do
            :ok ->
              execute_prepared_action(action, acc)

            {:error, :drift} ->
              {:halt, {:error, :drift, acc}}

            {:error, msg} ->
              {:halt, {:error, msg, acc}}
          end
        end)
      else
        {:error, :drift} -> {:error, :drift, %{pushed: 0, conflicts: 0}}
        {:error, msg} -> {:error, msg, %{pushed: 0, conflicts: 0}}
      end
      |> case do
        {:ok, pushed} ->
          finish_sync_run!(run_id, "ok", true, pushed, pulled)

          {:ok,
           %{
             "complete" => true,
             "pushed_count" => pushed.pushed,
             "pulled_count" => pulled.pulled,
             "tombstone_count" => pulled.tombstoned,
             "conflict_count" => pushed.conflicts + pulled.conflicts,
             "calendar_results" => payload["calendar_results"] || []
           }}

        {:error, :drift, pushed} ->
          finish_sync_run!(
            run_id,
            "drift",
            false,
            pushed,
            pulled,
            "Prepared todo sync plan drifted"
          )

          {:error, :drift}

        {:error, msg, pushed} ->
          finish_sync_run!(run_id, "error", false, pushed, pulled, msg)
          {:error, msg}
      end
    rescue
      exception ->
        interrupt_sync_run_if_running!(run_id)
        reraise exception, __STACKTRACE__
    catch
      kind, reason ->
        interrupt_sync_run_if_running!(run_id)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp execute_prepared_action(action, acc) do
    case Mcp.Caldav.execute_todo_action(action) do
      {:ok, %{"etag" => etag} = receipt} when etag in [nil, ""] ->
        recover_missing_response_etag(action, receipt, acc)

      {:ok, remote} ->
        apply_prepared_success(action, remote)
        {:cont, {:ok, %{acc | pushed: acc.pushed + 1}}}

      {:precondition, _status} ->
        mark_prepared_conflict(action)
        {:cont, {:ok, %{acc | conflicts: acc.conflicts + 1}}}

      {:error, reason} ->
        message = prepared_write_error_message(reason)
        mark_prepared_sync_error(action, message)
        {:halt, {:error, message, acc}}
    end
  end

  defp prepared_write_error_message(reason) do
    text = if is_binary(reason), do: reason, else: ""

    case Regex.run(~r/\bHTTP (\d{3})\b/, text, capture: :all_but_first) do
      [status] ->
        "CalDAV VTODO write failed (HTTP #{status}); remote outcome may be uncertain"

      _ ->
        "CalDAV VTODO write failed; remote outcome may be uncertain"
    end
  end

  defp recover_missing_response_etag(action, receipt, acc) do
    case verify_todo_at_href(action, receipt["href"]) do
      {:ok, remote} ->
        complete_missing_etag_recovery(action, remote, acc)

      {:error, :content_mismatch} ->
        missing_etag_error(action, acc, :content_mismatch)

      {:error, _direct_reason} ->
        recover_missing_etag_by_uid(action, acc)
    end
  end

  defp recover_missing_etag_by_uid(action, acc) do
    case Mcp.Caldav.find_todo_resource(action["calendar_url"], action["uid"]) do
      {:ok, remote} ->
        if same_vtodo_content?(action["ical"], remote),
          do: complete_missing_etag_recovery(action, remote, acc),
          else: missing_etag_error(action, acc, :content_mismatch)

      {:error, reason} ->
        missing_etag_error(action, acc, reason)
    end
  end

  defp complete_missing_etag_recovery(action, remote, acc) do
    apply_prepared_success(action, remote)
    {:cont, {:ok, %{acc | pushed: acc.pushed + 1}}}
  end

  defp verify_todo_at_href(action, href) when is_binary(href) do
    case Mcp.Caldav.fetch_todo_resource(href) do
      {:ok, %{"etag" => etag, "ical" => remote_ical}}
      when is_binary(etag) and etag != "" and is_binary(remote_ical) ->
        case ICal.parse_todos_strict(remote_ical) do
          {:ok, [remote]} ->
            if same_vtodo_content?(action["ical"], remote),
              do: {:ok, Map.merge(remote, %{"etag" => etag, "href" => href})},
              else: {:error, :content_mismatch}

          _other ->
            {:error, :invalid_resource}
        end

      {:ok, _resource} ->
        {:error, :missing_etag}

      {:error, _reason} ->
        {:error, :not_found}
    end
  end

  defp verify_todo_at_href(_action, _href), do: {:error, :invalid_target}

  defp missing_etag_error(action, acc, reason) do
    message = missing_etag_message(reason)
    mark_prepared_sync_error(action, message)
    {:halt, {:error, message, acc}}
  end

  defp missing_etag_message(:ambiguous),
    do:
      "CalDAV VTODO write returned no ETag and its UID lookup was ambiguous; remote outcome is uncertain"

  defp missing_etag_message(:content_mismatch),
    do:
      "CalDAV VTODO write returned no ETag and the stored content differs from the planned change; remote outcome is uncertain"

  defp missing_etag_message(:missing_etag),
    do:
      "CalDAV VTODO write returned no ETag and the stored resource also omitted its ETag; remote outcome is uncertain"

  defp missing_etag_message(_reason),
    do:
      "CalDAV VTODO write returned no ETag and its stored resource could not be verified; remote outcome is uncertain"

  defp same_vtodo_content?(expected_ical, remote) when is_map(remote) do
    case ICal.parse_todos_strict(expected_ical) do
      {:ok, [expected]} ->
        Enum.all?(@verified_vtodo_fields, &(Map.get(expected, &1) == Map.get(remote, &1))) and
          MapSet.new(Map.get(expected, "tags", [])) == MapSet.new(Map.get(remote, "tags", [])) and
          optional_vtodo_fields_match?(expected, remote)

      _ ->
        false
    end
  end

  defp same_vtodo_content?(_expected_ical, _remote), do: false

  defp optional_vtodo_fields_match?(expected, remote) do
    Enum.all?(~w(project parent_id), fn field ->
      not Map.has_key?(remote, field) or Map.get(expected, field) == Map.get(remote, field)
    end)
  end

  defp sync_payload_counts(payload),
    do: %{
      pulled: to_int(payload["pulled_count"], 0),
      tombstoned: to_int(payload["tombstone_count"], 0),
      conflicts: 0
    }

  # A linked row may only be mutated after its own calendar was read
  # completely in this run. A local-only row has no remote object yet, so a
  # complete read of the explicitly selected calendar (or all calendars when
  # unfiltered) is sufficient before creating it there.
  defp pushable_after_complete_read?(%{"caldav_href" => href}, _complete_calendars)
       when href in [nil, ""],
       do: true

  defp pushable_after_complete_read?(row, complete_calendars),
    do: calendar_was_read_completely?(row, complete_calendars)

  defp prepare_create(row, calendar, collections) do
    case Mcp.Caldav.prepare_create_todo(to_vtodo(row, calendar), collections) do
      {:ok, action} -> {:ok, stamp_prepared_action(row, action)}
      {:error, msg} -> {:error, msg}
    end
  end

  defp prepare_update(row) do
    case Mcp.Caldav.prepare_update_todo(
           row["caldav_href"],
           to_vtodo(row, row["caldav_calendar_url"] || row["caldav_calendar"]),
           row["caldav_etag"]
         ) do
      {:ok, action} ->
        {:ok, stamp_prepared_action(row, action)}

      {:error, reason} when reason in [:drift, :missing_etag] ->
        mark_conflict(
          row["public_id"],
          "Remote VTODO changed before local update could be applied"
        )

        :conflict

      {:error, msg} ->
        {:error, msg}
    end
  end

  defp prepare_delete(row) do
    if row["caldav_href"] in [nil, ""] do
      Repo.query!("UPDATE todos SET sync_state = 'clean', updated_at = ? WHERE public_id = ?", [
        now_iso(),
        row["public_id"]
      ])

      {:ok, nil}
    else
      case Mcp.Caldav.prepare_delete_todo(row["caldav_href"], row["caldav_etag"]) do
        {:ok, action} ->
          {:ok, stamp_prepared_action(row, action)}

        {:error, reason} when reason in [:drift, :missing_etag] ->
          mark_conflict(
            row["public_id"],
            "Remote VTODO changed before local delete could be applied"
          )

          :conflict

        {:error, msg} ->
          {:error, msg}
      end
    end
  end

  defp stamp_prepared_action(row, action) do
    action
    |> Map.put("todo_public_id", row["public_id"])
    |> Map.put("local_revision", row["local_revision"])
    |> Map.put("sync_state", row["sync_state"])
    |> Map.put("row_fingerprint", row_fingerprint(row))
    |> Map.put("provider", %{
      "type" => "caldav",
      "calendar" => action["calendar"] || row["caldav_calendar"],
      "calendar_url" => action["calendar_url"] || row["caldav_calendar_url"],
      "uid" => action["uid"] || row["caldav_uid"],
      "href" => action["href"]
    })
  end

  defp validate_prepared_action(%{"todo_public_id" => public_id} = action) do
    case get_row(public_id) do
      nil ->
        {:error, :drift}

      row ->
        cond do
          row["local_revision"] != action["local_revision"] -> {:error, :drift}
          row["sync_state"] != action["sync_state"] -> {:error, :drift}
          row_fingerprint(row) != action["row_fingerprint"] -> {:error, :drift}
          true -> :ok
        end
    end
  end

  defp validate_prepared_action(_), do: {:error, "todo sync action is invalid"}

  defp validate_prepared_actions(actions) do
    Enum.reduce_while(actions, :ok, fn action, :ok ->
      case validate_prepared_action(action) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp apply_prepared_success(%{"operation" => "delete"} = action, _remote) do
    Repo.query!(
      """
      UPDATE todos SET sync_state = 'clean', last_synced_at = ?, updated_at = ?
      WHERE public_id = ? AND local_revision = ?
      """,
      [now_iso(), now_iso(), action["todo_public_id"], action["local_revision"]]
    )
  end

  defp apply_prepared_success(action, remote) do
    remote =
      Map.merge(
        %{
          "calendar" => action["calendar"],
          "calendar_url" => action["calendar_url"],
          "uid" => action["uid"],
          "href" => action["href"],
          "sequence" => action["sequence"]
        },
        if(is_binary(remote), do: %{"etag" => remote}, else: remote)
      )

    # Compare against the revision that was approved, not a row re-read after
    # the HTTP request. A local edit made while CalDAV is responding must stay
    # dirty, while the newly created/updated remote identity is still attached.
    mark_clean(
      %{
        "public_id" => action["todo_public_id"],
        "local_revision" => action["local_revision"]
      },
      remote
    )
  end

  defp mark_prepared_conflict(%{"operation" => "delete"} = action),
    do:
      mark_conflict(
        action["todo_public_id"],
        "Remote VTODO changed before local delete could be applied",
        action["local_revision"]
      )

  defp mark_prepared_conflict(action),
    do:
      mark_conflict(
        action["todo_public_id"],
        "Remote VTODO changed before local update could be applied",
        action["local_revision"]
      )

  defp mark_prepared_sync_error(action, msg),
    do: mark_sync_error(action["todo_public_id"], msg, action["local_revision"])

  defp reconcile_remote(remote_todos, complete_calendars) do
    now = now_iso()

    {pulled, raced_updates} =
      Enum.reduce(remote_todos, {0, 0}, fn remote, {count, raced} ->
        case local_for_remote(remote) do
          nil ->
            insert_remote!(remote, now)
            {count + 1, raced}

          %{"sync_state" => "clean", "deleted_at" => nil} = row ->
            reconciliation_hook(:before_remote_update, row)

            if update_from_remote(row, remote, now),
              do: {count + 1, raced},
              else: {count, raced + 1}

          %{"caldav_href" => href, "deleted_at" => deleted_at} = row
          when href in [nil, ""] and not is_nil(deleted_at) ->
            reconciliation_hook(:before_deleted_identity_attach, row)

            if attach_deleted_remote_identity(row, remote, now),
              do: {count, raced},
              else: {count, raced + 1}

          %{"caldav_href" => href, "sync_state" => state, "deleted_at" => nil} = row
          when href in [nil, ""] and state in ["local_only", "dirty"] ->
            # A prior create may have reached the server while its response was
            # lost. Matching the stable UID attaches that remote object and lets
            # the pending local version update it with If-Match, instead of
            # creating a duplicate at a second href.
            reconciliation_hook(:before_remote_identity_attach, row)

            if attach_remote_identity(row, remote, now),
              do: {count, raced},
              else: {count, raced + 1}

          _dirty_or_conflicted ->
            {count, raced}
        end
      end)

    remote_hrefs = remote_todos |> Enum.map(& &1["href"]) |> Enum.reject(&is_nil/1)

    {tombstoned, raced_tombstones} =
      rows(
        Repo.query!(
          "SELECT * FROM todos WHERE caldav_href IS NOT NULL AND sync_state = 'clean' AND deleted_at IS NULL"
        )
      )
      |> Enum.filter(&calendar_was_read_completely?(&1, complete_calendars))
      |> Enum.reject(&(&1["caldav_href"] in remote_hrefs))
      |> Enum.reduce({0, 0}, fn row, {count, raced} ->
        reconciliation_hook(:before_remote_tombstone, row)

        result =
          Repo.query!(
            """
            UPDATE todos SET deleted_at = ?, deletion_reason = 'remote_deleted',
              sync_state = 'clean', updated_at = ?
            WHERE public_id = ? AND local_revision = ?
              AND sync_state = 'clean' AND deleted_at IS NULL
            """,
            [now, now, row["public_id"], row["local_revision"]]
          )

        if result.num_rows == 1,
          do: {count + 1, raced},
          else: {count, raced + 1}
      end)

    %{
      pulled: pulled,
      tombstoned: tombstoned,
      conflicts: 0,
      raced: raced_updates + raced_tombstones
    }
  end

  defp complete_calendar_identities(calendar_results) do
    calendars =
      calendar_results
      |> Enum.filter(&(&1.status == :ok))
      |> Enum.map(& &1.calendar)

    %{
      collections: calendars,
      urls: calendars |> Enum.map(& &1["url"]) |> Enum.reject(&is_nil/1) |> MapSet.new(),
      names: calendars |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1) |> MapSet.new()
    }
  end

  # URL is the stable machine identity. The name fallback exists only for rows
  # written by the first pre-URL schema during local development.
  defp calendar_was_read_completely?(row, complete_calendars) do
    case row["caldav_calendar_url"] do
      url when is_binary(url) and url != "" -> MapSet.member?(complete_calendars.urls, url)
      _ -> MapSet.member?(complete_calendars.names, row["caldav_calendar"])
    end
  end

  # ── row shaping ─────────────────────────────────────────────────────────────

  def public(row) do
    %{
      "id" => row["public_id"],
      "ref" => ref(row["public_id"]),
      "uid" => row["uid"],
      "title" => row["title"],
      "description" => row["description"],
      "status" => row["status"],
      "priority" => row["priority"],
      "defer_at" => row["defer_at"],
      "due_at" => row["due_at"],
      "completed_at" => row["completed_at"],
      "project" => row["project"],
      "parent_id" => row["parent_id"],
      "tags" => decode_json(row["tags_json"], []),
      "recurrence" => row["recurrence"],
      "deleted_at" => row["deleted_at"],
      "deletion_reason" => row["deletion_reason"],
      "local_revision" => row["local_revision"],
      "sync_state" => row["sync_state"],
      "sync_error" => row["sync_error"],
      "caldav" => %{
        "calendar" => row["caldav_calendar"],
        "calendar_url" => row["caldav_calendar_url"],
        "uid" => row["caldav_uid"],
        "href" => row["caldav_href"],
        "etag" => row["caldav_etag"],
        "sequence" => row["caldav_sequence"]
      },
      "created_at" => row["created_at"],
      "updated_at" => row["updated_at"]
    }
    |> drop_nils()
  end

  defp to_vtodo(row, calendar) do
    %{
      calendar: calendar,
      calendar_name: row["caldav_calendar"],
      calendar_url: row["caldav_calendar_url"],
      uid: row["uid"],
      title: row["title"],
      description: row["description"],
      status: row["status"],
      priority: row["priority"],
      defer_at: parse_iso(row["defer_at"]),
      due_at: parse_iso(row["due_at"]),
      completed_at: parse_iso(row["completed_at"]),
      project: row["project"],
      parent_id: row["parent_id"],
      tags: decode_json(row["tags_json"], []),
      recurrence: row["recurrence"],
      sequence: row["caldav_sequence"] || 0
    }
  end

  defp insert_remote!(remote, now) do
    public_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO todos
        (public_id, uid, title, description, status, priority, defer_at, due_at, completed_at,
         project, parent_id, tags_json, recurrence, sync_state, caldav_calendar,
         caldav_calendar_url, caldav_uid, caldav_href, caldav_etag, caldav_sequence,
         last_synced_at, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'clean', ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      remote_params(public_id, remote, now)
    )
  end

  defp update_from_remote(row, remote, now) do
    result =
      Repo.query!(
        """
        UPDATE todos SET uid = ?, title = ?, description = ?, status = ?, priority = ?,
          defer_at = ?, due_at = ?, completed_at = ?, project = COALESCE(?, project),
          parent_id = COALESCE(?, parent_id),
          tags_json = ?, recurrence = ?, sync_state = 'clean', sync_error = NULL,
          deleted_at = NULL, deletion_reason = NULL,
          caldav_calendar = ?, caldav_calendar_url = ?, caldav_uid = ?, caldav_href = ?,
          caldav_etag = ?, caldav_sequence = ?, last_synced_at = ?, updated_at = ?
        WHERE public_id = ? AND local_revision = ?
          AND sync_state = 'clean' AND deleted_at IS NULL
        """,
        [
          remote["uid"] || row["uid"],
          remote["title"] || remote["summary"] || "(untitled)",
          remote["description"],
          remote_status(remote["status"]),
          remote["priority"],
          remote["defer_at"],
          remote["due_at"],
          remote["completed_at"],
          remote["project"],
          remote["parent_id"],
          Jason.encode!(remote["tags"] || []),
          remote["recurrence"],
          remote["calendar"],
          remote["calendar_url"],
          remote["uid"],
          remote["href"],
          remote["etag"],
          remote["sequence"] || 0,
          now,
          now,
          row["public_id"],
          row["local_revision"]
        ]
      )

    result.num_rows == 1
  end

  defp attach_remote_identity(row, remote, now) do
    result =
      Repo.query!(
        """
        UPDATE todos SET sync_state = 'dirty', sync_error = NULL, caldav_calendar = ?,
          caldav_calendar_url = ?, caldav_uid = ?, caldav_href = ?, caldav_etag = ?,
          caldav_sequence = ?, last_synced_at = ?, updated_at = ?
        WHERE public_id = ? AND local_revision = ? AND sync_state = ?
          AND deleted_at IS NULL AND (caldav_href IS NULL OR caldav_href = '')
        """,
        [
          remote["calendar"],
          remote["calendar_url"],
          remote["uid"],
          remote["href"],
          remote["etag"],
          remote["sequence"] || 0,
          now,
          now,
          row["public_id"],
          row["local_revision"],
          row["sync_state"]
        ]
      )

    result.num_rows == 1
  end

  defp attach_deleted_remote_identity(row, remote, now) do
    result =
      Repo.query!(
        """
        UPDATE todos SET sync_state = 'deleted', sync_error = NULL, caldav_calendar = ?,
          caldav_calendar_url = ?, caldav_uid = ?, caldav_href = ?, caldav_etag = ?,
          caldav_sequence = ?, last_synced_at = ?, updated_at = ?
        WHERE public_id = ? AND local_revision = ? AND sync_state = ?
          AND deleted_at IS NOT NULL AND (caldav_href IS NULL OR caldav_href = '')
        """,
        [
          remote["calendar"],
          remote["calendar_url"],
          remote["uid"],
          remote["href"],
          remote["etag"],
          remote["sequence"] || 0,
          now,
          now,
          row["public_id"],
          row["local_revision"],
          row["sync_state"]
        ]
      )

    result.num_rows == 1
  end

  defp remote_params(public_id, remote, now) do
    [
      public_id,
      remote["uid"] || Ecto.UUID.generate() <> "@remote",
      remote["title"] || remote["summary"] || "(untitled)",
      remote["description"],
      remote_status(remote["status"]),
      remote["priority"],
      remote["defer_at"],
      remote["due_at"],
      remote["completed_at"],
      remote["project"],
      remote["parent_id"],
      Jason.encode!(remote["tags"] || []),
      remote["recurrence"],
      remote["calendar"],
      remote["calendar_url"],
      remote["uid"],
      remote["href"],
      remote["etag"],
      remote["sequence"] || 0,
      now,
      now,
      now
    ]
  end

  defp mark_clean(row, remote) do
    Repo.query!(
      """
      UPDATE todos SET
        sync_state = CASE
          WHEN deleted_at IS NOT NULL THEN 'deleted'
          WHEN local_revision = ? THEN 'clean'
          ELSE 'dirty'
        END,
        sync_error = NULL, caldav_calendar = ?, caldav_calendar_url = ?,
        caldav_uid = ?, caldav_href = ?, caldav_etag = ?, caldav_sequence = ?,
        last_synced_at = ?, updated_at = ? WHERE public_id = ?
      """,
      [
        row["local_revision"],
        remote["calendar"],
        remote["calendar_url"],
        remote["uid"],
        remote["href"],
        remote["etag"],
        remote["sequence"] || 0,
        now_iso(),
        now_iso(),
        row["public_id"]
      ]
    )
  end

  defp mark_sync_error(public_id, msg, local_revision),
    do:
      Repo.query!(
        "UPDATE todos SET sync_error = ?, updated_at = ? WHERE public_id = ? AND local_revision = ?",
        [to_string(msg), now_iso(), public_id, local_revision]
      )

  defp mark_conflict(public_id, msg),
    do:
      Repo.query!(
        "UPDATE todos SET sync_state = 'conflict', sync_error = ?, updated_at = ? WHERE public_id = ?",
        [msg, now_iso(), public_id]
      )

  defp mark_conflict(public_id, msg, local_revision),
    do:
      Repo.query!(
        """
        UPDATE todos SET sync_state = 'conflict', sync_error = ?, updated_at = ?
        WHERE public_id = ? AND local_revision = ?
        """,
        [msg, now_iso(), public_id, local_revision]
      )

  defp local_for_remote(remote) do
    one(
      Repo.query!("SELECT * FROM todos WHERE caldav_href = ? OR uid = ? LIMIT 1", [
        remote["href"],
        remote["uid"]
      ])
    )
  end

  defp get_row(public_id),
    do: one(Repo.query!("SELECT * FROM todos WHERE public_id = ? LIMIT 1", [public_id]))

  defp row_fingerprint(row) do
    row
    |> Map.take([
      "public_id",
      "uid",
      "title",
      "description",
      "status",
      "priority",
      "defer_at",
      "due_at",
      "completed_at",
      "project",
      "parent_id",
      "tags_json",
      "recurrence",
      "deleted_at",
      "deletion_reason",
      "local_revision",
      "sync_state",
      "caldav_calendar",
      "caldav_calendar_url",
      "caldav_uid",
      "caldav_href",
      "caldav_etag",
      "caldav_sequence"
    ])
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Deterministic concurrency seam for regression tests. Production leaves it
  # unset; the CAS predicates below remain the actual correctness boundary.
  defp reconciliation_hook(event, row) do
    case Application.get_env(:mcp, :todos_reconciliation_hook) do
      fun when is_function(fun, 2) -> fun.(event, row)
      _ -> :ok
    end
  end

  # ── sync run ledger ─────────────────────────────────────────────────────────

  @doc false
  def recover_abandoned_sync_runs do
    case Repo.query(
           """
           UPDATE todo_sync_runs
           SET finished_at = ?, status = 'interrupted', complete = 0, error = ?
           WHERE status = 'running'
           """,
           [now_iso(), @interrupted_sync_error]
         ) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_sync_run!(status) do
    %{rows: [[id]]} =
      Repo.query!("INSERT INTO todo_sync_runs (status) VALUES (?) RETURNING id", [status])

    id
  end

  defp finish_sync_run!(id, status, complete?, pushed, pulled, error \\ nil) do
    Repo.query!(
      """
      UPDATE todo_sync_runs SET finished_at = ?, status = ?, complete = ?, pushed_count = ?,
        pulled_count = ?, tombstone_count = ?, conflict_count = ?, error = ? WHERE id = ?
      """,
      [
        now_iso(),
        status,
        if(complete?, do: 1, else: 0),
        pushed.pushed,
        pulled.pulled,
        pulled.tombstoned,
        pushed.conflicts + pulled.conflicts,
        error,
        id
      ]
    )
  end

  defp interrupt_sync_run_if_running!(id) do
    Repo.query!(
      """
      UPDATE todo_sync_runs
      SET finished_at = ?, status = 'interrupted', complete = 0, error = ?
      WHERE id = ? AND status = 'running'
      """,
      [now_iso(), @interrupted_sync_error, id]
    )
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp rows(%{rows: rows, columns: cols}),
    do: Enum.map(rows, &(cols |> Enum.zip(&1) |> Map.new()))

  defp one(result), do: result |> rows() |> List.first()

  defp evidence_public(row) do
    target =
      case Mcp.Ref.summary(row["target_ref"]) do
        {:ok, summary} -> summary
        {:error, reason} -> %{"ref" => row["target_ref"], "status" => to_string(reason)}
      end

    %{
      "id" => row["public_id"],
      "todo_ref" => ref(row["todo_public_id"]),
      "target_ref" => row["target_ref"],
      "relation" => row["relation"],
      "state" => row["state"],
      "confidence" => row["confidence"],
      "note" => row["note"],
      "target" => target,
      "created_at" => row["created_at"],
      "updated_at" => row["updated_at"]
    }
    |> drop_nils()
  end

  defp required_ref_scopes(refs) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, scopes} ->
      case Mcp.Ref.required_scope(ref) do
        {:ok, scope} -> {:cont, {:ok, [scope | scopes]}}
        {:error, _reason} -> {:halt, {:error, "evidence target scope is unavailable"}}
      end
    end)
    |> case do
      {:ok, scopes} -> {:ok, scopes |> Enum.uniq() |> Enum.sort()}
      error -> error
    end
  end

  defp maybe_clause(clauses, _sql, nil), do: clauses
  defp maybe_clause(clauses, _sql, ""), do: clauses
  defp maybe_clause(clauses, sql, value), do: [{sql, [value]} | clauses]

  defp maybe_tag_clause(clauses, nil), do: clauses
  defp maybe_tag_clause(clauses, ""), do: clauses

  defp maybe_tag_clause(clauses, tag),
    do: [{"EXISTS (SELECT 1 FROM json_each(tags_json) WHERE value = ?)", [tag]} | clauses]

  defp string_keys(map), do: Map.new(map || %{}, fn {k, v} -> {to_string(k), v} end)
  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v
  defp truthy?(v), do: v in [true, "true", "1", 1]

  defp validate_status(status),
    do: if(Todo.valid_status?(status), do: :ok, else: {:error, "invalid status: #{status}"})

  defp validate_title_patch(attrs) do
    if Map.has_key?(attrs, "title") and normalize_title(attrs["title"]) == nil,
      do: {:error, "title cannot be blank"},
      else: :ok
  end

  defp validate_priority(nil), do: :ok
  defp validate_priority(""), do: :ok

  defp validate_priority(value) do
    priority = maybe_int(value)

    if is_integer(priority) and priority >= 1 and priority <= 9,
      do: :ok,
      else: {:error, "priority must be an integer from 1 to 9"}
  end

  defp parse_confidence(nil), do: {:ok, nil}
  defp parse_confidence(value) when is_integer(value), do: parse_confidence(value / 1)

  defp parse_confidence(value) when is_float(value) and value >= 0 and value <= 1,
    do: {:ok, value}

  defp parse_confidence(_), do: {:error, {:confidence, "confidence must be between 0 and 1"}}

  defp remote_status("COMPLETED"), do: "completed"
  defp remote_status("CANCELLED"), do: "cancelled"
  defp remote_status("IN-PROCESS"), do: "in_progress"
  defp remote_status("NEEDS-ACTION"), do: "open"

  defp remote_status(status)
       when status in ["proposed", "open", "in_progress", "completed", "cancelled"], do: status

  defp remote_status(_), do: "open"

  defp dirty_state(%{"sync_state" => "local_only"}), do: "local_only"
  defp dirty_state(_), do: "dirty"

  defp parse_patch_dt(attrs, key, current) do
    cond do
      Map.has_key?(attrs, key) ->
        parse_opt_dt(attrs[key])

      Map.has_key?(attrs, String.replace_suffix(key, "_at", "")) ->
        parse_opt_dt(attrs[String.replace_suffix(key, "_at", "")])

      true ->
        {:ok, current}
    end
  end

  defp parse_opt_dt(v) when v in [nil, ""], do: {:ok, nil}

  defp parse_opt_dt(%DateTime{} = dt),
    do: {:ok, DateTime.to_iso8601(DateTime.truncate(dt, :second))}

  defp parse_opt_dt(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> {:ok, DateTime.to_iso8601(DateTime.truncate(dt, :second))}
      _ -> {:error, "Invalid datetime (expected ISO 8601): #{str}"}
    end
  end

  defp parse_opt_dt(_), do: {:error, "Invalid datetime"}

  defp parse_iso(nil), do: nil

  defp parse_iso(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp encode_tags(nil), do: {:ok, "[]"}

  defp encode_tags(tags) when is_list(tags),
    do: {:ok, Jason.encode!(Enum.map(tags, &to_string/1))}

  defp encode_tags(tags) when is_binary(tags),
    do: {:ok, Jason.encode!(String.split(tags, ",", trim: true) |> Enum.map(&String.trim/1))}

  defp encode_tags(_), do: {:error, "tags must be a list or comma-separated string"}

  defp patch_tags(attrs, row),
    do:
      if(Map.has_key?(attrs, "tags"),
        do: encode_tags(attrs["tags"]),
        else: {:ok, row["tags_json"]}
      )

  defp decode_json(nil, default), do: default

  defp decode_json(json, default) do
    case Jason.decode(json) do
      {:ok, v} -> v
      _ -> default
    end
  end

  defp value_or_current(attrs, key, row),
    do: if(Map.has_key?(attrs, key), do: blank_to_nil(attrs[key]), else: row[key])

  defp maybe_int(nil), do: nil
  defp maybe_int(v) when is_integer(v), do: v

  defp maybe_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {i, ""} -> i
      _ -> nil
    end
  end

  defp to_int(v, _default) when is_integer(v), do: v

  defp to_int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {i, ""} -> i
      _ -> default
    end
  end

  defp to_int(_, default), do: default
  defp normalize_title(v) when is_binary(v), do: v |> String.trim() |> blank_to_nil()
  defp normalize_title(_), do: nil
  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp drop_nils(map), do: map |> Enum.reject(fn {_k, v} -> v == nil end) |> Map.new()
end
