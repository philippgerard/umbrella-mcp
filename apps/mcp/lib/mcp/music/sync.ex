defmodule Mcp.Music.Sync do
  @moduledoc """
  Orchestrates Last.fm imports without exposing a write-capable MCP surface.

  Historical import uses a fixed, exclusive cutoff and a durable page checkpoint.
  `Mcp.Music.commit_backfill_page/2` is the transaction boundary: it persists one
  page and advances the checkpoint together, so retrying a job cannot create a
  second copy of that page. Newer scrobbles are handled separately by the
  incremental window, which atomically reconciles the complete multiset in a
  half-open `[from, to)` interval. This is deliberate: Last.fm has no scrobble id
  and multiple legitimate plays may share a timestamp.

  The sync only persists completed, timestamped scrobbles. A `nowplaying` row is
  ignored even if the upstream response unexpectedly includes it in a bounded
  historical request.

  ## Persistence contract

  The default `Mcp.Music` module supplies:

    * `reconcile_window(tracks, from_s, to_s)`
    * `backfill_state/0`, `begin_backfill/2`
    * `commit_backfill_page(tracks, metadata)`
    * `complete_backfill/1`
    * `get_sync_state/1`, `record_sync/2`

  Modules and the sleep function are injectable for deterministic tests.
  """

  alias Mcp.Music.LastfmClient

  @incremental_kind "incremental"
  @backfill_kind "backfill"

  @default_overlap_hours 168
  @default_max_pages 25
  @default_backfill_pages 5
  @default_delay_ms 5_000
  @default_page_limit 200
  # Fixed wording: the provider's own text names the API key, which the
  # diagnostic sanitizer then redacts mid-sentence.
  @pro_required_message "Last.fm requires an active Pro subscription on the account that owns the configured key (error 33)"
  @pro_required_probe_ms 24 * 3_600 * 1_000

  @type sync_error :: %{
          required(:kind) => atom(),
          required(:retryable) => boolean(),
          required(:message) => String.t(),
          optional(:code) => integer() | nil,
          optional(:status) => integer() | nil,
          optional(:retry_after) => non_neg_integer() | nil,
          optional(:failure_count) => pos_integer()
        }

  @doc "True when scheduled work is enabled and its non-secret configuration is complete."
  def scheduled_enabled? do
    Application.get_env(:mcp, :lastfm_adapter_enabled) == true and
      present?(Application.get_env(:mcp, :lastfm_username)) and
      present?(Application.get_env(:mcp, :lastfm_api_key))
  end

  @doc """
  True while the last incremental run failed with Last.fm's Pro requirement and
  ran less than a day ago. The hourly worker then skips its tick, so the source
  probes once a day and resumes on its own once Pro is active.
  """
  def pro_required_pause?(now_ms \\ System.system_time(:millisecond)) do
    case status(include_library: false).incremental do
      %{status: "error", last_error: @pro_required_message, last_run_at: last_run_at}
      when is_integer(last_run_at) ->
        now_ms - last_run_at < @pro_required_probe_ms

      _ ->
        false
    end
  end

  @doc "Fetch and reconcile the recent overlap window."
  def run_incremental(opts \\ []) do
    cfg = config(opts)
    do_run_incremental(cfg, opts)
  end

  defp do_run_incremental(cfg, opts) do
    do_run_incremental(cfg, opts, System.monotonic_time(:millisecond))
  end

  defp do_run_incremental(cfg, opts, started_ms) do
    to_s = integer_opt(opts, :to_s, cfg.now_s)
    from_s = incremental_from_s(cfg, opts, to_s)

    result =
      with :ok <- validate_config(cfg),
           :ok <- validate_window(from_s, to_s),
           :ok <- ensure_backfill_boundary(cfg.music, from_s, cfg.user),
           {:ok, synced} <- sync_incremental_window(cfg, from_s, to_s) do
        row_count = stat(synced.reconciliation, :total, synced.tracks_fetched)

        record_sync(cfg.music, @incremental_kind, %{
          username: cfg.user,
          status: "complete",
          consecutive_errors: 0,
          last_run_at: cfg.now_ms,
          last_success_at: cfg.now_ms,
          last_error: nil,
          last_row_count: row_count,
          from_s: from_s,
          to_s: to_s,
          pages_processed: synced.pages_processed
        })

        {:ok,
         %{
           from_s: from_s,
           to_s: to_s,
           pages_processed: synced.pages_processed,
           segments_processed: synced.segments_processed,
           tracks_fetched: synced.tracks_fetched,
           reconciliation: synced.reconciliation
         }}
      end

    finish_with_error(result, cfg, @incremental_kind, started_ms)
  rescue
    exception ->
      error = storage_error(Exception.message(exception))
      failure_count = record_error(cfg, @incremental_kind, started_ms, error)
      {:error, Map.put(error, :failure_count, failure_count)}
  end

  @doc """
  Import at most the configured number of historical pages.

  The incremental lane fixes the exclusive cutoff before this worker is enqueued,
  so historical pages and recent-window reconciliation are exactly disjoint.
  Every successful page is durable before the next request begins. The return
  value tells the worker whether to finish or snooze and resume from the stored
  checkpoint. Tests and manual callers may supply an explicit `:cutoff_s` when
  initializing a standalone backfill.
  """
  def run_backfill_chunk(opts \\ []) do
    cfg = config(opts)
    do_run_backfill_chunk(cfg, opts)
  end

  defp do_run_backfill_chunk(cfg, opts) do
    do_run_backfill_chunk(cfg, opts, System.monotonic_time(:millisecond))
  end

  defp do_run_backfill_chunk(cfg, opts, started_ms) do
    result =
      with :ok <- validate_config(cfg),
           {:ok, state} <- ensure_backfill(cfg, opts) do
        if complete_state?(state) do
          {:ok, completed_result(state)}
        else
          import_pages(cfg, state, cfg.backfill_pages_per_job, %{
            pages_processed: 0,
            tracks_processed: 0
          })
        end
      end

    finish_with_error(result, cfg, @backfill_kind, started_ms)
  rescue
    exception ->
      error = storage_error(Exception.message(exception))
      failure_count = record_error(cfg, @backfill_kind, started_ms, error)
      {:error, Map.put(error, :failure_count, failure_count)}
  end

  @doc "Read-only operational status. Never includes the Last.fm API key."
  def status(opts \\ []) do
    cfg = config(opts)
    incremental = safe_sync_state(cfg.music, @incremental_kind)
    backfill = safe_backfill_state(cfg.music)

    library =
      if Keyword.get(opts, :include_library, true),
        do: safe_library_stats(cfg.music),
        else: %{}

    %{
      configured: present?(cfg.user) and present?(Application.get_env(:mcp, :lastfm_api_key)),
      enabled: Application.get_env(:mcp, :lastfm_adapter_enabled) == true,
      username: cfg.user,
      archive_username: state_value(backfill, :username),
      library: library,
      incremental: select_state(incremental),
      backfill: backfill_status(backfill)
    }
  end

  @doc false
  def retry_delay_seconds(error) do
    retry_delay_seconds(error, error_value(error, :failure_count, 1))
  end

  @doc false
  def retry_delay_seconds(error, attempt) do
    exponent = attempt |> max(1) |> min(8) |> Kernel.-(1)
    exponential = min(3_600, 30 * Integer.pow(2, exponent))
    max(exponential, error_value(error, :retry_after, 0) || 0)
  end

  @doc false
  def resume_delay_seconds do
    Application.get_env(:mcp, :lastfm_request_delay_ms, @default_delay_ms)
    |> positive_integer(@default_delay_ms)
    |> div(1_000)
    |> max(1)
  end

  # -- incremental ---------------------------------------------------------------

  defp sync_incremental_window(cfg, from_s, to_s) do
    case fetch_window(cfg, from_s, to_s) do
      {:ok, fetched} ->
        case reconcile(cfg.music, fetched.tracks, from_s, to_s) do
          {:ok, stats} ->
            {:ok,
             %{
               pages_processed: fetched.pages,
               segments_processed: 1,
               tracks_fetched: length(fetched.tracks),
               reconciliation: stats
             }}

          {:error, _error} = error ->
            error
        end

      {:error, %{kind: :window_too_large}} when to_s - from_s > 1 ->
        midpoint = from_s + div(to_s - from_s, 2)
        pause(cfg)

        with {:ok, older} <- sync_incremental_window(cfg, from_s, midpoint),
             :ok <- pause(cfg),
             {:ok, newer} <- sync_incremental_window(cfg, midpoint, to_s) do
          {:ok, merge_incremental_results(older, newer)}
        end

      {:error, %{kind: :window_too_large}} ->
        {:error,
         validation_error(
           "one second contains more than #{cfg.max_pages * cfg.page_limit} scrobbles; " <>
             "increase LASTFM_SYNC_MAX_PAGES"
         )}

      {:error, _error} = error ->
        error
    end
  end

  defp merge_incremental_results(left, right) do
    %{
      pages_processed: left.pages_processed + right.pages_processed,
      segments_processed: left.segments_processed + right.segments_processed,
      tracks_fetched: left.tracks_fetched + right.tracks_fetched,
      reconciliation: merge_reconciliation_stats(left.reconciliation, right.reconciliation)
    }
  end

  defp merge_reconciliation_stats(left, right) do
    Map.merge(left, right, fn
      _key, left_value, right_value when is_number(left_value) and is_number(right_value) ->
        left_value + right_value

      _key, _left_value, right_value ->
        right_value
    end)
  end

  defp fetch_window(cfg, from_s, to_s) do
    fetch_window(cfg, from_s, to_s, 1, [], 0)
  end

  defp fetch_window(cfg, from_s, to_s, page, pages, count) do
    if page > cfg.max_pages do
      {:error, window_too_large_error(cfg.max_pages)}
    else
      api_opts = [
        page: page,
        limit: cfg.page_limit,
        from: from_s,
        to: to_s - 1,
        extended: true
      ]

      case cfg.client.get_recent_tracks(cfg.user, api_opts) do
        {:ok, response} when response.total_pages > cfg.max_pages ->
          {:error, window_too_large_error(cfg.max_pages)}

        {:ok, response} ->
          tracks = completed_tracks(response.tracks, from_s, to_s)
          pages = [tracks | pages]
          count = count + 1

          if last_page?(response, page) do
            {:ok, %{tracks: pages |> Enum.reverse() |> List.flatten(), pages: count}}
          else
            pause(cfg)
            fetch_window(cfg, from_s, to_s, page + 1, pages, count)
          end

        {:error, error} ->
          {:error, normalize_client_error(error)}
      end
    end
  end

  defp reconcile(music, tracks, from_s, to_s) do
    case music.reconcile_window(tracks, from_s, to_s) do
      {:ok, stats} when is_map(stats) -> {:ok, stats}
      stats when is_map(stats) -> {:ok, stats}
      {:error, reason} -> {:error, storage_error(reason)}
      other -> {:error, storage_error("unexpected reconciliation result: #{inspect(other)}")}
    end
  end

  # -- backfill ------------------------------------------------------------------

  defp ensure_backfill(cfg, opts) do
    case cfg.music.backfill_state() do
      nil ->
        case Keyword.fetch(opts, :cutoff_s) do
          {:ok, cutoff_s} when is_integer(cutoff_s) and cutoff_s >= 0 ->
            case cfg.music.begin_backfill(cutoff_s, username: cfg.user) do
              {:ok, state} ->
                {:ok, state}

              state when is_map(state) ->
                {:ok, state}

              {:error, reason} ->
                {:error, storage_error(reason)}

              other ->
                {:error, storage_error("unexpected begin_backfill result: #{inspect(other)}")}
            end

          _ ->
            {:error,
             storage_error("backfill boundary is not initialized; run the incremental sync first")}
        end

      state ->
        case validate_archive_username(state, cfg.user) do
          :ok -> {:ok, state}
          {:error, _error} = error -> error
        end
    end
  end

  defp incremental_from_s(cfg, opts, to_s) do
    if Keyword.has_key?(opts, :from_s) do
      integer_opt(opts, :from_s, max(0, to_s - cfg.overlap_seconds))
    else
      overlap_start = max(0, to_s - cfg.overlap_seconds)

      case successful_incremental_to(cfg.music) do
        previous_to when is_integer(previous_to) ->
          min(overlap_start, max(0, previous_to - cfg.overlap_seconds))

        nil ->
          case safe_backfill_state(cfg.music) do
            state when not is_nil(state) ->
              case state_value(state, :cutoff_s) do
                cutoff_s when is_integer(cutoff_s) and cutoff_s >= 0 ->
                  min(overlap_start, cutoff_s)

                _ ->
                  overlap_start
              end

            nil ->
              overlap_start
          end
      end
    end
  end

  defp successful_incremental_to(music) do
    state = safe_sync_state(music, @incremental_kind)

    if is_integer(state_value(state, :last_success_at)) do
      case state_value(state, :to_s) do
        value when is_integer(value) and value >= 0 -> value
        _ -> nil
      end
    end
  end

  defp ensure_backfill_boundary(music, cutoff_s, username) do
    case music.backfill_state() do
      nil ->
        case music.begin_backfill(cutoff_s, username: username) do
          {:ok, _state} -> :ok
          state when is_map(state) -> :ok
          {:error, reason} -> {:error, storage_error(reason)}
          other -> {:error, storage_error("unexpected begin_backfill result: #{inspect(other)}")}
        end

      state ->
        validate_archive_username(state, username)
    end
  rescue
    exception -> {:error, storage_error(Exception.message(exception))}
  end

  defp validate_archive_username(state, configured_username) do
    archive_username = state_value(state, :username)

    cond do
      not present?(archive_username) ->
        {:error,
         configuration_error(
           "music archive has no bound Last.fm username; refusing to mix account histories"
         )}

      normalized_username(archive_username) != normalized_username(configured_username) ->
        {:error,
         configuration_error(
           "music archive is bound to Last.fm user #{archive_username}; configured user is " <>
             "#{configured_username}"
         )}

      true ->
        :ok
    end
  end

  defp import_pages(cfg, state, remaining, counts) do
    cutoff_s = state_value(state, :cutoff_s)
    page = state_value(state, :next_page, 1)

    cond do
      not is_integer(cutoff_s) ->
        {:error, storage_error("backfill checkpoint is missing cutoff_s")}

      not is_integer(page) or page < 1 ->
        {:error, storage_error("backfill checkpoint has an invalid next_page")}

      true ->
        fetch_backfill_page(cfg, state, cutoff_s, page, remaining, counts)
    end
  end

  defp fetch_backfill_page(cfg, state, cutoff_s, page, remaining, counts) do
    api_opts = [page: page, limit: cfg.page_limit, to: cutoff_s - 1, extended: true]

    case cfg.client.get_recent_tracks(cfg.user, api_opts) do
      {:ok, response} ->
        tracks = completed_tracks(response.tracks, 0, cutoff_s)
        total_pages = max(response.total_pages, 0)
        complete? = total_pages == 0 or page >= total_pages

        metadata = %{
          cutoff_s: cutoff_s,
          page: page,
          total_pages: total_pages,
          total: response.total,
          next_page: page + 1,
          complete: complete?
        }

        case commit_backfill_page(cfg.music, tracks, metadata) do
          :ok ->
            counts = %{
              pages_processed: counts.pages_processed + 1,
              tracks_processed: counts.tracks_processed + length(tracks)
            }

            finish_or_continue_backfill(
              cfg,
              state,
              metadata,
              complete?,
              remaining,
              counts
            )

          {:error, error} ->
            {:error, error}
        end

      {:error, error} ->
        {:error, normalize_client_error(error)}
    end
  end

  defp finish_or_continue_backfill(cfg, _state, metadata, true, _remaining, counts) do
    record_sync(cfg.music, @backfill_kind, %{
      username: cfg.user,
      status: "complete",
      consecutive_errors: 0,
      last_run_at: cfg.now_ms,
      last_success_at: cfg.now_ms,
      last_error: nil,
      last_row_count: counts.tracks_processed,
      cutoff_s: metadata.cutoff_s,
      next_page: metadata.next_page,
      total_pages: metadata.total_pages,
      total: metadata.total
    })

    {:ok,
     Map.merge(counts, %{
       complete?: true,
       cutoff_s: metadata.cutoff_s,
       next_page: metadata.next_page,
       total_pages: metadata.total_pages,
       total: metadata.total
     })}
  end

  defp finish_or_continue_backfill(cfg, state, metadata, false, remaining, counts)
       when remaining > 1 do
    pause(cfg)

    next_state =
      state
      |> state_to_map()
      |> Map.merge(metadata)

    import_pages(cfg, next_state, remaining - 1, counts)
  end

  defp finish_or_continue_backfill(cfg, _state, metadata, false, _remaining, counts) do
    record_sync(cfg.music, @backfill_kind, %{
      username: cfg.user,
      status: "running",
      consecutive_errors: 0,
      last_run_at: cfg.now_ms,
      last_success_at: cfg.now_ms,
      last_error: nil,
      last_row_count: counts.tracks_processed,
      cutoff_s: metadata.cutoff_s,
      next_page: metadata.next_page,
      total_pages: metadata.total_pages,
      total: metadata.total
    })

    {:ok,
     Map.merge(counts, %{
       complete?: false,
       cutoff_s: metadata.cutoff_s,
       next_page: metadata.next_page,
       total_pages: metadata.total_pages,
       total: metadata.total
     })}
  end

  defp commit_backfill_page(music, tracks, metadata) do
    case music.commit_backfill_page(tracks, metadata) do
      {:ok, _state} -> :ok
      :ok -> :ok
      state when is_map(state) -> :ok
      {:error, reason} -> {:error, storage_error(reason)}
      other -> {:error, storage_error("unexpected backfill commit result: #{inspect(other)}")}
    end
  end

  # -- status and common helpers -------------------------------------------------

  defp config(opts) do
    now_s = integer_opt(opts, :now_s, System.system_time(:second))
    now_ms = integer_opt(opts, :now_ms, now_s * 1_000)

    overlap_hours =
      integer_opt(
        opts,
        :overlap_hours,
        Application.get_env(:mcp, :lastfm_sync_overlap_hours, @default_overlap_hours)
      )
      |> positive_integer(@default_overlap_hours)

    %{
      user: opts[:user] || Application.get_env(:mcp, :lastfm_username),
      client: opts[:client] || Application.get_env(:mcp, :lastfm_client_module, LastfmClient),
      music: opts[:music] || Application.get_env(:mcp, :lastfm_music_module, Mcp.Music),
      sleep: opts[:sleep] || (&Process.sleep/1),
      oban_job_id: opts[:oban_job_id],
      now_s: now_s,
      now_ms: now_ms,
      overlap_seconds: overlap_hours * 3_600,
      max_pages:
        integer_opt(
          opts,
          :max_pages,
          Application.get_env(:mcp, :lastfm_sync_max_pages, @default_max_pages)
        )
        |> positive_integer(@default_max_pages),
      backfill_pages_per_job:
        integer_opt(
          opts,
          :pages_per_job,
          Application.get_env(
            :mcp,
            :lastfm_backfill_pages_per_job,
            @default_backfill_pages
          )
        )
        |> positive_integer(@default_backfill_pages),
      delay_ms:
        integer_opt(
          opts,
          :delay_ms,
          Application.get_env(:mcp, :lastfm_request_delay_ms, @default_delay_ms)
        )
        |> non_negative_integer(@default_delay_ms),
      page_limit:
        integer_opt(
          opts,
          :page_limit,
          Application.get_env(:mcp, :lastfm_page_limit, @default_page_limit)
        )
        |> positive_integer(@default_page_limit)
        |> min(200)
    }
  end

  defp validate_config(cfg) do
    cond do
      not present?(cfg.user) ->
        {:error, configuration_error("Last.fm username is not configured")}

      cfg.page_limit < 1 ->
        {:error, validation_error("page_limit must be positive")}

      true ->
        :ok
    end
  end

  defp validate_window(from_s, to_s)
       when is_integer(from_s) and is_integer(to_s) and from_s >= 0 and from_s < to_s,
       do: :ok

  defp validate_window(_from_s, _to_s),
    do: {:error, validation_error("sync window must satisfy 0 <= from_s < to_s")}

  defp completed_tracks(tracks, from_s, to_s) do
    tracks
    |> List.wrap()
    |> Enum.filter(fn track ->
      played_at = track_value(track, :played_at)

      track_value(track, :now_playing, false) != true and is_integer(played_at) and
        played_at >= from_s and played_at < to_s
    end)
    |> Enum.map(&storage_track/1)
  end

  defp storage_track(track) do
    played_at = track_value(track, :played_at)

    track
    |> state_to_map()
    |> Map.put(:scrobbled_at_uts, played_at)
    |> Map.put(:artist_name, track_value(track, :artist))
    |> Map.put(:track_name, track_value(track, :track))
    |> Map.put(:album_name, track_value(track, :album))
    |> Map.delete(:now_playing)
  end

  defp last_page?(response, page) do
    response.total_pages == 0 or page >= response.total_pages
  end

  defp pause(%{delay_ms: 0}), do: :ok

  defp pause(cfg) do
    _ = cfg.sleep.(cfg.delay_ms)
    :ok
  end

  defp finish_with_error({:error, error}, cfg, kind, started_ms) do
    failure_count = record_error(cfg, kind, started_ms, error)
    {:error, Map.put(error, :failure_count, failure_count)}
  end

  defp finish_with_error(result, _cfg, _kind, _started_ms), do: result

  defp record_error(cfg, kind, started_ms, error) do
    previous = safe_sync_state(cfg.music, kind)
    failure_count = state_value(previous, :consecutive_errors, 0) + 1

    record_sync(cfg.music, kind, %{
      status: "error",
      consecutive_errors: failure_count,
      last_run_at: cfg.now_ms,
      last_error: diagnostic_message(error)
    })

    Mcp.SyncFailures.record(%{
      mcp: "music",
      source_id: "lastfm",
      resource: kind,
      oban_job_id: cfg.oban_job_id,
      outcome: "failed",
      summary: "Last.fm #{kind} sync failed: #{diagnostic_message(error)}",
      errors: [diagnostic_error(error)],
      row_count: 0,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: cfg.now_ms
    })

    failure_count
  end

  defp diagnostic_error(error) do
    %{
      phase: "sync",
      kind: error |> error_value(:kind, :unknown) |> to_string(),
      message: diagnostic_message(error),
      http_status: integer_error_value(error, :status),
      provider_code: integer_error_value(error, :code),
      retryable: error_value(error, :retryable, nil)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp diagnostic_message(error) do
    case error_value(error, :kind, :unknown) do
      kind when kind in [:configuration, "configuration"] ->
        "Last.fm sync configuration is invalid"

      kind when kind in [:storage, "storage"] ->
        "Last.fm sync persistence failed"

      kind when kind in [:pro_required, "pro_required"] ->
        @pro_required_message

      _ ->
        error
        |> error_message()
        |> sanitize_diagnostic_message()
    end
  end

  defp sanitize_diagnostic_message(message) do
    message
    |> to_string()
    |> String.replace(~r{https?://[^\s\)]+}, &strip_url_query/1)
    |> String.replace(~r/[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/i, "[redacted]")
    |> String.replace(
      ~r/(?i)\b(authorization|bearer|api[_ -]?key|access[_ -]?token|refresh[_ -]?token|password)\b\s*[:=]?\s*[^\s,;]+/,
      "\\1 [redacted]"
    )
    |> String.slice(0, 500)
  end

  defp strip_url_query(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, path: path} when is_binary(scheme) and is_binary(host) ->
        URI.to_string(%URI{scheme: scheme, host: host, path: path})

      _ ->
        url
    end
  end

  defp integer_error_value(error, key) do
    case error_value(error, key, nil) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  defp record_sync(music, kind, attrs) do
    music.record_sync(kind, attrs)
  rescue
    _ -> :ok
  end

  defp safe_sync_state(music, kind) do
    music.get_sync_state(kind)
  rescue
    _ -> nil
  end

  defp safe_backfill_state(music) do
    music.backfill_state()
  rescue
    _ -> nil
  end

  defp safe_library_stats(music) do
    _ = Code.ensure_loaded(music)

    cond do
      function_exported?(music, :library_stats, 0) -> music.library_stats()
      function_exported?(music, :stats, 0) -> music.stats()
      true -> %{}
    end
  rescue
    _ -> %{}
  end

  defp select_state(nil), do: nil

  defp select_state(state) do
    keys = [
      :status,
      :username,
      :last_run_at,
      :last_success_at,
      :last_error,
      :consecutive_errors,
      :last_row_count,
      :from_s,
      :to_s,
      :pages_processed
    ]

    Map.new(keys, fn key -> {key, state_value(state, key)} end)
  end

  defp backfill_status(nil), do: %{status: "not_started", complete: false}

  defp backfill_status(state) do
    page = state_value(state, :next_page, 1)
    total_pages = state_value(state, :total_pages)
    complete = complete_state?(state)

    progress =
      cond do
        complete ->
          1.0

        is_integer(total_pages) and total_pages > 0 ->
          min(1.0, max(0.0, (page - 1) / total_pages))

        true ->
          nil
      end

    %{
      status: state_value(state, :status, if(complete, do: "complete", else: "running")),
      username: state_value(state, :username),
      complete: complete,
      cutoff_s: state_value(state, :cutoff_s),
      next_page: page,
      total_pages: total_pages,
      total: state_value(state, :total),
      rows_imported: state_value(state, :rows_imported, 0),
      consecutive_errors: state_value(state, :consecutive_errors, 0),
      progress: progress,
      last_run_at: state_value(state, :last_run_at),
      last_success_at: state_value(state, :last_success_at),
      last_error: state_value(state, :last_error)
    }
  end

  defp complete_state?(state) do
    state_value(state, :status) in ["complete", :complete] or
      state_value(state, :complete, false) == true
  end

  defp completed_result(state) do
    %{
      complete?: true,
      pages_processed: 0,
      tracks_processed: 0,
      cutoff_s: state_value(state, :cutoff_s),
      next_page: state_value(state, :next_page),
      total_pages: state_value(state, :total_pages),
      total: state_value(state, :total)
    }
  end

  defp normalize_client_error(%{retryable: retryable, message: message} = error)
       when is_boolean(retryable) and is_binary(message),
       do: error

  defp normalize_client_error(error),
    do: %{kind: :client, retryable: true, message: error_message(error)}

  defp configuration_error(message),
    do: %{kind: :configuration, retryable: false, message: message}

  defp validation_error(message),
    do: %{kind: :validation, retryable: false, message: message}

  defp window_too_large_error(max_pages),
    do: %{
      kind: :window_too_large,
      retryable: false,
      message: "Last.fm returned more than #{max_pages} pages for one incremental segment"
    }

  defp storage_error(reason),
    do: %{kind: :storage, retryable: true, message: error_message(reason)}

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(%{"message" => message}) when is_binary(message), do: message
  defp error_message(message) when is_binary(message), do: message
  defp error_message(reason), do: inspect(reason)

  defp error_value(error, key, default) when is_map(error) do
    Map.get(error, key, Map.get(error, Atom.to_string(key), default))
  end

  defp error_value(_error, _key, default), do: default

  defp state_value(state, key, default \\ nil)
  defp state_value(nil, _key, default), do: default

  defp state_value(state, key, default) when is_map(state) do
    Map.get(state, key, Map.get(state, Atom.to_string(key), default))
  end

  defp state_to_map(%_{} = struct), do: Map.from_struct(struct)
  defp state_to_map(map) when is_map(map), do: map

  defp track_value(track, key, default \\ nil), do: state_value(track, key, default)

  defp stat(stats, key, default), do: state_value(stats, key, default)

  defp integer_opt(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) -> value
      _ -> default
    end
  end

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default

  defp non_negative_integer(value, _default) when is_integer(value) and value >= 0, do: value
  defp non_negative_integer(_value, default), do: default

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp normalized_username(value), do: value |> String.trim() |> String.downcase()
end
