defmodule Mcp.Logbook.Upkeep do
  # Limits first, so the documentation below states the values the code uses.
  @kinds ~w(correction open_question)

  # The lexicon scan window, in entries per agent (newest first).
  @scan_entries 2000
  @overview_agents 50

  @correction_batch 15
  @open_question_batch 10
  @state_batch 40

  # Size bounds, in characters. A pending correction or open question longer
  # than @excerpt_chars is handed out as an excerpt of that length, which
  # starts @excerpt_lead characters before the wording that listed it
  # (`Mcp.Logbook.excerpt/2`, shared with the bounded search). Each budget caps
  # the entry text of one kind in one worklist.
  @excerpt_chars Mcp.Logbook.excerpt_chars()
  @excerpt_lead Mcp.Logbook.excerpt_lead()
  @correction_content_budget 8_000
  @open_question_content_budget 4_000
  @state_content_budget 14_000
  # Every limit also allows at most this many bytes per character.
  @bytes_per_char Mcp.Logbook.bytes_per_char()

  @open_question_min_age_days 7
  @first_run_window_days 30

  @max_reviewed 50
  @max_note 300

  @moduledoc """
  Bookkeeping for memory upkeep: a connected session periodically records
  missing correction links, settles old open questions and brings an agent's
  current-state document up to date. This module does none of that work. It
  computes a bounded, deterministic worklist with SQL and string matching,
  hands out the code-owned procedure text, and records what was reviewed and
  that a run happened. Links and document writes go through the existing
  guarded paths (`Mcp.Logbook.link/5`, `Mcp.Zettel.doc_set/5`).

  Three kinds of work are listed per agent:

    * pending corrections - entries that match the correction lexicon of
      `Mcp.Logbook`, have no outgoing `corrects` link and no `correction`
      review. Newest first.
    * pending open questions - entries that match the open-question lexicon
      below, are at least #{@open_question_min_age_days} days old, have no
      incoming `resolves` link and no `open_question` review. Oldest first.
    * state entries - entries past the state cursor, which is the highest
      `covered_through_entry_id` of the agent's recorded runs. Without a
      cursor the window is the entries of the last #{@first_run_window_days}
      days. Oldest first.

  Bounds. The lexicon scan reads only the agent's newest #{@scan_entries}
  entries, so its cost does not grow with the journal; an older entry is never
  listed as a pending correction or open question. State entries are counted
  and paged in SQL without reading text beyond the batch. The overview covers
  at most #{@overview_agents} agents.

  Size. Entries have no length cap, and the session doing the upkeep runs
  unattended, so the entry text of a worklist is bounded per kind. A batch
  holds the leading pending entries, up to #{@correction_batch} corrections,
  #{@open_question_batch} open questions and #{@state_batch} state entries, while the
  running sum of the handed-out text stays within #{@correction_content_budget},
  #{@open_question_content_budget} and #{@state_content_budget} characters. The first
  pending entry of a kind is always handed out, so every call makes progress.

    * A correction or open question of at most #{@excerpt_chars} characters is
      handed out whole. A longer one is handed out as an excerpt of exactly
      #{@excerpt_chars} characters that starts #{@excerpt_lead} characters before
      the first match of the lexicon that listed it, moved so that it lies
      inside the content. It carries `content_truncated: true`,
      `content_chars` (the full length) and `content_from_char` (the 0-based
      offset of the excerpt). Nothing is inserted into `content`.
    * State entries are handed out whole. The one exception is a first state
      entry that alone is longer than #{@state_content_budget} characters: it is
      the whole batch, `content` holds its first #{@state_content_budget}
      characters, and it carries `content_truncated: true`, `content_chars`
      and `next_from_char`. `Mcp.Logbook.get_entries/3` returns the rest.

  Characters are `String.length/1` units wherever text is cut. Such a
  character is a grapheme cluster and can hold any number of bytes, so every
  limit above is also a limit of #{@bytes_per_char} bytes per character, and
  an entry counts with its length in characters or a quarter of its byte
  length, whichever is more (`Mcp.Logbook.text_size/1`). Text of ordinary
  characters never reaches the byte limit. Where it is reached:

    * An excerpt or the cut state entry ends at the last character that still
      fits and holds fewer characters than stated above. `next_from_char` is
      the number of characters handed out.
    * An excerpt whose bytes run out before the wording that listed the entry
      starts at that wording instead.
    * A correction or open question whose few characters hold too many bytes
      is handed out as an excerpt as well.
    * A single character over the byte limit cannot be split by a character
      offset. At the start of the cut state entry its leading code points are
      handed out and `omitted_bytes` states what was left out of it.

  The state batch is chosen in SQL by SQLite `length(content)`, which counts
  code points, or by the byte length for an entry that holds a NUL character.
  Neither is smaller than the `String.length/1` count, and a code point has at
  most #{@bytes_per_char} bytes, so a batch chosen that way fits both limits.
  The same holds for the state document: one that is over its size limit in
  characters or in bytes is not inlined.

  The state cursor is the one value here that cannot be taken back, so a
  report advances it by at most one batch: `covered_through_entry_id` may not
  exceed the last id of the state batch a worklist hands out. One function
  chooses that batch for the worklist and for the report check.

  Detection is lexical. An unlabelled correction or question is not found, and
  a match is not a finding: the session decides. A review row means "examined,
  needs nothing further" and only removes the entry from future worklists.
  Nothing here hides, edits or deletes a logbook entry or a document.

  Every query is scoped to one agent. No function returns another agent's
  entry text, and an entry id of another agent is reported like an id that
  does not exist. The overview lists only agents whose stored value is a
  canonical slug (`Mcp.AgentId`), so no other stored text is replayed as a
  name.
  """
  alias Mcp.Logbook
  alias Mcp.Repos.Logbook, as: Repo

  # Open-question lexicon: labelled open questions and to-clarify markers, in
  # English and German, with ASCII spellings of umlauts. Deliberately narrow:
  # a missed question costs nothing, a noisy worklist costs every run.
  #
  #   * A marker right after a negation or completion word ("no open
  #     questions", "keine offenen Fragen", "alle offenen Punkte erledigt")
  #     states that nothing is open. Each lookbehind has a fixed length, so it
  #     reads exactly one whitespace character.
  #   * A bare "to clarify" or "zu klären" is usually a purpose clause ("called
  #     to clarify the dose"), so those need a label colon or a marker word.
  #   * No two whitespace quantifiers are adjacent. Entries have no length cap,
  #     and adjacent quantifiers backtrack quadratically on a whitespace run.
  @open_question_lexicon ~r/
    \b(?:
      (?<!\bno\s)(?<!\bno\smore\s)(?<!\bwithout\s)(?<!\ball\s)
        (?:open|unresolved|unanswered)\s+questions? |
      to\s+clarify(?=\s*:) | (?:still|yet|left|needs?)\s+to\s+clarify |
      needs?\s+clarification |
      (?:unclear|undecided|not\s+yet\s+clear)\s+(?:whether|if) |
      still\s+(?:unclear|undecided) |
      to\s+be\s+(?:clarified|decided|determined|confirmed) | tbd |
      (?<!\bkeine\s)(?<!\bkeinen\s)(?<!\bohne\s)(?<!\balle\s)(?<!\ballen\s)
        offene[nrs]?\s+(?:fragen?|punkte?) |
      ungekl(?:ä|ae)rt\w* | noch\s+zu\s+kl(?:ä|ae)ren |
      zu\s+kl(?:ä|ae)ren(?=\s*:|\s+(?:ist|sind|bleibt|bleiben)\b) |
      (?<!\bkein\s)(?<!\bkeinen\s)kl(?:ä|ae)rungsbedarf |
      (?:unklar|ungewiss|offen)(?:\s*,)?\s+ob | noch\s+unklar |
      noch\s+zu\s+entscheiden
    )\b
  /iux

  # The length of `content` for choosing the state batch in SQL. SQLite counts
  # a text value only up to its first NUL character, so an entry that holds one
  # is measured by its byte length instead, which is never smaller.
  @content_chars_sql """
  CASE WHEN instr(CAST(content AS BLOB), x'00') > 0
    THEN length(CAST(content AS BLOB)) ELSE length(content) END
  """

  # A run note is one line: no line breaks and no other control characters.
  @note_control ~r/[\p{Cc}\x{2028}\x{2029}]/u

  # Code-owned explanations for every reason a report can be rejected. The
  # reason code is what callers receive; the text is used in tool errors.
  @report_rejections %{
    "unknown_agent" =>
      "no logbook entries exist for this agent, so there is nothing to keep up; " <>
        "check the agent slug",
    "invalid_reviewed" =>
      "reviewed must be a list of objects, each with entry_id (a positive integer) and kind",
    "too_many_reviewed" =>
      "at most #{@max_reviewed} reviewed items per report; send the rest in another report",
    "invalid_kind" => "kind must be correction or open_question",
    "entry_not_found" => "a reviewed entry_id names no logbook entry of this agent",
    "invalid_cursor" => "covered_through_entry_id must be a positive integer entry id",
    "cursor_not_found" => "covered_through_entry_id names no logbook entry of this agent",
    "cursor_regression" =>
      "covered_through_entry_id is lower than the recorded state cursor; the cursor never " <>
        "moves back. Omit it, or call logbook_upkeep for the current cursor",
    "cursor_beyond_batch" =>
      "covered_through_entry_id is above the state_entries batch that logbook_upkeep hands " <>
        "out; one report advances the cursor by at most that batch. Call logbook_upkeep " <>
        "again and report the highest id of its state_entries, or omit it when that list " <>
        "is empty",
    "invalid_note" =>
      "note must be a single line of text without line breaks or other control characters",
    "note_too_long" => "note must be at most #{@max_note} characters"
  }

  @external_resource Path.expand("../../../priv/upkeep/procedure.md", __DIR__)
  @procedure File.read!(@external_resource)

  @doc "The code-owned procedure text handed to the session doing the upkeep."
  @spec procedure() :: String.t()
  def procedure, do: @procedure

  @doc "True when `content` matches the open-question lexicon."
  @spec open_question_wording?(String.t()) :: boolean()
  def open_question_wording?(content) when is_binary(content),
    do: Regex.match?(@open_question_lexicon, content)

  @doc "Code-owned explanation for a `report/3` rejection reason."
  @spec rejection_hint(String.t()) :: String.t()
  def rejection_hint(reason),
    do: Map.get(@report_rejections, reason, "the report was not recorded")

  @doc """
  The size bounds of a worklist, in characters: `excerpt_chars`,
  `excerpt_lead`, `correction_content_budget`, `open_question_content_budget`
  and `state_content_budget`, plus `bytes_per_char`, the bytes each of them
  allows per character. Descriptions state the values from here.
  """
  @spec limits() :: %{atom() => pos_integer()}
  def limits do
    %{
      bytes_per_char: @bytes_per_char,
      excerpt_chars: @excerpt_chars,
      excerpt_lead: @excerpt_lead,
      correction_content_budget: @correction_content_budget,
      open_question_content_budget: @open_question_content_budget,
      state_content_budget: @state_content_budget
    }
  end

  @doc """
  Pending work for every agent that has logbook entries under a canonical
  slug: counts only, never entry text. A stored agent value that is not a
  canonical slug is left out and does not count towards the cap. Each row has
  `agent`, `pending` (`corrections`, `open_questions`, `state_entries`),
  `state_document_exists`, `last_run_at` and `last_run_age_days` (both nil
  when the agent never reported a run).

  Returns `%{"agents" => rows}`, ordered by agent, with `"truncated" => true`
  when more than #{@overview_agents} agents exist.
  """
  @spec overview() :: map()
  def overview do
    # The store was adopted in place, so a stored agent value is not trusted to
    # be a slug: the GLOB patterns state `Mcp.AgentId`'s pattern in SQL, which
    # keeps the cap exact, and the validation below is the authority.
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT agent FROM log_entries
        WHERE agent GLOB '[a-z]*' AND agent NOT GLOB '*[^a-z0-9_-]*' AND length(agent) <= 64
        ORDER BY agent ASC LIMIT ?
        """,
        [@overview_agents + 1]
      )

    {agents, rest} =
      rows
      |> Enum.map(fn [agent] -> agent end)
      |> Enum.filter(&match?({:ok, _}, Mcp.AgentId.validate(&1)))
      |> Enum.split(@overview_agents)

    result = %{"agents" => Enum.map(agents, &overview_row/1)}

    if rest == [], do: result, else: Map.put(result, "truncated", true)
  end

  defp overview_row(agent) do
    run = last_run(agent)

    %{
      "agent" => agent,
      "pending" => counts(agent),
      "state_document_exists" => Mcp.Zettel.doc_get(Mcp.Zettel.state_doc_key(agent)) != nil,
      "last_run_at" => run && run["created_at"],
      "last_run_age_days" => run && run["age_days"]
    }
  end

  @doc """
  How many items of each kind are pending for `agent`: `corrections`,
  `open_questions` and `state_entries`.
  """
  @spec counts(String.t()) :: map()
  def counts(agent) when is_binary(agent) do
    %{corrections: corrections, open_questions: questions} = scan(agent)

    %{
      "corrections" => length(corrections),
      "open_questions" => length(questions),
      "state_entries" => state_count(agent, cursor(agent))
    }
  end

  @doc """
  One bounded batch of work for `agent`.

  Returns `corrections` (up to #{@correction_batch}, newest first, each with up
  to three `candidates` of `id`, `log_date` and `snippet`), `open_questions`
  (up to #{@open_question_batch}, oldest first) and `state_entries` (up to
  #{@state_batch}, oldest first). A batch holds fewer entries when they are
  long: see "Size" in the module documentation. It holds at least one entry of
  every kind that has pending work.

  Each entry has `id`, `log_date`, `created_at` and `content`, plus the link
  flags every logbook read adds. `content` is the full text unless the entry
  carries `content_truncated: true`. Such a correction or open question holds
  an excerpt of #{@excerpt_chars} characters, with `content_chars` and
  `content_from_char`; such a state entry holds its first
  #{@state_content_budget} characters, with `content_chars` and `next_from_char`.
  Either holds fewer characters when those would exceed #{@bytes_per_char}
  bytes per character of the limit. `candidates` are computed from the full
  stored text either way.

  `remaining` says how many more items of each kind exist beyond this batch.
  `state_cursor` is the recorded cursor or nil. `state_document` points at the
  current-state document (`key`, `exists`, `version`, `updated_at`, `chars`,
  `max_chars`; `version` is 0 when it does not exist). `last_run` is the latest
  recorded run or nil, and `procedure` is the code-owned procedure text.

  Opts:

    * `:state_content` - `true` adds the document `content`. The tool passes it
      only for a connection that holds `zettel:read`. Otherwise, and for a
      stored document over the size limit, `content_omitted` names the reason.
  """
  @spec worklist(String.t(), keyword()) :: map()
  def worklist(agent, opts \\ []) when is_binary(agent) do
    %{corrections: corrections, open_questions: questions} = scan(agent)
    cursor = cursor(agent)

    correction_batch =
      for {entry, _chars} = measured <-
            text_batch(corrections, @correction_batch, @correction_content_budget) do
        # Candidates come from the full stored text, not from the excerpt.
        measured
        |> Logbook.excerpt(&Logbook.correction_match_char/1)
        |> Map.put(
          "candidates",
          Logbook.correction_candidates(agent, entry["id"], entry["content"])
        )
      end

    question_batch =
      questions
      |> text_batch(@open_question_batch, @open_question_content_budget)
      |> Enum.map(fn measured -> Logbook.excerpt(measured, &open_question_match_char/1) end)

    state_batch = agent |> state_entries(state_batch_ids(agent, cursor)) |> cut_state()

    # One links query for the whole batch.
    {correction_batch, rest} =
      (correction_batch ++ question_batch ++ state_batch)
      |> Logbook.annotate()
      |> Enum.split(length(correction_batch))

    {question_batch, state_batch} = Enum.split(rest, length(question_batch))

    %{
      "agent" => agent,
      "corrections" => correction_batch,
      "open_questions" => question_batch,
      "state_entries" => state_batch,
      "remaining" => %{
        "corrections" => length(corrections) - length(correction_batch),
        "open_questions" => length(questions) - length(question_batch),
        "state_entries" => state_count(agent, cursor) - length(state_batch)
      },
      "state_cursor" => cursor,
      "state_document" => state_document(agent, opts[:state_content] == true),
      "last_run" => last_run(agent),
      "procedure" => @procedure
    }
  end

  @doc """
  Record what an upkeep run reviewed, and that it happened.

  `params` (atom or string keys):

    * `reviewed` - list of `%{entry_id, kind}`, at most #{@max_reviewed}. `kind`
      is `correction` or `open_question`. Each entry must be an entry of
      `agent`.
    * `covered_through_entry_id` - optional. The highest state entry up to
      which the session read every entry and the state document reflects it,
      whether or not that needed a save. It must be an entry of `agent`, must
      not be lower than the recorded cursor, and must not be higher than the
      last id of the state batch a worklist currently hands out. That batch
      is limited by size as well as by count, so it can end before the
      #{@state_batch}th entry past the cursor.
    * `note` - optional single line of at most #{@max_note} characters, without
      line breaks or other control characters.

  Validation is all-or-nothing in one transaction: a rejected report records
  nothing. Reviews are idempotent, so a repeated review is not an error. One
  run row is inserted per accepted report, including a report with nothing in
  it, because the run itself is the heartbeat.

  Returns `{:ok, %{"run_id", "reviews_recorded", "state_cursor", "remaining"}}`
  where `reviews_recorded` counts the reviews that were new and `remaining`
  holds the pending counts after this report, or `{:error, reason}` with a
  code-owned reason (see `rejection_hint/1`). Never raises for caller-supplied
  values.
  """
  @spec report(String.t(), map(), term()) :: {:ok, map()} | {:error, String.t()}
  def report(agent, params, caller \\ nil) when is_binary(agent) and is_map(params) do
    with {:ok, reviewed} <- reviewed(field(params, :reviewed)),
         {:ok, covered} <- covered(field(params, :covered_through_entry_id)),
         {:ok, note} <- note(field(params, :note)) do
      run = %{
        agent: agent,
        reviewed: reviewed,
        covered: covered,
        note: note,
        recorded_by: Logbook.caller_connection(caller)
      }

      # `mode: :immediate` takes the write lock at BEGIN, so the checks and the
      # inserts see one state and two reports cannot race the cursor.
      case Repo.transaction(fn -> record(run) end, mode: :immediate) do
        {:ok, result} -> {:ok, Map.put(result, "remaining", counts(agent))}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Whole days since the latest recorded run of `agent`. When no run exists it is
  the whole days since the agent's first logbook entry, with
  `"never_ran" => true`. `:no_entries` when the agent has no logbook entries.
  """
  @spec age(String.t()) :: {:ok, map()} | :no_entries
  def age(agent) when is_binary(agent) do
    case {first_entry_age_days(agent), last_run(agent)} do
      {nil, _run} -> :no_entries
      {days, nil} -> {:ok, %{"days" => days, "never_ran" => true}}
      {_days, run} -> {:ok, %{"days" => run["age_days"], "never_ran" => false}}
    end
  end

  # ── worklist scan ────────────────────────────────────────────────────────────

  # One pass over the agent's newest @scan_entries entries. SQL answers the
  # link, review and age conditions; the lexicons are matched here. Rows arrive
  # newest first.
  defp scan(agent) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT le.id, le.content, le.created_at, le.log_date,
          NOT EXISTS (
            SELECT 1 FROM log_entry_links l
            WHERE l.from_entry_id = le.id AND l.relation = 'corrects'
          ) AND NOT EXISTS (
            SELECT 1 FROM log_entry_reviews r
            WHERE r.entry_id = le.id AND r.kind = 'correction'
          ),
          le.created_at <= datetime('now', '-#{@open_question_min_age_days} days')
          AND NOT EXISTS (
            SELECT 1 FROM log_entry_links l
            WHERE l.to_entry_id = le.id AND l.relation = 'resolves'
          ) AND NOT EXISTS (
            SELECT 1 FROM log_entry_reviews r
            WHERE r.entry_id = le.id AND r.kind = 'open_question'
          )
        FROM log_entries le
        WHERE le.id IN (
          SELECT id FROM log_entries WHERE agent = ? ORDER BY id DESC LIMIT ?
        )
        ORDER BY le.id DESC
        """,
        [agent, @scan_entries]
      )

    corrections =
      for [_id, content, _created_at, _log_date, 1, _question?] = row <- rows,
          Logbook.correction_wording?(content),
          do: entry(row)

    questions =
      for [_id, content, _created_at, _log_date, _correction?, 1] = row <- rows,
          open_question_wording?(content),
          do: entry(row)

    %{corrections: corrections, open_questions: Enum.reverse(questions)}
  end

  defp entry([id, content, created_at, log_date | _]),
    do: %{"id" => id, "content" => content, "created_at" => created_at, "log_date" => log_date}

  defp open_question_match_char(content),
    do: Logbook.first_match_char(@open_question_lexicon, content)

  # The leading entries of a pending list that one worklist hands out, each as
  # `{entry, chars}`: at most `cap` entries whose handed-out text stays within
  # `budget`, and always the first one. A long entry counts with the length of
  # its excerpt. Lazy, so only the entries that are walked are measured.
  defp text_batch(entries, cap, budget) do
    entries
    |> Stream.take(cap)
    |> Stream.map(&{&1, Logbook.text_size(&1["content"])})
    |> Logbook.take_within_budget(budget, fn {_entry, {_chars, size}} ->
      min(size, @excerpt_chars)
    end)
  end

  # ── state cursor ─────────────────────────────────────────────────────────────

  defp cursor(agent) do
    %{rows: [[cursor]]} =
      Repo.query!(
        "SELECT MAX(covered_through_entry_id) FROM logbook_upkeep_runs WHERE agent = ?",
        [agent]
      )

    cursor
  end

  # Past the cursor, or the first-run window while no run has set a cursor.
  defp state_scope(nil),
    do: {"created_at >= datetime('now', '-#{@first_run_window_days} days')", []}

  defp state_scope(cursor), do: {"id > ?", [cursor]}

  defp state_count(agent, cursor) do
    {condition, params} = state_scope(cursor)

    %{rows: [[count]]} =
      Repo.query!(
        "SELECT COUNT(*) FROM log_entries WHERE agent = ? AND #{condition}",
        [agent | params]
      )

    count
  end

  # The ids of the state batch: the leading entries past the cursor, at most
  # @state_batch, whose lengths sum to at most @state_content_budget, and always
  # the first one. The worklist hands out exactly these entries and a report
  # may move the cursor at most to the last of them. Both call this function,
  # so they cannot disagree.
  defp state_batch_ids(agent, cursor) do
    {condition, params} = state_scope(cursor)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, #{@content_chars_sql} FROM log_entries
        WHERE agent = ? AND #{condition}
        ORDER BY id ASC
        LIMIT ?
        """,
        [agent | params] ++ [@state_batch]
      )

    rows
    |> Logbook.take_within_budget(@state_content_budget, fn [_id, chars] -> chars end)
    |> Enum.map(&hd/1)
  end

  defp state_entries(_agent, []), do: []

  defp state_entries(agent, ids) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, content, created_at, log_date FROM log_entries
        WHERE agent = ? AND id IN (SELECT value FROM json_each(?))
        ORDER BY id ASC
        """,
        [agent, Jason.encode!(ids)]
      )

    Enum.map(rows, &entry/1)
  end

  # Only a batch of one can exceed the budget, because the first entry is
  # always handed out. It is cut to the budget; `Logbook.get_entries/3` returns
  # the rest from `next_from_char`. A batch of several entries fits as chosen.
  defp cut_state([%{"content" => content} = entry]) do
    case Logbook.text_size(content) do
      {chars, size} when size > @state_content_budget ->
        [Logbook.cut_content(entry, chars, 0, @state_content_budget)]

      _ ->
        [entry]
    end
  end

  defp cut_state(entries), do: entries

  defp state_document(agent, content?) do
    key = Mcp.Zettel.state_doc_key(agent)
    max_chars = Mcp.Zettel.state_doc_max_chars()

    case Mcp.Zettel.doc_get(key) do
      nil ->
        %{"key" => key, "exists" => false, "version" => 0, "max_chars" => max_chars}

      doc ->
        {chars, size} = Logbook.text_size(doc["content"])

        pointer = %{
          "key" => key,
          "exists" => true,
          "version" => doc["version"],
          "updated_at" => doc["created_at"],
          "chars" => chars,
          "max_chars" => max_chars
        }

        cond do
          not content? -> Map.put(pointer, "content_omitted", "zettel_read_required")
          size > max_chars -> Map.put(pointer, "content_omitted", "too_large")
          true -> Map.put(pointer, "content", doc["content"])
        end
    end
  end

  # ── runs ─────────────────────────────────────────────────────────────────────

  defp last_run(agent) do
    case Repo.query!(
           """
           SELECT id, created_at, covered_through_entry_id, reviewed_count, note,
             MAX(CAST(julianday('now') - julianday(created_at) AS INTEGER), 0)
           FROM logbook_upkeep_runs WHERE agent = ? ORDER BY id DESC LIMIT 1
           """,
           [agent]
         ) do
      %{rows: [[id, created_at, covered, reviewed_count, note, age_days]]} ->
        %{
          "id" => id,
          "created_at" => created_at,
          "age_days" => age_days,
          "covered_through_entry_id" => covered,
          "reviewed_count" => reviewed_count,
          "note" => note
        }

      _ ->
        nil
    end
  end

  defp first_entry_age_days(agent) do
    %{rows: [[days]]} =
      Repo.query!(
        """
        SELECT MAX(CAST(julianday('now') - julianday(MIN(created_at)) AS INTEGER), 0)
        FROM log_entries WHERE agent = ?
        """,
        [agent]
      )

    days
  end

  # ── report ───────────────────────────────────────────────────────────────────

  # Key presence, not truthiness: a supplied `false` must reach validation
  # instead of reading as an omitted field.
  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp reviewed(nil), do: {:ok, []}

  defp reviewed(items) when is_list(items) do
    if length(items) > @max_reviewed do
      {:error, "too_many_reviewed"}
    else
      items
      |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
        case reviewed_item(item) do
          {:ok, review} -> {:cont, {:ok, [review | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, reviews} -> {:ok, reviews |> Enum.reverse() |> Enum.uniq()}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp reviewed(_items), do: {:error, "invalid_reviewed"}

  defp reviewed_item(%{} = item) do
    with {:ok, id} <- Logbook.parse_entry_id(field(item, :entry_id)),
         kind when kind in @kinds <- field(item, :kind) do
      {:ok, {id, kind}}
    else
      :error -> {:error, "invalid_reviewed"}
      _kind -> {:error, "invalid_kind"}
    end
  end

  defp reviewed_item(_item), do: {:error, "invalid_reviewed"}

  defp covered(nil), do: {:ok, nil}

  defp covered(id) do
    case Logbook.parse_entry_id(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "invalid_cursor"}
    end
  end

  defp note(nil), do: {:ok, nil}

  defp note(text) when is_binary(text) do
    with true <- String.valid?(text),
         text = String.trim(text),
         false <- Regex.match?(@note_control, text) do
      cond do
        text == "" -> {:ok, nil}
        String.length(text) > @max_note -> {:error, "note_too_long"}
        true -> {:ok, text}
      end
    else
      _ -> {:error, "invalid_note"}
    end
  end

  defp note(_text), do: {:error, "invalid_note"}

  # Runs inside the write transaction; a failed check rolls everything back.
  defp record(run) do
    with :ok <- known_agent(run.agent),
         :ok <- own_entries(run.agent, Enum.map(run.reviewed, &elem(&1, 0)), "entry_not_found"),
         :ok <- own_entries(run.agent, List.wrap(run.covered), "cursor_not_found"),
         cursor = cursor(run.agent),
         :ok <- forward(run.covered, cursor),
         :ok <- within_batch(run.agent, run.covered, cursor) do
      recorded = run.reviewed |> Enum.map(&insert_review(&1, run.recorded_by)) |> Enum.sum()

      %{rows: [[run_id]]} =
        Repo.query!(
          """
          INSERT INTO logbook_upkeep_runs
            (agent, covered_through_entry_id, reviewed_count, note, recorded_by)
          VALUES (?, ?, ?, ?, ?) RETURNING id
          """,
          [run.agent, run.covered, recorded, run.note, run.recorded_by]
        )

      %{
        "run_id" => run_id,
        "reviews_recorded" => recorded,
        "state_cursor" => cursor(run.agent)
      }
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp known_agent(agent) do
    case Repo.query!("SELECT 1 FROM log_entries WHERE agent = ? LIMIT 1", [agent]) do
      %{rows: [_ | _]} -> :ok
      _ -> {:error, "unknown_agent"}
    end
  end

  # An id of another agent fails exactly like an id that does not exist.
  defp own_entries(_agent, [], _reason), do: :ok

  defp own_entries(agent, ids, reason) do
    ids = Enum.uniq(ids)

    %{rows: [[found]]} =
      Repo.query!(
        """
        SELECT COUNT(*) FROM log_entries
        WHERE agent = ? AND id IN (SELECT value FROM json_each(?))
        """,
        [agent, Jason.encode!(ids)]
      )

    if found == length(ids), do: :ok, else: {:error, reason}
  end

  defp forward(nil, _cursor), do: :ok
  defp forward(_covered, nil), do: :ok
  defp forward(covered, cursor) when covered >= cursor, do: :ok
  defp forward(_covered, _cursor), do: {:error, "cursor_regression"}

  # A recorded cursor cannot be taken back, so one report advances it by at
  # most the batch a worklist hands out: the limit is the last id of that
  # batch. With nothing past the cursor, only the cursor itself is accepted.
  defp within_batch(_agent, nil, _cursor), do: :ok

  defp within_batch(agent, covered, cursor) do
    case List.last(state_batch_ids(agent, cursor)) || cursor do
      limit when is_integer(limit) and covered <= limit -> :ok
      _limit -> {:error, "cursor_beyond_batch"}
    end
  end

  # Returns 1 for a new review and 0 for one that was already recorded: a
  # conflicting insert returns no row.
  defp insert_review({entry_id, kind}, recorded_by) do
    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO log_entry_reviews (entry_id, kind, recorded_by) VALUES (?, ?, ?)
        ON CONFLICT (entry_id, kind) DO NOTHING
        RETURNING entry_id
        """,
        [entry_id, kind, recorded_by]
      )

    length(rows)
  end
end
