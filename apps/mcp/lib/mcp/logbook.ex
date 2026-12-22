defmodule Mcp.Logbook do
  @moduledoc """
  Append-only per-agent logbook with FTS5 (BM25, stemmed, prefix) search.
  Ported from the earlier TypeScript server, preserving its SQLite schema + ranking so the live
  database can be adopted in place.

  Entries are immutable. A later entry can be LINKED to an earlier entry of the
  same agent that it `corrects` or `resolves`; links live in the additive
  `log_entry_links` table and never change `log_entries`. Every read path
  annotates the entries it returns with those links (`corrected_by`,
  `resolved_by`, `corrects`, `resolves`, `corrected`), and search demotes fully
  corrected entries behind every other match. Nothing is ever hidden, and a
  recorded link is never changed.

  Entries have no length cap. `get_entries/3` and `search_bounded/3` bound the
  entry text of one result; `search/3` and `search_all/2` return full text for
  in-process callers.

  `Mcp.Logbook.Upkeep` lists entries that still lack such a link and keeps the
  bookkeeping of periodic upkeep runs; it reuses the lexicon, candidate query
  and link annotation of this module.
  """
  alias Mcp.Repos.Logbook, as: Repo

  @relations ~w(corrects resolves)
  @max_links 10
  @max_quote 500
  # SQLite row ids are signed 64-bit integers; a larger value cannot be bound.
  @max_entry_id 9_223_372_036_854_775_807

  # Code-owned explanations for every reason a link can be rejected. The reason
  # code is what callers receive; the text is only used in tool error envelopes.
  @link_rejections %{
    "invalid_link" => "a link needs a positive integer entry id and, for corrects, a text quote",
    "invalid_relation" => "relation must be corrects or resolves",
    "self_link" => "an entry cannot link to itself",
    "source_not_found" => "no logbook entry has the given from_entry_id",
    "target_not_found" => "no logbook entry has the given earlier entry id",
    "different_agent" => "both entries must belong to the given agent",
    "target_not_earlier" => "the linked entry must be earlier (lower id) than the linking entry",
    "quote_empty" => "quote must not be blank; omit it to mark the whole earlier entry",
    "quote_too_long" => "quote must be at most #{@max_quote} characters",
    "quote_not_found" => "quote must be a verbatim substring of the earlier entry",
    "quote_not_supported" => "quote applies only to corrects links",
    "already_linked" =>
      "these entries already have a corrects link with a different quote; a recorded link is never changed",
    "too_many_links" => "at most #{@max_links} links per call"
  }

  @max_get_ids 20
  # Characters of entry text one `get_entries/3` call returns at most.
  @get_content_budget 24_000
  # A character is a grapheme cluster and has no fixed byte length, so a
  # character limit alone does not bound bytes. Every size bound therefore
  # also allows at most this many bytes per character of its limit.
  @bytes_per_char 4

  # A long entry that is not handed out whole is handed out as an excerpt of
  # @excerpt_chars characters, which starts @excerpt_lead characters before the
  # wording it was found by. The upkeep worklist and `search_bounded/3` share
  # both values and `excerpt/2`.
  @excerpt_chars 1200
  @excerpt_lead 300

  @search_default_limit 20
  @search_max_limit 100
  # `search_bounded/3` shares the budget of `get_entries/3`. The leading hits
  # that always come with at least an excerpt are as many as excerpts fit that
  # budget, so the reserve for them can never exceed it.
  @search_assured_hits div(@get_content_budget, @excerpt_chars)
  # Of a search term joined by underscores, only this many leading parts are
  # looked for when an excerpt is placed. The position needs the start of a
  # term only, and an expression of thousands of parts is slow on repetitive
  # text.
  @search_term_parts 8

  @get_rejections %{
    "invalid_ids" =>
      "ids must be a non-empty list of positive integer entry ids (digit strings are accepted)",
    "too_many_ids" =>
      "at most #{@max_get_ids} ids per call, repeats included; fetch the rest in another call",
    "invalid_from_char" =>
      "from_char must be a non-negative integer and may be above 0 only when ids holds " <>
        "exactly one id; omit it to read from the start"
  }

  # Correction lexicon for the write-time nudge. German and English, because
  # entries are mixed; ASCII transliterations of umlauts are covered too.
  @correction_lexicon ~r/
    \b(?:
      korrigier\w* | korrektur\w* | pr(?:ä|ae)zisier\w* |
      klargestellt | klarstell\w* | stell(?:e|t|en|te|ten)\s+klar |
      richtiggestellt | richtigstell\w* | stell(?:e|t|en|te|ten)\s+richtig |
      zur(?:ü|ue)ckgenommen | zur(?:ü|ue)cknehm\w* | zur(?:ü|ue)ckgezogen |
      (?:nimmt|nehme|nehmen|nahm|nahmen)\b[^.!?\n]{0,80}\bzur(?:ü|ue)ck |
      widerruf\w* | widerrief\w* | revidier\w* |
      stimmt\s+(?:so\s+)?nicht | doch\s+nicht | gilt\s+nicht\s+mehr |
      hinf(?:ä|ae)llig\w* | (?:ü|ue)berholt\w* | streicht | streiche | gestrichen |
      corrects | corrected | correction\w* | correcting |
      clarifies | clarified | clarification\w* |
      withdraws | withdrawn | withdrew | retracts | retracted | retraction\w* |
      supersedes | superseded | no\s+longer | revises | revised | revision\w* |
      takes?\s+back | took\s+back | taken\s+back | (?:was|were)\s+wrong
    )\b
  /iux

  @nudge_candidates 3
  @nudge_snippet_max 160
  @nudge_token_min 5
  @nudge_token_count 12

  # Frequent German and English words of at least @nudge_token_min characters
  # that say nothing about an entry's subject.
  @nudge_stopwords MapSet.new(~w(
    nicht keine keinen einen einer eines einem diese dieser dieses diesem diesen
    wurde wurden werden worden haben hatte hatten damit dabei dafür sowie jetzt
    heute gestern morgen schon immer wieder weiter zwischen durch gegen unter
    nachdem bereits sollte sollen können konnte müssen wegen seine seiner ihrer
    ihren eintrag einträge früher frühere früheren vorher davor statt sondern
    about above after again because before being between could earlier entry
    entries every first other should since still their there these those
    through today under until where which while without would yesterday
  ))

  @nudge_hint "This entry uses correction wording but names no corrected entry. " <>
                "If it corrects, withdraws or supersedes a point from one of these earlier " <>
                "entries, record that with logbook_link (from_entry_id = this entry's id, " <>
                "to_entry_id = the candidate id, relation = corrects, quote = the exact " <>
                "earlier wording that is affected; omit quote only when the whole earlier " <>
                "entry is superseded). Candidates are keyword matches only, not a finding; " <>
                "do not link a candidate you have not checked."

  # True when a whole-entry correction (a corrects link without a quote) points
  # at the entry. Used as the primary sort key of both searches, ahead of LIMIT.
  @fully_corrected_sql """
  EXISTS (
    SELECT 1 FROM log_entry_links l
    WHERE l.to_entry_id = le.id AND l.relation = 'corrects' AND l.quote IS NULL
  )
  """

  @doc """
  Append an entry. The entry is ALWAYS written; links are optional and each is
  validated on its own.

  Opts:

    * `:corrects` - list of `%{entry_id, quote?}` (atom or string keys) naming
      earlier entries of the same agent that this entry corrects. `quote` is a
      verbatim span of the EARLIER entry; without it the whole entry is
      corrected.
    * `:resolves` - list of earlier entry ids whose open question this entry
      answers.
    * `:caller` - the map returned by `Mcp.Observation.caller/1`. When it names
      a connection or subject, a `log_entry_provenance` row is written and
      accepted links record the connection id.
    * `:nudge_snippets` - `false` leaves the content snippet out of the nudge
      candidates (id and log_date only). The write tool passes it for a caller
      without `logbook:read`, so a write-only grant never reads entry text back.
      Defaults to `true`.

  Returns `id`, `log_date`, `created_at`, plus (only when non-empty) `links`
  (accepted), `rejected_links` (each with a code-owned `reason`) and
  `possible_correction` (the nudge: correction wording without `corrects`).
  The entry insert, its provenance row and the accepted links commit in one
  transaction.
  """
  @spec write(String.t(), String.t(), keyword()) :: map()
  def write(agent, content, opts \\ []) when is_binary(agent) and is_binary(content) do
    corrects = list_opt(opts[:corrects])
    caller = caller_identity(opts[:caller])

    {requests, overflow} =
      (Enum.map(corrects, &link_request("corrects", &1)) ++
         Enum.map(list_opt(opts[:resolves]), &link_request("resolves", &1)))
      |> Enum.split(@max_links)

    {:ok, {entry, outcomes}} =
      Repo.transaction(fn ->
        %{rows: [[id, log_date, created_at]]} =
          Repo.query!(
            "INSERT INTO log_entries (agent, content) VALUES (?, ?) RETURNING id, log_date, created_at",
            [agent, content]
          )

        put_provenance(id, caller)
        outcomes = Enum.map(requests, &apply_link(agent, id, &1, caller.connection_id))

        {%{"id" => id, "log_date" => log_date, "created_at" => created_at}, outcomes}
      end)

    rejected_overflow = Enum.map(overflow, &{:error, rejection(&1, "too_many_links")})

    entry
    |> put_link_outcomes(outcomes ++ rejected_overflow)
    |> put_nudge(agent, content, corrects, opts[:nudge_snippets] != false)
  end

  @doc """
  Link two EXISTING entries of `agent` after the fact: `from_id` (the later
  entry) `corrects` or `resolves` `to_id` (the earlier entry). Same validation
  as write-time links; `from_id` must be greater than `to_id`. Idempotent: the
  same link twice succeeds.

  A recorded link is never changed. When the pair already has a whole-entry
  `corrects` link, a later quote is covered by it and the stored link (without
  quote) is returned. When it has a quoted link, a request with another quote or
  with none is rejected as `already_linked`.

  Returns `{:ok, link}` or `{:error, reason}` with a code-owned reason (see
  `rejection_hint/1`).
  """
  @spec link(String.t(), term(), term(), term(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def link(agent, from_id, to_id, relation, opts \\ []) when is_binary(agent) do
    caller = caller_identity(opts[:caller])

    with {:ok, relation} <- relation(relation),
         {:ok, from_id} <- entry_id(from_id),
         {:ok, _content} <- fetch_entry(agent, from_id, "source_not_found"),
         request = %{relation: relation, to: to_id, quote: opts[:quote]},
         {:ok, link} <- apply_link(agent, from_id, request, caller.connection_id) do
      {:ok,
       link
       |> Map.delete("entry_id")
       |> Map.merge(%{"from_entry_id" => from_id, "to_entry_id" => link["entry_id"]})}
    else
      {:error, %{"reason" => reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Code-owned explanation for a link rejection reason."
  @spec rejection_hint(String.t()) :: String.t()
  def rejection_hint(reason), do: Map.get(@link_rejections, reason, "the link was not recorded")

  @spec read(String.t(), integer()) :: [map()]
  def read(agent, days \\ 7) when is_binary(agent) do
    agent |> recent_entries(days, nil) |> annotate() |> group_by_date()
  end

  @doc """
  `read/2` capped to the newest `limit` entries. Returns `%{"days" => groups}`;
  when the cap cut the window it adds `"truncated" => true` and
  `"oldest_returned_id"`, so truncation is never silent. A non-positive or
  non-integer limit means no cap.
  """
  @spec read_limited(String.t(), integer(), term()) :: map()
  def read_limited(agent, days, limit) when is_binary(agent) do
    if is_integer(limit) and limit > 0 do
      {kept, rest} = agent |> recent_entries(days, limit + 1) |> Enum.split(limit)
      result = %{"days" => kept |> annotate() |> group_by_date()}

      if rest == [],
        do: result,
        else:
          Map.merge(result, %{
            "truncated" => true,
            "oldest_returned_id" => List.last(kept)["id"]
          })
    else
      %{"days" => read(agent, days)}
    end
  end

  @doc """
  Fetch entries of `agent` by id. `ids` is a list of 1..#{@max_get_ids} items, each a
  positive integer or a digit string (the bounded parsing links use). The limit
  counts list items, repeats included, so the work stays bounded.

  Returns `{:ok, %{"entries" => entries, "missing" => ids}}`. `entries` are in
  ascending id order with `id`, `content`, `created_at`, `log_date` and the
  link flags every read adds. `missing` lists, ascending, the requested ids
  that name no entry of this agent: an id that belongs to another agent is
  reported exactly like one that does not exist, and its content is never
  returned. A repeated id is returned once.

  Size bound. One call returns at most #{@get_content_budget} characters of
  entry text (`String.length/1` units). Entries are returned in full, in
  ascending id order, while the running sum of their lengths stays within that
  budget; the first found entry is always returned. Found entries that did not
  fit are listed, ascending, under `"not_returned"`. The key is present only
  when it is not empty, so a small request has the shape described above.

  When the first entry alone exceeds the budget it is the only entry of the
  result: its `content` holds #{@get_content_budget} characters and it carries
  `"content_truncated" => true`, `"content_chars"` (the full length of the
  stored entry) and `"next_from_char"` (the offset of the next part).

  Byte bound. A character is a grapheme cluster and can hold any number of
  bytes, so the budget also allows at most #{@bytes_per_char} bytes per
  character: #{@bytes_per_char * @get_content_budget} bytes of entry text per
  call. An entry counts with its length in characters or a quarter of its byte
  length, whichever is more, and a part ends at the last character that still
  fits, so it can hold fewer than #{@get_content_budget} characters;
  `"next_from_char"` is always the offset after the last character returned.
  A single character that alone is over the byte bound cannot be split by a
  character offset: its leading code points up to the bound are returned and
  the entry carries `"omitted_bytes"`, the number of bytes of that character
  that were left out. Text of ordinary characters never reaches the byte
  bound.

  Opts:

    * `:from_char` - a non-negative integer, default 0: the 0-based character
      offset at which the returned content starts. Above 0 it needs exactly
      one distinct id, and the entry carries `"from_char"`. An offset at or
      past the end returns empty content. Reading an entry from 0 and then
      from every `next_from_char` yields parts that join to the stored content.

  Returns `{:error, reason}` with `invalid_ids` (not a list, empty, or an id
  that is not a positive integer), `too_many_ids` or `invalid_from_char` (not
  a non-negative integer, or above 0 with more than one id); see
  `get_rejection_hint/1`.
  """
  @spec get_entries(String.t(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def get_entries(agent, ids, opts \\ []) when is_binary(agent) and is_list(opts) do
    with {:ok, ids} <- entry_ids(ids),
         {:ok, from_char} <- from_char(opts[:from_char], ids) do
      %{rows: rows} =
        Repo.query!(
          """
          SELECT id, content, created_at, log_date FROM log_entries
          WHERE agent = ? AND id IN (SELECT value FROM json_each(?))
          ORDER BY id ASC
          """,
          [agent, Jason.encode!(ids)]
        )

      # Lazy, so an entry past the budget is not measured.
      entries =
        rows
        |> Stream.map(fn [id, content, created_at, log_date] ->
          {%{
             "id" => id,
             "content" => content,
             "created_at" => created_at,
             "log_date" => log_date
           }, text_size(content)}
        end)
        |> take_within_budget(@get_content_budget, fn {_entry, {_chars, size}} -> size end)
        |> Enum.map(&part(&1, from_char))
        |> annotate()

      found = Enum.map(rows, &hd/1)

      {:ok,
       put_non_empty(
         %{"entries" => entries, "missing" => ids -- found},
         "not_returned",
         Enum.drop(found, length(entries))
       )}
    end
  end

  @doc "Characters of entry text one `get_entries/3` call returns at most."
  @spec get_content_budget() :: pos_integer()
  def get_content_budget, do: @get_content_budget

  @doc """
  Bytes every size bound of the logbook allows per character of its limit. A
  limit of N characters is also a limit of N times this many bytes.
  """
  @spec bytes_per_char() :: pos_integer()
  def bytes_per_char, do: @bytes_per_char

  @doc """
  Characters of an excerpt: a long entry that the upkeep worklist or
  `search_bounded/3` does not hand out whole is cut to a window of this length.
  """
  @spec excerpt_chars() :: pos_integer()
  def excerpt_chars, do: @excerpt_chars

  @doc "Characters an excerpt starts before the wording its entry was found by."
  @spec excerpt_lead() :: pos_integer()
  def excerpt_lead, do: @excerpt_lead

  @doc "The highest `limit` `search_bounded/3` applies; a higher value counts as this one."
  @spec search_max_limit() :: pos_integer()
  def search_max_limit, do: @search_max_limit

  @doc """
  How many leading hits of `search_bounded/3` always come with at least an
  excerpt: as many as excerpts fit the content budget.
  """
  @spec search_assured_hits() :: pos_integer()
  def search_assured_hits, do: @search_assured_hits

  @doc "Code-owned explanation for a `get_entries/3` rejection reason."
  @spec get_rejection_hint(String.t()) :: String.t()
  def get_rejection_hint(reason),
    do: Map.get(@get_rejections, reason, "no entries were returned")

  defp entry_ids([_ | _] = ids) do
    parsed = ids |> Enum.take(@max_get_ids + 1) |> Enum.map(&entry_id/1)

    cond do
      length(ids) > @max_get_ids -> {:error, "too_many_ids"}
      Enum.any?(parsed, &match?({:error, _}, &1)) -> {:error, "invalid_ids"}
      true -> {:ok, parsed |> Enum.map(fn {:ok, id} -> id end) |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp entry_ids(_ids), do: {:error, "invalid_ids"}

  # `ids` are the distinct parsed ids. An offset names a position in one entry.
  defp from_char(nil, _ids), do: {:ok, 0}
  defp from_char(0, _ids), do: {:ok, 0}
  defp from_char(offset, [_id]) when is_integer(offset) and offset > 0, do: {:ok, offset}
  defp from_char(_offset, _ids), do: {:error, "invalid_from_char"}

  # What one call hands out of a measured entry. Only the first returned entry
  # can start at an offset or exceed the budget; every other one fit in full.
  defp part({entry, {_chars, size}}, 0) when size <= @get_content_budget, do: entry

  defp part({entry, {chars, _size}}, from_char) do
    entry
    |> cut_content(chars, from_char, @get_content_budget)
    |> put_present("from_char", if(from_char > 0, do: from_char))
  end

  # ── helpers shared with Mcp.Logbook.Upkeep ───────────────────────────────────
  # Public so the upkeep worklist reuses the one lexicon, candidate query, link
  # annotation, bounded id parsing, size budget and excerpt instead of carrying
  # copies.

  @doc false
  @spec correction_wording?(String.t()) :: boolean()
  def correction_wording?(content) when is_binary(content),
    do: Regex.match?(@correction_lexicon, content)

  # Where the first correction-lexicon match starts, as a 0-based character
  # offset; nil without a match.
  @doc false
  @spec correction_match_char(String.t()) :: non_neg_integer() | nil
  def correction_match_char(content) when is_binary(content),
    do: first_match_char(@correction_lexicon, content)

  # `Regex.run/3` reports byte offsets. The text before the match is counted in
  # `String.length/1` units, the unit `String.slice/3` cuts in, so the offset
  # stays right after umlauts, emoji and other multi-byte text.
  @doc false
  @spec first_match_char(Regex.t(), String.t()) :: non_neg_integer() | nil
  def first_match_char(regex, content) when is_binary(content) do
    case Regex.run(regex, content, return: :index) do
      [{byte_start, _byte_length} | _] ->
        content |> binary_part(0, byte_start) |> String.length()

      _ ->
        nil
    end
  end

  # The size of a text against a character budget, as `{chars, size}`: `chars`
  # is its `String.length/1`, and `size` is that or a quarter of its byte
  # length, whichever is more. Text of at most @bytes_per_char bytes per
  # character, which is all ordinary text, has `size == chars`.
  @doc false
  @spec text_size(String.t()) :: {non_neg_integer(), non_neg_integer()}
  def text_size(text) when is_binary(text) do
    chars = String.length(text)
    {chars, max(chars, div(byte_size(text) + @bytes_per_char - 1, @bytes_per_char))}
  end

  # The part of `text` that starts at character offset `from` and holds at most
  # `max_chars` characters and at most @bytes_per_char * `max_chars` bytes. It
  # ends at a character boundary. Returns `{part, chars, omitted_bytes}` with
  # the number of characters handed out.
  #
  # A character that alone is over the byte bound cannot be split by a
  # character offset. When the part would start with one, its leading code
  # points up to the bound are the part, it counts as one character, and
  # `omitted_bytes` is what was left out of it. Otherwise `omitted_bytes` is 0.
  @doc false
  @spec text_part(String.t(), non_neg_integer(), pos_integer()) ::
          {String.t(), non_neg_integer(), non_neg_integer()}
  def text_part(text, from, max_chars) when is_binary(text) do
    part = String.slice(text, from, max_chars)
    max_bytes = max_chars * @bytes_per_char

    if byte_size(part) <= max_bytes do
      {part, String.length(part), 0}
    else
      case leading_chars(part, max_bytes, 0, 0) do
        {0, 0} ->
          {char, _rest} = String.next_grapheme(part)
          kept = leading_codepoints(char, max_bytes, 0)
          {binary_part(char, 0, kept), 1, byte_size(char) - kept}

        {bytes, chars} ->
          {binary_part(part, 0, bytes), chars, 0}
      end
    end
  end

  defp leading_chars(text, max_bytes, bytes, chars) do
    case String.next_grapheme_size(text) do
      {size, rest} when bytes + size <= max_bytes ->
        leading_chars(rest, max_bytes, bytes + size, chars + 1)

      _ ->
        {bytes, chars}
    end
  end

  defp leading_codepoints(text, max_bytes, bytes) do
    case String.next_codepoint(text) do
      {codepoint, rest} when bytes + byte_size(codepoint) <= max_bytes ->
        leading_codepoints(rest, max_bytes, bytes + byte_size(codepoint))

      _ ->
        bytes
    end
  end

  # `entry` with the part of its content that `text_part/3` hands out. `chars`
  # is the full length of the content. When text follows the part, the entry
  # carries `content_truncated`, `content_chars` and `next_from_char`, the
  # offset after the last character handed out.
  @doc false
  @spec cut_content(map(), non_neg_integer(), non_neg_integer(), pos_integer()) :: map()
  def cut_content(%{"content" => content} = entry, chars, from, max_chars) do
    {part, taken, omitted} = text_part(content, from, max_chars)

    entry =
      entry
      |> Map.put("content", part)
      |> put_present("omitted_bytes", if(omitted > 0, do: omitted))

    if from + taken < chars do
      Map.merge(entry, %{
        "content_truncated" => true,
        "content_chars" => chars,
        "next_from_char" => from + taken
      })
    else
      entry
    end
  end

  # A measured entry, `{entry, text_size(content)}`, as it is handed out when
  # it is not handed out whole. An entry of at most @excerpt_chars in size is
  # returned unchanged. A longer one is a window of @excerpt_chars characters
  # around the wording it was found by: `match_char` returns the character
  # offset of that wording, or nil, which reads as 0. The window starts
  # @excerpt_lead characters before the wording, moved so that it lies inside
  # the content, and the entry carries `content_truncated`, `content_chars`
  # (the full length) and `content_from_char` (the offset of the window).
  # Nothing is inserted into the text. The window holds fewer characters only
  # when it reaches the byte limit; when it then ends before the wording, it
  # starts at the wording instead. Its size is never above @excerpt_chars.
  @doc false
  @spec excerpt(
          {map(), {non_neg_integer(), non_neg_integer()}},
          (String.t() -> non_neg_integer() | nil)
        ) :: map()
  def excerpt({entry, {_chars, size}}, _match_char) when size <= @excerpt_chars, do: entry

  def excerpt({%{"content" => content} = entry, {chars, _size}}, match_char)
      when is_function(match_char, 1) do
    match = match_char.(content) || 0
    lead = (match - @excerpt_lead) |> min(chars - @excerpt_chars) |> max(0)

    {from, text} =
      case text_part(content, lead, @excerpt_chars) do
        {_text, taken, _omitted} when lead + taken <= match ->
          {match, content |> text_part(match, @excerpt_chars) |> elem(0)}

        {text, _taken, _omitted} ->
          {lead, text}
      end

    Map.merge(entry, %{
      "content" => text,
      "content_truncated" => true,
      "content_chars" => chars,
      "content_from_char" => from
    })
  end

  # The leading items of `items` whose sizes sum to at most `budget`. The first
  # item is always taken, so a caller with pending work never gets an empty
  # batch. Stops at the first item that does not fit; it never skips one.
  @doc false
  @spec take_within_budget(Enumerable.t(), non_neg_integer(), (term() -> non_neg_integer())) ::
          [term()]
  def take_within_budget(items, budget, size) when is_function(size, 1) do
    items
    |> Enum.reduce_while({[], 0}, fn item, {taken, sum} ->
      sum = sum + size.(item)

      if taken == [] or sum <= budget,
        do: {:cont, {[item | taken], sum}},
        else: {:halt, {taken, sum}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  @doc false
  @spec parse_entry_id(term()) :: {:ok, pos_integer()} | :error
  def parse_entry_id(id) do
    case entry_id(id) do
      {:ok, id} -> {:ok, id}
      {:error, _reason} -> :error
    end
  end

  @doc false
  @spec caller_connection(term()) :: String.t() | nil
  def caller_connection(caller), do: caller_identity(caller).connection_id

  @doc "The most recent entry across ALL agents (`agent` + `created_at`), or nil when empty."
  @spec latest_entry() :: map() | nil
  def latest_entry do
    case Repo.query!(
           "SELECT agent, created_at FROM log_entries ORDER BY created_at DESC, id DESC LIMIT 1"
         ) do
      %{rows: [[agent, created_at]]} -> %{"agent" => agent, "created_at" => created_at}
      _ -> nil
    end
  end

  @doc "The most recent entry for one logical project agent, or nil when empty."
  @spec latest_entry(String.t()) :: map() | nil
  def latest_entry(agent) when is_binary(agent) do
    case Repo.query!(
           "SELECT agent, created_at FROM log_entries WHERE agent = ? ORDER BY created_at DESC, id DESC LIMIT 1",
           [agent]
         ) do
      %{rows: [[entry_agent, created_at]]} ->
        %{"agent" => entry_agent, "created_at" => created_at}

      _ ->
        nil
    end
  end

  @spec search(String.t(), String.t(), integer()) :: [map()]
  def search(agent, query, limit \\ 20) when is_binary(agent) and is_binary(query) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 20

    case sanitize_fts(query) do
      nil ->
        []

      fts ->
        %{rows: rows} =
          Repo.query!(
            """
            SELECT le.id, le.content, le.created_at, le.log_date
            FROM log_entries_fts fts
            JOIN log_entries le ON le.id = fts.rowid
            WHERE log_entries_fts MATCH ? AND le.agent = ?
            ORDER BY #{@fully_corrected_sql} ASC, bm25(log_entries_fts) ASC, le.log_date DESC
            LIMIT ?
            """,
            [fts, agent, limit]
          )

        rows
        |> Enum.map(fn [id, content, created_at, log_date] ->
          %{"id" => id, "content" => content, "created_at" => created_at, "log_date" => log_date}
        end)
        |> annotate()
    end
  end

  @doc """
  `search/3` with a bounded amount of entry text, for a caller that hands the
  hits to a client. Hits, rank order and link flags are those of `search/3`.

  `limit` defaults to #{@search_default_limit}. A value above #{@search_max_limit} counts as
  #{@search_max_limit}; a non-positive or non-integer one as #{@search_default_limit}.

  Returns `%{"results" => hits}`, best match first. One call returns at most
  #{@get_content_budget} characters of entry text, the budget of `get_entries/3`.
  Text is measured as there (`text_size/1`: the length in characters or a
  quarter of the byte length, whichever is more), so one call also returns at
  most #{@bytes_per_char * @get_content_budget} bytes of entry text.

  Each hit, in rank order, is one of:

    * whole - its `content` is the full text, when that fits the budget that
      is still available.
    * an excerpt - `content` holds up to #{@excerpt_chars} characters and the hit
      carries `"content_truncated" => true`, `"content_chars"` (the full
      length) and `"content_from_char"` (the 0-based offset of the excerpt),
      the keys and the window of the upkeep worklist (`excerpt/2`). The
      window starts #{@excerpt_lead} characters before the first place where a query
      term starts a word, compared without regard to case. The terms are the
      ones the search itself uses; of a term joined by underscores, the
      first #{@search_term_parts} parts are looked for. When none is found as written,
      which happens because the search also matches other word forms and
      ignores diacritics, the window starts at 0.
    * not returned - not even its excerpt fits. Its id is listed, in rank
      order, under `"not_returned"`. The key is present only when it is not
      empty. A shorter hit further down the ranking can still be returned.

  A hit of at most #{@excerpt_chars} characters is never cut, unless its few
  characters hold more than #{@bytes_per_char * @excerpt_chars} bytes.

  Guarantee. Each of the first #{@search_assured_hits} hits comes with at least an excerpt:
  while the hits are walked, the size of an excerpt is held back for every
  later hit among those #{@search_assured_hits}, and a hit is returned whole only when
  its text fits the budget without that reserve.
  """
  @spec search_bounded(String.t(), String.t(), term()) :: map()
  def search_bounded(agent, query, limit \\ @search_default_limit)
      when is_binary(agent) and is_binary(query) do
    limit =
      if is_integer(limit) and limit > 0,
        do: min(limit, @search_max_limit),
        else: @search_default_limit

    {results, not_returned} =
      agent
      |> search(query, limit)
      |> Enum.map(&{&1, text_size(&1["content"])})
      |> within_search_budget(term_match_char(query))

    put_non_empty(%{"results" => results}, "not_returned", not_returned)
  end

  # Walks measured hits in rank order and decides for each one whether it is
  # returned whole, as an excerpt or not at all. Returns `{results, ids of the
  # hits left out}`, both in rank order.
  #
  # An excerpt of a hit of size s has at most min(s, @excerpt_chars) in size;
  # call that e. `left` is the budget not yet handed out and `reserve` is the
  # sum of e over the assured hits that come after the current one.
  #
  # Invariant: before an assured hit is decided, left >= e + reserve.
  #   * Start: left is the budget and e + reserve is the sum of e over at most
  #     @search_assured_hits hits, each at most @excerpt_chars. The budget is at
  #     least @search_assured_hits * @excerpt_chars by the definition of
  #     @search_assured_hits.
  #   * Whole: taken only when s <= left - reserve, so left - s >= reserve.
  #   * Excerpt: left - e >= reserve by the invariant itself.
  #   In both cases the new left covers the next hit's e plus its reserve.
  #
  # So an assured hit always gets at least its excerpt, and an assured hit of
  # at most @excerpt_chars in size (s == e) is always whole. Past the assured
  # hits the reserve is 0 and a hit gets what is left. Sizes are `text_size/1`
  # sizes, which bound characters and, times @bytes_per_char, bytes; the
  # handed-out sizes sum to at most the budget, so both bounds hold.
  defp within_search_budget(measured, match_char) do
    reserve =
      measured |> Enum.take(@search_assured_hits) |> Enum.map(&excerpt_size/1) |> Enum.sum()

    {results, left_out, _left, _reserve} =
      measured
      |> Enum.with_index()
      |> Enum.reduce({[], [], @get_content_budget, reserve}, fn
        {{hit, {_chars, size}} = hit_size, index}, {results, left_out, left, reserve} ->
          cut = excerpt_size(hit_size)
          reserve = if index < @search_assured_hits, do: reserve - cut, else: 0

          cond do
            size <= left - reserve ->
              {[hit | results], left_out, left - size, reserve}

            cut <= left ->
              {[excerpt(hit_size, match_char) | results], left_out, left - cut, reserve}

            true ->
              {results, [hit["id"] | left_out], left, reserve}
          end
      end)

    {Enum.reverse(results), Enum.reverse(left_out)}
  end

  defp excerpt_size({_hit, {_chars, size}}), do: min(size, @excerpt_chars)

  # Where a query term first starts a word in a text, as the `match_char`
  # function of `excerpt/2`. The terms are those of `sanitize_fts/1`, which hold
  # letters, digits and underscores only; they are escaped all the same. The
  # tokenizer of the index splits at every character that is neither a letter
  # nor a digit and keeps a combining mark with the letter before it. So a
  # word starts where none of the three precedes, and an underscore inside a
  # term stands for a run of separators. Only the first @search_term_parts
  # parts of such a term go into the expression, which bounds it at 16 terms
  # of @search_term_parts parts each. A query without a usable term, or one
  # whose expression cannot be compiled, finds nothing.
  defp term_match_char(query) do
    patterns =
      query
      |> fts_terms()
      |> Enum.map(fn term ->
        term
        |> String.split("_", trim: true)
        |> Enum.take(@search_term_parts)
        |> Enum.map_join("[^\\p{L}\\p{N}]+", &Regex.escape/1)
      end)
      |> Enum.reject(&(&1 == ""))

    with [_ | _] <- patterns,
         source = "(?<![\\p{L}\\p{N}\\p{M}])(?:" <> Enum.join(patterns, "|") <> ")",
         {:ok, regex} <- Regex.compile(source, "iu") do
      &first_match_char(regex, &1)
    else
      _ -> fn _content -> nil end
    end
  end

  @doc """
  Entries across ALL agents whose creation instant falls within the LOCAL-day
  window [from, to] (inclusive, YYYY-MM-DD in LOCAL_TZ), oldest first. Filters
  on `created_at` (UTC) — NOT the row's `log_date`, which SQLite stamps with
  the UTC date at write time, so a late-evening local entry (00:30 Berlin =
  22:30 UTC the previous day) would land on the wrong day. Matches the zettel
  source's window semantics. Powers cross-context day reads (`Mcp.Timeline`).
  """
  @spec entries_between(String.t(), String.t(), integer()) :: [map()]
  def entries_between(from, to, limit \\ 100) when is_binary(from) and is_binary(to) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 100

    with {:ok, from_date} <- Date.from_iso8601(from),
         {:ok, to_date} <- Date.from_iso8601(to) do
      %{rows: rows} =
        Repo.query!(
          """
          SELECT id, agent, content, created_at, log_date FROM log_entries
          WHERE created_at >= ? AND created_at < ?
          ORDER BY created_at ASC
          LIMIT ?
          """,
          [local_day_start_utc(from_date), local_day_start_utc(Date.add(to_date, 1)), limit]
        )

      rows
      |> Enum.map(fn [id, agent, content, created_at, log_date] ->
        %{
          "id" => id,
          "agent" => agent,
          "content" => content,
          "created_at" => created_at,
          "log_date" => log_date
        }
      end)
      |> annotate()
    else
      _ -> []
    end
  end

  # UTC instant of local midnight for `date`, in SQLite's datetime format
  # ("YYYY-MM-DD HH:MM:SS") so it string-compares against the created_at
  # column's `datetime('now')` default.
  defp local_day_start_utc(date) do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    DateTime.new!(date, ~T[00:00:00], tz)
    |> DateTime.shift_zone!("Etc/UTC")
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end

  @doc "FTS search across ALL agents' logbook entries (powers the federated knowledge search)."
  @spec search_all(String.t(), integer()) :: [map()]
  def search_all(query, limit \\ 20) when is_binary(query) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 20

    case sanitize_fts(query) do
      nil ->
        []

      fts ->
        %{rows: rows} =
          Repo.query!(
            """
            SELECT le.id, le.content, le.created_at, le.log_date, le.agent
            FROM log_entries_fts fts
            JOIN log_entries le ON le.id = fts.rowid
            WHERE log_entries_fts MATCH ?
            ORDER BY #{@fully_corrected_sql} ASC, bm25(log_entries_fts) ASC, le.log_date DESC
            LIMIT ?
            """,
            [fts, limit]
          )

        rows
        |> Enum.map(fn [id, content, created_at, log_date, agent] ->
          %{
            "id" => id,
            "content" => content,
            "created_at" => created_at,
            "log_date" => log_date,
            "agent" => agent
          }
        end)
        |> annotate()
    end
  end

  # Port of the earlier server's sanitizeFts5Query: <=16 tokens, strip non-word chars,
  # prefix-match each. Returns nil when nothing usable remains. Each term is
  # written as a quoted string, so that AND, OR and NOT are searched as words
  # and not read as operators. A term holds letters, digits and underscores
  # only, so nothing in it needs escaping.
  defp sanitize_fts(input) do
    case fts_terms(input) do
      [] -> nil
      terms -> Enum.map_join(terms, " ", &("\"" <> &1 <> "\"*"))
    end
  end

  # The search terms of a query, without the prefix marker.
  defp fts_terms(input) do
    input
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(16)
    |> Enum.map(&String.replace(&1, ~r/[^\p{L}\p{N}_]/u, ""))
    |> Enum.reject(&(&1 == ""))
  end

  # ── recent reads ─────────────────────────────────────────────────────────────

  # Newest first. `id DESC` only breaks ties between entries written in the same
  # second, which keeps a capped read deterministic.
  defp recent_entries(agent, days, limit) do
    days = if is_integer(days) and days > 0, do: days, else: 7
    {limit_sql, limit_params} = if limit, do: {"LIMIT ?", [limit]}, else: {"", []}

    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, content, created_at, log_date FROM log_entries
        WHERE agent = ? AND log_date >= date('now', '-' || ? || ' days')
        ORDER BY log_date DESC, created_at DESC, id DESC
        #{limit_sql}
        """,
        [agent, days | limit_params]
      )

    Enum.map(rows, fn [id, content, created_at, log_date] ->
      %{"id" => id, "content" => content, "created_at" => created_at, "log_date" => log_date}
    end)
  end

  defp group_by_date(entries) do
    entries
    |> Enum.group_by(& &1["log_date"])
    |> Enum.map(fn {date, day_entries} ->
      %{"date" => date, "entries" => Enum.map(day_entries, &Map.delete(&1, "log_date"))}
    end)
    |> Enum.sort_by(& &1["date"], :desc)
  end

  # ── link writes ──────────────────────────────────────────────────────────────

  defp list_opt(nil), do: []
  defp list_opt(list) when is_list(list), do: list
  defp list_opt(other), do: [other]

  defp link_request(relation, %{} = item),
    do: %{relation: relation, to: field(item, :entry_id), quote: field(item, :quote)}

  defp link_request(relation, item), do: %{relation: relation, to: item, quote: nil}

  # Key presence, not truthiness: a supplied `false` must reach validation
  # instead of reading as an omitted field.
  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  # Validates one link and stores it. Returns `{:ok, link}` or
  # `{:error, rejection}`; never raises for caller-supplied values.
  defp apply_link(agent, from_id, %{relation: relation} = request, recorded_by) do
    with {:ok, to_id} <- entry_id(request.to),
         {:ok, span} <- quoted_span(relation, request.quote),
         :ok <- distinct_entries(from_id, to_id),
         {:ok, target_content} <- fetch_entry(agent, to_id, "target_not_found"),
         :ok <- earlier(from_id, to_id),
         :ok <- verbatim(target_content, span),
         {:ok, link} <- store_link(from_id, to_id, relation, span, recorded_by) do
      {:ok, link}
    else
      {:error, reason} -> {:error, rejection(request, reason)}
    end
  end

  defp relation(relation) when relation in @relations, do: {:ok, relation}
  defp relation(_relation), do: {:error, "invalid_relation"}

  # Bounded to the SQLite integer range: a larger id can name no entry, and
  # binding it would raise inside the write transaction.
  defp entry_id(id) when is_integer(id) and id > 0 and id <= @max_entry_id, do: {:ok, id}

  defp entry_id(id) when is_binary(id) do
    case Integer.parse(String.trim(id)) do
      {parsed, ""} -> entry_id(parsed)
      _ -> {:error, "invalid_link"}
    end
  end

  defp entry_id(_id), do: {:error, "invalid_link"}

  defp quoted_span(_relation, nil), do: {:ok, nil}
  defp quoted_span("resolves", _span), do: {:error, "quote_not_supported"}

  defp quoted_span("corrects", span) when is_binary(span) do
    case String.trim(span) do
      "" ->
        {:error, "quote_empty"}

      text ->
        if String.length(text) > @max_quote, do: {:error, "quote_too_long"}, else: {:ok, text}
    end
  end

  defp quoted_span("corrects", _span), do: {:error, "invalid_link"}

  defp distinct_entries(id, id), do: {:error, "self_link"}
  defp distinct_entries(_from_id, _to_id), do: :ok

  defp earlier(from_id, to_id) when to_id < from_id, do: :ok
  defp earlier(_from_id, _to_id), do: {:error, "target_not_earlier"}

  defp fetch_entry(agent, id, missing_reason) do
    case Repo.query!("SELECT agent, content FROM log_entries WHERE id = ?", [id]) do
      %{rows: [[^agent, content]]} -> {:ok, content}
      %{rows: [[_other_agent, _content]]} -> {:error, "different_agent"}
      _ -> {:error, missing_reason}
    end
  end

  defp verbatim(_content, nil), do: :ok

  defp verbatim(content, span) do
    if String.contains?(content, span), do: :ok, else: {:error, "quote_not_found"}
  end

  # A repeated link is a success, not an error: the unique conflict is ignored
  # and the STORED row is what gets reported. A stored whole-entry link (no
  # quote) covers any later quote. A stored quoted link cannot also carry
  # another span or the whole entry, and link rows are never changed, so that
  # request is reported as `already_linked` instead of being dropped silently.
  defp store_link(from_id, to_id, relation, span, recorded_by) do
    Repo.query!(
      """
      INSERT INTO log_entry_links (from_entry_id, to_entry_id, relation, quote, recorded_by)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT (from_entry_id, to_entry_id, relation) DO NOTHING
      """,
      [from_id, to_id, relation, span, recorded_by]
    )

    %{rows: [[stored_span]]} =
      Repo.query!(
        "SELECT quote FROM log_entry_links WHERE from_entry_id = ? AND to_entry_id = ? AND relation = ?",
        [from_id, to_id, relation]
      )

    if stored_span in [nil, span] do
      {:ok, put_present(%{"relation" => relation, "entry_id" => to_id}, "quote", stored_span)}
    else
      {:error, "already_linked"}
    end
  end

  # Only the relation, the reason and (when it is a plain id) the entry id are
  # echoed; free text such as a rejected quote never is.
  defp rejection(%{relation: relation, to: to}, reason) do
    base = %{"relation" => relation, "reason" => reason}

    case entry_id(to) do
      {:ok, id} -> Map.put(base, "entry_id", id)
      _ -> base
    end
  end

  defp put_link_outcomes(entry, outcomes) do
    links = for {:ok, link} <- outcomes, uniq: true, do: link
    rejected = for {:error, rejection} <- outcomes, do: rejection

    entry
    |> put_non_empty("links", links)
    |> put_non_empty("rejected_links", rejected)
  end

  # ── provenance ───────────────────────────────────────────────────────────────

  # `Mcp.Observation.caller/1` reports a missing subject as "unknown".
  defp caller_identity(%{} = caller) do
    %{
      connection_id: identity(caller["connection_id"]),
      subject: identity(caller["recorded_by"])
    }
  end

  defp caller_identity(_caller), do: %{connection_id: nil, subject: nil}

  defp identity(value) when is_binary(value) and value not in ["", "unknown"], do: value
  defp identity(_value), do: nil

  defp put_provenance(_entry_id, %{connection_id: nil, subject: nil}), do: :ok

  defp put_provenance(entry_id, %{connection_id: connection_id, subject: subject}) do
    Repo.query!(
      """
      INSERT INTO log_entry_provenance (entry_id, connection_id, subject) VALUES (?, ?, ?)
      ON CONFLICT (entry_id) DO NOTHING
      """,
      [entry_id, connection_id, subject]
    )

    :ok
  end

  # ── read-side annotation ─────────────────────────────────────────────────────

  # One links query for all returned ids, never one per entry. Keys are added
  # only when non-empty so unlinked entries keep their compact shape.
  @doc false
  @spec annotate([map()]) :: [map()]
  def annotate([]), do: []

  def annotate(entries) do
    ids = Jason.encode!(Enum.map(entries, & &1["id"]))

    %{rows: rows} =
      Repo.query!(
        """
        SELECT l.from_entry_id, l.to_entry_id, l.relation, l.quote, f.created_at
        FROM log_entry_links l
        JOIN log_entries f ON f.id = l.from_entry_id
        WHERE l.to_entry_id IN (SELECT value FROM json_each(?))
           OR l.from_entry_id IN (SELECT value FROM json_each(?))
        ORDER BY l.from_entry_id ASC, l.id ASC
        """,
        [ids, ids]
      )

    incoming = Enum.group_by(rows, fn [_from, to | _] -> to end)
    outgoing = Enum.group_by(rows, fn [from | _] -> from end)

    Enum.map(entries, fn entry ->
      entry
      |> put_incoming(Map.get(incoming, entry["id"], []))
      |> put_outgoing(Map.get(outgoing, entry["id"], []))
    end)
  end

  defp put_incoming(entry, rows) do
    corrected_by =
      for [from, _to, "corrects", span, created_at] <- rows,
          do: put_present(%{"id" => from, "created_at" => created_at}, "quote", span)

    resolved_by =
      for [from, _to, "resolves", _span, created_at] <- rows,
          do: %{"id" => from, "created_at" => created_at}

    entry
    |> put_non_empty("corrected_by", corrected_by)
    |> put_present("corrected", corrected(corrected_by))
    |> put_non_empty("resolved_by", resolved_by)
  end

  defp put_outgoing(entry, rows) do
    entry
    |> put_non_empty("corrects", for([_from, to, "corrects" | _] <- rows, do: to))
    |> put_non_empty("resolves", for([_from, to, "resolves" | _] <- rows, do: to))
  end

  defp corrected([]), do: nil

  defp corrected(corrected_by) do
    if Enum.all?(corrected_by, &Map.has_key?(&1, "quote")), do: "partial", else: "full"
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp put_non_empty(map, _key, []), do: map
  defp put_non_empty(map, key, list), do: Map.put(map, key, list)

  # ── correction nudge ─────────────────────────────────────────────────────────

  defp put_nudge(entry, _agent, _content, [_ | _], _snippets?), do: entry

  defp put_nudge(entry, agent, content, [], snippets?) do
    case correction_candidates(agent, entry["id"], content) do
      [] ->
        entry

      candidates ->
        candidates =
          if snippets?, do: candidates, else: Enum.map(candidates, &Map.delete(&1, "snippet"))

        Map.put(entry, "possible_correction", %{"hint" => @nudge_hint, "candidates" => candidates})
    end
  end

  # A hint only: any failure (odd text, FTS syntax, storage) yields no
  # candidates and never reaches the caller, whose entry is already committed.
  # Candidates are earlier entries of the same agent, never another agent's.
  @doc false
  @spec correction_candidates(String.t(), pos_integer(), String.t()) :: [map()]
  def correction_candidates(agent, entry_id, content) do
    with true <- Regex.match?(@correction_lexicon, content),
         [_ | _] = tokens <- distinctive_tokens(content) do
      %{rows: rows} =
        Repo.query!(
          """
          SELECT le.id, le.log_date, snippet(log_entries_fts, 0, '', '', ' ... ', 32)
          FROM log_entries_fts fts
          JOIN log_entries le ON le.id = fts.rowid
          WHERE log_entries_fts MATCH ? AND le.agent = ? AND le.id < ?
          ORDER BY bm25(log_entries_fts) ASC, le.id DESC
          LIMIT ?
          """,
          [Enum.map_join(tokens, " OR ", &~s("#{&1}"*)), agent, entry_id, @nudge_candidates]
        )

      Enum.map(rows, fn [id, log_date, snippet] ->
        %{"id" => id, "log_date" => log_date, "snippet" => nudge_snippet(snippet)}
      end)
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  # The existing sanitizer ANDs every token, which a long entry almost never
  # satisfies. The nudge instead ORs a bounded set of the longest distinct
  # subject tokens; tokens are letters and digits only, so quoting them is safe.
  defp distinctive_tokens(content) do
    content
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.uniq()
    |> Enum.filter(fn token ->
      String.length(token) >= @nudge_token_min and String.match?(token, ~r/\p{L}/u) and
        not MapSet.member?(@nudge_stopwords, token) and
        not Regex.match?(@correction_lexicon, token)
    end)
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.take(@nudge_token_count)
  end

  defp nudge_snippet(text) do
    text = text |> to_string() |> String.replace(~r/\s+/u, " ") |> String.trim()

    case text_size(text) do
      {_chars, size} when size > @nudge_snippet_max ->
        {part, _chars, _omitted} = text_part(text, 0, @nudge_snippet_max - 3)
        part <> "..."

      _ ->
        text
    end
  end
end
