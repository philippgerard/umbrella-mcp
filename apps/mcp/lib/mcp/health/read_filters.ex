defmodule Mcp.Health.ReadFilters do
  @moduledoc """
  Shared source-policy validation and shaping for every bounded Health read.

  The resolver, the paginated observation read, the quantity-series reads, and
  the derived sleep read must all speak exactly one filter vocabulary. Keeping
  it here prevents a second, drifting copy of the rules that decide which
  evidence a caller is allowed to name.

  Nothing in this module selects between candidates or ranks providers.
  """

  alias Mcp.Health.{CanonicalHash, MetricCatalog}
  alias Mcp.Repos.Health, as: Repo

  @max_days 366

  def max_days, do: @max_days

  # ── filter validation ───────────────────────────────────────────────────────

  @doc """
  Validate and normalize a caller-supplied filter map against an allowlist.

  `metric_spec` narrows `method` and `time_semantics` to the values the catalog
  allows for one metric; `:sessions` narrows time semantics to the session set;
  `nil` allows any cataloged value.
  """
  def validate_filters(opts, allowed, metric_spec \\ nil)

  def validate_filters(opts, allowed, metric_spec) when is_map(opts) do
    Enum.reduce_while(opts, {:ok, %{}}, fn {key, value}, {:ok, normalized} ->
      key = filter_key(key)

      cond do
        is_nil(key) or key not in allowed ->
          {:halt, {:error, "invalid_filter: #{filter_label(key)}"}}

        is_nil(value) ->
          {:cont, {:ok, normalized}}

        true ->
          with :ok <- validate_filter(key, value, metric_spec),
               :ok <- reject_conflicting_filter(normalized, key, value) do
            {:cont, {:ok, Map.put(normalized, key, value)}}
          else
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
  end

  def validate_filters(_, _, _), do: {:error, "invalid_filters"}

  defp filter_key(key) when is_binary(key), do: key
  defp filter_key(key) when is_atom(key), do: Atom.to_string(key)
  defp filter_key(_), do: nil

  defp filter_label(nil), do: "unknown"
  defp filter_label(key), do: key

  defp reject_conflicting_filter(filters, key, value) do
    case Map.fetch(filters, key) do
      :error -> :ok
      {:ok, ^value} -> :ok
      {:ok, _other} -> {:error, "invalid_filter: #{key}"}
    end
  end

  def validate_filter("connector", value, _metric_spec),
    do: validate_slug_filter(value, 80, "connector")

  def validate_filter("producer", value, _metric_spec),
    do: validate_slug_filter(value, 120, "producer")

  def validate_filter("source_ref", value, _metric_spec) do
    if is_binary(value) and Regex.match?(~r/\A[0-9a-f]{32}\z/, value),
      do: :ok,
      else: {:error, "invalid_filter: source_ref"}
  end

  def validate_filter("device_ref", value, _metric_spec) do
    if is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value),
      do: :ok,
      else: {:error, "invalid_filter: device_ref"}
  end

  def validate_filter("method", value, metric_spec) do
    methods =
      case metric_spec do
        %{methods: methods} -> Map.keys(methods)
        _ -> MetricCatalog.metrics() |> Map.values() |> Enum.flat_map(&Map.keys(&1.methods))
      end

    if is_binary(value) and byte_size(value) <= 80 and value in methods,
      do: :ok,
      else: {:error, "invalid_method"}
  end

  def validate_filter("time_semantics", value, metric_spec) do
    semantics =
      case metric_spec do
        %{time_semantics: semantics} -> semantics
        :sessions -> ~w(calendar_day sleep_day session physiological_cycle)
        _ -> MetricCatalog.time_semantics()
      end

    if is_binary(value) and value in semantics,
      do: :ok,
      else: {:error, "invalid_time_semantics"}
  end

  def validate_slug_filter(value, max, name) do
    if is_binary(value) and byte_size(value) <= max and
         Regex.match?(~r/\A[a-z0-9][a-z0-9._-]*\z/, value),
       do: :ok,
       else: {:error, "invalid_filter: #{name}"}
  end

  @doc "Read one filter regardless of whether the caller used string or atom keys."
  def opt(opts, key) when is_binary(key) do
    Map.get(opts, key) || Map.get(opts, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(opts, key)
  end

  # ── shaping ─────────────────────────────────────────────────────────────────

  @doc """
  Opaque device reference.

  A device is identified by its source instance, producer, and normalized
  device id. The raw device id never leaves Health.
  """
  def device_ref(%{"device_id" => device_id}) when device_id in [nil, ""], do: nil

  def device_ref(row) do
    CanonicalHash.sha256([
      "health_device",
      row["source_ref"],
      row["producer"],
      row["device_id"]
    ])
  end

  @doc "Opaque evidence reference for one logical source object."
  def evidence_ref(row) do
    CanonicalHash.sha256([
      "health_evidence",
      row["source_ref"],
      row["resource_kind"],
      row["external_id"]
    ])
  end

  @doc "Provenance envelope shared by every bounded read."
  def source(row, transport_kinds \\ nil) do
    %{
      "source_ref" => row["source_ref"],
      "connector" => row["connector"],
      "transport_kinds" => transport_kinds || split_transport_kinds(row["transport_kinds"]),
      "producer" => row["producer"],
      "device_ref" => device_ref(row)
    }
  end

  def split_transport_kinds(nil), do: []

  def split_transport_kinds(value) when is_binary(value) do
    value |> String.split(",", trim: true) |> Enum.uniq() |> Enum.sort()
  end

  # ── dates ───────────────────────────────────────────────────────────────────

  def date_range(from, to) when is_binary(from) and is_binary(to) do
    with {:ok, from_date} <- Date.from_iso8601(from),
         {:ok, to_date} <- Date.from_iso8601(to),
         true <- Date.compare(from_date, to_date) in [:lt, :eq],
         days when days < @max_days <- Date.diff(to_date, from_date) do
      {:ok, Date.range(from_date, to_date) |> Enum.map(&Date.to_iso8601/1)}
    else
      false -> {:error, "invalid_date_range"}
      days when is_integer(days) -> {:error, "date_range_too_large"}
      _ -> {:error, "invalid_date_range"}
    end
  end

  def date_range(_, _), do: {:error, "invalid_date_range"}

  @doc "Validate a range without materializing every date in it."
  def validate_date_range(from, to) when is_binary(from) and is_binary(to) do
    with {:ok, from_date} <- Date.from_iso8601(from),
         {:ok, to_date} <- Date.from_iso8601(to),
         true <- Date.compare(from_date, to_date) in [:lt, :eq],
         days when days < @max_days <- Date.diff(to_date, from_date) do
      :ok
    else
      false -> {:error, "invalid_date_range"}
      days when is_integer(days) -> {:error, "date_range_too_large"}
      _ -> {:error, "invalid_date_range"}
    end
  end

  def validate_date_range(_, _), do: {:error, "invalid_date_range"}

  def validate_local_date(value) do
    case Date.from_iso8601(value) do
      {:ok, _date} -> :ok
      _ -> {:error, "invalid_local_date"}
    end
  end

  @doc """
  Parse a caller-supplied instant into a canonical UTC epoch with sub-second
  precision, matching SQLite's `unixepoch(..., 'subsec')`.
  """
  def instant_epoch(value) when is_binary(value) and byte_size(value) <= 80 do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, DateTime.to_unix(datetime, :microsecond) / 1_000_000}

      _ ->
        {:error, "invalid_instant"}
    end
  end

  def instant_epoch(_value), do: {:error, "invalid_instant"}

  # ── bounded execution ───────────────────────────────────────────────────────

  @doc """
  Resolve a query cap. Application configuration may only lower a default,
  never raise it.
  """
  def query_limit(defaults, kind, env_key) do
    default = Map.fetch!(defaults, kind)
    configured = Application.get_env(:mcp, env_key, %{})

    value =
      cond do
        is_map(configured) ->
          Map.get(configured, kind) || Map.get(configured, Atom.to_string(kind))

        is_list(configured) ->
          Keyword.get(configured, kind)

        true ->
          nil
      end

    if is_integer(value) and value > 0 and value <= default, do: value, else: default
  end

  def within_limit(rows, limit, kind) do
    if length(rows) <= limit do
      :ok
    else
      {:error,
       "result_too_large: #{kind} (max #{limit}); narrow the date range or add exact source filters"}
    end
  end

  @doc """
  Run a read inside one SQLite snapshot.

  A deferred transaction establishes the snapshot on its first SELECT. A
  caller-owned transaction is reused so a read never introduces a nested
  boundary or escapes the caller's existing snapshot.
  """
  def in_read_snapshot(fun) do
    if Repo.in_transaction?() do
      fun.()
    else
      case Repo.transaction(fun, mode: :deferred) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def query_maps(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end
end
