defmodule Mcp.Health.AppleHealth.SleepBackfill do
  @moduledoc """
  Composes already-stored raw sleep evidence into derived sessions.

  The projector runs inside ingest, so it only ever sees samples a batch is
  currently delivering or correcting. Evidence accepted before the projector
  existed would otherwise stay uncomposed forever, and the derived read would
  look broken while the samples sit right there in the store.

  Progress is a monotonic cursor over the sample start instant, so a run is
  resumable, a crash replays at most one bounded step, and the cursor can never
  move past work that did not complete. Rebuilding a window is a full recompute
  from current evidence, so an overlapping replay is idempotent rather than
  additive.
  """

  require Logger

  alias Mcp.Health.AppleHealth.{SleepProjector, SourceIdentity}
  alias Mcp.Health.{ReadFilters, SyncCursor}
  alias Mcp.Repos.Health, as: Repo

  @connector "apple_health"
  @resource_kind "apple_health.sleep_sample"
  @provider "apple_sleep"
  @default_batch 200
  @max_batch 2_000

  # Exception classes whose message describes the database engine rather than
  # the data it holds, and is therefore safe to log. See `safe_message/1`.
  @message_safe_exceptions [Exqlite.Error]
  @max_message_bytes 200

  def resource_cursor_kind, do: "sleep_backfill_v#{SleepProjector.projector_version()}"

  @doc """
  Run one bounded step.

  Returns `{:ok, :complete}` when no unprocessed evidence remains, or
  `{:ok, %{processed: n, cursor: us}}` when more work is pending.
  """
  def step(opts \\ []) do
    batch = bounded_batch(Keyword.get(opts, :batch_size))
    cursor = SyncCursor.get(@connector, connection_id(), resource_cursor_kind()) || 0

    result =
      case pending(cursor, batch) do
        [] ->
          mark_complete!()
          {:ok, :complete}

        rows ->
          run_step(rows, batch)
      end

    # A rolled-back transaction returns a code without raising, so the status
    # surface has to be updated here too, not only in the rescue below.
    with {:error, code} <- result, do: record_failure(code)

    result
  rescue
    error ->
      code = failure_code(error)
      log_failure(error, __STACKTRACE__)
      record_failure(code)
      {:error, code}
  end

  defp run_step(rows, batch) do
    objects = Enum.map(rows, &%{"resource_kind" => @resource_kind, "id" => &1["id"]})
    next_cursor = rows |> Enum.map(& &1["started_epoch_us"]) |> Enum.max()

    Repo.transaction(
      fn ->
        SleepProjector.rebuild_for_objects!(objects)
        SyncCursor.advance(@connector, connection_id(), resource_cursor_kind(), next_cursor)
        record_progress!(length(rows), length(rows) == batch)
        %{processed: length(rows), cursor: next_cursor}
      end,
      mode: :immediate
    )
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, reason} when is_atom(reason) -> {:error, Atom.to_string(reason)}
      {:error, _reason} -> {:error, "sleep_backfill_failed"}
    end
  end

  # Ordered by start instant so the cursor is monotonic. A sample without a
  # parseable interval cannot be composed, but it still advances the cursor -
  # otherwise one unusable row would stall the backfill forever.
  defp pending(cursor, batch) do
    ReadFilters.query_maps(
      """
      SELECT so.id,
             CAST(unixepoch(so.started_at, 'subsec') * 1000000 AS INTEGER) AS started_epoch_us
      FROM health_source_objects so
      WHERE so.resource_kind = ?
        AND so.is_current = 1 AND so.projection_state = 'projected'
        AND unixepoch(so.started_at, 'subsec') IS NOT NULL
        AND CAST(unixepoch(so.started_at, 'subsec') * 1000000 AS INTEGER) > ?
      ORDER BY started_epoch_us, so.id
      LIMIT ?
      """,
      [@resource_kind, cursor, batch]
    )
  end

  @doc "Bounded progress for the status surface."
  def progress do
    case ReadFilters.query_maps(
           """
           SELECT status, processed_count, error_count, last_error_code, completed_at
           FROM health_provider_backfills
           WHERE provider = ? AND version = ?
           """,
           [@provider, SleepProjector.projector_version()]
         ) do
      [row] ->
        %{
          "state" => row["status"],
          "processed_samples" => row["processed_count"],
          "error_count" => row["error_count"],
          "last_error_code" => row["last_error_code"],
          "completed_at" => row["completed_at"],
          "cursor_kind" => resource_cursor_kind()
        }

      _ ->
        %{"state" => "not_started", "cursor_kind" => resource_cursor_kind()}
    end
  end

  @doc "True when raw sleep evidence exists that no derived session covers yet."
  def pending?,
    do: pending(SyncCursor.get(@connector, connection_id(), resource_cursor_kind()) || 0, 1) != []

  defp record_progress!(processed, more_pending?) do
    now = System.system_time(:millisecond)
    status = if more_pending?, do: "running", else: "complete"
    completed_at = if more_pending?, do: nil, else: now

    Repo.query!(
      """
      INSERT INTO health_provider_backfills (
        provider, version, connection_id, status, processed_count, error_count,
        completed_at, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?)
      ON CONFLICT(provider, version) DO UPDATE SET
        status = excluded.status,
        processed_count = health_provider_backfills.processed_count + excluded.processed_count,
        completed_at = excluded.completed_at,
        updated_at = excluded.updated_at
      """,
      [
        @provider,
        SleepProjector.projector_version(),
        connection_id(),
        status,
        processed,
        completed_at,
        now,
        now
      ]
    )
  end

  defp mark_complete! do
    now = System.system_time(:millisecond)

    Repo.query!(
      """
      INSERT INTO health_provider_backfills (
        provider, version, connection_id, status, processed_count, error_count,
        completed_at, created_at, updated_at
      ) VALUES (?, ?, ?, 'complete', 0, 0, ?, ?, ?)
      ON CONFLICT(provider, version) DO UPDATE SET
        status = 'complete',
        completed_at = excluded.completed_at,
        updated_at = excluded.updated_at
      """,
      [@provider, SleepProjector.projector_version(), connection_id(), now, now, now]
    )
  end

  # Records that a step failed, so `progress/0` — and through it
  # `health.get_intake_status` — stops reporting a stalled backfill as a healthy
  # `running` one. Runs outside the failed transaction, which has already rolled
  # back. Never raises: a bookkeeping failure must not replace the real code with
  # a misleading one, so it is logged and the original result stands.
  @doc false
  # Public only so the status contract can be asserted directly; the failure
  # paths that reach it are hard to induce without corrupting a real store.
  def record_failure(code) do
    now = System.system_time(:millisecond)

    Repo.query!(
      """
      INSERT INTO health_provider_backfills (
        provider, version, connection_id, status, processed_count, error_count,
        last_error_code, completed_at, created_at, updated_at
      ) VALUES (?, ?, ?, 'running', 0, 1, ?, NULL, ?, ?)
      ON CONFLICT(provider, version) DO UPDATE SET
        -- A row that already drained is `complete`. If later evidence arrives
        -- and its run fails, leaving that status would report a healthy,
        -- finished backfill for a cursor that did not advance -- the exact
        -- false-health condition this write exists to remove. Completion is
        -- therefore withdrawn, not merely annotated.
        status = 'running',
        completed_at = NULL,
        error_count = health_provider_backfills.error_count + 1,
        last_error_code = excluded.last_error_code,
        updated_at = excluded.updated_at
      """,
      [@provider, SleepProjector.projector_version(), connection_id(), code, now, now]
    )

    :ok
  rescue
    bookkeeping ->
      Logger.error(
        "Apple sleep backfill could not record failure #{inspect(code)}: " <>
          inspect(bookkeeping.__struct__)
      )

      :ok
  end

  # The exception class, where it was raised, and — for a narrow allowlist of
  # classes — the message.
  #
  # A message is withheld by default because it quotes values: a MatchError
  # carries the term that failed to match, which for this projector is health
  # evidence. `Exqlite.Error` is different in kind. Its message is the SQLite
  # error string — "UNIQUE constraint failed: table.column", "database is
  # locked", "too many SQL variables" — which names schema objects and engine
  # conditions, never row values. Withholding it cost a full diagnosis cycle on
  # a stalled backfill whose only remaining symptom was `exqlite_error`, so the
  # rule that made sense for MatchError was actively harmful here.
  #
  # The stacktrace is not payload-safe either, which is easy to miss. A frame
  # may carry the actual argument list rather than an arity -- Erlang keeps it
  # for the top frame of a function_clause or a BIF badarg -- and
  # `Exception.format_stacktrace/1` renders those values. Projector frames
  # receive stored evidence, so an unsanitized trace can quote timestamps,
  # labels, and envelope content. Every frame is therefore reduced to
  # module/function/arity plus file and line before it is formatted.
  defp log_failure(error, stacktrace) do
    Logger.error(
      "Apple sleep backfill step raised #{inspect(error.__struct__)}" <>
        safe_message(error) <>
        "\n" <> Exception.format_stacktrace(sanitize_stacktrace(stacktrace))
    )
  end

  @doc false
  # Adding a class here is a deliberate act, not a convenience: its message must
  # describe the engine rather than the data. A test pins the list by name so a
  # new entry cannot arrive unreviewed. The byte bound is belt-and-braces — an
  # unexpectedly chatty message still cannot dump much.
  def safe_message(%{__struct__: struct} = error) when struct in @message_safe_exceptions do
    ": " <> (error |> Exception.message() |> String.slice(0, @max_message_bytes))
  end

  def safe_message(_error), do: ""

  @doc false
  def sanitize_stacktrace(stacktrace) do
    Enum.map(stacktrace, fn
      {mod, fun, args, location} when is_list(args) ->
        {mod, fun, length(args), safe_location(location)}

      {mod, fun, arity, location} ->
        {mod, fun, arity, safe_location(location)}

      entry ->
        entry
    end)
  end

  # Only source position survives. `location` may also carry `:error_info`,
  # whose formatter can reach back into the offending arguments.
  defp safe_location(location) when is_list(location),
    do: Keyword.take(location, [:file, :line])

  defp safe_location(_location), do: []

  defp connection_id, do: SourceIdentity.connection_id()

  defp bounded_batch(value) when is_integer(value) and value > 0 and value <= @max_batch,
    do: value

  defp bounded_batch(_value), do: @default_batch

  # Failure codes stay bounded and privacy-safe so the status surface can report
  # them without leaking payload content.
  #
  # The whole module name, not just its last segment. `List.last/1` collapsed
  # every exception whose module ends in `Error` — the common Elixir convention,
  # including `Exqlite.Error` — to the single useless code `error`, which is
  # exactly what a stalled backfill reported in production while its real cause
  # stayed unknown. A module name is a code identifier, not payload, so keeping
  # all of it costs no privacy.
  #
  # `rescue` always binds a normalized exception struct, so there is no
  # non-struct case to fall back to.
  @doc false
  def failure_code(%{__struct__: struct}),
    do: struct |> Module.split() |> Enum.join("_") |> slug()

  defp slug(name) do
    name
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.downcase()
    |> String.slice(0, 80)
  end
end
