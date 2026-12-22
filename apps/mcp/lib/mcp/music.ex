defmodule Mcp.Music do
  @moduledoc """
  Durable local archive for completed Last.fm scrobbles.

  Last.fm does not expose a scrobble ID and can return indistinguishable plays
  in the same second. The archive therefore models a fetched window as a
  multiset: a fingerprint identifies `(timestamp, artist, track)` and an
  occurrence number preserves every repeated member. The database's integer
  `id` remains the stable local surrogate when a complete window is fetched
  again.

  `reconcile_window/3` must only be called with a complete half-open UTC window
  (`from_s <= timestamp < to_s`). It atomically inserts/updates the fetched
  multiset and removes local rows no longer present in that window.
  """

  import Ecto.Query

  alias Mcp.Music.{Scrobble, SyncState}
  alias Mcp.Repos.Music, as: Repo

  @source "lastfm"
  @default_limit 50
  @max_limit 200
  @sync_fields ~w(
    username status from_s to_s cursor_s target_s cutoff_s next_page total_pages total rows_imported
    pages_processed consecutive_errors last_row_count last_run_at last_success_at last_error started_at
    completed_at metadata
  )a
  @replace_fields ~w(
    scrobbled_at_uts scrobbled_at local_date artist_name artist_mbid track_name
    track_mbid album_name album_mbid track_url loved raw_payload updated_at
  )a

  @type reconciliation_stats :: %{
          received: non_neg_integer(),
          inserted: non_neg_integer(),
          updated: non_neg_integer(),
          deleted: non_neg_integer(),
          stored: non_neg_integer()
        }

  @doc """
  Atomically reconcile one complete half-open UTC window `[from_s, to_s)`.

  Track maps accept `played_at`, `uts`, or `scrobbled_at_uts`,
  `artist_name`/`artist`, and `track_name`/`name`/`track`. Album, MBID, URL and
  loved fields are optional.
  `raw_payload` may contain the original response item; otherwise the complete
  supplied map is retained as JSON.
  """
  @spec reconcile_window([map()], integer(), integer()) ::
          {:ok, reconciliation_stats()} | {:error, term()}
  def reconcile_window(tracks, from_s, to_s)
      when is_list(tracks) and is_integer(from_s) and is_integer(to_s) and from_s <= to_s do
    with {:ok, normalized} <- normalize_tracks(tracks),
         :ok <- validate_window(normalized, from_s, to_s) do
      rows = assign_occurrences(normalized)

      Repo.transaction(
        fn -> reconcile_rows(rows, from_s, to_s) end,
        mode: :immediate
      )
    end
  end

  def reconcile_window(_, _, _), do: {:error, :invalid_window}

  @doc "Keyword-bound variant used by callers that keep bounds in an options list."
  def reconcile_window(tracks, opts) when is_list(opts) do
    reconcile_window(tracks, Keyword.fetch!(opts, :from_s), Keyword.fetch!(opts, :to_s))
  end

  @doc "Compatibility alias with bounds first."
  def reconcile_scrobbles(from_s, to_s, tracks),
    do: reconcile_window(tracks, from_s, to_s)

  defp reconcile_rows(rows, from_s, to_s) do
    existing =
      from(s in Scrobble,
        where:
          s.source == @source and s.scrobbled_at_uts >= ^from_s and
            s.scrobbled_at_uts < ^to_s,
        select: {s.id, s.event_fingerprint, s.occurrence}
      )
      |> Repo.all()

    existing_keys =
      existing
      |> Enum.map(fn {_id, fingerprint, occurrence} -> {fingerprint, occurrence} end)
      |> MapSet.new()

    incoming_keys =
      rows
      |> Enum.map(&{&1.event_fingerprint, &1.occurrence})
      |> MapSet.new()

    stale_ids =
      for {id, fingerprint, occurrence} <- existing,
          not MapSet.member?(incoming_keys, {fingerprint, occurrence}),
          do: id

    delete_ids(stale_ids)
    insert_rows(rows)

    updated = MapSet.intersection(existing_keys, incoming_keys) |> MapSet.size()
    inserted = MapSet.difference(incoming_keys, existing_keys) |> MapSet.size()

    %{
      received: length(rows),
      inserted: inserted,
      updated: updated,
      deleted: length(stale_ids),
      stored: MapSet.size(incoming_keys)
    }
  end

  defp delete_ids([]), do: :ok

  defp delete_ids(ids) do
    ids
    |> Enum.chunk_every(500)
    |> Enum.each(fn chunk ->
      Repo.delete_all(from(s in Scrobble, where: s.id in ^chunk))
    end)
  end

  defp insert_rows([]), do: {0, nil}

  defp insert_rows(rows) do
    Repo.insert_all(Scrobble, rows,
      on_conflict: {:replace, @replace_fields},
      conflict_target: [:source, :event_fingerprint, :occurrence]
    )
  end

  # ── durable synchronization state ───────────────────────────────────────────

  @doc "Return the durable ledger row for a synchronization kind, if present."
  @spec get_sync_state(String.t() | atom()) :: SyncState.t() | nil
  def get_sync_state(kind), do: Repo.get(SyncState, to_string(kind))

  @doc "Partially upsert a synchronization ledger row."
  @spec put_sync_state(String.t() | atom(), map() | keyword()) ::
          {:ok, SyncState.t()} | {:error, Ecto.Changeset.t()}
  def put_sync_state(kind, attrs) when is_map(attrs) or is_list(attrs) do
    fields = sync_fields(attrs) |> Map.put(:updated_at, now_ms())
    row = struct(SyncState, Map.put(fields, :kind, to_string(kind)))

    Repo.insert(row,
      on_conflict: {:replace, Map.keys(fields)},
      conflict_target: :kind,
      returning: true
    )
  end

  @doc "Record a synchronization outcome; defaults `last_run_at` to now."
  def record_sync(kind, attrs) when is_map(attrs) or is_list(attrs) do
    attrs = attrs |> Map.new() |> Map.put_new(:last_run_at, now_ms())
    put_sync_state(kind, attrs)
  end

  @doc "The historical-import checkpoint, or nil before an import is started."
  def backfill_state, do: get_sync_state("backfill")

  @doc "Idempotently start the one fixed-cutoff historical import."
  def begin_backfill(cutoff_s, attrs \\ %{})

  def begin_backfill(cutoff_s, attrs)
      when is_integer(cutoff_s) and cutoff_s >= 0 and (is_map(attrs) or is_list(attrs)) do
    Repo.transaction(
      fn ->
        case backfill_state() do
          nil ->
            {:ok, state} =
              put_sync_state("backfill", %{
                status: "running",
                username: option(attrs, :username),
                cutoff_s: cutoff_s,
                target_s: cutoff_s,
                next_page: 1,
                rows_imported: 0,
                consecutive_errors: 0,
                started_at: now_ms(),
                last_error: nil
              })

            state

          %SyncState{cutoff_s: ^cutoff_s} = state ->
            state

          %SyncState{cutoff_s: existing} ->
            Repo.rollback({:cutoff_mismatch, existing, cutoff_s})
        end
      end,
      mode: :immediate
    )
  end

  def begin_backfill(_, _), do: {:error, :invalid_cutoff}

  @doc "Alias emphasizing that starting an existing fixed-cutoff import is harmless."
  def ensure_backfill(cutoff_s), do: begin_backfill(cutoff_s)

  @doc """
  Atomically persist one fixed-cutoff historical page and advance its checkpoint.

  `meta` requires `cutoff_s` and `page`; it may also provide `next_page`,
  `total_pages`, `total`, JSON-encodable `metadata`, and `complete: true` for the
  terminal page. Terminal completion is committed in the same transaction as
  that page. Replaying a page older than the durable `next_page` is a no-op.
  Skipping ahead is rejected.
  """
  def commit_backfill_page(tracks, meta) when is_list(tracks) and is_map(meta) do
    with {:ok, normalized} <- normalize_tracks(tracks),
         {:ok, page} <- required_non_negative_integer(meta, :page, positive: true),
         {:ok, cutoff_s} <- required_non_negative_integer(meta, :cutoff_s) do
      Repo.transaction(
        fn -> commit_backfill_rows(normalized, meta, page, cutoff_s) end,
        mode: :immediate
      )
    end
  end

  def commit_backfill_page(_, _), do: {:error, :invalid_backfill_page}

  defp commit_backfill_rows(rows, meta, page, cutoff_s) do
    state = backfill_state() || Repo.rollback(:backfill_not_started)

    cond do
      state.cutoff_s != cutoff_s ->
        Repo.rollback({:cutoff_mismatch, state.cutoff_s, cutoff_s})

      state.status == "complete" ->
        %{status: :already_complete, page: page, stored: 0, state: state}

      page < state.next_page ->
        %{status: :already_committed, page: page, stored: 0, state: state}

      page > state.next_page ->
        Repo.rollback({:unexpected_page, state.next_page, page})

      Enum.any?(rows, &(&1.scrobbled_at_uts >= cutoff_s)) ->
        Repo.rollback(:track_after_backfill_cutoff)

      true ->
        offsets = max_occurrences(rows)
        rows = assign_occurrences(rows, offsets)
        insert_rows(rows)

        now = now_ms()
        complete? = option(meta, :complete) == true
        cursor_s = rows |> Enum.map(& &1.scrobbled_at_uts) |> min_or(state.cursor_s)
        next_page = option(meta, :next_page) || page + 1

        state_attrs = %{
          status: if(complete?, do: "complete", else: "running"),
          cursor_s: cursor_s,
          target_s: cutoff_s,
          cutoff_s: cutoff_s,
          next_page: next_page,
          total_pages: option(meta, :total_pages) || state.total_pages,
          total: option(meta, :total) || state.total,
          rows_imported: (state.rows_imported || 0) + length(rows),
          consecutive_errors: 0,
          last_row_count: length(rows),
          last_run_at: now,
          last_success_at: now,
          last_error: nil,
          metadata: option(meta, :metadata)
        }

        state_attrs =
          if complete?, do: Map.put(state_attrs, :completed_at, now), else: state_attrs

        {:ok, next_state} =
          put_sync_state("backfill", state_attrs)

        %{status: :committed, page: page, stored: length(rows), state: next_state}
    end
  end

  @doc "Mark the historical import complete while retaining its final checkpoint."
  def complete_backfill(attrs \\ %{}) when is_map(attrs) or is_list(attrs) do
    now = now_ms()

    attrs =
      attrs
      |> Map.new()
      |> Map.merge(%{
        status: "complete",
        consecutive_errors: 0,
        completed_at: now,
        last_run_at: now,
        last_success_at: now,
        last_error: nil
      })

    put_sync_state("backfill", attrs)
  end

  # ── archive reads ───────────────────────────────────────────────────────────

  @doc """
  List one newest-first keyset page.

  Options accept `from_s`/`to_s` (half-open UTC seconds), `from_date`/`to_date`
  (inclusive local dates), `limit` (1..200), the previous `cursor`, and
  `include_raw`. Returns `{:ok, %{scrobbles: [...], next_cursor: ...}}`.
  """
  def list_scrobbles(opts \\ %{}) when is_map(opts) or is_list(opts) do
    with {:ok, from_date} <- optional_date(option(opts, :from_date)),
         {:ok, to_date} <- optional_date(option(opts, :to_date)),
         :ok <- validate_date_order(from_date, to_date),
         {:ok, cursor} <- decode_cursor(option(opts, :cursor)) do
      limit = bounded_limit(option(opts, :limit))

      query =
        from(s in Scrobble,
          where: s.source == @source,
          order_by: [desc: s.scrobbled_at_uts, desc: s.id],
          limit: ^(limit + 1)
        )
        |> maybe_from_s(option(opts, :from_s))
        |> maybe_to_s(option(opts, :to_s))
        |> maybe_from_date(from_date)
        |> maybe_to_date(to_date)
        |> maybe_after_cursor(cursor)

      results = Repo.all(query)
      shown = Enum.take(results, limit)

      next_cursor =
        if length(results) > limit do
          shown |> List.last() |> encode_cursor()
        end

      {:ok,
       %{
         scrobbles: Enum.map(shown, &shape_scrobble(&1, option(opts, :include_raw) == true)),
         next_cursor: next_cursor
       }}
    end
  end

  @doc "Per-local-day listening aggregates over an inclusive date range."
  def daily_summaries(from_date, to_date) do
    with {:ok, from} <- required_date(from_date),
         {:ok, to} <- required_date(to_date),
         :ok <- validate_date_order(from, to) do
      %{rows: rows} =
        Repo.query!(
          """
          SELECT local_date,
                 COUNT(*) AS scrobbles,
                 COUNT(DISTINCT artist_name) AS unique_artists,
                 COUNT(DISTINCT artist_name || char(31) || track_name) AS unique_tracks,
                 MIN(scrobbled_at_uts) AS first_scrobble_uts,
                 MAX(scrobbled_at_uts) AS last_scrobble_uts
          FROM scrobbles
          WHERE source = ? AND local_date >= ? AND local_date <= ?
          GROUP BY local_date
          ORDER BY local_date ASC
          """,
          [@source, Date.to_iso8601(from), Date.to_iso8601(to)]
        )

      {:ok,
       Enum.map(rows, fn [date, count, artists, tracks, first_uts, last_uts] ->
         %{
           date: date,
           scrobbles: count,
           unique_artists: artists,
           unique_tracks: tracks,
           first_scrobble_uts: first_uts,
           last_scrobble_uts: last_uts
         }
       end)}
    end
  end

  @doc "Top artists, tracks, or albums over an inclusive local-date range."
  def top_items(kind, from_date, to_date, limit \\ 20)

  def top_items(kind, from_date, to_date, limit)
      when kind in [:artist, "artist", :track, "track", :album, "album"] do
    with {:ok, from} <- required_date(from_date),
         {:ok, to} <- required_date(to_date),
         :ok <- validate_date_order(from, to) do
      limit = bounded_limit(limit)
      {select, present, group_by, shape} = top_item_query(kind)

      %{rows: rows} =
        Repo.query!(
          """
          SELECT #{select}, COUNT(*) AS scrobbles, MAX(scrobbled_at_uts) AS last_scrobble_uts
          FROM scrobbles
          WHERE source = ? AND local_date >= ? AND local_date <= ? #{present}
          GROUP BY #{group_by}
          ORDER BY scrobbles DESC, last_scrobble_uts DESC
          LIMIT ?
          """,
          [@source, Date.to_iso8601(from), Date.to_iso8601(to), limit]
        )

      {:ok, Enum.map(rows, shape)}
    end
  end

  def top_items(_, _, _, _), do: {:error, :invalid_item_kind}

  @doc "Archive count and oldest/newest completed-scrobble timestamps."
  def library_stats do
    %{rows: [[count, earliest, latest]]} =
      Repo.query!(
        """
        SELECT COUNT(*), MIN(scrobbled_at_uts), MAX(scrobbled_at_uts)
        FROM scrobbles WHERE source = ?
        """,
        [@source]
      )

    %{
      scrobble_count: count,
      earliest_scrobbled_at_uts: earliest,
      latest_scrobbled_at_uts: latest,
      earliest_scrobbled_at: iso8601(earliest),
      latest_scrobbled_at: iso8601(latest)
    }
  end

  @doc "String-keyed alias suitable for tool response shaping."
  def coverage do
    stats = library_stats()

    %{
      "scrobble_count" => stats.scrobble_count,
      "oldest_scrobbled_at_uts" => stats.earliest_scrobbled_at_uts,
      "newest_scrobbled_at_uts" => stats.latest_scrobbled_at_uts,
      "oldest_scrobbled_at" => stats.earliest_scrobbled_at,
      "newest_scrobbled_at" => stats.latest_scrobbled_at
    }
  end

  # ── normalization and query helpers ─────────────────────────────────────────

  defp normalize_tracks(tracks) do
    tracks
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {track, index}, {:ok, acc} ->
      case normalize_track(track) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_track, index, reason}}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp normalize_track(track) when is_map(track) do
    uts =
      option(track, :scrobbled_at_uts) || option(track, :played_at) || option(track, :uts) ||
        nested_option(track, :date, :uts)

    artist_value = option(track, :artist_name) || option(track, :artist)
    track_value = option(track, :track_name) || option(track, :name) || option(track, :track)
    album_value = option(track, :album_name) || option(track, :album)

    with {:ok, uts} <- integer_value(uts),
         true <- uts >= 0 || {:error, :invalid_timestamp},
         {:ok, artist_name} <- required_text(artist_value),
         {:ok, track_name} <- required_text(track_value) do
      scrobbled_at = DateTime.from_unix!(uts)
      now = now_ms()

      {:ok,
       %{
         source: @source,
         event_fingerprint: fingerprint(uts, artist_name, track_name),
         scrobbled_at_uts: uts,
         scrobbled_at: scrobbled_at,
         local_date: local_date(scrobbled_at),
         artist_name: artist_name,
         artist_mbid:
           nullable_text(option(track, :artist_mbid) || nested_text(artist_value, :mbid)),
         track_name: track_name,
         track_mbid: nullable_text(option(track, :track_mbid) || option(track, :mbid)),
         album_name: nullable_text(album_value),
         album_mbid: nullable_text(option(track, :album_mbid) || nested_text(album_value, :mbid)),
         track_url: nullable_text(option(track, :track_url) || option(track, :url)),
         loved: boolean_value(option(track, :loved)),
         raw_payload: raw_payload(track),
         created_at: now,
         updated_at: now
       }}
    else
      {:error, reason} -> {:error, reason}
    end
  rescue
    ArgumentError -> {:error, :invalid_timestamp}
  end

  defp normalize_track(_), do: {:error, :not_a_map}

  defp assign_occurrences(rows, initial \\ %{}) do
    {rows, _counts} =
      Enum.map_reduce(rows, initial, fn row, counts ->
        occurrence = Map.get(counts, row.event_fingerprint, 0) + 1

        {Map.put(row, :occurrence, occurrence),
         Map.put(counts, row.event_fingerprint, occurrence)}
      end)

    rows
  end

  defp max_occurrences([]), do: %{}

  defp max_occurrences(rows) do
    fingerprints = rows |> Enum.map(& &1.event_fingerprint) |> Enum.uniq()

    from(s in Scrobble,
      where: s.source == @source and s.event_fingerprint in ^fingerprints,
      group_by: s.event_fingerprint,
      select: {s.event_fingerprint, max(s.occurrence)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp validate_window(rows, from_s, to_s) do
    case Enum.find(rows, &(&1.scrobbled_at_uts < from_s or &1.scrobbled_at_uts >= to_s)) do
      nil -> :ok
      row -> {:error, {:track_outside_window, row.scrobbled_at_uts}}
    end
  end

  defp fingerprint(uts, artist, track) do
    Jason.encode!([1, @source, uts, artist, track])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp local_date(datetime) do
    datetime
    |> DateTime.shift_zone!(Application.get_env(:mcp, :local_tz, "Etc/UTC"))
    |> DateTime.to_date()
  end

  defp raw_payload(track) do
    case option(track, :raw_payload) do
      nil -> Jason.encode!(track)
      value when is_binary(value) -> value
      value -> Jason.encode!(value)
    end
  end

  defp required_text(value) do
    case nullable_text(value) do
      nil -> {:error, :missing_text}
      text -> {:ok, text}
    end
  end

  defp nullable_text(%{} = value) do
    (Map.get(value, "#text") || option(value, :text) || option(value, :name))
    |> nullable_text()
  end

  defp nullable_text(value) when is_binary(value), do: value |> String.trim() |> empty_to_nil()
  defp nullable_text(_), do: nil

  defp nested_text(%{} = value, key), do: option(value, key)
  defp nested_text(_, _), do: nil

  defp boolean_value(nil), do: nil
  defp boolean_value(value) when value in [true, 1, "1", "true"], do: true
  defp boolean_value(value) when value in [false, 0, "0", "false"], do: false
  defp boolean_value(_), do: nil

  defp integer_value(value) when is_integer(value), do: {:ok, value}

  defp integer_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> {:ok, integer}
      _ -> {:error, :invalid_integer}
    end
  end

  defp integer_value(_), do: {:error, :missing_integer}

  defp required_non_negative_integer(map, key, opts \\ []) do
    with {:ok, value} <- integer_value(option(map, key)),
         true <- value >= 0,
         true <- opts[:positive] != true or value > 0 do
      {:ok, value}
    else
      _ -> {:error, {:invalid_integer, key}}
    end
  end

  defp sync_fields(attrs) do
    Enum.reduce(@sync_fields, %{}, fn field, acc ->
      case fetch_option(attrs, field) do
        {:ok, value} when field == :metadata -> Map.put(acc, field, encode_metadata(value))
        {:ok, value} -> Map.put(acc, field, value)
        :error -> acc
      end
    end)
  end

  defp encode_metadata(nil), do: nil
  defp encode_metadata(value) when is_binary(value), do: value
  defp encode_metadata(value), do: Jason.encode!(value)

  defp option(opts, key) do
    case fetch_option(opts, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp fetch_option(opts, key) when is_list(opts), do: Keyword.fetch(opts, key)

  defp fetch_option(opts, key) when is_map(opts) do
    case Map.fetch(opts, key) do
      :error -> Map.fetch(opts, Atom.to_string(key))
      result -> result
    end
  end

  defp nested_option(map, parent, child) do
    case option(map, parent) do
      %{} = nested -> option(nested, child)
      _ -> nil
    end
  end

  defp bounded_limit(value) when is_integer(value), do: value |> max(1) |> min(@max_limit)
  defp bounded_limit(_), do: @default_limit

  defp optional_date(nil), do: {:ok, nil}
  defp optional_date(value), do: required_date(value)
  defp required_date(%Date{} = date), do: {:ok, date}
  defp required_date(value) when is_binary(value), do: Date.from_iso8601(value)
  defp required_date(_), do: {:error, :invalid_date}

  defp validate_date_order(nil, _), do: :ok
  defp validate_date_order(_, nil), do: :ok

  defp validate_date_order(%Date{} = from, %Date{} = to) do
    if Date.compare(from, to) in [:lt, :eq], do: :ok, else: {:error, :invalid_date_range}
  end

  defp maybe_from_s(query, value) when is_integer(value),
    do: where(query, [s], s.scrobbled_at_uts >= ^value)

  defp maybe_from_s(query, _), do: query

  defp maybe_to_s(query, value) when is_integer(value),
    do: where(query, [s], s.scrobbled_at_uts < ^value)

  defp maybe_to_s(query, _), do: query
  defp maybe_from_date(query, nil), do: query
  defp maybe_from_date(query, date), do: where(query, [s], s.local_date >= ^date)
  defp maybe_to_date(query, nil), do: query
  defp maybe_to_date(query, date), do: where(query, [s], s.local_date <= ^date)
  defp maybe_after_cursor(query, nil), do: query

  defp maybe_after_cursor(query, {uts, id}) do
    where(query, [s], s.scrobbled_at_uts < ^uts or (s.scrobbled_at_uts == ^uts and s.id < ^id))
  end

  defp encode_cursor(%Scrobble{} = scrobble) do
    Jason.encode!(%{"v" => 1, "uts" => scrobble.scrobbled_at_uts, "id" => scrobble.id})
    |> Base.url_encode64(padding: false)
  end

  defp decode_cursor(nil), do: {:ok, nil}
  defp decode_cursor(""), do: {:ok, nil}

  defp decode_cursor(cursor) when is_binary(cursor) and byte_size(cursor) <= 1_024 do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{"v" => 1, "uts" => uts, "id" => id}} <- Jason.decode(json),
         true <- is_integer(uts) and is_integer(id) and uts >= 0 and id > 0 do
      {:ok, {uts, id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_), do: {:error, :invalid_cursor}

  defp shape_scrobble(scrobble, include_raw?) do
    %{
      id: scrobble.id,
      scrobbled_at_uts: scrobble.scrobbled_at_uts,
      scrobbled_at: DateTime.to_iso8601(scrobble.scrobbled_at),
      local_date: Date.to_iso8601(scrobble.local_date),
      artist_name: scrobble.artist_name,
      artist_mbid: scrobble.artist_mbid,
      track_name: scrobble.track_name,
      track_mbid: scrobble.track_mbid,
      album_name: scrobble.album_name,
      album_mbid: scrobble.album_mbid,
      track_url: scrobble.track_url,
      loved: scrobble.loved
    }
    |> maybe_raw(scrobble.raw_payload, include_raw?)
  end

  defp maybe_raw(map, raw, true), do: Map.put(map, :raw_payload, raw)
  defp maybe_raw(map, _raw, false), do: map

  defp top_item_query(kind) when kind in [:artist, "artist"] do
    {
      "artist_name",
      "",
      "artist_name",
      fn [artist, count, last_uts] ->
        %{artist_name: artist, scrobbles: count, last_scrobble_uts: last_uts}
      end
    }
  end

  defp top_item_query(kind) when kind in [:track, "track"] do
    {
      "artist_name, track_name",
      "",
      "artist_name, track_name",
      fn [artist, track, count, last_uts] ->
        %{
          artist_name: artist,
          track_name: track,
          scrobbles: count,
          last_scrobble_uts: last_uts
        }
      end
    }
  end

  defp top_item_query(kind) when kind in [:album, "album"] do
    {
      "artist_name, album_name",
      "AND album_name IS NOT NULL AND album_name != ''",
      "artist_name, album_name",
      fn [artist, album, count, last_uts] ->
        %{
          artist_name: artist,
          album_name: album,
          scrobbles: count,
          last_scrobble_uts: last_uts
        }
      end
    }
  end

  defp iso8601(nil), do: nil
  defp iso8601(uts), do: uts |> DateTime.from_unix!() |> DateTime.to_iso8601()
  defp now_ms, do: System.system_time(:millisecond)
  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value
  defp min_or([], fallback), do: fallback
  defp min_or(values, _fallback), do: Enum.min(values)
end
