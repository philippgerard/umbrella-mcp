defmodule Mcp.Environment.Home do
  @moduledoc """
  Domain-aware management of Environment's persisted home place.

  The persisted `places.home` row is authoritative. The
  `:environment_home_location` application value is only a bootstrap query when
  no persisted home exists.

  `preview/2` geocodes a bounded query into at most five bounded, deterministic
  `%Candidate{}` values. `set/2` accepts only one of those structs, validates it
  again, atomically makes it the sole home place, records a metadata-only Console
  audit event, and queues background reconciliation without fetching provider
  data inline.
  """

  alias Mcp.Environment
  alias Mcp.Environment.Home.Candidate
  alias Mcp.Environment.{LocationSyncWorker, OpenMeteo, SyncWorker}
  alias Mcp.Repos.Environment, as: Repo

  @max_query_length 200
  @max_candidates 5
  @max_geocoder_candidates 50
  @max_label_length 240
  @max_timezone_length 100
  @max_provider_length 100
  @max_provider_id_length 200
  @max_actor_length 200

  @doc "Return the persisted home place, or nil."
  def current, do: Environment.home_place()

  @doc """
  Whether Weather has either an authoritative persisted home or a non-empty
  bootstrap query it can resolve on first use.
  """
  def configured?, do: not is_nil(current()) or not is_nil(bootstrap_query())

  @doc """
  Human-readable provider account label. A persisted home always wins over the
  bootstrap query.
  """
  def account_label do
    case current() do
      %{canonical_label: label} -> label
      nil -> bootstrap_query()
    end
  end

  @doc "Return the normalized environment-variable bootstrap query, or nil."
  def bootstrap_query do
    case Application.get_env(:mcp, :environment_home_location) do
      value when is_binary(value) ->
        case normalize_text(value, @max_query_length) do
          {:ok, query} -> query
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Resolve a query to a deterministic, bounded candidate preview.

  The optional `:geocode` function receives `(query, country_code)`. A trailing
  two-letter country code such as `"Sample City, XB"` is removed from the query
  and supplied separately. An explicit `:country_code` option takes precedence.
  """
  def preview(query, opts \\ [])

  def preview(query, opts) when is_list(opts) do
    with {:ok, query} <- normalize_query(query),
         {:ok, explicit_country_code} <- normalize_country_code(Keyword.get(opts, :country_code)),
         {place_query, suffix_country_code} <- split_country_code(query),
         country_code = explicit_country_code || suffix_country_code,
         geocode <- Keyword.get(opts, :geocode, default_geocoder()),
         {:ok, raw_candidates} <- safe_geocode(geocode, place_query, country_code),
         {:ok, candidates, truncated?} <- canonical_candidates(raw_candidates) do
      case candidates do
        [] ->
          {:error, :not_found}

        candidates ->
          {:ok,
           %{
             query: query,
             candidates: candidates,
             ambiguous?: length(candidates) > 1,
             truncated?: truncated?
           }}
      end
    end
  end

  def preview(_query, _opts), do: {:error, :invalid_options}

  @doc """
  Persist a preview candidate as the sole home place.

  `:actor` is required and is written to the Console audit chain. The event and
  target are fixed (`environment_home_set`, `environment.home`); the location
  label and coordinates never enter the audit row.

  Queue and audit seams are injectable as `:enqueue` (arity 3) and `:audit`
  (arity 3). Queue failures do not roll back the already-persisted setting and
  are returned in the `:queue` status map.
  """
  def set(candidate, opts \\ [])

  def set(%Candidate{} = candidate, opts) when is_list(opts) do
    with {:ok, actor} <- normalize_actor(Keyword.get(opts, :actor)),
         {:ok, candidate} <- validate_candidate(candidate),
         {:ok, home} <- persist(candidate) do
      audit_status = audit(actor, opts)
      queue_status = enqueue_refresh(opts)

      {:ok, %{home: home, audit: audit_status, queue: queue_status}}
    end
  end

  def set(_candidate, opts) when is_list(opts), do: {:error, :invalid_candidate}
  def set(_candidate, _opts), do: {:error, :invalid_options}

  @doc """
  Return the authoritative home, bootstrapping it from the environment query
  only when the database has no home row.

  This is used by background sync. Bootstrap selects the first deterministic
  canonical preview candidate, then immediately persists that choice so later
  environment changes cannot silently move the home.
  """
  def ensure(opts \\ [])

  def ensure(opts) when is_list(opts) do
    case current() do
      nil -> bootstrap(opts)
      home -> {:ok, home}
    end
  end

  def ensure(_opts), do: {:error, "environment home options must be a keyword list"}

  defp bootstrap(opts) do
    case bootstrap_query() do
      nil ->
        {:error, "environment home location is not configured"}

      query ->
        case preview(query, Keyword.take(opts, [:geocode])) do
          {:ok, %{candidates: [candidate | _]}} ->
            persist_bootstrap(candidate)

          {:error, :not_found} ->
            {:error, "home location could not be resolved"}

          {:error, reason} ->
            {:error, "home location could not be resolved: #{message(reason)}"}
        end
    end
  end

  # Geocoding deliberately happens outside the write transaction, but that means
  # a Console selection can become authoritative while the bootstrap lookup is in
  # flight. Re-check only after acquiring the SQLite write lock: if another writer
  # established a home, return it unchanged instead of letting the late bootstrap
  # overwrite the owner's newer choice.
  defp persist_bootstrap(candidate) do
    case Repo.transaction(
           fn ->
             case current() do
               nil ->
                 case persist(candidate) do
                   {:ok, home} -> home
                   {:error, reason} -> Repo.rollback(reason)
                 end

               home ->
                 home
             end
           end,
           mode: :immediate
         ) do
      {:ok, home} -> {:ok, home}
      {:error, reason} -> {:error, reason}
    end
  end

  defp canonical_candidates(candidates) when is_list(candidates) do
    inspected = Enum.take(candidates, @max_geocoder_candidates + 1)

    with true <- length(inspected) <= @max_geocoder_candidates,
         {:ok, canonical} <- canonicalize_all(inspected) do
      unique =
        canonical
        |> Enum.uniq_by(&{&1.provider, &1.provider_id})
        |> Enum.sort_by(fn candidate ->
          {
            String.downcase(candidate.canonical_label),
            candidate.country_code || "",
            candidate.provider,
            candidate.provider_id,
            candidate.latitude,
            candidate.longitude
          }
        end)

      {:ok, Enum.take(unique, @max_candidates), length(unique) > @max_candidates}
    else
      false -> {:error, :invalid_geocoder_response}
      {:error, _reason} = error -> error
    end
  end

  defp canonicalize_all(candidates) do
    Enum.reduce_while(candidates, {:ok, []}, fn raw, {:ok, acc} ->
      case canonical_candidate(raw) do
        {:ok, candidate} -> {:cont, {:ok, [candidate | acc]}}
        {:error, _reason} -> {:halt, {:error, :invalid_geocoder_response}}
      end
    end)
    |> case do
      {:ok, candidates} -> {:ok, Enum.reverse(candidates)}
      error -> error
    end
  end

  defp canonical_candidate(raw) when is_map(raw) do
    with {:ok, label} <-
           raw
           |> first_field([:display_name, :canonical_label, :name])
           |> normalize_text(@max_label_length),
         {:ok, country_code} <- normalize_country_code(field(raw, :country_code)),
         {:ok, latitude} <- coordinate(field(raw, :latitude) || field(raw, :lat), -90, 90),
         {:ok, longitude} <-
           coordinate(field(raw, :longitude) || field(raw, :lon), -180, 180),
         {:ok, timezone} <-
           raw
           |> field(:timezone)
           |> normalize_timezone(),
         {:ok, provider} <-
           raw
           |> field(:provider)
           |> default_value(OpenMeteo.provider())
           |> stringify()
           |> normalize_text(@max_provider_length),
         {:ok, provider_id} <-
           raw
           |> field(:provider_id)
           |> stringify()
           |> normalize_text(@max_provider_id_length) do
      {:ok,
       %Candidate{
         canonical_label: label,
         country_code: country_code,
         latitude: latitude,
         longitude: longitude,
         timezone: timezone,
         provider: provider,
         provider_id: provider_id
       }}
    end
  end

  defp canonical_candidate(_raw), do: {:error, :invalid_candidate}

  defp validate_candidate(%Candidate{} = candidate) do
    candidate
    |> Map.from_struct()
    |> canonical_candidate()
    |> case do
      {:ok, ^candidate} -> {:ok, candidate}
      {:ok, _normalized} -> {:error, :invalid_candidate}
      {:error, _reason} -> {:error, :invalid_candidate}
    end
  end

  defp persist(candidate) do
    candidate
    |> Map.from_struct()
    |> Map.put(:home, true)
    |> Environment.upsert_place()
    |> case do
      {:ok, home} -> {:ok, home}
      {:error, reason} -> {:error, {:persistence_failed, message(reason)}}
    end
  end

  defp enqueue_refresh(opts) do
    if Application.get_env(:mcp, :environment_sync_enabled, false) do
      enqueue = Keyword.get(opts, :enqueue, &default_enqueue/3)
      location_configured? = location_configured?()

      location =
        if location_configured? do
          enqueue_one(enqueue, :location, %{"force" => true}, 0)
        else
          :not_configured
        end

      # Give an independently queued calendar reconciliation a head start. The
      # shared sync lock remains the final concurrency guard.
      weather_delay = if location == :queued, do: 30, else: 0
      weather = enqueue_one(enqueue, :weather, %{"force" => true}, weather_delay)

      %{location: location, weather: weather}
    else
      %{location: :disabled, weather: :disabled}
    end
  end

  defp enqueue_one(enqueue, kind, args, delay_seconds) when is_function(enqueue, 3) do
    case enqueue.(kind, args, delay_seconds) do
      :ok -> :queued
      {:ok, _job} -> :queued
      {:error, reason} -> {:error, bounded_message(reason)}
      other -> {:error, "invalid enqueue response: #{bounded_message(other)}"}
    end
  rescue
    error -> {:error, bounded_message(Exception.message(error))}
  catch
    kind, reason -> {:error, bounded_message("#{kind}: #{inspect(reason)}")}
  end

  defp enqueue_one(_enqueue, _kind, _args, _delay_seconds),
    do: {:error, "enqueue callback must accept three arguments"}

  defp default_enqueue(:location, args, delay_seconds) do
    args
    |> LocationSyncWorker.new(schedule_in: delay_seconds)
    |> Oban.insert()
  end

  defp default_enqueue(:weather, args, delay_seconds) do
    args
    |> SyncWorker.new(schedule_in: delay_seconds)
    |> Oban.insert()
  end

  defp audit(actor, opts) do
    audit = Keyword.get(opts, :audit, &Mcp.Approvals.console_audit/3)

    case audit.(actor, "environment_home_set", "environment.home") do
      {:error, reason} -> {:error, bounded_message(reason)}
      _ -> :ok
    end
  rescue
    error -> {:error, bounded_message(Exception.message(error))}
  catch
    kind, reason -> {:error, bounded_message("#{kind}: #{inspect(reason)}")}
  end

  defp location_configured? do
    present?(Application.get_env(:mcp, :caldav_base_url)) and
      present?(Application.get_env(:mcp, :caldav_username)) and
      present?(Application.get_env(:mcp, :caldav_password))
  end

  defp default_geocoder do
    Application.get_env(:mcp, :environment_geocode, &OpenMeteo.geocode/2)
  end

  defp safe_geocode(geocode, query, country_code) when is_function(geocode, 2) do
    case geocode.(query, country_code) do
      {:ok, candidates} when is_list(candidates) -> {:ok, candidates}
      {:error, reason} -> {:error, {:geocoder_failed, bounded_message(reason)}}
      _other -> {:error, :invalid_geocoder_response}
    end
  rescue
    error -> {:error, {:geocoder_failed, bounded_message(Exception.message(error))}}
  catch
    kind, reason -> {:error, {:geocoder_failed, bounded_message("#{kind}: #{inspect(reason)}")}}
  end

  defp safe_geocode(_geocode, _query, _country_code), do: {:error, :invalid_geocoder}

  defp normalize_query(query) when is_binary(query) do
    cond do
      byte_size(query) > @max_query_length * 4 -> {:error, :too_long}
      not String.valid?(query) -> {:error, :invalid_query}
      true -> normalize_text(query, @max_query_length)
    end
  end

  defp normalize_query(_query), do: {:error, :invalid_query}

  defp normalize_actor(actor) when is_binary(actor) do
    case normalize_text(actor, @max_actor_length) do
      {:ok, actor} -> {:ok, actor}
      _ -> {:error, :invalid_actor}
    end
  end

  defp normalize_actor(_actor), do: {:error, :invalid_actor}

  defp normalize_text(value, max_length) when is_binary(value) do
    if byte_size(value) <= max_length * 4 and String.valid?(value) do
      value = String.trim(value)

      cond do
        value == "" -> {:error, :empty}
        String.length(value) > max_length -> {:error, :too_long}
        true -> {:ok, value}
      end
    else
      {:error, :invalid_text}
    end
  end

  defp normalize_text(_value, _max_length), do: {:error, :invalid_text}

  defp normalize_country_code(value) when value in [nil, ""], do: {:ok, nil}

  defp normalize_country_code(value) when is_binary(value) do
    code =
      if String.valid?(value),
        do: value |> String.trim() |> String.upcase(),
        else: nil

    if is_binary(code) and String.match?(code, ~r/^[A-Z]{2}$/),
      do: {:ok, code},
      else: {:error, :invalid_country_code}
  end

  defp normalize_country_code(_value), do: {:error, :invalid_country_code}

  defp normalize_timezone(value) do
    with {:ok, timezone} <- normalize_text(value, @max_timezone_length),
         {:ok, _datetime} <- DateTime.shift_zone(DateTime.utc_now(), timezone) do
      {:ok, timezone}
    else
      _ -> {:error, :invalid_timezone}
    end
  end

  defp coordinate(value, min, max) when is_number(value) and value >= min and value <= max,
    do: {:ok, value / 1}

  defp coordinate(_value, _min, _max), do: {:error, :invalid_coordinate}

  defp split_country_code(query) do
    case Regex.run(~r/^(.*?),\s*([A-Za-z]{2})$/u, query, capture: :all_but_first) do
      [name, country_code] when name != "" -> {String.trim(name), String.upcase(country_code)}
      _ -> {query, nil}
    end
  end

  defp first_field(map, keys) do
    Enum.find_value(keys, &field(map, &1))
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp default_value(nil, fallback), do: fallback
  defp default_value(value, _fallback), do: value

  defp stringify(value) when is_binary(value), do: value
  defp stringify(value) when is_atom(value) or is_integer(value), do: to_string(value)
  defp stringify(_value), do: nil

  defp present?(value) when is_binary(value),
    do: String.valid?(value) and String.trim(value) != ""

  defp present?(_value), do: false

  defp bounded_message(reason) do
    case message(reason) do
      value when is_binary(value) ->
        if String.valid?(value), do: String.slice(value, 0, 300), else: "invalid binary error"

      _ ->
        "unknown error"
    end
  end

  defp message(%Ecto.Changeset{} = changeset), do: inspect(changeset.errors)
  defp message({:geocoder_failed, reason}), do: reason
  defp message(reason) when is_binary(reason), do: reason
  defp message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp message(reason), do: inspect(reason)
end
