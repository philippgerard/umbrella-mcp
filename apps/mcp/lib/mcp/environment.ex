defmodule Mcp.Environment do
  @moduledoc """
  Persistence for the environment context: canonical places, an hourly location
  timeline, provider weather/air/pollen observations, daily aggregates, and
  background-sync bookkeeping.

  Hour ranges are half-open (`from <= hour < to`) and use aligned UTC Unix
  seconds. Daily ranges are inclusive. All bookkeeping timestamps are Unix
  milliseconds. A manually pinned location hour is never replaced or deleted by
  an automatic reconciliation.
  """

  import Ecto.Query

  alias Mcp.Environment.{
    EnvironmentDay,
    EnvironmentHour,
    LocationHour,
    LocationNormalization,
    LocationObservation,
    Place,
    SyncState
  }

  alias Mcp.Environment.LocationAdapters
  alias Mcp.Repos.Environment, as: Repo

  @place_fields ~w(canonical_label country_code latitude longitude timezone provider provider_id home created_at updated_at)a
  @place_replace_fields ~w(canonical_label country_code latitude longitude timezone home updated_at)a
  @location_fields ~w(hour_at place_id source confidence reason evidence_uid evidence_href evidence_etag anchor_at manual updated_at)a
  @location_replace_fields ~w(place_id source confidence reason evidence_uid evidence_href evidence_etag anchor_at manual updated_at)a
  @location_observation_fields ~w(event_uid source source_topic tracker_id event_type observed_at received_at latitude longitude accuracy_m altitude_m velocity_kmh vertical_accuracy_m battery_percent course_deg connection trigger transition_event waypoint raw_payload place_id)a
  @sync_fields ~w(last_run_at last_success_at last_error last_row_count cursor)a
  @max_manual_hours 24 * 366

  def now_ms, do: System.system_time(:millisecond)

  @doc "The environment context's local-day timezone."
  def timezone, do: Application.get_env(:mcp, :local_tz, "Etc/UTC")

  @doc "Today's date in the environment context's configured local timezone."
  def today_local do
    DateTime.utc_now() |> DateTime.shift_zone!(timezone()) |> DateTime.to_date()
  end

  # ── city normalization cache ────────────────────────────────────────────────

  @doc "Return a cached high-confidence city normalization by opaque source hash."
  def get_location_normalization(source_hash) when is_binary(source_hash) do
    Repo.get(LocationNormalization, String.downcase(source_hash))
  end

  def get_location_normalization(_source_hash), do: nil

  @doc "Insert or refresh a city normalization without retaining its source text."
  def upsert_location_normalization(attrs) when is_map(attrs) or is_list(attrs) do
    now = now_ms()

    attrs =
      attrs
      |> known_attrs(~w(source_hash city country_code confidence model)a)
      |> Map.put_new(:confidence, "high")
      |> Map.put(:created_at, now)
      |> Map.put(:updated_at, now)

    changeset = LocationNormalization.changeset(%LocationNormalization{}, attrs)

    Repo.insert(changeset,
      on_conflict: {:replace, [:city, :country_code, :confidence, :model, :updated_at]},
      conflict_target: [:source_hash],
      returning: true
    )
  end

  def upsert_location_normalization(_attrs), do: {:error, :invalid_attributes}

  # ── places ──────────────────────────────────────────────────────────────────

  @doc """
  Insert or update a canonical place, idempotently keyed by
  `{provider, provider_id}`. Open-Meteo geocoder candidates are accepted
  directly: `display_name`/`name` map to `canonical_label`, and `lat`/`lon` are
  accepted as coordinate aliases.
  """
  def upsert_place(attrs) when is_map(attrs) or is_list(attrs) do
    now = now_ms()

    attrs = known_attrs(attrs, @place_fields ++ [:display_name, :name, :lat, :lon])
    home_explicit? = Map.has_key?(attrs, :home)

    attrs =
      attrs
      |> alias_attr(:canonical_label, [:display_name, :name])
      |> alias_attr(:latitude, [:lat])
      |> alias_attr(:longitude, [:lon])
      |> stringify_attr(:provider)
      |> stringify_attr(:provider_id)
      |> Map.put_new(:home, false)
      |> Map.put(:created_at, now)
      |> Map.put(:updated_at, now)

    changeset = Place.changeset(%Place{}, attrs)

    replace_fields =
      if home_explicit?, do: @place_replace_fields, else: @place_replace_fields -- [:home]

    replace_fields =
      if is_nil(Ecto.Changeset.get_field(changeset, :country_code)),
        do: replace_fields -- [:country_code],
        else: replace_fields

    if changeset.valid? do
      transaction_result(fn ->
        if Ecto.Changeset.get_field(changeset, :home) do
          Repo.update_all(from(p in Place, where: p.home == true),
            set: [home: false, updated_at: now]
          )
        end

        case Repo.insert(changeset,
               on_conflict: {:replace, replace_fields},
               conflict_target: [:provider, :provider_id],
               returning: true
             ) do
          {:ok, _} ->
            find_place(
              Ecto.Changeset.get_field(changeset, :provider),
              Ecto.Changeset.get_field(changeset, :provider_id)
            )

          {:error, failed_changeset} ->
            Repo.rollback(failed_changeset)
        end
      end)
    else
      {:error, changeset}
    end
  end

  def upsert_place(_), do: {:error, :invalid_attributes}

  @doc "Return a place by numeric id, or nil."
  def get_place(id) when is_integer(id), do: Repo.get(Place, id)
  def get_place(_), do: nil

  @doc "Return a place by provider identity, or nil."
  def find_place(provider, provider_id) when is_atom(provider) or is_binary(provider) do
    Repo.one(
      from(p in Place,
        where: p.provider == ^to_string(provider) and p.provider_id == ^to_string(provider_id)
      )
    )
  end

  def find_place(_, _), do: nil

  @doc "List every known place, with the home place first and then by label."
  def list_places do
    Repo.all(from(p in Place, order_by: [desc: p.home, asc: p.canonical_label, asc: p.id]))
  end

  @doc """
  Delete obsolete calendar-coordinate places only after every relational and
  daily-snapshot reference has disappeared.

  Provider-backed and home places are never considered. The JSON check keeps a
  secondary location embedded in an older daily aggregate from becoming a
  dangling Inspector relation even though it has no database foreign key.
  """
  def prune_unreferenced_calendar_geo_places do
    sql = """
    DELETE FROM places
    WHERE provider = 'calendar_geo'
      AND home = 0
      AND NOT EXISTS (
        SELECT 1 FROM location_hours WHERE location_hours.place_id = places.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM environment_hours WHERE environment_hours.place_id = places.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM environment_days WHERE environment_days.primary_place_id = places.id
      )
      AND NOT EXISTS (
        SELECT 1
        FROM environment_days, json_each(environment_days.locations) AS location
        WHERE CAST(json_extract(location.value, '$.place_id') AS INTEGER) = places.id
      )
    """

    sql_count(sql, [])
  end

  @doc "Return the configured home place, or nil."
  def home_place, do: Repo.one(from(p in Place, where: p.home == true, limit: 1))

  @doc "Atomically make one existing place the sole home place."
  def set_home_place(place_or_id) do
    with id when is_integer(id) <- place_id(place_or_id) do
      transaction_result(fn ->
        now = now_ms()

        Repo.update_all(from(p in Place, where: p.home == true and p.id != ^id),
          set: [home: false, updated_at: now]
        )

        case Repo.update_all(from(p in Place, where: p.id == ^id),
               set: [home: true, updated_at: now]
             ) do
          {1, _} -> Repo.get!(Place, id)
          {0, _} -> Repo.rollback(:place_not_found)
        end
      end)
    else
      _ -> {:error, :place_not_found}
    end
  end

  # ── hourly locations ────────────────────────────────────────────────────────

  @doc """
  Upsert one location hour. The `manual` bit is derived from `source`; an
  automatic row returns an existing manual row unchanged rather than replacing
  it.
  """
  def upsert_location_hour(attrs) when is_map(attrs) or is_list(attrs) do
    changeset = location_changeset(attrs)

    cond do
      not changeset.valid? ->
        {:error, changeset}

      is_nil(get_place(Ecto.Changeset.get_field(changeset, :place_id))) ->
        {:error, Ecto.Changeset.add_error(changeset, :place_id, "does not exist")}

      true ->
        transaction_result(fn ->
          case insert_location_hour(changeset) do
            {:ok, row} -> row
            {:error, failed_changeset} -> Repo.rollback(failed_changeset)
          end
        end)
    end
  end

  def upsert_location_hour(_), do: {:error, :invalid_attributes}

  @doc """
  Replace all automatic location hours in a half-open range. Manual hours in the
  range survive untouched. Every supplied row must be automatic, unique by hour,
  and lie inside the replacement range.
  """
  def replace_automatic_location_hours(from, to, rows) when is_list(rows) do
    with {:ok, from_epoch, to_epoch} <- epoch_range(from, to),
         changesets <- Enum.map(rows, &location_changeset/1),
         :ok <- validate_location_replacement(changesets, from_epoch, to_epoch) do
      transaction_result(fn ->
        replaceable_sources = ["calendar", "carry_forward", "home"]

        Repo.delete_all(
          from(l in LocationHour,
            where:
              l.hour_at >= ^from_epoch and l.hour_at < ^to_epoch and
                l.source in ^replaceable_sources
          )
        )

        Enum.map(changesets, fn changeset ->
          case insert_location_hour(changeset) do
            {:ok, row} -> row
            {:error, failed_changeset} -> Repo.rollback(failed_changeset)
          end
        end)
      end)
    end
  end

  def replace_automatic_location_hours(_, _, _), do: {:error, :rows_must_be_a_list}

  @doc """
  Pin a place for every UTC hour overlapped by a bounded DateTime interval.
  Intervals may span at most 366 days; the end is exclusive before hourly
  expansion. Repeating the same call updates the same rows and count.
  """
  def set_manual_location(place_or_id, from, to, opts \\ %{}) do
    set_as_home? =
      opts
      |> known_attrs([:set_as_home])
      |> Map.get(:set_as_home, false)
      |> Kernel.==(true)

    with id when is_integer(id) <- place_id(place_or_id),
         %Place{} <- get_place(id),
         {:ok, first_hour, end_hour} <- expanded_hour_range(from, to),
         count when count <= @max_manual_hours <- div(end_hour - first_hour, 3600) do
      opts =
        opts
        |> known_attrs(~w(reason evidence_uid evidence_href evidence_etag anchor_at)a)
        |> normalize_epoch_attr(:anchor_at)

      changesets =
        for hour <- hour_sequence(first_hour, end_hour) do
          location_changeset(
            Map.merge(opts, %{
              hour_at: hour,
              place_id: id,
              source: "manual",
              confidence: "high"
            })
          )
        end

      case Enum.find(changesets, &(not &1.valid?)) do
        nil ->
          transaction_result(fn ->
            if set_as_home?, do: set_home_place_in_transaction(id)

            Enum.each(changesets, fn changeset ->
              case insert_location_hour(changeset) do
                {:ok, _row} -> :ok
                {:error, failed_changeset} -> Repo.rollback(failed_changeset)
              end
            end)

            count
          end)

        failed_changeset ->
          {:error, failed_changeset}
      end
    else
      nil -> {:error, :place_not_found}
      false -> {:error, :interval_too_large}
      count when is_integer(count) -> {:error, :interval_too_large}
      {:error, _} = error -> error
      _ -> {:error, :place_not_found}
    end
  end

  @doc "Return the location row for the UTC hour containing `at`, or nil."
  def get_location_hour(at) do
    with {:ok, epoch} <- epoch_seconds(at) do
      Repo.get(LocationHour, floor_hour(epoch))
    else
      _ -> nil
    end
  end

  @doc "Return location hours in a half-open epoch/DateTime range, oldest first."
  def list_location_hours(from, to) do
    with {:ok, from_epoch, to_epoch} <- epoch_range(from, to) do
      Repo.all(
        from(l in LocationHour,
          where: l.hour_at >= ^from_epoch and l.hour_at < ^to_epoch,
          order_by: [asc: l.hour_at]
        )
      )
    else
      _ -> []
    end
  end

  @doc """
  Timezone in effect at `at`, and where that answer came from.

  Returns `{:ok, timezone, provenance}` where provenance is `:location` when the
  hourly timeline covers that instant, or `:home` when it does not and a home
  place is declared. `:error` when neither is available.

  This is the whole of the environment context's contribution to dating evidence
  recorded elsewhere. It is deliberately a question — "where was the owner at
  this instant" — rather than a table another context reads, so the timeline's
  shape stays private and a caller cannot accidentally depend on carry-forward
  and observed hours being distinguishable here. The provenance is returned
  because a caller that records a derived date must be able to say it derived it.
  """
  def capture_timezone_at(at) do
    case location_timezone_at(at) do
      nil ->
        case home_timezone() do
          nil -> :error
          timezone -> {:ok, timezone, :home}
        end

      timezone ->
        {:ok, timezone, :location}
    end
  end

  # Any hour resolving to the home place answers `:home`, whatever route the
  # timeline took to get there. Filtering on `source` alone is not enough:
  # `Sync.preserve_and_extend/4` extends a previous automatic row, so once an
  # hour falls back to home the next hours carry that same home place forward
  # under `source: "carry_forward"`. Keying on the place instead means a caller
  # that switches the home assumption off is not quietly served it anyway.
  #
  # This understates a genuine observation recorded at home, calling it `:home`
  # rather than `:location`. That is the safe direction: the zone is identical
  # either way so no date changes, and the conservative label is the one that
  # keeps the caller's switch honest.
  defp location_timezone_at(at) do
    with {:ok, epoch} <- epoch_seconds(at) do
      Repo.one(
        from(l in LocationHour,
          join: p in Place,
          on: p.id == l.place_id,
          where: l.hour_at == ^floor_hour(epoch) and p.home == false,
          select: p.timezone
        )
      )
    else
      _ -> nil
    end
  end

  defp home_timezone do
    Repo.one(from(p in Place, where: p.home == true, select: p.timezone, limit: 1))
  end

  @doc "Return the most recent location row strictly before `at`, or nil."
  def latest_location_hour_before(at) do
    with {:ok, epoch} <- epoch_seconds(at) do
      Repo.one(
        from(l in LocationHour,
          where: l.hour_at < ^epoch,
          order_by: [desc: l.hour_at],
          limit: 1
        )
      )
    else
      _ -> nil
    end
  end

  @doc "Return the most recent automatic location row strictly before `at`, or nil."
  def latest_automatic_location_hour_before(at) do
    with {:ok, epoch} <- epoch_seconds(at) do
      Repo.one(
        from(l in LocationHour,
          where: l.hour_at < ^epoch and l.manual == false,
          order_by: [desc: l.hour_at],
          limit: 1
        )
      )
    else
      _ -> nil
    end
  end

  # ── location observations ──────────────────────────────────────────────────

  @doc """
  Accept one provider payload through the location ingest adapter.

  The complete JSON payload is retained up to 64 KiB for future owner-controlled
  uses. Core location and telemetry fields are also stored as typed columns for
  stable queries, hourly reconciliation, and replay/idempotency. The first
  accepted payload for a deterministic event ID is immutable; replays return
  that retained observation without rewriting its evidence. OwnTracks JSON is
  the first supported format, selected automatically from its `_type` field or
  explicitly with `format: :owntracks`.
  """
  def ingest_location(payload, opts \\ [])

  def ingest_location(payload, opts) when is_map(payload) and is_list(opts) do
    format = Keyword.get_lazy(opts, :format, fn -> LocationAdapters.detect(payload) end)
    source_topic = Keyword.get(opts, :source_topic)
    source_identity = Keyword.get(opts, :source_identity, [])
    received_at = Keyword.get(opts, :received_at, now_ms())

    with {:ok, attrs} <-
           LocationAdapters.normalize(format, payload,
             source_topic: source_topic,
             source_identity: source_identity,
             received_at: received_at
           ),
         {:ok, place} <- upsert_location_observation_place(attrs),
         attrs <- Map.put(attrs, :place_id, place.id),
         {:ok, observation, replay?} <- upsert_location_observation(attrs),
         {:ok, location_hour} <- materialize_location_observation(observation) do
      {:ok, %{observation: observation, location_hour: location_hour, replay?: replay?}}
    end
  end

  def ingest_location(_, _), do: {:error, :invalid_payload}

  @doc "Return a retained location observation by its deterministic event id."
  def get_location_observation(event_uid) when is_binary(event_uid) do
    Repo.get(LocationObservation, event_uid)
  end

  def get_location_observation(_), do: nil

  # ── environmental hours ─────────────────────────────────────────────────────

  @doc """
  Upsert a provider hour by `{place_id, observed_at, provider}`. Only fields
  present in `attrs` replace existing fields; an explicitly supplied nil is
  therefore preserved while a missing field leaves a prior weather/air value
  intact. `timestamp` is accepted as an alias for `observed_at`.
  """
  def upsert_environment_hour(attrs) when is_map(attrs) or is_list(attrs) do
    input_fields = EnvironmentHour.fields()

    attrs =
      attrs
      |> known_attrs(input_fields ++ [:timestamp])
      |> alias_attr(:observed_at, [:timestamp])
      |> normalize_place_attr(:place_id)
      |> normalize_epoch_attr(:observed_at)
      |> stringify_attr(:provider)
      |> Map.put_new(:fetched_at, now_ms())

    changeset = EnvironmentHour.changeset(%EnvironmentHour{}, attrs)

    cond do
      not changeset.valid? ->
        {:error, changeset}

      is_nil(get_place(Ecto.Changeset.get_field(changeset, :place_id))) ->
        {:error, Ecto.Changeset.add_error(changeset, :place_id, "does not exist")}

      true ->
        replace_fields =
          attrs
          |> Map.keys()
          |> Enum.filter(&(&1 in input_fields))
          |> Enum.reject(&(&1 in [:place_id, :observed_at, :provider]))

        case Repo.insert(changeset,
               on_conflict: {:replace, replace_fields},
               conflict_target: [:place_id, :observed_at, :provider],
               returning: true
             ) do
          {:ok, _} ->
            {:ok,
             get_environment_hour(
               Ecto.Changeset.get_field(changeset, :place_id),
               Ecto.Changeset.get_field(changeset, :observed_at),
               Ecto.Changeset.get_field(changeset, :provider)
             )}

          {:error, failed_changeset} ->
            {:error, failed_changeset}
        end
    end
  end

  def upsert_environment_hour(_), do: {:error, :invalid_attributes}

  @doc "Return one provider observation hour, or nil."
  def get_environment_hour(place_or_id, observed_at, provider) do
    with id when is_integer(id) <- place_id(place_or_id),
         {:ok, epoch} <- epoch_seconds(observed_at) do
      Repo.one(
        from(h in EnvironmentHour,
          where:
            h.place_id == ^id and h.observed_at == ^floor_hour(epoch) and
              h.provider == ^to_string(provider),
          limit: 1
        )
      )
    else
      _ -> nil
    end
  end

  @doc "Return one place's provider hours in a half-open range, oldest first."
  def list_environment_hours(place_or_id, from, to) do
    with id when is_integer(id) <- place_id(place_or_id),
         {:ok, from_epoch, to_epoch} <- epoch_range(from, to) do
      Repo.all(
        from(h in EnvironmentHour,
          where: h.place_id == ^id and h.observed_at >= ^from_epoch and h.observed_at < ^to_epoch,
          order_by: [asc: h.observed_at, asc: h.provider]
        )
      )
    else
      _ -> []
    end
  end

  @doc """
  Delete cached provider hours in a range when the reconciled location timeline
  no longer assigns their place at that exact hour.

  This is deliberately bounded to the current reconciliation window. Historical
  observations outside it remain intact until that period is explicitly rebuilt.
  """
  def delete_unassigned_environment_hours(from, to) do
    with {:ok, from_epoch, to_epoch} <- epoch_range(from, to) do
      sql = """
      DELETE FROM environment_hours
      WHERE observed_at >= ? AND observed_at < ?
        AND NOT EXISTS (
          SELECT 1
          FROM location_hours
          WHERE location_hours.hour_at = environment_hours.observed_at
            AND location_hours.place_id = environment_hours.place_id
        )
      """

      sql_count(sql, [from_epoch, to_epoch])
    end
  end

  @doc "Delete derived environment hours and days at or after a local-day boundary."
  def delete_environment_from(boundary, local_date) do
    with {:ok, boundary_epoch} <- epoch_seconds(boundary),
         {:ok, date} <- iso_date(local_date) do
      Repo.transaction(fn ->
        {hour_count, _} =
          Repo.delete_all(from(h in EnvironmentHour, where: h.observed_at >= ^boundary_epoch))

        {day_count, _} =
          Repo.delete_all(from(d in EnvironmentDay, where: d.local_date >= ^date))

        hour_count + day_count
      end)
    end
  end

  # ── daily aggregates ────────────────────────────────────────────────────────

  @doc "Upsert the final daily aggregate for one local calendar date."
  def upsert_environment_day(attrs) when is_map(attrs) or is_list(attrs) do
    fields = EnvironmentDay.fields()

    attrs =
      attrs
      |> known_attrs(fields ++ [:date, :primary_place])
      |> alias_attr(:local_date, [:date])
      |> alias_attr(:primary_place_id, [:primary_place])
      |> normalize_place_attr(:primary_place_id)
      |> normalize_date_attr(:local_date)
      |> stringify_attr(:provider)
      |> Map.put_new(:locations, [])
      |> Map.put_new(:missing, [])
      |> Map.put_new(:location_hours, 0)
      |> Map.put_new(:weather_hours, 0)
      |> Map.put_new(:air_quality_hours, 0)
      |> Map.put_new(:pollen_hours, 0)
      |> Map.put_new(:modeled, true)
      |> Map.put(:updated_at, now_ms())

    changeset = EnvironmentDay.changeset(%EnvironmentDay{}, attrs)

    cond do
      not changeset.valid? ->
        {:error, changeset}

      is_nil(get_place(Ecto.Changeset.get_field(changeset, :primary_place_id))) ->
        {:error, Ecto.Changeset.add_error(changeset, :primary_place_id, "does not exist")}

      true ->
        replace_fields = Enum.reject(fields, &(&1 == :local_date))

        case Repo.insert(changeset,
               on_conflict: {:replace, replace_fields},
               conflict_target: :local_date,
               returning: true
             ) do
          {:ok, _} -> {:ok, get_environment_day(Ecto.Changeset.get_field(changeset, :local_date))}
          {:error, failed_changeset} -> {:error, failed_changeset}
        end
    end
  end

  def upsert_environment_day(_), do: {:error, :invalid_attributes}

  @doc "Return one local-date aggregate, or nil."
  def get_environment_day(date) do
    with {:ok, iso_date} <- iso_date(date),
         do: Repo.get(EnvironmentDay, iso_date),
         else: (_ -> nil)
  end

  @doc "Return daily aggregates in an inclusive local-date range, oldest first."
  def list_environment_days(from, to) do
    with {:ok, from_date} <- iso_date(from),
         {:ok, to_date} <- iso_date(to),
         true <- from_date <= to_date do
      Repo.all(
        from(d in EnvironmentDay,
          where: d.local_date >= ^from_date and d.local_date <= ^to_date,
          order_by: [asc: d.local_date]
        )
      )
    else
      _ -> []
    end
  end

  # ── sync state ──────────────────────────────────────────────────────────────

  @doc """
  Record a named sync outcome. Omitted result fields retain their previous
  values; an explicitly supplied nil clears that value. `last_run_at` defaults
  to now.
  """
  def record_sync_state(name, attrs \\ %{})

  def record_sync_state(name, attrs)
      when (is_atom(name) or is_binary(name)) and (is_map(attrs) or is_list(attrs)) do
    attrs =
      attrs
      |> known_attrs(@sync_fields)
      |> normalize_ms_attr(:last_run_at)
      |> normalize_ms_attr(:last_success_at)
      |> Map.put_new(:last_run_at, now_ms())
      |> Map.put(:name, to_string(name))

    changeset = SyncState.changeset(%SyncState{}, attrs)

    if changeset.valid? do
      replace_fields = Map.keys(attrs) |> Enum.filter(&(&1 in @sync_fields))

      case Repo.insert(changeset,
             on_conflict: {:replace, replace_fields},
             conflict_target: :name,
             returning: true
           ) do
        {:ok, _} -> {:ok, get_sync_state(to_string(name))}
        {:error, failed_changeset} -> {:error, failed_changeset}
      end
    else
      {:error, changeset}
    end
  end

  def record_sync_state(_, _), do: {:error, :invalid_attributes}

  @doc "Return one named sync-state row, or nil."
  def get_sync_state(name) when is_atom(name) or is_binary(name) do
    Repo.get(SyncState, to_string(name))
  end

  def get_sync_state(_), do: nil

  # ── internal normalization / validation ─────────────────────────────────────

  defp location_changeset(attrs) do
    attrs =
      attrs
      |> known_attrs(@location_fields ++ [:timestamp, :place])
      |> alias_attr(:hour_at, [:timestamp])
      |> alias_attr(:place_id, [:place])
      |> normalize_place_attr(:place_id)
      |> normalize_epoch_attr(:hour_at)
      |> normalize_epoch_attr(:anchor_at)
      |> stringify_attr(:source)
      |> stringify_attr(:confidence)
      |> truncate_attr(:reason, 500)
      |> truncate_attr(:evidence_uid, 255)
      |> truncate_attr(:evidence_href, 2_048)
      |> truncate_attr(:evidence_etag, 512)
      |> derive_manual()
      |> Map.put(:updated_at, now_ms())

    LocationHour.changeset(%LocationHour{}, attrs)
  end

  defp insert_location_hour(changeset) do
    hour = Ecto.Changeset.get_field(changeset, :hour_at)
    incoming_source = Ecto.Changeset.get_field(changeset, :source)
    incoming_anchor = Ecto.Changeset.get_field(changeset, :anchor_at)

    case Repo.get(LocationHour, hour) do
      %LocationHour{} = existing ->
        if preserve_location_hour?(existing, incoming_source, incoming_anchor) do
          {:ok, existing}
        else
          Repo.insert(changeset,
            on_conflict: {:replace, @location_replace_fields},
            conflict_target: :hour_at,
            returning: true
          )
        end

      nil ->
        Repo.insert(changeset,
          on_conflict: {:replace, @location_replace_fields},
          conflict_target: :hour_at,
          returning: true
        )
    end
  end

  defp preserve_location_hour?(existing, incoming_source, incoming_anchor) do
    higher_priority? =
      location_source_rank(existing.source) > location_source_rank(incoming_source)

    newer_observation? =
      existing.source == "observation" and incoming_source == "observation" and
        is_integer(existing.anchor_at) and is_integer(incoming_anchor) and
        existing.anchor_at >= incoming_anchor

    higher_priority? or newer_observation?
  end

  defp location_source_rank("manual"), do: 4
  defp location_source_rank("observation"), do: 3
  defp location_source_rank("calendar"), do: 2
  defp location_source_rank("carry_forward"), do: 1
  defp location_source_rank("home"), do: 0
  defp location_source_rank(_), do: -1

  defp set_home_place_in_transaction(id) do
    now = now_ms()

    Repo.update_all(from(p in Place, where: p.home == true and p.id != ^id),
      set: [home: false, updated_at: now]
    )

    case Repo.update_all(from(p in Place, where: p.id == ^id),
           set: [home: true, updated_at: now]
         ) do
      {1, _} -> :ok
      {0, _} -> Repo.rollback(:place_not_found)
    end
  end

  defp validate_location_replacement(changesets, from_epoch, to_epoch) do
    cond do
      failed = Enum.find(changesets, &(not &1.valid?)) ->
        {:error, failed}

      Enum.any?(changesets, &Ecto.Changeset.get_field(&1, :manual)) ->
        {:error, :automatic_rows_only}

      Enum.any?(changesets, fn changeset ->
        hour = Ecto.Changeset.get_field(changeset, :hour_at)
        hour < from_epoch or hour >= to_epoch
      end) ->
        {:error, :row_outside_replacement_range}

      duplicate_hours?(changesets) ->
        {:error, :duplicate_location_hour}

      missing_place =
          Enum.find(changesets, fn changeset ->
            is_nil(get_place(Ecto.Changeset.get_field(changeset, :place_id)))
          end) ->
        {:error, Ecto.Changeset.add_error(missing_place, :place_id, "does not exist")}

      true ->
        :ok
    end
  end

  defp duplicate_hours?(changesets) do
    hours = Enum.map(changesets, &Ecto.Changeset.get_field(&1, :hour_at))
    length(hours) != MapSet.size(MapSet.new(hours))
  end

  defp derive_manual(attrs) do
    case Map.get(attrs, :source) do
      "manual" -> Map.put(attrs, :manual, true)
      nil -> attrs
      _automatic -> Map.put(attrs, :manual, false)
    end
  end

  defp location_float_identity(value) when is_float(value),
    do: :erlang.float_to_binary(value, [:short])

  defp upsert_location_observation_place(attrs) do
    latitude = Map.fetch!(attrs, :latitude)
    longitude = Map.fetch!(attrs, :longitude)

    upsert_place(%{
      canonical_label: location_observation_place_label(attrs),
      latitude: latitude,
      longitude: longitude,
      timezone: timezone(),
      provider: Map.fetch!(attrs, :source),
      provider_id: location_observation_place_id(latitude, longitude)
    })
  end

  defp location_observation_place_label(%{transition_event: event, waypoint: waypoint})
       when is_binary(event) and is_binary(waypoint),
       do: "Observed #{event} transition: #{waypoint}"

  defp location_observation_place_label(%{waypoint: waypoint}) when is_binary(waypoint),
    do: "Observed location: #{waypoint}"

  defp location_observation_place_label(_), do: "Observed location"

  defp location_observation_place_id(latitude, longitude) do
    [location_float_identity(latitude), location_float_identity(longitude)]
    |> Enum.join(",")
  end

  defp upsert_location_observation(attrs) do
    changeset =
      %LocationObservation{}
      |> LocationObservation.changeset(known_attrs(attrs, @location_observation_fields))

    cond do
      not changeset.valid? ->
        {:error, changeset}

      is_nil(get_place(Ecto.Changeset.get_field(changeset, :place_id))) ->
        {:error, Ecto.Changeset.add_error(changeset, :place_id, "does not exist")}

      true ->
        attrs =
          changeset
          |> Ecto.Changeset.apply_changes()
          |> Map.from_struct()
          |> Map.take(@location_observation_fields)

        # Location evidence is append-only and first-write-wins. A replay may
        # differ in transport-only fields (OwnTracks `_id`, proxy headers), so
        # never mutate the retained first payload for the same event identity.
        case Repo.insert_all(LocationObservation, [attrs],
               on_conflict: :nothing,
               conflict_target: [:event_uid]
             ) do
          {inserted, _rows} when inserted in [0, 1] ->
            {:ok, Repo.get!(LocationObservation, attrs.event_uid), inserted == 0}
        end
    end
  end

  defp materialize_location_observation(%LocationObservation{} = observation) do
    upsert_location_hour(%{
      hour_at: floor_hour(observation.observed_at),
      place_id: observation.place_id,
      source: "observation",
      confidence: location_observation_confidence(observation),
      reason: location_observation_reason(observation),
      evidence_uid: observation.event_uid,
      anchor_at: observation.observed_at
    })
  end

  defp location_observation_confidence(%{accuracy_m: accuracy})
       when is_number(accuracy) and accuracy <= 100,
       do: "high"

  defp location_observation_confidence(%{accuracy_m: accuracy})
       when is_number(accuracy) and accuracy <= 1_000,
       do: "medium"

  defp location_observation_confidence(_), do: "low"

  defp location_observation_reason(%{
         event_type: "transition",
         transition_event: event,
         waypoint: waypoint
       })
       when is_binary(event) and is_binary(waypoint),
       do: "Location #{event} transition at #{waypoint}"

  defp location_observation_reason(%{event_type: "transition", transition_event: event})
       when is_binary(event),
       do: "Location #{event} transition"

  defp location_observation_reason(_), do: "Observed location"

  defp transaction_result(fun) do
    case Repo.transaction(fun, mode: :immediate) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sql_count(sql, params) do
    case Ecto.Adapters.SQL.query(Repo, sql, params) do
      {:ok, %{num_rows: count}} when is_integer(count) -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end

  defp place_id(%Place{id: id}), do: id
  defp place_id(id) when is_integer(id), do: id
  defp place_id(_), do: nil

  defp epoch_range(from, to) do
    with {:ok, from_epoch} <- epoch_seconds(from),
         {:ok, to_epoch} <- epoch_seconds(to),
         true <- from_epoch < to_epoch do
      {:ok, from_epoch, to_epoch}
    else
      false -> {:error, :invalid_range}
      {:error, _} = error -> error
    end
  end

  defp expanded_hour_range(from, to) do
    with {:ok, from_epoch, to_epoch} <- epoch_range(from, to) do
      {:ok, floor_hour(from_epoch), ceil_hour(to_epoch)}
    end
  end

  defp epoch_seconds(%DateTime{} = datetime), do: {:ok, DateTime.to_unix(datetime)}

  defp epoch_seconds(%NaiveDateTime{} = datetime) do
    datetime
    |> DateTime.from_naive!("Etc/UTC")
    |> epoch_seconds()
  end

  defp epoch_seconds(epoch) when is_integer(epoch), do: {:ok, epoch}
  defp epoch_seconds(_), do: {:error, :invalid_datetime}

  defp floor_hour(epoch), do: Integer.floor_div(epoch, 3600) * 3600

  defp ceil_hour(epoch) do
    floor = floor_hour(epoch)
    if floor == epoch, do: epoch, else: floor + 3600
  end

  defp hour_sequence(first_hour, end_hour) do
    Stream.iterate(first_hour, &(&1 + 3600))
    |> Enum.take_while(&(&1 < end_hour))
  end

  defp iso_date(%Date{} = date), do: {:ok, Date.to_iso8601(date)}

  defp iso_date(date) when is_binary(date) do
    case Date.from_iso8601(date) do
      {:ok, parsed} -> {:ok, Date.to_iso8601(parsed)}
      _ -> {:error, :invalid_date}
    end
  end

  defp iso_date(_), do: {:error, :invalid_date}

  defp known_attrs(attrs, fields) do
    attrs = if is_map(attrs), do: attrs, else: Map.new(attrs)

    Enum.reduce(fields, %{}, fn field, acc ->
      case fetch_attr(attrs, field) do
        {:ok, value} -> Map.put(acc, field, value)
        :error -> acc
      end
    end)
  end

  defp fetch_attr(attrs, field) do
    cond do
      Map.has_key?(attrs, field) ->
        {:ok, Map.fetch!(attrs, field)}

      Map.has_key?(attrs, Atom.to_string(field)) ->
        {:ok, Map.fetch!(attrs, Atom.to_string(field))}

      true ->
        :error
    end
  end

  defp alias_attr(attrs, target, sources) do
    if Map.has_key?(attrs, target) do
      attrs
    else
      case Enum.find(sources, &Map.has_key?(attrs, &1)) do
        nil -> attrs
        source -> Map.put(attrs, target, Map.get(attrs, source))
      end
    end
  end

  defp stringify_attr(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, nil} -> attrs
      {:ok, value} -> Map.put(attrs, field, to_string(value))
      :error -> attrs
    end
  end

  defp truncate_attr(attrs, field, max_length) do
    case Map.fetch(attrs, field) do
      {:ok, value} when is_binary(value) ->
        Map.put(attrs, field, String.slice(value, 0, max_length))

      _ ->
        attrs
    end
  end

  defp normalize_place_attr(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, %Place{id: id}} -> Map.put(attrs, field, id)
      _ -> attrs
    end
  end

  defp normalize_epoch_attr(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, value} ->
        case epoch_seconds(value) do
          {:ok, epoch} -> Map.put(attrs, field, epoch)
          _ -> attrs
        end

      :error ->
        attrs
    end
  end

  defp normalize_ms_attr(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, %DateTime{} = datetime} ->
        Map.put(attrs, field, DateTime.to_unix(datetime, :millisecond))

      _ ->
        attrs
    end
  end

  defp normalize_date_attr(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, value} ->
        case iso_date(value) do
          {:ok, date} -> Map.put(attrs, field, date)
          _ -> attrs
        end

      :error ->
        attrs
    end
  end
end
