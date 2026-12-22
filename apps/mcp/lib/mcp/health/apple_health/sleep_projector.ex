defmodule Mcp.Health.AppleHealth.SleepProjector do
  @moduledoc """
  Versioned projector composing raw HealthKit sleep-analysis samples into
  derived sessions and segments.

  Apple documents that detailed stage samples overlap the in-bed sample but not
  each other, and that Apple Watch emits `awake` only between two sleep samples,
  so a stage partition may legitimately not reach the beginning or the end of an
  in-bed interval. Partial coverage is therefore an expected outcome, not an
  error, and it is reported rather than filled in.

  Composition rules, all bound to `projector_version/0`:

    * Samples are grouped strictly by `(source_instance, producer, device)`.
      Independent sources are never merged, so two devices that recorded the same
      night stay two sessions.
    * Inside a group, an `in_bed` sample anchors a session and every stage it
      contains joins it. Stages without an anchor cluster only while consecutive
      gaps stay within the merge gap returned by `merge_gap_seconds/0`.
    * The wake day is the local date of the session end in the capture timezone.
      Durations are elapsed instants, so a daylight-saving change cannot inflate
      or shrink them.
    * Most HealthKit producers set no capture timezone, so a session is dated
      from the best evidence available and `dating_state` records which that was:
      `wake_day` when a contributing sample carried one, `inferred_from_location`
      when the hourly location timeline covers the wake instant, and
      `assumed_home_zone` when neither did and the declared home place is
      assumed. A derived date is never presented as an evidenced one, and
      `timezone_unknown` still applies when not even a home place is declared.
    * Overlapping anchors, overlapping stages, and unknown categories suppress
      the derived durations instead of producing a plausible number. A missing
      duration is never zero.
    * Nothing here writes `health_observations` or `health_daily_projections`.
      Sleep metrics stay unemitted so this projector cannot double count against
      WHOOP or Withings sleep, and so `health.get_metric_series` is unchanged.
  """

  alias Mcp.Health.AppleHealth.Normalizer
  alias Mcp.Health.{CanonicalHash, ReadFilters}
  alias Mcp.Repos.Health, as: Repo

  # 2 adds the location-derived and home-assumed dating bases. Bumping it is what
  # rebuilds: the backfill's cursor is keyed `sleep_backfill_v<version>`, so a new
  # version starts a fresh cursor and recomposes every retained sample. Version 1
  # sessions stay in the table and simply stop being read, so the previous
  # projection is still there if this one is ever reverted.
  @projector_version 2
  @resource_kind "apple_health.sleep_sample"
  @merge_gap_s 900
  @day_us 86_400_000_000
  @load_pad_us 2 * @day_us
  @rebuild_pad_us @day_us
  @max_group_samples 20_000
  @max_window_expansions 8
  @asleep_labels ~w(core deep rem asleep_unspecified)
  @container_label "in_bed"

  def projector_version, do: @projector_version
  def merge_gap_seconds, do: @merge_gap_s

  # Application configuration may only lower the ceiling, never raise it.
  defp max_group_samples do
    case Application.get_env(:mcp, :health_sleep_projector_max_group_samples) do
      value when is_integer(value) and value > 0 and value <= @max_group_samples -> value
      _ -> @max_group_samples
    end
  end

  @doc """
  Recompute every derived sleep session touched by a projected batch.

  Runs inside the caller's ingest transaction. Batches without a sleep sample
  take a zero-cost branch so provider syncs are unaffected.
  """
  def rebuild_for_objects!(objects) do
    objects
    |> Enum.filter(&(&1["resource_kind"] == @resource_kind))
    |> Enum.map(& &1["id"])
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> :ok
      ids -> rebuild_touched!(ids)
    end
  end

  defp rebuild_touched!(object_ids) do
    object_ids
    |> touched_windows()
    |> Enum.each(&rebuild_window!/1)
  end

  # A tombstone carries no interval of its own, so the rebuild window is derived
  # from every stored revision of each touched logical object. Omitting this
  # would leave the deleted sample's session standing.
  defp touched_windows(object_ids) do
    placeholders = Enum.map_join(object_ids, ",", fn _ -> "?" end)

    ReadFilters.query_maps(
      """
      SELECT sibling.source_instance_id, sibling.producer, sibling.device_id,
             MIN(unixepoch(sibling.started_at, 'subsec')) AS from_epoch,
             MAX(unixepoch(COALESCE(sibling.ended_at, sibling.started_at), 'subsec')) AS to_epoch
      FROM health_source_objects touched
      JOIN health_source_objects sibling
        ON sibling.source_instance_id = touched.source_instance_id
       AND sibling.resource_kind = touched.resource_kind
       AND sibling.external_id = touched.external_id
      WHERE touched.id IN (#{placeholders})
        AND touched.resource_kind = ?
      GROUP BY sibling.source_instance_id, sibling.producer, sibling.device_id,
               touched.external_id
      """,
      object_ids ++ [@resource_kind]
    )
    |> Enum.reject(&(is_nil(&1["from_epoch"]) or is_nil(&1["to_epoch"])))
    |> Enum.map(fn row ->
      %{
        source_instance_id: row["source_instance_id"],
        producer: row["producer"],
        device_id: row["device_id"] || "",
        from_us: trunc(row["from_epoch"] * 1_000_000),
        to_us: trunc(row["to_epoch"] * 1_000_000)
      }
    end)
    |> merge_windows()
  end

  # One window per touched logical object, merged only where they are close
  # enough that separate rebuilds would overlap anyway. Taking min/max across a
  # whole batch instead would make a batch holding one old correction plus one
  # new sample re-project the entire span between them inside the write
  # transaction.
  defp merge_windows(windows) do
    windows
    |> Enum.group_by(&{&1.source_instance_id, &1.producer, &1.device_id})
    |> Enum.flat_map(fn {_group, group_windows} ->
      group_windows
      |> Enum.sort_by(& &1.from_us)
      |> Enum.reduce([], fn window, merged ->
        case merged do
          [previous | rest] when window.from_us - previous.to_us <= 2 * @rebuild_pad_us ->
            [%{previous | to_us: max(previous.to_us, window.to_us)} | rest]

          _ ->
            [window | merged]
        end
      end)
      |> Enum.reverse()
    end)
  end

  defp rebuild_window!(group) do
    {rebuild_from, rebuild_to} = resolve_window!(group)

    samples = load_samples!(group, rebuild_from - @load_pad_us, rebuild_to + @load_pad_us)

    delete_sessions!(group, rebuild_from, rebuild_to)

    # Overlap, not start containment: a cluster can begin well before the
    # rebuild window and still be the one a correction changed. Matching the
    # delete and insert predicates keeps every deleted session recomputed.
    samples
    |> cluster()
    |> Enum.filter(&(&1.started_at_us <= rebuild_to and &1.ended_at_us >= rebuild_from))
    |> Enum.each(&insert_session!(group, &1))

    refresh_conflicts!(rebuild_from - @day_us, rebuild_to + @day_us)
  end

  # A cluster chains samples that are at most one merge gap apart, so it can in
  # principle be longer than the fixed pad. Growing the window until both edges
  # are gap-clean guarantees every cluster that starts inside the rebuild window
  # is also fully loaded; otherwise a truncated cluster could be deleted and
  # silently recreated short, or dropped entirely and left stale.
  defp resolve_window!(group) do
    Enum.reduce_while(
      1..@max_window_expansions,
      {group.from_us - @rebuild_pad_us, group.to_us + @rebuild_pad_us},
      fn _attempt, {from_us, to_us} ->
        if boundary_clean?(group, from_us - @load_pad_us, to_us + @load_pad_us) do
          {:halt, {from_us, to_us}}
        else
          {:cont, {from_us - @day_us, to_us + @day_us}}
        end
      end
    )
  end

  defp boundary_clean?(group, load_from_us, load_to_us) do
    gap_us = @merge_gap_s * 1_000_000

    [%{"crossing" => crossing}] =
      ReadFilters.query_maps(
        """
        SELECT COUNT(*) AS crossing
        FROM health_source_objects so
        WHERE so.source_instance_id = ? AND so.producer = ? AND so.device_id = ?
          AND so.resource_kind = ?
          AND so.is_current = 1 AND so.projection_state = 'projected'
          AND (
            (unixepoch(so.ended_at, 'subsec') BETWEEN ? AND ?)
            OR (unixepoch(so.started_at, 'subsec') BETWEEN ? AND ?)
            OR (unixepoch(so.started_at, 'subsec') < ?
                AND unixepoch(so.ended_at, 'subsec') >= ?)
            OR (unixepoch(so.started_at, 'subsec') <= ?
                AND unixepoch(so.ended_at, 'subsec') > ?)
          )
        """,
        [
          group.source_instance_id,
          group.producer,
          group.device_id,
          @resource_kind,
          (load_from_us - gap_us) / 1_000_000,
          load_from_us / 1_000_000,
          load_to_us / 1_000_000,
          (load_to_us + gap_us) / 1_000_000,
          # A sample can also straddle a boundary entirely, in which case neither
          # its start nor its end lands near it.
          load_from_us / 1_000_000,
          load_from_us / 1_000_000,
          load_to_us / 1_000_000,
          load_to_us / 1_000_000
        ]
      )

    crossing == 0
  end

  defp load_samples!(group, from_us, to_us) do
    ceiling = max_group_samples()

    ReadFilters.query_maps(
      """
      SELECT so.id, so.external_id, so.revision, so.mapping_version, so.timezone,
             so.started_at, so.ended_at, so.lineage_key, so.envelope_json,
             unixepoch(so.started_at, 'subsec') AS started_epoch,
             unixepoch(so.ended_at, 'subsec') AS ended_epoch
      FROM health_source_objects so
      WHERE so.source_instance_id = ? AND so.producer = ? AND so.device_id = ?
        AND so.resource_kind = ?
        AND so.is_current = 1 AND so.projection_state = 'projected'
        AND unixepoch(so.started_at, 'subsec') <= ?
        AND unixepoch(so.ended_at, 'subsec') >= ?
      ORDER BY unixepoch(so.started_at, 'subsec'), so.id
      LIMIT ?
      """,
      [
        group.source_instance_id,
        group.producer,
        group.device_id,
        @resource_kind,
        to_us / 1_000_000,
        from_us / 1_000_000,
        ceiling + 1
      ]
    )
    |> case do
      rows when length(rows) > ceiling ->
        # Truncating here would delete existing sessions and rebuild them from a
        # partial sample set, which is silent data loss. Fail the projection
        # instead; the batch is marked failed with a bounded code and the
        # previously projected sessions stay intact.
        Repo.rollback(:sleep_group_too_large)

      rows ->
        rows |> Enum.map(&shape_sample/1) |> Enum.reject(&is_nil/1)
    end
  end

  defp shape_sample(row) do
    with started when is_number(started) <- row["started_epoch"],
         ended when is_number(ended) <- row["ended_epoch"] do
      {label, unmapped} = Normalizer.sleep_sample_label(raw_value(row))

      %{
        id: row["id"],
        external_id: row["external_id"],
        revision: row["revision"],
        mapping_version: row["mapping_version"],
        timezone: row["timezone"],
        lineage_key: row["lineage_key"],
        started_at: row["started_at"],
        ended_at: row["ended_at"],
        started_at_us: trunc(started * 1_000_000),
        ended_at_us: trunc(ended * 1_000_000),
        label: label,
        unmapped: unmapped,
        container?: label == @container_label
      }
    else
      _ -> nil
    end
  end

  defp raw_value(row) do
    case Jason.decode(row["envelope_json"] || "{}") do
      {:ok, %{"payload" => %{"value" => value}}} when is_binary(value) -> value
      _ -> ""
    end
  end

  # ── clustering ──────────────────────────────────────────────────────────────

  # An in-bed anchor absorbs every stage it contains. Stages with no anchor join
  # only while the gap to the running cluster stays within the merge gap, so
  # unrelated nights never fuse.
  defp cluster([]), do: []

  defp cluster(samples) do
    samples
    |> Enum.sort_by(&{&1.started_at_us, &1.id})
    |> Enum.reduce([], fn sample, clusters ->
      case clusters do
        [current | rest] ->
          if joins?(current, sample) do
            [absorb(current, sample) | rest]
          else
            [new_cluster(sample), current | rest]
          end

        [] ->
          [new_cluster(sample)]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(&finalize_cluster/1)
  end

  defp new_cluster(sample) do
    %{
      started_at_us: sample.started_at_us,
      ended_at_us: sample.ended_at_us,
      anchor_end_us: if(sample.container?, do: sample.ended_at_us, else: nil),
      samples: [sample]
    }
  end

  defp joins?(cluster, sample) do
    contained_by_anchor? =
      cluster.anchor_end_us != nil and sample.started_at_us < cluster.anchor_end_us

    overlaps? = sample.started_at_us < cluster.ended_at_us
    within_gap? = sample.started_at_us - cluster.ended_at_us <= @merge_gap_s * 1_000_000

    contained_by_anchor? or overlaps? or within_gap?
  end

  defp absorb(cluster, sample) do
    %{
      cluster
      | ended_at_us: max(cluster.ended_at_us, sample.ended_at_us),
        anchor_end_us:
          if(sample.container?,
            do: max(cluster.anchor_end_us || sample.ended_at_us, sample.ended_at_us),
            else: cluster.anchor_end_us
          ),
        samples: [sample | cluster.samples]
    }
  end

  defp finalize_cluster(cluster) do
    samples = Enum.sort_by(cluster.samples, &{&1.started_at_us, &1.id})
    {containers, stages} = Enum.split_with(samples, & &1.container?)

    container_state =
      cond do
        containers == [] -> "stages_only"
        overlapping?(containers) -> "anchor_overlap"
        true -> "anchored"
      end

    stage_state =
      cond do
        stages == [] -> "none"
        overlapping?(stages) -> "overlapping"
        true -> "disjoint"
      end

    unmapped = Enum.reduce(stages, 0, &(&1.unmapped + &2))
    gaps = gap_count(stages, containers)
    trustworthy? = container_state != "anchor_overlap" and stage_state != "overlapping"
    derivable? = trustworthy? and unmapped == 0

    coverage_state =
      cond do
        not trustworthy? -> "unknown"
        containers == [] -> "stages_only"
        gaps == 0 and covers_containers?(stages, containers) -> "anchored_full"
        true -> "anchored_partial"
      end

    Map.merge(cluster, %{
      samples: samples,
      containers: containers,
      stages: stages,
      # Reuse the contributing samples' own timestamp representations rather
      # than reformatting an epoch, so the session never invents a precision the
      # evidence did not have.
      started_at: Enum.min_by(samples, & &1.started_at_us).started_at,
      ended_at: Enum.max_by(samples, & &1.ended_at_us).ended_at,
      container_state: container_state,
      stage_state: stage_state,
      coverage_state: coverage_state,
      unmapped_segment_count: unmapped,
      overlap_conflict_count: overlap_count(stages) + overlap_count(containers),
      gap_count: gaps,
      completeness: completeness(coverage_state, trustworthy?, unmapped),
      in_bed_duration_s: if(container_state == "anchored", do: duration_s(containers)),
      asleep_duration_s:
        if(derivable?, do: duration_s(Enum.filter(stages, &(&1.label in @asleep_labels)))),
      awake_duration_s:
        if(derivable?, do: duration_s(Enum.filter(stages, &(&1.label == "awake"))))
    })
  end

  defp completeness("unknown", _trustworthy?, _unmapped), do: "unknown"
  defp completeness("anchored_full", true, 0), do: "complete"
  defp completeness(_coverage_state, _trustworthy?, _unmapped), do: "partial"

  defp overlapping?(samples), do: overlap_count(samples) > 0

  defp overlap_count(samples) do
    samples
    |> Enum.sort_by(& &1.started_at_us)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.count(fn [first, second] -> second.started_at_us < first.ended_at_us end)
  end

  defp gap_count([], _containers), do: 0

  defp gap_count(stages, _containers) do
    stages
    |> Enum.sort_by(& &1.started_at_us)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.count(fn [first, second] -> second.started_at_us > first.ended_at_us end)
  end

  defp covers_containers?(stages, containers) do
    stages != [] and
      Enum.all?(containers, fn container ->
        covered =
          stages
          |> Enum.filter(
            &(&1.started_at_us < container.ended_at_us and
                &1.ended_at_us > container.started_at_us)
          )
          |> Enum.sort_by(& &1.started_at_us)

        case covered do
          [] ->
            false

          [first | _] = list ->
            first.started_at_us <= container.started_at_us and
              List.last(list).ended_at_us >= container.ended_at_us
        end
      end)
  end

  defp duration_s(samples) do
    samples
    |> Enum.reduce(0, &(&1.ended_at_us - &1.started_at_us + &2))
    |> div(1_000_000)
  end

  # ── persistence ─────────────────────────────────────────────────────────────

  defp delete_sessions!(group, from_us, to_us) do
    Repo.query!(
      """
      DELETE FROM health_apple_sleep_sessions
      WHERE source_instance_id = ? AND producer = ? AND device_id = ?
        AND projector_version = ?
        AND started_at_us <= ? AND ended_at_us >= ?
      """,
      [
        group.source_instance_id,
        group.producer,
        group.device_id,
        @projector_version,
        to_us,
        from_us
      ]
    )
  end

  defp insert_session!(group, cluster) do
    {timezone, sleep_day, dating_state, window_date} = dating(cluster)
    session_key = "sleep-" <> Integer.to_string(cluster.started_at_us)

    Repo.query!(
      """
      INSERT INTO health_apple_sleep_sessions (
        source_instance_id, producer, device_id, session_key, window_date, sleep_day,
        dating_state, timezone, started_at, ended_at, started_at_us, ended_at_us,
        container_state, stage_state, coverage_state, completeness, resolution_state,
        in_bed_duration_s, asleep_duration_s, awake_duration_s,
        segment_count, unmapped_segment_count, overlap_conflict_count, gap_count,
        lineage_group, lineage_conflict_group_count, input_count, projector_version,
        input_hash, computed_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'resolved',
                ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?)
      """,
      [
        group.source_instance_id,
        group.producer,
        group.device_id,
        session_key,
        window_date,
        sleep_day,
        dating_state,
        timezone,
        cluster.started_at,
        cluster.ended_at,
        cluster.started_at_us,
        cluster.ended_at_us,
        cluster.container_state,
        cluster.stage_state,
        cluster.coverage_state,
        cluster.completeness,
        cluster.in_bed_duration_s,
        cluster.asleep_duration_s,
        cluster.awake_duration_s,
        length(cluster.stages),
        cluster.unmapped_segment_count,
        cluster.overlap_conflict_count,
        cluster.gap_count,
        lineage_group(group),
        length(cluster.samples),
        @projector_version,
        input_hash(cluster),
        System.system_time(:millisecond)
      ]
    )

    [%{"id" => session_id}] =
      ReadFilters.query_maps("SELECT last_insert_rowid() AS id", [])

    insert_segments!(session_id, cluster)
    insert_inputs!(session_id, cluster)
  end

  defp insert_segments!(session_id, cluster) do
    cluster.stages
    |> Enum.with_index()
    |> Enum.each(fn {stage, ordinal} ->
      contained =
        if Enum.any?(
             cluster.containers,
             &(stage.started_at_us >= &1.started_at_us and stage.ended_at_us <= &1.ended_at_us)
           ),
           do: 1,
           else: 0

      Repo.query!(
        """
        INSERT INTO health_apple_sleep_session_segments (
          session_id, ordinal, segment_key, canonical_label, provider_label,
          started_at, ended_at, started_at_us, ended_at_us, contained
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
          session_id,
          ordinal,
          segment_key(stage),
          stage.label,
          nil,
          stage.started_at,
          stage.ended_at,
          stage.started_at_us,
          stage.ended_at_us,
          contained
        ]
      )
    end)
  end

  defp insert_inputs!(session_id, cluster) do
    Enum.each(cluster.samples, fn sample ->
      Repo.query!(
        """
        INSERT INTO health_apple_sleep_session_inputs (session_id, source_object_id)
        VALUES (?, ?) ON CONFLICT DO NOTHING
        """,
        [session_id, sample.id]
      )
    end)
  end

  # Sessions from different lineages that cover the same time are separate rows
  # and are marked so that no consumer can treat them as additive.
  defp refresh_conflicts!(from_us, to_us) do
    overlap_count_sql = """
    SELECT COUNT(*) FROM health_apple_sleep_sessions other
    WHERE other.id != s.id
      AND other.projector_version = s.projector_version
      AND other.started_at_us < s.ended_at_us
      AND other.ended_at_us > s.started_at_us
      AND (other.source_instance_id != s.source_instance_id
           OR other.producer != s.producer
           OR other.device_id != s.device_id)
    """

    Repo.query!(
      """
      UPDATE health_apple_sleep_sessions AS s
      SET lineage_conflict_group_count = (#{overlap_count_sql}),
          resolution_state =
            CASE WHEN (#{overlap_count_sql}) > 0 THEN 'lineage_conflict' ELSE 'resolved' END
      WHERE s.projector_version = ?
        AND s.started_at_us <= ? AND s.ended_at_us >= ?
      """,
      [@projector_version, to_us, from_us]
    )
  end

  # Three ways to date a session, ranked by how much the evidence actually says,
  # and each recorded distinctly so a reader can always tell which one applied.
  #
  #   wake_day               a contributing sample carried a canonical capture
  #                          timezone. The evidence dates itself.
  #   inferred_from_location the hourly location timeline covers the wake
  #                          instant. Derived, but from recorded evidence about
  #                          where the owner was.
  #   assumed_home_zone      neither. The declared home place's zone is assumed.
  #                          This is a guess, and it is wrong exactly when it
  #                          matters most — for a night spent in another zone.
  #
  # `timezone_unknown` survives for the case where even a home place is absent,
  # so the projector still never invents a date it has no basis for at all.
  defp dating(cluster) do
    ended = DateTime.from_unix!(cluster.ended_at_us, :microsecond)

    case sample_timezone(cluster) do
      nil -> derived_dating(ended)
      timezone -> dated(ended, timezone, "wake_day")
    end
  end

  defp sample_timezone(cluster) do
    cluster.samples
    |> Enum.reject(&is_nil(&1.timezone))
    |> Enum.max_by(& &1.ended_at_us, fn -> nil end)
    |> case do
      nil -> nil
      sample -> sample.timezone
    end
  end

  defp derived_dating(ended) do
    case capture_timezone_at(ended) do
      {:ok, timezone, :location} ->
        dated(ended, timezone, "inferred_from_location")

      {:ok, timezone, :home} ->
        # The weakest of the three and the only one that is a guess rather than
        # a derivation, so it is the one that can be switched off. Turning it off
        # returns those sessions to `timezone_unknown` on the next rebuild;
        # readers who want the same effect without a rebuild can exclude
        # `assumed_home_zone` when they read.
        if assume_home_timezone?(),
          do: dated(ended, timezone, "assumed_home_zone"),
          else: undated(ended)

      _ ->
        undated(ended)
    end
  end

  defp assume_home_timezone? do
    Application.get_env(:mcp, :health_assume_home_timezone, false) == true
  end

  defp dated(ended, timezone, dating_state) do
    case DateTime.shift_zone(ended, timezone) do
      {:ok, local} ->
        day = local |> DateTime.to_date() |> Date.to_iso8601()
        {timezone, day, dating_state, day}

      _ ->
        undated(ended)
    end
  end

  defp undated(ended) do
    {nil, nil, "timezone_unknown", ended |> DateTime.to_date() |> Date.to_iso8601()}
  end

  # Injectable so the projector's tests stay hermetic and do not need the
  # environment context's repo checked out to compose a session.
  defp capture_timezone_at(ended) do
    case Application.get_env(
           :mcp,
           :health_capture_timezone_source,
           &Mcp.Environment.capture_timezone_at/1
         ) do
      resolver when is_function(resolver, 1) -> resolver.(ended)
      _ -> :error
    end
  end

  defp lineage_group(group) do
    CanonicalHash.sha256([
      "health_sleep_lineage",
      group.source_instance_id,
      group.producer,
      group.device_id
    ])
  end

  defp segment_key(stage) do
    CanonicalHash.sha256(["health_sleep_segment", stage.external_id, stage.revision])
  end

  defp input_hash(cluster) do
    cluster.samples
    |> Enum.map(
      &[
        &1.external_id,
        &1.revision,
        &1.mapping_version,
        &1.label,
        &1.started_at_us,
        &1.ended_at_us
      ]
    )
    |> CanonicalHash.sha256()
  end
end
