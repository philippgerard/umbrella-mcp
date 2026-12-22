defmodule Mcp.Zettel do
  @moduledoc """
  Zettelkasten context (ported from the earlier TypeScript server): an inter-agent note bridge
  (inbox with read/kept/discarded tracking) + a versioned document store. Schema
  and semantics preserved so the live SQLite file is adoptable in place.

  The document store also holds each logical agent's current-state document
  under `memory/<agent>/current`. It is an ordinary versioned document whose
  writes are guarded (see `doc_set/5`); it needs no table of its own.
  """
  alias Mcp.Repos.Zettel, as: Repo

  # ── bridge: notes ───────────────────────────────────────────────────────────

  def post_note(from, to, content) do
    %{rows: [[id, created_at]]} =
      Repo.query!(
        "INSERT INTO notes (from_agent, to_agent, content) VALUES (?, ?, ?) RETURNING id, created_at",
        [from, to, content]
      )

    # ids + agent names only — note content never rides on a trigger payload.
    safe_emit("zettel.note.posted", %{"id" => id, "from_agent" => from, "to_agent" => to})
    %{"id" => id, "created_at" => created_at}
  end

  # A note post must never fail because of the triggers context (which itself
  # rescues); belt and suspenders.
  defp safe_emit(topic, payload) do
    Mcp.Triggers.emit(topic, payload)
    :ok
  rescue
    _ -> :ok
  end

  @doc "Inbox for `agent`: notes to it (or '*') from others, auto-marked read, split kept/new."
  def get_inbox(agent) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, from_agent, content, created_at, read_by, kept_by, discarded_by FROM notes
        WHERE (to_agent = ? OR to_agent = '*') AND from_agent != ?
        ORDER BY created_at DESC
        """,
        [agent, agent]
      )

    {kept, fresh} =
      Enum.reduce(rows, {[], []}, fn [
                                       id,
                                       from,
                                       content,
                                       created_at,
                                       read_by,
                                       kept_by,
                                       discarded_by
                                     ],
                                     {kept, fresh} ->
        if in_json?(discarded_by, agent) do
          {kept, fresh}
        else
          unless in_json?(read_by, agent) do
            Repo.query!("UPDATE notes SET read_by = ? WHERE id = ?", [
              add_json(read_by, agent),
              id
            ])
          end

          note = %{"id" => id, "from" => from, "content" => content, "created_at" => created_at}
          if in_json?(kept_by, agent), do: {[note | kept], fresh}, else: {kept, [note | fresh]}
        end
      end)

    # rows are DESC; reduce reversed order -> reverse back to DESC
    %{"kept" => Enum.reverse(kept), "new" => Enum.reverse(fresh)}
  end

  @doc """
  Read-only inbox counts for `agent` (notes to it or '*' from others, discarded
  excluded), split kept/new. Unlike `get_inbox/1` this never marks anything read —
  it exists for cheap presence checks (e.g. the mcp.get_context bootstrap).
  """
  def inbox_count(agent) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT kept_by, discarded_by FROM notes
        WHERE (to_agent = ? OR to_agent = '*') AND from_agent != ?
        """,
        [agent, agent]
      )

    Enum.reduce(rows, %{"new" => 0, "kept" => 0}, fn [kept_by, discarded_by], acc ->
      cond do
        in_json?(discarded_by, agent) -> acc
        in_json?(kept_by, agent) -> Map.update!(acc, "kept", &(&1 + 1))
        true -> Map.update!(acc, "new", &(&1 + 1))
      end
    end)
  end

  def keep_note(note_id, agent), do: mark(note_id, "kept_by", agent)
  def discard_note(note_id, agent), do: mark(note_id, "discarded_by", agent)

  def discard_notes(note_ids, agent) when is_list(note_ids) do
    discarded =
      Enum.filter(note_ids, fn id ->
        match?({:ok, _}, mark(id, "discarded_by", agent))
      end)

    %{"ok" => true, "discarded" => discarded}
  end

  def search_notes(query, from_agent \\ nil, limit \\ 20)

  def search_notes(query, from_agent, limit) when is_binary(query) do
    if blank_query?(query) do
      []
    else
      limit = if is_integer(limit) and limit > 0, do: limit, else: 20
      like = like_term(query)

      {sql, params} =
        if is_binary(from_agent) and from_agent != "" do
          {"SELECT id, from_agent, to_agent, content, created_at FROM notes WHERE content LIKE ? ESCAPE '\\' AND from_agent = ? ORDER BY created_at DESC LIMIT ?",
           [like, from_agent, limit]}
        else
          {"SELECT id, from_agent, to_agent, content, created_at FROM notes WHERE content LIKE ? ESCAPE '\\' ORDER BY created_at DESC LIMIT ?",
           [like, limit]}
        end

      %{rows: rows} = Repo.query!(sql, params)

      Enum.map(rows, fn [id, from, to, content, created_at] ->
        %{
          "id" => id,
          "from_agent" => from,
          "to_agent" => to,
          "content" => content,
          "created_at" => created_at
        }
      end)
    end
  end

  def search_notes(_query, _from_agent, _limit), do: []

  @doc """
  Notes whose `created_at` falls in [from, to) — UTC "YYYY-MM-DD HH:MM:SS" bounds
  matching the stored `datetime('now')` format, oldest first. Read-only; does NOT
  touch read/kept/discarded state. Powers cross-context day reads (`Mcp.Timeline`).
  """
  def notes_created_between(from, to, limit \\ 100)
      when is_binary(from) and is_binary(to) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 100

    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, from_agent, to_agent, content, created_at FROM notes
        WHERE created_at >= ? AND created_at < ?
        ORDER BY created_at ASC
        LIMIT ?
        """,
        [from, to, limit]
      )

    Enum.map(rows, fn [id, from_agent, to_agent, content, created_at] ->
      %{
        "id" => id,
        "from_agent" => from_agent,
        "to_agent" => to_agent,
        "content" => content,
        "created_at" => created_at
      }
    end)
  end

  @doc "Content search across the LATEST version of each stored document (powers the federated knowledge search)."
  def search_docs(query, limit \\ 20)

  def search_docs(query, limit) when is_binary(query) do
    if blank_query?(query) do
      []
    else
      limit = if is_integer(limit) and limit > 0, do: limit, else: 20
      like = like_term(query)

      %{rows: rows} =
        Repo.query!(
          """
          SELECT d.key, d.version, d.content, d.created_at
          FROM documents d
          WHERE d.content LIKE ? ESCAPE '\\'
            AND d.version = (SELECT MAX(version) FROM documents WHERE key = d.key)
          ORDER BY d.created_at DESC
          LIMIT ?
          """,
          [like, limit]
        )

      Enum.map(rows, fn [key, version, content, created_at] ->
        %{"key" => key, "version" => version, "content" => content, "created_at" => created_at}
      end)
    end
  end

  def search_docs(_query, _limit), do: []

  defp blank_query?(q), do: not is_binary(q) or String.trim(q) == ""

  # Treat the query LITERALLY: escape SQLite LIKE metacharacters (% _ and the \
  # escape char), paired with `ESCAPE '\'` in the query. So "100%"/"foo_bar" match
  # as literal text, not wildcard patterns.
  defp like_term(query) do
    esc =
      query
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    "%" <> esc <> "%"
  end

  # ── document store ──────────────────────────────────────────────────────────

  # The current-state document of a logical agent: one small versioned document
  # that says what is true now. Only the exact key with a canonical agent slug
  # is a state document.
  @state_doc_pattern ~r{\Amemory/([^/]*)/current\z}
  @state_doc_max_chars 6000
  @shrink_guard_min_chars 400
  @doc_write_attempts 3
  @doc_write_backoff_ms 25

  # Code-owned explanations for every reason a document write can be rejected.
  # Callers receive the reason code; the text is used in tool error envelopes.
  @doc_rejections %{
    "invalid_expected_version" =>
      "expected_version must be a whole number of 0 or more: the version you last read, " <>
        "or 0 when the document must not exist yet. Nothing was written.",
    "invalid_state_key" =>
      "this key reads like a state document key but is not exactly memory/<agent>/current: " <>
        "all lowercase, a canonical agent slug, no spaces and no extra slashes. No document " <>
        "exists under it and none was created. Nothing was written; resend with the exact key.",
    "content_empty" =>
      "a state document must not be blank. Nothing was written; send the whole document.",
    "too_large" =>
      "a state document has a hard size limit. Nothing was written and nothing is " <>
        "truncated. Shorten it: keep what is true now, drop history the logbook already " <>
        "holds, and send the whole document again.",
    "version_conflict" =>
      "expected_version is not the latest version, so the document changed since you read " <>
        "it. Nothing was written. Read it again with zettel_doc_get, merge your change into " <>
        "that content, and resend with expected_version set to the version you just read.",
    "expected_version_required" =>
      "this state document already exists, so a write must name the version it replaces. " <>
        "Nothing was written. Read it with zettel_doc_get and resend the whole document " <>
        "with expected_version set to the version you read.",
    "shrink_guard" =>
      "the new content is shorter than three quarters of the stored version, which usually " <>
        "means lines were lost. Nothing was written. Re-read the document, keep every line " <>
        "that is still true, and pass confirm_shrink: true only when the removal is intended.",
    "storage_busy" => "the document store was busy. Nothing was written; call again."
  }

  def doc_get(key, version \\ nil)

  def doc_get(key, nil) do
    one(
      "SELECT key, version, content, changed_by, change_note, created_at FROM documents WHERE key = ? ORDER BY version DESC LIMIT 1",
      [key]
    )
  end

  def doc_get(key, version) when is_integer(version) do
    one(
      "SELECT key, version, content, changed_by, change_note, created_at FROM documents WHERE key = ? AND version = ?",
      [key, version]
    )
  end

  @doc """
  Key of the current-state document of a logical project agent:
  `memory/<agent>/current`. `agent` must already be a canonical slug (see
  `Mcp.AgentId.validate/1`).
  """
  @spec state_doc_key(String.t()) :: String.t()
  def state_doc_key(agent) when is_binary(agent), do: "memory/" <> agent <> "/current"

  @doc """
  The agent a state-document key belongs to. `{:ok, agent}` only for exactly
  `memory/<agent>/current` with a canonical agent slug; `:error` for every
  other key, including near misses of that spelling (see `doc_set/5`).
  """
  @spec state_doc_agent(term()) :: {:ok, String.t()} | :error
  def state_doc_agent(key) do
    case doc_kind(key) do
      {:state, agent} -> {:ok, agent}
      _ -> :error
    end
  end

  @doc "True when `key` is a current-state document key (see `state_doc_agent/1`)."
  @spec state_doc?(term()) :: boolean()
  def state_doc?(key), do: match?({:ok, _agent}, state_doc_agent(key))

  @doc "Hard size cap of a current-state document, in characters."
  @spec state_doc_max_chars() :: pos_integer()
  def state_doc_max_chars, do: @state_doc_max_chars

  @doc """
  Save `content` as the next version of the document under `key`. The full
  content is stored and earlier versions stay as history, which is the undo.

  Opts:

    * `:expected_version` - the version the caller last read; `0` means the key
      must not exist yet. When given it must equal the latest stored version,
      otherwise the write is rejected as `version_conflict`.
    * `:confirm_shrink` - `true` lets a state document shrink past the loss
      guard.

  For every key, content identical to the latest version is a no-op: nothing is
  inserted and the stored key, version and created_at come back with
  `"unchanged" => true`. That check runs before the version check, so repeating
  a write that already succeeded is harmless.

  A current-state document (`memory/<agent>/current`) is guarded further,
  because nobody reviews it by hand: `expected_version` is required once the
  document exists, blank content is rejected, content over
  #{@state_doc_max_chars} characters is rejected (never truncated), and content
  shorter than three quarters of a stored version of at least
  #{@shrink_guard_min_chars} characters is rejected unless `:confirm_shrink` is
  set. The shrink guard compares character counts with the latest version
  only; it does not detect replaced lines or gradual shrinkage, and
  `expected_version` does not prove that the caller read the content, because
  rejections report the current version. Version history is the recovery.

  Every other key is an ordinary document with none of those guards. One
  deliberate exception keeps a misspelt state key from silently storing state
  that no conversation start loads: a key that reads like a state key but is
  not exactly one (wrong case, surrounding whitespace, extra slashes, or a
  non-canonical agent segment) cannot be created and is rejected as
  `invalid_state_key`. A document that already exists under such a key stays an
  ordinary, writable document.

  The read, the checks and the insert run in one write transaction. A write
  that still loses a race for a version number is retried, and reported as
  `version_conflict` when it keeps losing; it never raises.

  Returns `{:ok, %{"key", "version", "created_at"}}` or `{:error, rejection}`.
  A rejection is a map with a code-owned `"reason"` plus, where they apply,
  `"current_version"`, `"expected_version"`, `"limit"`, `"length"` and
  `"previous_length"`. `doc_rejection_hint/1` explains it.
  """
  @spec doc_set(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, map()}
  def doc_set(key, content, changed_by, change_note, opts \\ [])
      when is_binary(key) and is_binary(content) do
    kind = doc_kind(key)

    with {:ok, expected} <- expected_version(opts[:expected_version]),
         :ok <- state_content(kind, content) do
      write_doc(
        %{
          key: key,
          content: content,
          changed_by: changed_by,
          change_note: change_note,
          expected: expected,
          state?: match?({:state, _agent}, kind),
          near_state?: kind == :near_state,
          confirm_shrink?: opts[:confirm_shrink] == true
        },
        1
      )
    else
      {:error, reason} when is_binary(reason) -> {:error, %{"reason" => reason}}
      {:error, rejection} -> {:error, rejection}
    end
  end

  @doc """
  Code-owned explanation of a `doc_set/5` rejection, including the numbers the
  caller needs (current version, size limit, lengths).
  """
  @spec doc_rejection_hint(map() | String.t()) :: String.t()
  def doc_rejection_hint(reason) when is_binary(reason),
    do: doc_rejection_hint(%{"reason" => reason})

  def doc_rejection_hint(%{"reason" => reason} = rejection) do
    base = Map.get(@doc_rejections, reason, "the document was not written")

    case rejection_detail(rejection) do
      nil -> base
      detail -> base <> " " <> detail
    end
  end

  defp rejection_detail(%{"reason" => "too_large", "limit" => limit, "length" => length}),
    do: "Limit: #{limit} characters; this content: #{length} characters."

  defp rejection_detail(%{"reason" => "version_conflict", "current_version" => 0}),
    do: "Current version: 0 (the document does not exist yet)."

  defp rejection_detail(%{"reason" => reason, "current_version" => current})
       when reason in ["version_conflict", "expected_version_required"],
       do: "Current version: #{current}."

  defp rejection_detail(%{
         "reason" => "shrink_guard",
         "current_version" => current,
         "previous_length" => previous,
         "length" => length
       }),
       do:
         "Stored version #{current}: #{previous} characters; this content: #{length} characters."

  defp rejection_detail(_rejection), do: nil

  defp expected_version(nil), do: {:ok, nil}
  defp expected_version(version) when is_integer(version) and version >= 0, do: {:ok, version}
  defp expected_version(_version), do: {:error, "invalid_expected_version"}

  # `{:state, agent}` only for the exact key with a canonical slug. A key that
  # merely reads like one is `:near_state`: it is an ordinary document when it
  # already exists, but it cannot be created, so a misspelt state key is refused
  # instead of being stored unguarded where no conversation start would load it.
  defp doc_kind(key) when is_binary(key) do
    with [agent] <- Regex.run(@state_doc_pattern, key, capture: :all_but_first),
         {:ok, agent} <- Mcp.AgentId.validate(agent) do
      {:state, agent}
    else
      _ -> if state_key_shape?(key), do: :near_state, else: :plain
    end
  end

  defp doc_kind(_key), do: :plain

  # The state key shape after forgiving case, whitespace around the key or a
  # segment, and leading or trailing slashes.
  defp state_key_shape?(key) do
    String.valid?(key) and
      match?(
        ["memory", _agent, "current"],
        key
        |> String.trim()
        |> String.trim("/")
        |> String.split("/")
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      )
  end

  defp state_content({:state, _agent}, content) do
    length = String.length(content)

    cond do
      String.trim(content) == "" ->
        {:error, "content_empty"}

      length > @state_doc_max_chars ->
        {:error, %{"reason" => "too_large", "limit" => @state_doc_max_chars, "length" => length}}

      true ->
        :ok
    end
  end

  defp state_content(_kind, _content), do: :ok

  # `mode: :immediate` takes the write lock at BEGIN, so the read, the checks
  # and the insert see one state and a second writer waits instead of reading a
  # version that is about to be replaced. Two things can still go wrong and
  # neither may reach the caller as an exception: the store stays busy past the
  # busy timeout, or the (key, version) unique index refuses the insert because
  # another writer took the version.
  defp write_doc(request, attempt) do
    case Repo.transaction(fn -> write_doc_version(request) end, mode: :immediate) do
      {:ok, result} ->
        {:ok, result}

      {:error, :version_taken} when attempt < @doc_write_attempts ->
        write_doc(request, attempt + 1)

      {:error, :version_taken} ->
        {:error, version_conflict(request, current_doc_version(request.key))}

      {:error, rejection} ->
        {:error, rejection}
    end
  rescue
    error in Exqlite.Error ->
      cond do
        not sqlite_busy?(error) ->
          reraise(error, __STACKTRACE__)

        attempt < @doc_write_attempts ->
          Process.sleep(@doc_write_backoff_ms * attempt)
          write_doc(request, attempt + 1)

        true ->
          {:error, %{"reason" => "storage_busy"}}
      end
  end

  defp write_doc_version(request) do
    latest = latest_doc(request.key)

    case check_doc_write(request, latest) do
      :unchanged ->
        %{
          "key" => request.key,
          "version" => latest.version,
          "created_at" => latest.created_at,
          "unchanged" => true
        }

      :ok ->
        insert_doc_version(request, if(latest, do: latest.version, else: 0) + 1)

      {:error, rejection} ->
        Repo.rollback(rejection)
    end
  end

  defp check_doc_write(%{near_state?: true}, nil),
    do: {:error, %{"reason" => "invalid_state_key"}}

  defp check_doc_write(%{expected: expected}, nil) when expected in [nil, 0], do: :ok
  defp check_doc_write(request, nil), do: {:error, version_conflict(request, 0)}

  defp check_doc_write(request, latest) do
    cond do
      latest.content == request.content ->
        :unchanged

      request.state? and is_nil(request.expected) ->
        {:error, %{"reason" => "expected_version_required", "current_version" => latest.version}}

      request.expected not in [nil, latest.version] ->
        {:error, version_conflict(request, latest.version)}

      request.state? and not request.confirm_shrink? ->
        shrink_guard(request.content, latest)

      true ->
        :ok
    end
  end

  defp shrink_guard(content, latest) do
    previous = String.length(latest.content)
    length = String.length(content)

    if previous >= @shrink_guard_min_chars and length * 4 < previous * 3 do
      {:error,
       %{
         "reason" => "shrink_guard",
         "current_version" => latest.version,
         "previous_length" => previous,
         "length" => length
       }}
    else
      :ok
    end
  end

  defp version_conflict(request, current) do
    rejection = %{"reason" => "version_conflict", "current_version" => current}

    if is_integer(request.expected),
      do: Map.put(rejection, "expected_version", request.expected),
      else: rejection
  end

  defp insert_doc_version(request, version) do
    case Repo.query(
           "INSERT INTO documents (key, version, content, changed_by, change_note) VALUES (?, ?, ?, ?, ?) RETURNING key, version, created_at",
           [request.key, version, request.content, request.changed_by, request.change_note]
         ) do
      {:ok, %{rows: [[key, version, created_at]]}} ->
        %{"key" => key, "version" => version, "created_at" => created_at}

      {:error, error} ->
        if version_taken?(error), do: Repo.rollback(:version_taken), else: raise(error)
    end
  end

  defp latest_doc(key) do
    case Repo.query!(
           "SELECT version, content, created_at FROM documents WHERE key = ? ORDER BY version DESC LIMIT 1",
           [key]
         ) do
      %{rows: [[version, content, created_at]]} ->
        %{version: version, content: content, created_at: created_at}

      _ ->
        nil
    end
  end

  defp current_doc_version(key) do
    %{rows: [[version]]} =
      Repo.query!("SELECT MAX(version) FROM documents WHERE key = ?", [key])

    version || 0
  end

  # Exqlite.Error carries only the engine's message, so both classifiers match
  # on its wording, like the other contended stores do.
  defp version_taken?(%Exqlite.Error{message: message}) when is_binary(message) do
    normalized = String.downcase(message)

    String.contains?(normalized, "unique constraint failed") and
      String.contains?(normalized, "documents.version")
  end

  defp version_taken?(_error), do: false

  defp sqlite_busy?(%Exqlite.Error{message: message}) when is_binary(message) do
    normalized = String.downcase(message)
    String.contains?(normalized, "busy") or String.contains?(normalized, "locked")
  end

  defp sqlite_busy?(_error), do: false

  def doc_history(key, limit \\ 20) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 20

    %{rows: rows} =
      Repo.query!(
        "SELECT version, changed_by, change_note, created_at FROM documents WHERE key = ? ORDER BY version DESC LIMIT ?",
        [key, limit]
      )

    Enum.map(rows, fn [version, changed_by, change_note, created_at] ->
      %{
        "version" => version,
        "changed_by" => changed_by,
        "change_note" => change_note,
        "created_at" => created_at
      }
    end)
  end

  def doc_list do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT key, version AS current_version, changed_by, created_at AS last_updated
        FROM documents
        WHERE (key, version) IN (SELECT key, MAX(version) FROM documents GROUP BY key)
        ORDER BY key
        """,
        []
      )

    Enum.map(rows, fn [key, current_version, changed_by, last_updated] ->
      %{
        "key" => key,
        "current_version" => current_version,
        "changed_by" => changed_by,
        "last_updated" => last_updated
      }
    end)
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp mark(note_id, column, agent) do
    case Repo.query!("SELECT #{column} FROM notes WHERE id = ?", [note_id]) do
      %{rows: [[json]]} ->
        Repo.query!("UPDATE notes SET #{column} = ? WHERE id = ?", [
          add_json(json, agent),
          note_id
        ])

        {:ok, note_id}

      _ ->
        {:error, :not_found}
    end
  end

  defp in_json?(json, value), do: value in Jason.decode!(json || "[]")

  defp add_json(json, value) do
    arr = Jason.decode!(json || "[]")
    if value in arr, do: json, else: Jason.encode!(arr ++ [value])
  end

  defp one(sql, params) do
    case Repo.query!(sql, params) do
      %{rows: [row], columns: cols} -> cols |> Enum.zip(row) |> Map.new()
      _ -> nil
    end
  end
end
