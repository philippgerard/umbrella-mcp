defmodule Mcp.Health.IntakeStatus do
  @moduledoc """
  Versioned import and coverage status for the Health intake pipeline.

  Everything the server can prove is derived from the ingest tables at read
  time. No counter is denormalized, so no counter can drift away from the data
  it describes.

  The document keeps three kinds of statement strictly apart:

    * `server_observed` - exact counts the server can prove.
    * `client_claimed` - the companion's unverified self-report, absent when no
      client has ever reported.
    * `completeness_claims` - the only places the word "complete" may appear,
      each with a closed definition.

  `projection` is the single stage that may claim completeness, and it means
  only that every accepted batch has finished processing. It never means the
  history is complete: HealthKit makes a denied read indistinguishable from an
  absence of data, its deletion records are temporary, and the API that reports
  a limited history window is unavailable on the companion's deployment target.
  `healthkit_history` is therefore permanently `not_provable`.
  """

  alias Mcp.Health.AppleHealth.OriginMap
  alias Mcp.Health.{Projection, ReadFilters}

  @status_version 1
  # scan_rows is the budget above which the expensive per-object aggregates are
  # omitted. Like every other cap here it can only be lowered by configuration,
  # so an operator on a large store can shrink this read without a deploy.
  @limits %{
    sources: 50,
    resource_kinds: 40,
    failure_codes: 40,
    scan_lanes: 64,
    scan_rows: 2_000_000
  }
  @env_key :health_read_limits

  @history_reasons [
    "read_authorization_not_observable",
    "deletion_records_are_temporary",
    "limited_history_window_api_unavailable"
  ]

  @doc """
  Build the status document.

  `opts` accepts an exact `connector` slug and `include_client_claims`.
  """
  def summary(opts \\ %{}) do
    opts = stringify(opts)

    with {:ok, connector} <- validate_connector(opts),
         {:ok, include_claims} <- validate_flag(opts, "include_client_claims", true) do
      ReadFilters.in_read_snapshot(fn -> build(connector, include_claims) end)
    end
  end

  defp build(connector, include_claims) do
    with {:ok, sources} <- sources(connector) do
      counts_state = counts_state()

      instance_ids = Enum.map(sources, & &1["id"])

      details =
        case {sources, counts_state} do
          {[], _} -> {:ok, %{}}
          {_, "too_large"} -> lean_details(instance_ids)
          _ -> details(instance_ids)
        end

      with {:ok, details} <- details do
        {:ok,
         %{
           "status_version" => @status_version,
           "projector_version" => Projection.projector_version(),
           "counts_state" => counts_state,
           "sources" =>
             Enum.map(sources, &shape_source(&1, details, counts_state, include_claims)),
           "notes" => notes(counts_state)
         }}
      end
    end
  end

  # An O(1) upper bound on stored source objects. Above the budget the grouped
  # aggregates are omitted rather than turning a status read into a full scan.
  defp counts_state do
    [%{"watermark" => watermark}] =
      ReadFilters.query_maps(
        "SELECT COALESCE(MAX(id), 0) AS watermark FROM health_source_objects",
        []
      )

    if watermark > limit(:scan_rows), do: "too_large", else: "exact"
  end

  # Above the scan budget only the cheap, already-aggregated batch bookkeeping and
  # the bounded scan reports are read. The expensive per-object grouped
  # aggregates are omitted and reported as omitted rather than approximated.
  defp lean_details(instance_ids) do
    with {:ok, batches} <- batches(instance_ids),
         {:ok, failures} <- failures(instance_ids),
         {:ok, series} <- quantity_series(instance_ids),
         {:ok, scans, scans_truncated} <- scan_reports(instance_ids) do
      {:ok,
       %{
         batches: batches,
         failures: failures,
         series: series,
         scans: scans,
         scans_truncated: scans_truncated
       }}
    end
  end

  defp details(instance_ids) do
    with {:ok, batches} <- batches(instance_ids),
         {:ok, failures} <- failures(instance_ids),
         {:ok, objects} <- objects(instance_ids),
         {:ok, coverage} <- coverage(instance_ids),
         {:ok, metrics} <- metric_visibility(instance_ids),
         {:ok, typed} <- typed_fact_counts(instance_ids),
         {:ok, visibility} <- read_visibility(instance_ids),
         {:ok, series} <- quantity_series(instance_ids),
         {:ok, scans, scans_truncated} <- scan_reports(instance_ids),
         {:ok, producers} <- healthkit_producers(instance_ids),
         :ok <- bounded_resource_kinds(objects) do
      {:ok,
       %{
         batches: batches,
         failures: failures,
         objects: objects,
         coverage: coverage,
         metrics: metrics,
         typed: typed,
         visibility: visibility,
         series: series,
         scans: scans,
         scans_truncated: scans_truncated,
         producers: producers
       }}
    end
  end

  # ── source-level shaping ────────────────────────────────────────────────────

  defp shape_source(source, details, counts_state, include_claims) do
    id = source["id"]

    batches = get(details, :batches, id, [])
    by_status = Map.new(batches, &{&1["status"], &1})
    objects = get(details, :objects, id, [])
    failures = get(details, :failures, id, [])

    accepted_batches = count_of(by_status, "accepted")
    failed_batches = count_of(by_status, "failed")
    pending_objects = state_count(objects, "accepted")

    projection_state =
      cond do
        failed_batches > 0 -> "failed"
        accepted_batches > 0 or pending_objects > 0 -> "pending"
        true -> "complete"
      end

    base = %{
      "source_ref" => source["source_ref"],
      "connector" => source["connector"],
      "transport_kinds" => transport_kinds(batches),
      "counts_state" => counts_state,
      "history_coverage" => %{"claim" => "not_provable", "reasons" => @history_reasons}
    }

    base
    |> Map.put("intake", intake_block(by_status, objects, counts_state))
    |> Map.put(
      "projection",
      projection_block(
        projection_state,
        accepted_batches,
        pending_objects,
        failures,
        counts_state
      )
    )
    |> Map.put("revisions", revisions_block(objects, counts_state))
    |> Map.put(
      "evidence_only",
      evidence_block(objects, get(details, :series, id, []), counts_state)
    )
    |> Map.put("types", types_block(id, details, counts_state))
    |> Map.put("read_visibility", visibility_block(get(details, :visibility, id, nil)))
    |> Map.put("healthkit_producers", producers_block(get(details, :producers, id, [])))
    |> maybe_put_claims(id, details, include_claims)
  end

  defp intake_block(by_status, objects, counts_state) do
    accepted_at =
      by_status |> Map.values() |> Enum.map(& &1["first_accepted_at"]) |> Enum.reject(&is_nil/1)

    last_at =
      by_status |> Map.values() |> Enum.map(& &1["last_accepted_at"]) |> Enum.reject(&is_nil/1)

    %{
      "claim_basis" => "server_authoritative",
      "batches" => %{
        "accepted" => count_of(by_status, "accepted"),
        "projected" => count_of(by_status, "projected"),
        "failed" => count_of(by_status, "failed"),
        "total" => by_status |> Map.values() |> Enum.reduce(0, &(&1["count"] + &2))
      },
      "objects" => bounded(counts_state, fn -> total_objects(objects) end),
      "first_accepted_at" => Enum.min(accepted_at, fn -> nil end),
      "last_accepted_at" => Enum.max(last_at, fn -> nil end)
    }
  end

  defp projection_block(state, accepted_batches, pending_objects, failures, counts_state) do
    %{
      "claim_basis" => "server_authoritative",
      "state" => state,
      "pending_batches" => accepted_batches,
      "pending_objects" => bounded(counts_state, fn -> pending_objects end),
      # A projection job cancels on any non-storage error, so a failed batch is
      # terminal and needs an explicit operator action rather than a retry.
      "terminal_failures" => failures != [],
      "failed_batches" =>
        Enum.map(failures, fn row ->
          %{
            "failure_phase" => row["failure_phase"],
            "failure_code" => safe_code(row["failure_code"]),
            "count" => row["count"],
            "first_failed_at" => row["first_failed_at"],
            "last_failed_at" => row["last_failed_at"]
          }
        end)
    }
  end

  defp revisions_block(objects, counts_state) do
    bounded(counts_state, fn ->
      %{
        "current_objects" => state_count(objects, "projected"),
        "superseded_objects" => state_count(objects, "superseded"),
        "tombstoned_objects" => state_count(objects, "tombstoned"),
        "accepted_objects" => state_count(objects, "accepted")
      }
    end)
  end

  defp evidence_block(objects, series, counts_state) do
    series_counts =
      Map.new(~w(staging validated complete tombstoned), fn status ->
        {status,
         series |> Enum.filter(&(&1["status"] == status)) |> Enum.reduce(0, &(&1["count"] + &2))}
      end)

    %{
      "objects_with_unmapped_fields" =>
        bounded(counts_state, fn -> sum_where(objects, "unmapped_objects") end),
      "unmapped_field_total" => bounded(counts_state, fn -> sum_where(objects, "unmapped") end),
      "timezone_unknown_objects" =>
        bounded(counts_state, fn -> sum_where(objects, "timezone_unknown") end),
      "timezone_unknown_with_raw_zone" =>
        bounded(counts_state, fn -> sum_where(objects, "timezone_unknown_with_raw") end),
      "timezone_unknown_note" =>
        "timezone_unknown_objects counts objects with no canonical capture timezone. " <>
          "timezone_unknown_with_raw_zone is the subset whose producer did supply a value " <>
          "that was not a known IANA identifier, so the original string is still retained as " <>
          "evidence. The two are different problems: the remainder carried no timezone at all, " <>
          "and only a guess could date it.",
      "unmapped_field_note" =>
        "unmapped_field_total counts source fields that produced no typed fact. It aggregates unsupported HealthKit types, condensed count>1 quantity series, samples whose capture timezone is unknown, and automated samples without device provenance. It is not a per-type support claim.",
      "quantity_series" => series_counts,
      "derived_sleep_backfill" => Mcp.Health.AppleHealth.SleepBackfill.progress(),
      "quantity_series_note" =>
        "Apple quantity series are retained as evidence and are never expanded into typed observations. Read their points with health.get_quantity_series_points."
    }
  end

  defp types_block(_id, _details, "too_large"), do: []

  defp types_block(id, details, _counts_state) do
    objects = get(details, :objects, id, [])
    coverage = get(details, :coverage, id, []) |> Map.new(&{&1["resource_kind"], &1})
    metrics = get(details, :metrics, id, []) |> Enum.group_by(& &1["resource_kind"])
    typed = get(details, :typed, id, []) |> Map.new(&{&1["resource_kind"], &1})

    objects
    |> Enum.group_by(& &1["resource_kind"])
    |> Enum.sort_by(fn {resource_kind, _rows} -> resource_kind end)
    |> Enum.map(fn {resource_kind, rows} ->
      dates = Map.get(coverage, resource_kind, %{})
      facts = Map.get(typed, resource_kind, %{})

      %{
        "resource_kind" => resource_kind,
        "current_objects" => state_count(rows, "projected"),
        "superseded_objects" => state_count(rows, "superseded"),
        "tombstoned_objects" => state_count(rows, "tombstoned"),
        "accepted_objects" => state_count(rows, "accepted"),
        "earliest_local_date" => Map.get(dates, "earliest_local_date"),
        "latest_local_date" => Map.get(dates, "latest_local_date"),
        "coverage_claim" => "observed_range_only",
        "visible_sessions" => Map.get(facts, "sessions", 0),
        "visible_assessments" => Map.get(facts, "assessments", 0),
        "metrics" =>
          metrics
          |> Map.get(resource_kind, [])
          |> Enum.sort_by(& &1["metric_id"])
          |> Enum.map(fn metric ->
            %{
              "metric_id" => metric["metric_id"],
              "visible_observations" => metric["count"],
              "earliest_local_date" => metric["earliest_local_date"],
              "latest_local_date" => metric["latest_local_date"],
              "coverage_claim" => "observed_range_only"
            }
          end),
        "projection_note" => projection_note(resource_kind, facts)
      }
    end)
  end

  # Makes a deliberate gap visible instead of silently absent: a resource kind
  # that is retained but produces no typed fact says so.
  defp projection_note(resource_kind, facts) do
    typed_total =
      Map.get(facts, "observations", 0) + Map.get(facts, "sessions", 0) +
        Map.get(facts, "assessments", 0)

    cond do
      typed_total > 0 ->
        nil

      resource_kind == "apple_health.sleep_sample" ->
        # Raw sleep never becomes a typed fact on its own object; it is composed
        # into derived sessions, so point at that surface rather than implying
        # the evidence is unused.
        "composed_into_derived_sleep_sessions"

      true ->
        "evidence_only_no_typed_facts"
    end
  end

  # Undeclared producers are listed so an owner can turn "unknown HealthKit app"
  # into a declared mirror without archaeology, and so a mirror that is already
  # declared is visibly attributed.
  defp producers_block(producers) do
    Enum.map(producers, &Map.delete(&1, "source_instance_id"))
  end

  defp visibility_block(nil) do
    %{"claim_basis" => "server_authoritative"}
  end

  defp visibility_block(row) do
    %{
      "claim_basis" => "server_authoritative",
      "observations" => row["observations"],
      "sessions" => row["sessions"],
      "session_segments" => row["session_segments"],
      "assessments" => row["assessments"],
      "daily_projections" => row["daily_projections"]
    }
  end

  defp maybe_put_claims(source, _id, _details, false), do: source

  defp maybe_put_claims(source, id, details, true) do
    case get(details, :scans, id, []) do
      [] ->
        Map.put(source, "device_scan", %{
          "claim_basis" => "unreported",
          "state" => "unknown",
          "reason" => "no_client_scan_report_received"
        })

      lanes ->
        Map.put(source, "device_scan", %{
          "claim_basis" => "client_reported",
          "state" => scan_state(lanes),
          "unverified" => true,
          "truncated" => Map.get(details, :scans_truncated, false),
          "note" =>
            "Reported by the companion and not verifiable by the server. HealthKit cannot reveal a denied read permission, so this never proves history completeness.",
          "lanes" =>
            Enum.map(lanes, fn lane ->
              %{
                "lane" => lane["lane"],
                "scan_state" => lane["scan_state"],
                "catch_up_complete" => lane["catch_up_complete"] == 1,
                "baseline_available" => lane["baseline_available"] == 1,
                "discovered_record_count" => lane["discovered_record_count"],
                "confirmed_record_count" => lane["confirmed_record_count"],
                "open_record_count" => lane["open_record_count"],
                "resolved_without_confirmation_count" =>
                  lane["resolved_without_confirmation_count"],
                "report_seq" => lane["report_seq"],
                "reported_at" => lane["reported_at"],
                "received_at" => lane["received_at"]
              }
            end)
        })
    end
  end

  # Never "complete": a caught-up query lane is a statement about that lane, not
  # about what HealthKit holds.
  defp scan_state(lanes) do
    cond do
      Enum.all?(lanes, &(&1["catch_up_complete"] == 1)) -> "caught_up_claimed"
      Enum.any?(lanes, &(&1["scan_state"] == "scanning")) -> "scanning"
      Enum.all?(lanes, &(&1["scan_state"] == "paused")) -> "paused"
      true -> "scanning"
    end
  end

  # ── queries ─────────────────────────────────────────────────────────────────

  defp sources(connector) do
    limit = limit(:sources)
    {sql, params} = if connector, do: {" WHERE connector = ?", [connector]}, else: {"", []}

    rows =
      ReadFilters.query_maps(
        """
        SELECT id, source_ref, connector
        FROM health_source_instances#{sql}
        ORDER BY connector, source_ref
        LIMIT ?
        """,
        params ++ [limit + 1]
      )

    with :ok <- ReadFilters.within_limit(rows, limit, :sources), do: {:ok, rows}
  end

  defp batches([]), do: {:ok, %{}}

  defp batches(ids) do
    grouped(
      """
      SELECT source_instance_id, status, COUNT(*) AS count,
             SUM(object_count) AS object_count,
             MIN(accepted_at) AS first_accepted_at,
             MAX(accepted_at) AS last_accepted_at,
             group_concat(DISTINCT transport_kind) AS transport_kinds
      FROM health_ingest_batches
      WHERE source_instance_id IN (#{placeholders(ids)})
      GROUP BY source_instance_id, status
      """,
      ids
    )
  end

  defp failures([]), do: {:ok, %{}}

  defp failures(ids) do
    limit = limit(:failure_codes)

    rows =
      ReadFilters.query_maps(
        """
        SELECT source_instance_id, failure_phase, failure_code, COUNT(*) AS count,
               MIN(failed_at) AS first_failed_at, MAX(failed_at) AS last_failed_at
        FROM health_ingest_batches
        WHERE source_instance_id IN (#{placeholders(ids)}) AND status = 'failed'
        GROUP BY source_instance_id, failure_phase, failure_code
        ORDER BY count DESC, failure_phase, failure_code
        LIMIT ?
        """,
        ids ++ [limit + 1]
      )

    with :ok <- ReadFilters.within_limit(rows, limit, :failure_codes),
         do: {:ok, Enum.group_by(rows, & &1["source_instance_id"])}
  end

  defp objects([]), do: {:ok, %{}}

  defp objects(ids) do
    limit = limit(:resource_kinds) * length(ids) * 4

    rows =
      ReadFilters.query_maps(
        """
        SELECT source_instance_id, resource_kind, projection_state, COUNT(*) AS count,
               SUM(unmapped_count) AS unmapped,
               SUM(CASE WHEN unmapped_count > 0 THEN 1 ELSE 0 END) AS unmapped_objects,
               SUM(CASE WHEN timezone IS NULL THEN 1 ELSE 0 END) AS timezone_unknown,
               -- Read the retained string itself rather than mapping_version.
               -- That column means "raw_time_zone present" only for objects that
               -- cannot carry a quantity series: `maybe_put_quantity_series/3`
               -- also bumps it for series and manifest evidence, so using it
               -- would count undatable series samples as recoverable. The AND
               -- short-circuits, so the JSON is only parsed for rows that are
               -- already undatable.
               SUM(
                 CASE
                   WHEN timezone IS NULL
                        AND json_extract(envelope_json, '$.payload.metadata.raw_time_zone')
                            IS NOT NULL
                   THEN 1
                   ELSE 0
                 END
               ) AS timezone_unknown_with_raw
        FROM health_source_objects
        WHERE source_instance_id IN (#{placeholders(ids)})
        GROUP BY source_instance_id, resource_kind, projection_state
        LIMIT ?
        """,
        ids ++ [limit + 1]
      )

    with :ok <- ReadFilters.within_limit(rows, limit, :resource_kinds),
         do: {:ok, Enum.group_by(rows, & &1["source_instance_id"])}
  end

  # Which HealthKit apps actually wrote evidence, and whether each is declared as
  # a mirror of a connector this installation also syncs directly.
  #
  # The bundle id is read from stored evidence rather than guessed. Showing it to
  # the owner is a different act from inferring a provider identity during
  # ingest: the ingest path still refuses to conclude that a foreign bundle id
  # means WHOOP or Withings, and nothing is attributed until the owner declares
  # it. A bundle id is a public application identifier, not a credential, a
  # device identifier, or a measurement.
  # No empty-list clause: `build/2` returns before `details/1` when there are no
  # source instances, so this is only ever called with a non-empty list.
  defp healthkit_producers(ids) do
    limit = limit(:resource_kinds)

    rows =
      ReadFilters.query_maps(
        """
        SELECT so.source_instance_id, so.producer, COUNT(*) AS object_count,
               MIN(so.local_date) AS earliest_local_date,
               MAX(so.local_date) AS latest_local_date,
               MIN(so.id) AS sample_object_id
        FROM health_source_objects so
        WHERE so.source_instance_id IN (#{placeholders(ids)})
          AND so.is_current = 1 AND so.projection_state = 'projected'
          AND so.producer LIKE 'healthkit.%'
        GROUP BY so.source_instance_id, so.producer
        ORDER BY object_count DESC, so.producer
        LIMIT ?
        """,
        ids ++ [limit + 1]
      )

    with :ok <- ReadFilters.within_limit(rows, limit, :healthkit_producers) do
      {:ok, rows |> Enum.map(&shape_producer/1) |> Enum.group_by(& &1["source_instance_id"])}
    end
  end

  defp shape_producer(row) do
    declared = OriginMap.attributed_connector(row["producer"])

    %{
      "source_instance_id" => row["source_instance_id"],
      "producer" => row["producer"],
      "bundle_id" => bundle_id(row["sample_object_id"]),
      "declared_mirror_of" => with({:ok, connector} <- declared, do: connector, else: (_ -> nil)),
      "object_count" => row["object_count"],
      "earliest_local_date" => row["earliest_local_date"],
      "latest_local_date" => row["latest_local_date"]
    }
  end

  defp bundle_id(object_id) do
    ReadFilters.query_maps(
      "SELECT envelope_json FROM health_source_objects WHERE id = ?",
      [object_id]
    )
    |> case do
      [%{"envelope_json" => json}] when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, %{"payload" => %{"source" => %{"bundle_id" => bundle}}}} when is_binary(bundle) ->
            if byte_size(bundle) <= 160, do: bundle

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp coverage([]), do: {:ok, %{}}

  defp coverage(ids) do
    grouped(
      """
      SELECT source_instance_id, resource_kind,
             MIN(local_date) AS earliest_local_date,
             MAX(local_date) AS latest_local_date
      FROM health_source_objects
      WHERE source_instance_id IN (#{placeholders(ids)})
        AND is_current = 1 AND projection_state = 'projected'
      GROUP BY source_instance_id, resource_kind
      """,
      ids
    )
  end

  defp metric_visibility([]), do: {:ok, %{}}

  defp metric_visibility(ids) do
    grouped(
      """
      SELECT so.source_instance_id, so.resource_kind, o.metric_id, COUNT(*) AS count,
             MIN(o.local_date) AS earliest_local_date,
             MAX(o.local_date) AS latest_local_date
      FROM health_observations o
      JOIN health_source_objects so ON so.id = o.source_object_id
      WHERE so.source_instance_id IN (#{placeholders(ids)})
        AND so.is_current = 1 AND so.projection_state = 'projected'
      GROUP BY so.source_instance_id, so.resource_kind, o.metric_id
      """,
      ids
    )
  end

  defp typed_fact_counts([]), do: {:ok, %{}}

  # Grouped aggregates, never a row plus correlated subqueries per source
  # object: at Apple sample volume that shape would issue millions of subqueries
  # and materialize one row per stored object.
  defp typed_fact_counts(ids) do
    with {:ok, observations} <- typed_fact_kind(ids, "health_observations", "o"),
         {:ok, sessions} <- typed_fact_kind(ids, "health_sessions", "s"),
         {:ok, assessments} <- typed_fact_kind(ids, "health_provider_assessments", "a") do
      instance_ids =
        [observations, sessions, assessments] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

      {:ok,
       Map.new(instance_ids, fn instance_id ->
         kinds =
           [observations, sessions, assessments]
           |> Enum.flat_map(&Map.get(&1, instance_id, %{}))
           |> Enum.map(&elem(&1, 0))
           |> Enum.uniq()

         {instance_id,
          Enum.map(kinds, fn resource_kind ->
            %{
              "resource_kind" => resource_kind,
              "observations" => fact_count(observations, instance_id, resource_kind),
              "sessions" => fact_count(sessions, instance_id, resource_kind),
              "assessments" => fact_count(assessments, instance_id, resource_kind)
            }
          end)}
       end)}
    end
  end

  defp typed_fact_kind(ids, table, alias_name) do
    rows =
      ReadFilters.query_maps(
        """
        SELECT so.source_instance_id, so.resource_kind, COUNT(*) AS count
        FROM #{table} AS #{alias_name}
        JOIN health_source_objects so ON so.id = #{alias_name}.source_object_id
        WHERE so.source_instance_id IN (#{placeholders(ids)})
          AND so.is_current = 1 AND so.projection_state = 'projected'
        GROUP BY so.source_instance_id, so.resource_kind
        """,
        ids
      )

    {:ok,
     rows
     |> Enum.group_by(& &1["source_instance_id"])
     |> Map.new(fn {instance_id, kind_rows} ->
       {instance_id, Map.new(kind_rows, &{&1["resource_kind"], &1["count"]})}
     end)}
  end

  defp fact_count(counts, instance_id, resource_kind) do
    counts |> Map.get(instance_id, %{}) |> Map.get(resource_kind, 0)
  end

  defp read_visibility([]), do: {:ok, %{}}

  defp read_visibility(ids) do
    rows =
      ReadFilters.query_maps(
        """
        SELECT si.id AS source_instance_id,
               (SELECT COUNT(*) FROM health_observations o
                  JOIN health_source_objects so ON so.id = o.source_object_id
                 WHERE so.source_instance_id = si.id AND so.is_current = 1
                   AND so.projection_state = 'projected') AS observations,
               (SELECT COUNT(*) FROM health_sessions hs
                  JOIN health_source_objects so ON so.id = hs.source_object_id
                 WHERE so.source_instance_id = si.id AND so.is_current = 1
                   AND so.projection_state = 'projected') AS sessions,
               (SELECT COUNT(*) FROM health_session_segments ss
                  JOIN health_sessions hs ON hs.id = ss.session_id
                  JOIN health_source_objects so ON so.id = hs.source_object_id
                 WHERE so.source_instance_id = si.id AND so.is_current = 1
                   AND so.projection_state = 'projected') AS session_segments,
               (SELECT COUNT(*) FROM health_provider_assessments a
                  JOIN health_source_objects so ON so.id = a.source_object_id
                 WHERE so.source_instance_id = si.id AND so.is_current = 1
                   AND so.projection_state = 'projected') AS assessments,
               (SELECT COUNT(*) FROM health_daily_projections p
                 WHERE p.source_instance_id = si.id
                   AND p.projector_version = ?) AS daily_projections
        FROM health_source_instances si
        WHERE si.id IN (#{placeholders(ids)})
        """,
        [Projection.projector_version() | ids]
      )

    {:ok, Map.new(rows, &{&1["source_instance_id"], &1})}
  end

  defp quantity_series([]), do: {:ok, %{}}

  defp quantity_series(ids) do
    grouped(
      """
      SELECT source_instance_id, status, COUNT(*) AS count
      FROM health_apple_quantity_series
      WHERE source_instance_id IN (#{placeholders(ids)})
      GROUP BY source_instance_id, status
      """,
      ids
    )
  end

  defp scan_reports([]), do: {:ok, %{}}

  # The scan-report table is written by an untrusted, shared-bearer side channel
  # and grows with every installation. Failing the whole status document when it
  # gets long would let that side channel disable the operator's only view of the
  # pipeline, so the newest reports are kept and the rest are reported as
  # truncated instead.
  defp scan_reports(ids) do
    limit = limit(:scan_lanes)

    rows =
      ReadFilters.query_maps(
        """
        SELECT source_instance_id, lane, scan_state, baseline_available,
               discovered_record_count, confirmed_record_count, open_record_count,
               resolved_without_confirmation_count, catch_up_complete,
               report_seq, reported_at, received_at
        FROM health_intake_scan_reports
        WHERE source_instance_id IN (#{placeholders(ids)})
        ORDER BY received_at DESC, source_instance_id, lane
        LIMIT ?
        """,
        ids ++ [limit + 1]
      )

    truncated? = length(rows) > limit

    grouped =
      rows
      |> Enum.take(limit)
      |> Enum.sort_by(&{&1["source_instance_id"], &1["lane"]})
      |> Enum.group_by(& &1["source_instance_id"])

    {:ok, grouped, truncated?}
  end

  # The grouped object query is bounded overall, but one source could still
  # consume the whole budget. Cap the per-source type list explicitly so the
  # response size is bounded per source, and fail closed rather than truncate.
  defp bounded_resource_kinds(objects) do
    limit = limit(:resource_kinds)

    objects
    |> Enum.find(fn {_instance_id, rows} ->
      rows |> Enum.map(& &1["resource_kind"]) |> Enum.uniq() |> length() > limit
    end)
    |> case do
      nil -> :ok
      _ -> ReadFilters.within_limit(List.duplicate(:over, limit + 1), limit, :resource_kinds)
    end
  end

  defp grouped(sql, ids) do
    {:ok, sql |> ReadFilters.query_maps(ids) |> Enum.group_by(& &1["source_instance_id"])}
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp placeholders(ids), do: Enum.map_join(ids, ",", fn _ -> "?" end)

  defp get(details, key, id, default),
    do: details |> Map.get(key, %{}) |> Map.get(id, default)

  defp count_of(by_status, status), do: get_in(by_status, [status, "count"]) || 0

  defp state_count(rows, state) do
    rows |> Enum.filter(&(&1["projection_state"] == state)) |> Enum.reduce(0, &(&1["count"] + &2))
  end

  defp total_objects(rows), do: Enum.reduce(rows, 0, &(&1["count"] + &2))

  defp sum_where(rows, field), do: Enum.reduce(rows, 0, &((&1[field] || 0) + &2))

  defp transport_kinds(batches) do
    batches
    |> Enum.flat_map(&ReadFilters.split_transport_kinds(&1["transport_kinds"]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp bounded("too_large", _fun), do: nil
  defp bounded(_counts_state, fun), do: fun.()

  # failure_code is code-owned and already bounded, but the read boundary
  # refuses to forward anything that does not look like a code.
  defp safe_code(code) when is_binary(code) do
    if Regex.match?(~r/\A[a-z0-9_]{1,80}\z/, code), do: code, else: "unclassified"
  end

  defp safe_code(_code), do: "unclassified"

  defp notes("too_large") do
    [
      "Object-level counts were omitted because the stored source-object volume exceeds the status scan budget."
    ]
  end

  defp notes(_counts_state), do: []

  defp limit(kind), do: ReadFilters.query_limit(@limits, kind, @env_key)

  defp validate_connector(opts) do
    case Map.get(opts, "connector") do
      nil ->
        {:ok, nil}

      value ->
        case ReadFilters.validate_slug_filter(value, 80, "connector") do
          :ok -> {:ok, value}
          error -> error
        end
    end
  end

  defp validate_flag(opts, key, default) do
    case Map.get(opts, key) do
      nil -> {:ok, default}
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, "invalid_#{key}"}
    end
  end

  defp stringify(opts) when is_map(opts),
    do: Map.new(opts, fn {key, value} -> {to_string(key), value} end)

  defp stringify(_opts), do: %{}
end
