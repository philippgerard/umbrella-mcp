defmodule Mcp.Inspector.Catalog do
  @moduledoc """
  The complete allowlist for the owner Inspector.

  This module is deliberately static. SQLite introspection verifies these
  declarations at query time, but it never discovers or exposes a table or
  column automatically.
  """

  alias Mcp.Inspector.{Collection, Field, Relation}
  alias Mcp.Repos.{Bank, Documents, Environment, Food, Health, Mood, Music, Parqet}

  @contexts [
    %{name: :health, title: "Health", classification: :health},
    %{name: :food, title: "Food", classification: :health},
    %{name: :mood, title: "Mood", classification: :health},
    %{name: :environment, title: "Environment", classification: :personal},
    %{name: :music, title: "Music", classification: :personal},
    %{name: :bank, title: "Bank", classification: :financial},
    %{name: :parqet, title: "Parqet", classification: :financial},
    %{name: :documents, title: "Documents", classification: :personal_document}
  ]

  @doc "The explicitly supported Inspector contexts."
  def contexts do
    Enum.map(@contexts, fn context ->
      Map.put(context, :collections, Enum.map(collections(context.name), & &1.name))
    end)
  end

  @doc "All explicitly exposed collections, and no discovered schema objects."
  def all do
    health_collections() ++
      food_collections() ++
      mood_collections() ++
      environment_collections() ++
      music_collections() ++
      bank_collections() ++
      parqet_collections() ++
      document_collections()
  end

  @doc "Collections for a known context; unknown contexts return an empty list."
  def collections(context) do
    case context_name(context) do
      {:ok, name} -> Enum.filter(all(), &(&1.context == name))
      :error -> []
    end
  end

  @doc "Fetch a collection without converting caller input into atoms."
  @spec fetch(atom() | String.t(), atom() | String.t()) ::
          {:ok, Collection.t()} | {:error, :unknown_collection}
  def fetch(context, name) do
    with {:ok, context} <- context_name(context),
         %Collection{} = collection <-
           Enum.find(all(), fn item ->
             item.context == context and Atom.to_string(item.name) == to_string(name)
           end) do
      {:ok, collection}
    else
      _ -> {:error, :unknown_collection}
    end
  end

  @doc "Fetch one declared field without atomizing caller input."
  def field(%Collection{} = collection, name) do
    case Enum.find(collection.fields, &(Atom.to_string(&1.name) == to_string(name))) do
      %Field{} = field -> {:ok, field}
      nil -> {:error, :unknown_field}
    end
  end

  defp context_name(name) when is_atom(name) do
    if Enum.any?(@contexts, &(&1.name == name)), do: {:ok, name}, else: :error
  end

  defp context_name(name) when is_binary(name) do
    case Enum.find(@contexts, &(Atom.to_string(&1.name) == name)) do
      nil -> :error
      context -> {:ok, context.name}
    end
  end

  defp context_name(_), do: :error

  defp health_collections do
    common_source = [
      f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
      f(:source, :text, preview: true, sortable: true, filter: text_ops()),
      f(:source_event_id, :text, filter: text_ops())
    ]

    bookkeeping = [
      f(:raw_payload, :json, lazy: true, interpretation: :json),
      unix_ms(:created_at, sortable: true),
      unix_ms(:updated_at, sortable: true)
    ]

    [
      c(
        :health,
        :activity,
        "Activity",
        "activity_events",
        Health,
        :health,
        common_source ++
          [
            iso(:started_at, preview: true, sortable: true),
            iso(:ended_at),
            date(:local_date, preview: true, sortable: true),
            f(:activity_kind, :text, preview: true, sortable: true, filter: text_ops()),
            f(:active_kcal, :float, preview: true, sortable: true, filter: numeric_ops()),
            f(:intensity, :float, sortable: true, filter: numeric_ops())
          ] ++ bookkeeping,
        default_sort: :started_at,
        warning:
          "Provider activity kinds and calories are stored normalizations; inspect raw_payload for provider-native values."
      ),
      c(
        :health,
        :daily_biometrics,
        "Daily biometrics",
        "biometric_daily",
        Health,
        :health,
        common_source ++
          [
            date(:local_date, preview: true, sortable: true),
            f(:recovery_score, :integer, preview: true, sortable: true, filter: numeric_ops()),
            f(:hrv_rmssd_ms, :float, preview: true, sortable: true, filter: numeric_ops()),
            f(:rhr_bpm, :float, preview: true, sortable: true, filter: numeric_ops()),
            f(:sleep_minutes, :integer, preview: true, sortable: true, filter: numeric_ops()),
            f(:sleep_efficiency, :float, sortable: true, filter: numeric_ops()),
            f(:strain, :float, preview: true, sortable: true, filter: numeric_ops()),
            f(:total_kcal_24h, :float, sortable: true, filter: numeric_ops())
          ] ++ bookkeeping,
        default_sort: :local_date,
        warning:
          "Whoop rows are dated by wake day, not by cycle start; values remain provider-derived."
      ),
      c(
        :health,
        :body_composition,
        "Body composition",
        "body_composition",
        Health,
        :health,
        common_source ++
          [
            iso(:measured_at, preview: true, sortable: true),
            date(:local_date, preview: true, sortable: true),
            f(:weight_kg, :float, preview: true, sortable: true, filter: numeric_ops()),
            f(:body_fat_pct, :float, preview: true, sortable: true, filter: numeric_ops()),
            f(:fat_free_mass_kg, :float, filter: numeric_ops()),
            f(:fat_mass_kg, :float, filter: numeric_ops()),
            f(:muscle_mass_kg, :float, filter: numeric_ops()),
            f(:bone_mass_kg, :float, filter: numeric_ops()),
            f(:hydration_kg, :float, filter: numeric_ops())
          ] ++ bookkeeping,
        default_sort: :measured_at,
        warning:
          "Composition metrics are provider estimates and are not interchangeable across devices."
      ),
      c(
        :health,
        :blood_panels,
        "Blood panels",
        "blood_panels",
        Health,
        :health,
        common_source ++
          [
            iso(:sampled_at, preview: true, sortable: true),
            f(:lab, :text, preview: true, sortable: true, filter: text_ops()),
            f(:panel_name, :text, preview: true, sortable: true, filter: text_ops()),
            f(:notes, :text, filter: text_ops())
          ] ++ bookkeeping,
        default_sort: :id,
        warning: "Reference and optimal ranges live on marker rows and may differ by laboratory."
      ),
      c(
        :health,
        :blood_markers,
        "Blood markers",
        "blood_markers",
        Health,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:panel_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:marker, :text, preview: true, sortable: true, filter: text_ops()),
          f(:value, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:value_text, :text, preview: true, filter: text_ops()),
          f(:comparator, :text, preview: true, filter: text_ops()),
          f(:unit, :text, preview: true, sortable: true, filter: text_ops()),
          f(:reference_low, :float, filter: numeric_ops()),
          f(:reference_high, :float, filter: numeric_ops()),
          f(:optimal_low, :float, filter: numeric_ops()),
          f(:optimal_high, :float, filter: numeric_ops()),
          f(:flag, :text, preview: true, sortable: true, filter: text_ops()),
          unix_ms(:created_at, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        default_sort: :id,
        warning:
          "A marker can be numeric or textual; units and lab reference ranges must be read together.",
        relations: [rel(:panel_id, :health, :blood_panels, :id)]
      ),
      c(
        :health,
        :vitals,
        "Vital measurements",
        "vital_measurements",
        Health,
        :health,
        common_source ++
          [
            iso(:measured_at, preview: true, sortable: true),
            date(:local_date, preview: true, sortable: true),
            f(:kind, :text, preview: true, sortable: true, filter: text_ops()),
            f(:systolic_mmhg, :float, preview: true, filter: numeric_ops()),
            f(:diastolic_mmhg, :float, preview: true, filter: numeric_ops()),
            f(:pulse_rate_bpm, :float, filter: numeric_ops()),
            f(:temperature_c, :float, preview: true, filter: numeric_ops()),
            f(:spo2_pct, :float, preview: true, filter: numeric_ops()),
            f(:heart_rate_bpm, :float, preview: true, filter: numeric_ops()),
            f(:glucose_mg_dl, :float, preview: true, filter: numeric_ops()),
            f(:value, :float, preview: true, filter: numeric_ops()),
            f(:unit, :text, preview: true, filter: text_ops()),
            f(:notes, :text, filter: text_ops())
          ] ++ bookkeeping,
        default_sort: :measured_at,
        warning:
          "Only fields applicable to a row's kind are populated; NULL is meaningful, not zero."
      ),
      c(
        :health,
        :regimen,
        "Regimen",
        "regimen_items",
        Health,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:kind, :text, preview: true, sortable: true, filter: text_ops()),
          f(:name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:dose, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:dose_unit, :text, preview: true, filter: text_ops()),
          f(:form, :text, filter: text_ops()),
          f(:schedule, :text, preview: true, filter: text_ops()),
          f(:reason, :text, filter: text_ops()),
          date(:started_on, preview: true, sortable: true),
          date(:ended_on, preview: true, sortable: true),
          f(:notes, :text, filter: text_ops()),
          unix_ms(:created_at, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        default_sort: :id,
        warning:
          "An item is current only while ended_on is NULL; this is a stored regimen, not prescribing advice."
      ),
      c(
        :health,
        :symptoms,
        "Symptom observations",
        "symptom_observations",
        Health,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:source, :text, sortable: true, filter: [:exact]),
          f(:source_event_id, :text, filter: [:exact]),
          f(:recorded_by, :text, sortable: true, filter: [:exact]),
          iso(:observed_at, preview: true, sortable: true),
          date(:local_date, preview: true, sortable: true),
          f(:evidence_kind, :text, preview: true, sortable: true, filter: [:exact]),
          f(:basis, :text, filter: [:exact]),
          f(:review_status, :text, preview: true, sortable: true, filter: [:exact]),
          f(:symptom, :text, preview: true, sortable: true, filter: text_ops()),
          f(:symptom_key, :text, filter: [:exact]),
          f(:canonical_symptom, :text,
            preview: true,
            sortable: true,
            filter: text_ops()
          ),
          f(:canonical_key, :text, filter: [:exact]),
          f(:normalization_status, :text,
            preview: true,
            sortable: true,
            filter: [:exact]
          ),
          f(:normalization_method, :text, filter: [:exact]),
          f(:normalization_confidence, :text, filter: [:exact]),
          f(:normalization_suggestion, :text, filter: text_ops()),
          f(:normalization_reason, :text, lazy: true, filter: [:contains]),
          f(:normalization_model, :text, filter: [:exact]),
          f(:normalization_version, :integer, filter: numeric_ops()),
          f(:normalization_catalog_revision, :text,
            filter: [:exact],
            interpretation: :sha256
          ),
          unix_seconds(:normalization_attempted_at, sortable: true),
          unix_seconds(:normalization_retry_after, sortable: true),
          f(:state, :text, preview: true, sortable: true, filter: [:exact]),
          f(:severity, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:body_area, :text, lazy: true, filter: text_ops()),
          f(:notes, :text, lazy: true, filter: [:contains]),
          f(:confidence, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:reviewed_by, :text, filter: [:exact]),
          iso(:reviewed_at, sortable: true),
          unix_ms(:created_at, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        default_sort: :observed_at,
        warning:
          "Reported observations are confirmed; agent observations begin unconfirmed. Raw and canonical symptom labels are separate, and terminology-cache rows remain hidden."
      )
    ]
  end

  defp mood_collections do
    [
      c(
        :mood,
        :observations,
        "Mood observations",
        "mood_observations",
        Mood,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:source, :text, sortable: true, filter: [:exact]),
          f(:source_event_id, :text, filter: [:exact]),
          f(:recorded_by, :text, sortable: true, filter: [:exact]),
          iso(:observed_at, preview: true, sortable: true),
          date(:local_date, preview: true, sortable: true),
          f(:evidence_kind, :text, preview: true, sortable: true, filter: [:exact]),
          f(:basis, :text, filter: [:exact]),
          f(:review_status, :text, preview: true, sortable: true, filter: [:exact]),
          f(:valence, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:arousal, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:stress, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:energy, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:labels_json, :json,
            preview: true,
            filter: [:contains],
            interpretation: :json
          ),
          f(:canonical_labels_json, :json,
            preview: true,
            filter: [:contains],
            interpretation: :json
          ),
          f(:label_normalizations_json, :json,
            lazy: true,
            filter: [:contains],
            interpretation: :json
          ),
          f(:normalization_review_count, :integer,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:notes, :text, lazy: true, filter: [:contains]),
          f(:confidence, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:reviewed_by, :text, filter: [:exact]),
          iso(:reviewed_at, sortable: true),
          unix_ms(:created_at, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        default_sort: :observed_at,
        warning:
          "Reported observations are confirmed; agent observations begin unconfirmed. Raw labels remain separate from canonical labels, and the learned terminology cache is hidden."
      )
    ]
  end

  defp music_collections do
    [
      c(
        :music,
        :scrobbles,
        "Scrobbles",
        "scrobbles",
        Music,
        :personal,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:source, :text, sortable: true, filter: [:exact]),
          f(:event_fingerprint, :text, filter: [:exact]),
          f(:occurrence, :integer, preview: true, sortable: true, filter: numeric_ops()),
          unix_seconds(:scrobbled_at_uts, sortable: true),
          iso(:scrobbled_at, preview: true, sortable: true),
          date(:local_date, preview: true, sortable: true),
          f(:artist_name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:artist_mbid, :text, filter: [:exact]),
          f(:track_name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:track_mbid, :text, filter: [:exact]),
          f(:album_name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:album_mbid, :text, filter: [:exact]),
          f(:track_url, :text, filter: [:exact]),
          boolean(:loved, preview: true, sortable: true),
          f(:raw_payload, :json, lazy: true, interpretation: :json),
          unix_ms(:created_at, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        default_sort: :scrobbled_at_uts,
        warning:
          "Last.fm has no stable scrobble ID. Fingerprint plus occurrence preserves repeated plays in the same second; raw_payload is loaded only after expansion."
      )
    ]
  end

  defp environment_collections do
    [
      c(
        :environment,
        :days,
        "Daily summaries",
        "environment_days",
        Environment,
        :personal,
        [
          date(:local_date, preview: true, sortable: true),
          f(:primary_place_id, :integer,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:locations, :json, lazy: true, interpretation: :json),
          f(:sunshine_hours, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:daylight_hours, :float, sortable: true, filter: numeric_ops()),
          f(:temperature_min_c, :float,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:temperature_mean_c, :float,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:temperature_max_c, :float,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:apparent_temperature_min_c, :float, sortable: true, filter: numeric_ops()),
          f(:apparent_temperature_mean_c, :float, sortable: true, filter: numeric_ops()),
          f(:apparent_temperature_max_c, :float, sortable: true, filter: numeric_ops()),
          f(:precipitation_sum_mm, :float,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:european_aqi_mean, :float, sortable: true, filter: numeric_ops()),
          f(:european_aqi_max, :float,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:pm2_5_mean_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:pm2_5_max_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:pm10_mean_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:pm10_max_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:nitrogen_dioxide_mean_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:nitrogen_dioxide_max_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:ozone_mean_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:ozone_max_ug_m3, :float, sortable: true, filter: numeric_ops()),
          f(:alder_pollen_max_grains_m3, :float, sortable: true, filter: numeric_ops()),
          f(:birch_pollen_max_grains_m3, :float, sortable: true, filter: numeric_ops()),
          f(:grass_pollen_max_grains_m3, :float,
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:mugwort_pollen_max_grains_m3, :float, sortable: true, filter: numeric_ops()),
          f(:olive_pollen_max_grains_m3, :float, sortable: true, filter: numeric_ops()),
          f(:ragweed_pollen_max_grains_m3, :float, sortable: true, filter: numeric_ops()),
          f(:location_hours, :integer, sortable: true, filter: numeric_ops()),
          f(:weather_hours, :integer, sortable: true, filter: numeric_ops()),
          f(:air_quality_hours, :integer, sortable: true, filter: numeric_ops()),
          f(:pollen_hours, :integer, sortable: true, filter: numeric_ops()),
          f(:missing, :json,
            preview: true,
            filter: [:contains],
            interpretation: :json
          ),
          f(:provider, :text, sortable: true, filter: text_ops()),
          f(:attribution, :text, filter: [:contains]),
          boolean(:modeled, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        primary_key: [:local_date],
        default_sort: :local_date,
        warning:
          "Daily values are modeled aggregates over the inferred location timeline. Read coverage and missing together; NULL means the provider did not supply enough hourly evidence.",
        relations: [rel(:primary_place_id, :environment, :places, :id)]
      ),
      c(
        :environment,
        :hours,
        "Hourly conditions",
        "environment_hours",
        Environment,
        :personal,
        [
          f(:id, :integer, sortable: true, filter: numeric_ops()),
          f(:place_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          unix_seconds(:observed_at, preview: true, sortable: true),
          f(:provider, :text, sortable: true, filter: text_ops()),
          f(:temperature_2m, :float,
            label: "Temperature (°C)",
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:apparent_temperature, :float,
            label: "Apparent temperature (°C)",
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:relative_humidity_2m, :float,
            label: "Relative humidity (%)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:precipitation, :float,
            label: "Precipitation (mm)",
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:rain, :float, label: "Rain (mm)", sortable: true, filter: numeric_ops()),
          f(:snowfall, :float, label: "Snowfall (cm)", sortable: true, filter: numeric_ops()),
          f(:weather_code, :integer,
            label: "Weather code (WMO)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:cloud_cover, :float,
            label: "Cloud cover (%)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:wind_speed_10m, :float,
            label: "Wind speed at 10 m (km/h)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:wind_gusts_10m, :float,
            label: "Wind gusts at 10 m (km/h)",
            sortable: true,
            filter: numeric_ops()
          ),
          boolean(:is_day, sortable: true),
          f(:sunshine_duration, :float,
            label: "Sunshine duration (s)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:shortwave_radiation, :float,
            label: "Shortwave radiation (W/m²)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:european_aqi, :float,
            label: "European AQI (index)",
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:pm10, :float, label: "PM10 (µg/m³)", sortable: true, filter: numeric_ops()),
          f(:pm2_5, :float,
            label: "PM2.5 (µg/m³)",
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:carbon_monoxide, :float,
            label: "Carbon monoxide (µg/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:nitrogen_dioxide, :float,
            label: "Nitrogen dioxide (µg/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:sulphur_dioxide, :float,
            label: "Sulphur dioxide (µg/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:ozone, :float, label: "Ozone (µg/m³)", sortable: true, filter: numeric_ops()),
          f(:aerosol_optical_depth, :float,
            label: "Aerosol optical depth (unitless)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:dust, :float, label: "Dust (µg/m³)", sortable: true, filter: numeric_ops()),
          f(:uv_index, :float, label: "UV index", sortable: true, filter: numeric_ops()),
          f(:alder_pollen, :float,
            label: "Alder pollen (grains/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:birch_pollen, :float,
            label: "Birch pollen (grains/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:grass_pollen, :float,
            label: "Grass pollen (grains/m³)",
            preview: true,
            sortable: true,
            filter: numeric_ops()
          ),
          f(:mugwort_pollen, :float,
            label: "Mugwort pollen (grains/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:olive_pollen, :float,
            label: "Olive pollen (grains/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          f(:ragweed_pollen, :float,
            label: "Ragweed pollen (grains/m³)",
            sortable: true,
            filter: numeric_ops()
          ),
          unix_ms(:fetched_at, sortable: true),
          f(:raw_weather, :json, lazy: true, interpretation: :json),
          f(:raw_air, :json, lazy: true, interpretation: :json)
        ],
        default_sort: :observed_at,
        warning:
          "Each row is one provider response for one canonical place and UTC hour. Raw provider payloads load only after expansion; measurement units are printed in the Inspector labels.",
        relations: [rel(:place_id, :environment, :places, :id)]
      ),
      c(
        :environment,
        :location_hours,
        "Inferred location hours",
        "location_hours",
        Environment,
        :personal,
        [
          unix_seconds(:hour_at, preview: true, sortable: true),
          f(:place_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:source, :text, preview: true, sortable: true, filter: [:exact]),
          f(:confidence, :text, preview: true, sortable: true, filter: [:exact]),
          f(:reason, :text, filter: [:contains]),
          f(:evidence_uid, :text, lazy: true, filter: [:exact]),
          unix_seconds(:anchor_at, sortable: true),
          boolean(:manual, preview: true, sortable: true),
          unix_ms(:updated_at, sortable: true)
        ],
        primary_key: [:hour_at],
        default_sort: :hour_at,
        warning:
          "Location hours are inferred from calendar evidence, carried forward, set from home, or manually pinned. Source and confidence qualify every row; CalDAV locators remain hidden.",
        relations: [rel(:place_id, :environment, :places, :id)]
      ),
      c(
        :environment,
        :places,
        "Places",
        "places",
        Environment,
        :personal,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:canonical_label, :text,
            preview: true,
            sortable: true,
            filter: text_ops()
          ),
          f(:country_code, :text, preview: true, sortable: true, filter: [:exact]),
          f(:latitude, :float, sortable: true, filter: numeric_ops()),
          f(:longitude, :float, sortable: true, filter: numeric_ops()),
          f(:timezone, :text, preview: true, sortable: true, filter: text_ops()),
          f(:provider, :text, preview: true, sortable: true, filter: [:exact]),
          f(:provider_id, :text, filter: [:exact]),
          boolean(:home, preview: true, sortable: true),
          unix_ms(:created_at, sortable: true),
          unix_ms(:updated_at, preview: true, sortable: true)
        ],
        default_sort: :updated_at,
        warning:
          "Places are provider-backed sampling locations used by the inferred timeline. calendar_geo rows come from coordinates embedded in calendar events; their labels may be airport codes or street addresses, and country code may be absent. Other rows are geocoder-backed canonical places. Home marks the fallback location, not a live position."
      )
    ]
  end

  defp food_collections do
    [
      c(
        :food,
        :entries,
        "Entries",
        "food_entries",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:client_request_id, :text, filter: text_ops()),
          unix_ms(:logged_at, sortable: true),
          unix_ms(:eaten_at, preview: true, sortable: true),
          date(:local_date, preview: true, sortable: true),
          f(:input_modality, :text, preview: true, sortable: true, filter: text_ops()),
          f(:raw_input, :text, lazy: true, filter: text_ops()),
          f(:image_storage, :text, preview: true, filter: [:exact]),
          unix_ms(:image_archived_at),
          f(:image_mime, :text, filter: [:exact]),
          f(:image_bytes, :integer, filter: numeric_ops()),
          f(:image_sha256, :text, filter: [:exact], interpretation: :sha256),
          f(:meal_type, :text, preview: true, sortable: true, filter: text_ops()),
          f(:status, :text, preview: true, sortable: true, filter: text_ops()),
          f(:status_reason, :text, filter: text_ops()),
          f(:notes, :text, filter: text_ops()),
          f(:total_kcal, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:total_protein_g, :float, preview: true, filter: numeric_ops()),
          f(:total_carbs_g, :float, preview: true, filter: numeric_ops()),
          f(:total_fat_g, :float, preview: true, filter: numeric_ops()),
          f(:total_sugar_g, :float, filter: numeric_ops()),
          f(:total_fiber_g, :float, filter: numeric_ops()),
          f(:total_sodium_mg, :float, filter: numeric_ops()),
          f(:total_water_ml, :float, filter: numeric_ops()),
          f(:total_caffeine_mg, :float, filter: numeric_ops()),
          f(:total_alcohol_g, :float, filter: numeric_ops())
        ],
        default_sort: :eaten_at,
        warning:
          "Nutrition totals are stored estimates; raw_input is lazy and image locators are never exposed."
      ),
      c(
        :food,
        :items,
        "Items",
        "food_items",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:entry_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:position, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:food_label, :text, preview: true, sortable: true, filter: text_ops()),
          f(:identity_source, :text, preview: true, filter: text_ops()),
          f(:identity_confidence, :text, preview: true, filter: text_ops()),
          f(:identity_kind, :text, filter: text_ops()),
          f(:portion_source, :text, preview: true, filter: text_ops()),
          f(:portion_confidence, :text, filter: text_ops()),
          f(:portion_g, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:portion_desc, :text, preview: true, filter: text_ops()),
          f(:nutrition_source, :text, preview: true, sortable: true, filter: text_ops()),
          f(:nutrition_source_ref, :text, filter: text_ops()),
          f(:nutrition_data_type, :text, filter: text_ops()),
          f(:nutrition_match_score, :float, filter: numeric_ops()),
          f(:nutrition_confidence, :text, filter: text_ops()),
          f(:kcal_per_100g, :float, filter: numeric_ops()),
          f(:protein_per_100g, :float, filter: numeric_ops()),
          f(:carbs_per_100g, :float, filter: numeric_ops()),
          f(:fat_per_100g, :float, filter: numeric_ops()),
          f(:sugar_per_100g, :float, filter: numeric_ops()),
          f(:fiber_per_100g, :float, filter: numeric_ops()),
          f(:sodium_per_100g, :float, filter: numeric_ops()),
          f(:caffeine_per_100g, :float, filter: numeric_ops()),
          f(:alcohol_per_100g, :float, filter: numeric_ops()),
          f(:kcal, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:protein_g, :float, preview: true, filter: numeric_ops()),
          f(:carbs_g, :float, preview: true, filter: numeric_ops()),
          f(:fat_g, :float, preview: true, filter: numeric_ops()),
          f(:sugar_g, :float, filter: numeric_ops()),
          f(:fiber_g, :float, filter: numeric_ops()),
          f(:sodium_mg, :float, filter: numeric_ops()),
          f(:water_ml, :float, filter: numeric_ops()),
          f(:caffeine_mg, :float, filter: numeric_ops()),
          f(:alcohol_g, :float, filter: numeric_ops()),
          f(:manual_overrides, :json, lazy: true, interpretation: :json),
          f(:notes, :text, filter: text_ops()),
          f(:dish_role, :text, filter: text_ops()),
          f(:cuisine, :text, filter: text_ops())
        ],
        default_sort: :id,
        warning:
          "Per-100g source values and portion-scaled totals are distinct; confidence fields are stored labels.",
        relations: [rel(:entry_id, :food, :entries, :id)]
      ),
      c(
        :food,
        :revisions,
        "Item revisions",
        "item_revisions",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:item_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          unix_ms(:revised_at, preview: true, sortable: true),
          f(:reason, :text, preview: true, sortable: true, filter: text_ops()),
          f(:prior_state, :json, lazy: true, interpretation: :json)
        ],
        default_sort: :revised_at,
        warning:
          "prior_state is the exact pre-revision snapshot and is loaded only on row expansion.",
        relations: [rel(:item_id, :food, :items, :id)]
      ),
      c(
        :food,
        :goals,
        "Goals",
        "goals",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          date(:effective_from, preview: true, sortable: true),
          f(:daily_kcal, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:daily_protein_g, :float, preview: true, filter: numeric_ops()),
          f(:daily_carbs_g, :float, preview: true, filter: numeric_ops()),
          f(:daily_fat_g, :float, preview: true, filter: numeric_ops()),
          f(:daily_sugar_g, :float, filter: numeric_ops()),
          f(:daily_fiber_g, :float, filter: numeric_ops()),
          f(:daily_water_ml, :float, filter: numeric_ops()),
          f(:weight_kg, :float, filter: numeric_ops()),
          f(:target_deficit_kcal, :float, filter: numeric_ops()),
          f(:notes, :text, filter: text_ops()),
          unix_ms(:created_at, sortable: true),
          f(:daily_caffeine_mg, :float, filter: numeric_ops())
        ],
        default_sort: :effective_from,
        warning: "The latest effective_from row governs a date; old rows remain historical."
      ),
      c(
        :food,
        :weight,
        "Weight",
        "weight_log",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          unix_ms(:logged_at, preview: true, sortable: true),
          date(:local_date, preview: true, sortable: true),
          f(:weight_kg, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:body_fat_pct, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:source, :text, preview: true, sortable: true, filter: text_ops()),
          f(:notes, :text, filter: text_ops())
        ],
        default_sort: :logged_at,
        warning: "Rows from different sources can use different measurement methods."
      ),
      c(
        :food,
        :profile,
        "Profile",
        "user_profile",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: [:exact]),
          f(:height_cm, :float, preview: true, filter: numeric_ops()),
          date(:date_of_birth, preview: true),
          f(:sex, :text, preview: true, filter: [:exact]),
          f(:activity_level, :text, preview: true, filter: text_ops()),
          f(:notes, :text, filter: text_ops()),
          unix_ms(:updated_at, preview: true, sortable: true)
        ],
        default_sort: :id,
        warning: "This is the single stored nutrition profile row, not a historical series."
      ),
      c(
        :food,
        :memory,
        "Food memory",
        "food_memory",
        Food,
        :health,
        [
          f(:normalized_label, :text, preview: true, sortable: true, filter: text_ops()),
          f(:food_label, :text, preview: true, sortable: true, filter: text_ops()),
          f(:nutrition_source, :text, preview: true, filter: text_ops()),
          f(:nutrition_source_ref, :text, filter: text_ops()),
          f(:kcal_per_100g, :float, preview: true, filter: numeric_ops()),
          f(:protein_per_100g, :float, filter: numeric_ops()),
          f(:carbs_per_100g, :float, filter: numeric_ops()),
          f(:fat_per_100g, :float, filter: numeric_ops()),
          f(:sugar_per_100g, :float, filter: numeric_ops()),
          f(:fiber_per_100g, :float, filter: numeric_ops()),
          f(:sodium_per_100g, :float, filter: numeric_ops()),
          f(:caffeine_per_100g, :float, filter: numeric_ops()),
          f(:alcohol_per_100g, :float, filter: numeric_ops()),
          f(:typical_portion_g, :float, preview: true, filter: numeric_ops()),
          f(:typical_portion_desc, :text, filter: text_ops()),
          f(:hit_count, :integer, preview: true, sortable: true, filter: numeric_ops()),
          unix_ms(:last_confirmed_at, preview: true, sortable: true),
          unix_ms(:created_at, sortable: true)
        ],
        primary_key: [:normalized_label],
        default_sort: :last_confirmed_at,
        warning:
          "Memory is a reusable estimate cache shaped by prior confirmations, not a reference database."
      ),
      c(
        :food,
        :verification_verdicts,
        "Verification verdicts",
        "verify_verdicts",
        Food,
        :health,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:entry_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:item_label, :text, preview: true, filter: text_ops()),
          f(:db_label, :text, preview: true, filter: text_ops()),
          f(:db_source, :text, preview: true, sortable: true, filter: text_ops()),
          boolean(:consistent, preview: true, sortable: true),
          boolean(:corrected, preview: true, sortable: true),
          f(:reason, :text, filter: text_ops()),
          f(:model, :text, preview: true, filter: text_ops()),
          unix_ms(:created_at, preview: true, sortable: true)
        ],
        default_sort: :created_at,
        warning:
          "Verdicts are model-produced consistency checks; they are evidence, not ground truth.",
        relations: [rel(:entry_id, :food, :entries, :id)]
      )
    ]
  end

  defp bank_collections do
    [
      c(
        :bank,
        :banks,
        "Banks",
        "banks",
        Bank,
        :financial,
        [
          f(:aspsp_name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:aspsp_country, :text, preview: true, sortable: true, filter: text_ops())
        ],
        primary_key: [:aspsp_name, :aspsp_country],
        default_sort: :aspsp_name,
        direction: :asc,
        warning:
          "This is provider identity metadata; consent sessions are intentionally excluded."
      ),
      c(
        :bank,
        :accounts,
        "Accounts",
        "accounts",
        Bank,
        :financial,
        [
          f(:uid, :text, preview: true, sortable: true, filter: text_ops()),
          f(:iban, :text, preview: true, filter: [:exact], mask: :iban),
          f(:name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:currency, :text, preview: true, sortable: true, filter: text_ops()),
          f(:cash_account_type, :text, filter: text_ops()),
          f(:product, :text, filter: text_ops()),
          f(:label, :text, preview: true, sortable: true, filter: text_ops())
        ],
        primary_key: [:uid],
        default_sort: :uid,
        direction: :asc,
        warning:
          "IBANs are masked in lists and exact only in an explicitly expanded row; consent session IDs are hidden."
      ),
      c(
        :bank,
        :transactions,
        "Transactions",
        "transactions",
        Bank,
        :financial,
        [
          f(:account_uid, :text, preview: true, sortable: true, filter: text_ops()),
          f(:entry_reference, :text, preview: true, filter: text_ops()),
          date(:booking_date, preview: true, sortable: true),
          date(:value_date, sortable: true),
          f(:amount_cents, :integer,
            preview: true,
            sortable: true,
            filter: numeric_ops(),
            interpretation: :minor_units
          ),
          f(:currency, :text, preview: true, sortable: true, filter: text_ops()),
          f(:status, :text, preview: true, sortable: true, filter: text_ops()),
          f(:creditor_name, :text, preview: true, filter: text_ops()),
          f(:debtor_name, :text, preview: true, filter: text_ops()),
          f(:remittance_info, :text, preview: true, filter: text_ops()),
          f(:raw_json, :json, lazy: true, interpretation: :json),
          iso(:fetched_at, sortable: true),
          f(:merchant_canonical, :text, preview: true, sortable: true, filter: text_ops())
        ],
        primary_key: [:account_uid, :entry_reference],
        default_sort: :fetched_at,
        warning:
          "amount_cents is the exact signed minor-unit value; raw_json is lazy and may contain provider-only detail.",
        relations: [rel(:account_uid, :bank, :accounts, :uid)]
      ),
      c(
        :bank,
        :balances,
        "Balance history",
        "balances_history",
        Bank,
        :financial,
        [
          f(:account_uid, :text, preview: true, sortable: true, filter: text_ops()),
          iso(:snapshot_at, preview: true, sortable: true),
          f(:balance_type, :text, preview: true, sortable: true, filter: text_ops()),
          f(:amount_cents, :integer,
            preview: true,
            sortable: true,
            filter: numeric_ops(),
            interpretation: :minor_units
          ),
          f(:currency, :text, preview: true, sortable: true, filter: text_ops())
        ],
        primary_key: [:account_uid, :snapshot_at, :balance_type],
        default_sort: :snapshot_at,
        warning:
          "Balance types are provider-defined snapshots; amount_cents is stored in signed minor units.",
        relations: [rel(:account_uid, :bank, :accounts, :uid)]
      ),
      c(
        :bank,
        :nudges,
        "Nudges",
        "nudges",
        Bank,
        :financial,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          iso(:created_at, preview: true, sortable: true),
          f(:kind, :text, preview: true, sortable: true, filter: text_ops()),
          f(:payload_json, :json, lazy: true, interpretation: :json),
          iso(:acknowledged_at, preview: true, sortable: true)
        ],
        default_sort: :id,
        warning:
          "Nudges are transient operational notices; payloads are lazy and may be historical."
      ),
      c(
        :bank,
        :categories,
        "Categories",
        "categories",
        Bank,
        :financial,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:kind, :text, preview: true, sortable: true, filter: text_ops()),
          iso(:created_at, preview: true, sortable: true)
        ],
        default_sort: :id,
        warning:
          "Category kind is a stored label and does not by itself determine transaction sign."
      ),
      c(
        :bank,
        :assignments,
        "Category assignments",
        "transaction_category",
        Bank,
        :financial,
        [
          f(:account_uid, :text, preview: true, sortable: true, filter: text_ops()),
          f(:entry_reference, :text, preview: true, filter: text_ops()),
          f(:category_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:source, :text, preview: true, sortable: true, filter: text_ops()),
          f(:rule_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          iso(:assigned_at, preview: true, sortable: true)
        ],
        primary_key: [:account_uid, :entry_reference],
        default_sort: :assigned_at,
        warning: "Manual assignments remain pinned; rule assignments may be recomputed.",
        relations: [
          rel(:account_uid, :bank, :accounts, :uid),
          rel(:category_id, :bank, :categories, :id),
          rel(:rule_id, :bank, :rules, :id)
        ]
      ),
      c(
        :bank,
        :rules,
        "Category rules",
        "category_rules",
        Bank,
        :financial,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:category_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:priority, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:match_field, :text, preview: true, sortable: true, filter: text_ops()),
          f(:match_type, :text, preview: true, sortable: true, filter: text_ops()),
          f(:pattern, :text, preview: true, filter: text_ops()),
          f(:direction, :text, preview: true, filter: [:exact]),
          f(:min_cents, :integer, filter: numeric_ops(), interpretation: :minor_units),
          f(:max_cents, :integer, filter: numeric_ops(), interpretation: :minor_units),
          f(:account_uid, :text, filter: text_ops()),
          boolean(:enabled, preview: true, sortable: true),
          iso(:created_at, sortable: true)
        ],
        default_sort: :priority,
        direction: :asc,
        warning:
          "Rules execute by priority then ID; regex patterns are stored data and are never evaluated by Inspector.",
        relations: [
          rel(:category_id, :bank, :categories, :id),
          rel(:account_uid, :bank, :accounts, :uid)
        ]
      ),
      c(
        :bank,
        :merchant_aliases,
        "Merchant aliases",
        "merchant_aliases",
        Bank,
        :financial,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:match_type, :text, preview: true, sortable: true, filter: text_ops()),
          f(:pattern, :text, preview: true, filter: text_ops()),
          f(:canonical, :text, preview: true, sortable: true, filter: text_ops()),
          f(:priority, :integer, preview: true, sortable: true, filter: numeric_ops()),
          boolean(:enabled, preview: true, sortable: true),
          iso(:created_at, sortable: true)
        ],
        default_sort: :priority,
        direction: :asc,
        warning:
          "Aliases normalize display names; regex patterns are shown as text and never executed by Inspector."
      )
    ]
  end

  defp parqet_collections do
    [
      c(
        :parqet,
        :portfolios,
        "Portfolios",
        "portfolios",
        Parqet,
        :financial,
        [
          f(:id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:base_currency, :text, preview: true, sortable: true, filter: [:exact]),
          f(:external_id, :text, filter: [:exact]),
          f(:parqet_portfolio_id, :text, filter: [:exact]),
          boolean(:archived, preview: true, sortable: true),
          iso(:created_at, sortable: true),
          iso(:updated_at, sortable: true)
        ],
        default_sort: :name,
        direction: :asc,
        warning:
          "The local portfolio is the system of record. A Parqet portfolio ID is downstream linkage, not evidence that the remote view is current."
      ),
      c(
        :parqet,
        :holdings,
        "Holdings",
        "holdings",
        Parqet,
        :financial,
        [
          f(:id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:portfolio_id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:kind, :text, preview: true, sortable: true, filter: [:exact]),
          f(:name, :text, preview: true, sortable: true, filter: text_ops()),
          f(:isin, :text, preview: true, sortable: true, filter: text_ops()),
          f(:symbol, :text, preview: true, sortable: true, filter: text_ops()),
          f(:metal, :text, filter: [:exact]),
          f(:commodity_amount, :float, sortable: true, filter: numeric_ops()),
          f(:commodity_purity, :float, filter: numeric_ops()),
          f(:commodity_unit, :text, filter: [:exact]),
          f(:asset_product, :text, filter: [:exact]),
          f(:currency, :text, preview: true, sortable: true, filter: [:exact]),
          f(:metadata, :json, lazy: true, interpretation: :json),
          f(:external_id, :text, filter: [:exact]),
          f(:parqet_holding_id, :text, filter: [:exact]),
          boolean(:archived, preview: true, sortable: true),
          iso(:created_at, sortable: true),
          iso(:updated_at, sortable: true),
          f(:linked_holding_id, :text, filter: [:exact]),
          f(:rate, :float, filter: numeric_ops()),
          f(:principal, :float, filter: numeric_ops())
        ],
        default_sort: :name,
        direction: :asc,
        warning:
          "Holdings are local instrument records, not computed positions or current valuations. Liability fields apply only when populated.",
        relations: [
          rel(:portfolio_id, :parqet, :portfolios, :id),
          rel(:linked_holding_id, :parqet, :holdings, :id)
        ]
      ),
      c(
        :parqet,
        :activities,
        "Activities",
        "activities",
        Parqet,
        :financial,
        [
          f(:id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:portfolio_id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:holding_id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:type, :text, preview: true, sortable: true, filter: [:exact]),
          iso(:datetime, preview: true, sortable: true),
          f(:shares, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:price, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:fee, :float, sortable: true, filter: numeric_ops()),
          f(:tax, :float, sortable: true, filter: numeric_ops()),
          f(:currency, :text, preview: true, sortable: true, filter: [:exact]),
          f(:description, :text, lazy: true, filter: [:contains]),
          f(:broker, :text, filter: text_ops()),
          f(:asset_identifier_type, :text, filter: [:exact]),
          f(:isin, :text, filter: text_ops()),
          f(:symbol, :text, filter: text_ops()),
          f(:external_id, :text, filter: [:exact]),
          boolean(:voided, preview: true, sortable: true),
          iso(:parqet_pushed_at, sortable: true),
          iso(:created_at, sortable: true),
          iso(:updated_at, sortable: true)
        ],
        default_sort: :datetime,
        warning:
          "Prices, shares, fees, and taxes are exact stored activity inputs. They are not a derived cash value or performance calculation.",
        relations: [
          rel(:portfolio_id, :parqet, :portfolios, :id),
          rel(:holding_id, :parqet, :holdings, :id)
        ]
      ),
      c(
        :parqet,
        :quotes,
        "Quotes",
        "quotes",
        Parqet,
        :financial,
        [
          f(:id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:holding_id, :text, preview: true, sortable: true, filter: [:exact]),
          iso(:datetime, preview: true, sortable: true),
          f(:price, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:currency, :text, preview: true, sortable: true, filter: [:exact]),
          f(:external_id, :text, filter: [:exact]),
          boolean(:voided, preview: true, sortable: true),
          iso(:parqet_pushed_at, sortable: true),
          iso(:created_at, sortable: true),
          iso(:updated_at, sortable: true)
        ],
        default_sort: :datetime,
        warning:
          "A quote is one stored price observation. It does not establish a current market value or portfolio valuation.",
        relations: [rel(:holding_id, :parqet, :holdings, :id)]
      ),
      c(
        :parqet,
        :rent_schedules,
        "Rent schedules",
        "rent_schedules",
        Parqet,
        :financial,
        [
          f(:id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:portfolio_id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:holding_id, :text, preview: true, sortable: true, filter: [:exact]),
          f(:amount, :float, preview: true, sortable: true, filter: numeric_ops()),
          f(:currency, :text, preview: true, sortable: true, filter: [:exact]),
          f(:day_of_month, :integer, preview: true, sortable: true, filter: numeric_ops()),
          date(:start_date, preview: true, sortable: true),
          date(:end_date, preview: true, sortable: true),
          f(:income_type, :text, preview: true, sortable: true, filter: [:exact]),
          f(:description, :text, lazy: true, filter: [:contains]),
          f(:status, :text, preview: true, sortable: true, filter: [:exact]),
          f(:last_period, :text, sortable: true, filter: range_text_ops()),
          iso(:created_at, sortable: true),
          iso(:updated_at, sortable: true)
        ],
        default_sort: :start_date,
        warning:
          "Schedules are generation templates. last_period records processing state, not proof that income was received.",
        relations: [
          rel(:portfolio_id, :parqet, :portfolios, :id),
          rel(:holding_id, :parqet, :holdings, :id)
        ]
      )
    ]
  end

  defp document_collections do
    [
      c(
        :documents,
        :documents,
        "Documents",
        "documents",
        Documents,
        :personal_document,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:sha256, :text, filter: [:exact], interpretation: :sha256),
          f(:filename, :text, preview: true, sortable: true, filter: text_ops()),
          f(:content_type, :text, preview: true, sortable: true, filter: text_ops()),
          f(:byte_size, :integer,
            preview: true,
            sortable: true,
            filter: numeric_ops(),
            interpretation: :bytes
          ),
          f(:page_count, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:status, :text, preview: true, sortable: true, filter: text_ops()),
          f(:stage, :text, preview: true, sortable: true, filter: text_ops()),
          f(:last_error, :text, filter: text_ops()),
          f(:title, :text, preview: true, sortable: true, filter: text_ops()),
          date(:doc_date, preview: true, sortable: true),
          f(:correspondent, :text, preview: true, sortable: true, filter: text_ops()),
          f(:doctype, :text, preview: true, sortable: true, filter: text_ops()),
          f(:language, :text, filter: text_ops()),
          f(:summary, :text, filter: text_ops()),
          f(:ingest_source, :text, filter: text_ops()),
          f(:ocr_model, :text, filter: text_ops()),
          sqlite_datetime(:deleted_at, preview: true, sortable: true),
          sqlite_datetime(:inserted_at, preview: true, sortable: true),
          sqlite_datetime(:updated_at, sortable: true)
        ],
        default_sort: :id,
        warning:
          "Soft-deleted rows remain visible and labeled; encrypted storage paths are never exposed."
      ),
      c(
        :documents,
        :tags,
        "Document tags",
        "document_tags",
        Documents,
        :personal_document,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:document_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:tag, :text, preview: true, sortable: true, filter: text_ops())
        ],
        default_sort: :id,
        warning: "Tags are exact stored labels and may describe soft-deleted documents.",
        relations: [rel(:document_id, :documents, :documents, :id)]
      ),
      c(
        :documents,
        :ocr_pages,
        "OCR pages",
        "document_pages",
        Documents,
        :personal_document,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:document_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:page_no, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:markdown, :text, lazy: true, filter: [:contains])
        ],
        default_sort: :id,
        warning: "OCR markdown is model output and is loaded only after explicit expansion.",
        relations: [rel(:document_id, :documents, :documents, :id)]
      ),
      c(
        :documents,
        :pipeline_events,
        "Pipeline events",
        "document_events",
        Documents,
        :personal_document,
        [
          f(:id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:document_id, :integer, preview: true, sortable: true, filter: numeric_ops()),
          f(:stage, :text, preview: true, sortable: true, filter: text_ops()),
          f(:status, :text, preview: true, sortable: true, filter: text_ops()),
          f(:detail, :text, filter: text_ops()),
          f(:duration_ms, :integer, preview: true, sortable: true, filter: numeric_ops()),
          sqlite_datetime(:inserted_at, preview: true, sortable: true)
        ],
        default_sort: :id,
        warning:
          "Events are append-only pipeline observations; detail may describe a historical failure.",
        relations: [rel(:document_id, :documents, :documents, :id)]
      )
    ]
  end

  defp c(context, name, title, table, repo, classification, fields, opts) do
    preview_fields = fields |> Enum.filter(& &1.preview?) |> Enum.map(& &1.name)
    lazy_fields = fields |> Enum.filter(& &1.lazy?) |> Enum.map(& &1.name)

    %Collection{
      context: context,
      name: name,
      title: title,
      table: table,
      repo: repo,
      classification: classification,
      primary_key: Keyword.get(opts, :primary_key, [:id]),
      fields: fields,
      preview_fields: preview_fields,
      detail_fields: Enum.map(fields, & &1.name),
      lazy_fields: lazy_fields,
      searchable_fields:
        fields |> Enum.filter(&(:contains in &1.filter_ops)) |> Enum.map(& &1.name),
      filterable_fields: fields |> Enum.reject(&(&1.filter_ops == [])) |> Enum.map(& &1.name),
      sortable_fields: fields |> Enum.filter(& &1.sortable?) |> Enum.map(& &1.name),
      default_sort: Keyword.fetch!(opts, :default_sort),
      default_direction: Keyword.get(opts, :direction, :desc),
      semantic_warning: Keyword.fetch!(opts, :warning),
      relations: Keyword.get(opts, :relations, [])
    }
  end

  defp f(name, type, opts) do
    %Field{
      name: name,
      label: Keyword.get(opts, :label, humanize(name)),
      type: type,
      preview?: Keyword.get(opts, :preview, false),
      lazy?: Keyword.get(opts, :lazy, false),
      filter_ops: Keyword.get(opts, :filter, []),
      sortable?: Keyword.get(opts, :sortable, false),
      interpretation: Keyword.get(opts, :interpretation),
      mask: Keyword.get(opts, :mask)
    }
  end

  defp unix_ms(name, opts \\ []) do
    f(name, :timestamp, Keyword.merge([filter: numeric_ops(), interpretation: :unix_ms], opts))
  end

  defp unix_seconds(name, opts) do
    f(
      name,
      :integer,
      Keyword.merge([filter: numeric_ops(), interpretation: :unix_seconds], opts)
    )
  end

  defp iso(name, opts \\ []) do
    f(name, :timestamp, Keyword.merge([filter: range_text_ops(), interpretation: :iso8601], opts))
  end

  defp sqlite_datetime(name, opts) do
    f(
      name,
      :timestamp,
      Keyword.merge([filter: range_text_ops(), interpretation: :sqlite_datetime], opts)
    )
  end

  defp date(name, opts) do
    f(name, :date, Keyword.merge([filter: range_text_ops(), interpretation: :date], opts))
  end

  defp boolean(name, opts) do
    f(name, :boolean, Keyword.merge([filter: [:exact], interpretation: :boolean], opts))
  end

  defp rel(field, context, collection, target_field) do
    %Relation{
      field: field,
      target_context: context,
      target_collection: collection,
      target_field: target_field
    }
  end

  defp humanize(name) do
    name |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  defp text_ops, do: [:contains, :exact]
  defp numeric_ops, do: [:exact, :gte, :lte]
  defp range_text_ops, do: [:exact, :gte, :lte]
end
