defmodule Mcp.Health.ToolParams do
  @moduledoc false

  @profiles %{
    activity_events: [
      date_fields: [:from, :to],
      date_defaults: :today,
      range: {:from, :to},
      limit_max: 1000
    ],
    biometric_daily: [
      date_fields: [:from, :to],
      date_defaults: :today,
      range: {:from, :to},
      limit_max: 1000
    ],
    body_composition: [date_fields: [:from, :to], range: {:from, :to}, limit_max: 1000],
    vital_measurements: [date_fields: [:from, :to], range: {:from, :to}, limit_max: 1000],
    blood_panels: [timestamp_fields: [:from, :to], range: {:from, :to}, limit_max: 500],
    blood_markers: [timestamp_fields: [:from, :to], range: {:from, :to}, limit_max: 1000],
    daily_summary: [date_fields: [:date]],
    weight_series: [date_fields: [:from, :to], range: {:from, :to}, limit_max: 366],
    symptoms: [date_fields: [:from, :to], range: {:from, :to}, limit_max: 500],
    symptom_summary: [date_fields: [:date]],
    medications: [limit_max: 1000],
    supplements: [limit_max: 1000]
  }

  @type profile ::
          :activity_events
          | :biometric_daily
          | :body_composition
          | :vital_measurements
          | :blood_panels
          | :blood_markers
          | :daily_summary
          | :weight_series
          | :symptoms
          | :symptom_summary
          | :medications
          | :supplements

  @spec validate(profile(), map()) :: {:ok, map()} | {:error, String.t()}
  def validate(profile, params) when is_map(params) do
    opts = Map.fetch!(@profiles, profile)
    params = apply_date_defaults(params, opts)

    with {:ok, params, parsed_dates} <-
           validate_fields(params, Keyword.get(opts, :date_fields, []), :date),
         {:ok, params, parsed_timestamps} <-
           validate_fields(params, Keyword.get(opts, :timestamp_fields, []), :timestamp),
         :ok <- validate_range(parsed_dates, parsed_timestamps, Keyword.get(opts, :range)),
         :ok <- validate_limit(params, Keyword.get(opts, :limit_max)) do
      {:ok, params}
    end
  end

  defp apply_date_defaults(params, opts) do
    case Keyword.get(opts, :date_defaults) do
      :today ->
        today = Mcp.Health.today_local()

        opts
        |> Keyword.fetch!(:date_fields)
        |> Enum.reduce(params, fn field, params ->
          if Map.get(params, field) in [nil], do: Map.put(params, field, today), else: params
        end)

      nil ->
        params
    end
  end

  defp validate_fields(params, fields, kind) do
    Enum.reduce_while(fields, {:ok, params, %{}}, fn field, {:ok, params, parsed} ->
      case Map.get(params, field) do
        nil ->
          {:cont, {:ok, params, parsed}}

        value ->
          case parse_field(kind, field, value) do
            {:ok, normalized, comparable} ->
              {:cont,
               {:ok, Map.put(params, field, normalized), Map.put(parsed, field, comparable)}}

            {:error, message} ->
              {:halt, {:error, message}}
          end
      end
    end)
  end

  defp parse_field(:date, field, value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, Date.to_iso8601(date), {:date, date}}
      _ -> invalid_date(field)
    end
  end

  defp parse_field(:date, field, _value), do: invalid_date(field)

  defp parse_field(:timestamp, field, value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} ->
        datetime = date_bound(date, field)
        {:ok, DateTime.to_iso8601(datetime), {:datetime, datetime}}

      _ ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _offset} ->
            datetime = DateTime.shift_zone!(datetime, "Etc/UTC")
            {:ok, DateTime.to_iso8601(datetime), {:datetime, datetime}}

          _ ->
            invalid_timestamp(field)
        end
    end
  end

  defp parse_field(:timestamp, field, _value), do: invalid_timestamp(field)

  defp date_bound(date, :to) do
    date
    |> Date.add(1)
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    |> DateTime.add(-1, :microsecond)
  end

  defp date_bound(date, _field), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  defp validate_range(_dates, _timestamps, nil), do: :ok

  defp validate_range(dates, timestamps, {from_field, to_field}) do
    parsed = Map.merge(dates, timestamps)

    case {Map.get(parsed, from_field), Map.get(parsed, to_field)} do
      {nil, _} -> :ok
      {_, nil} -> :ok
      {from, to} -> compare_range(from, to)
    end
  end

  defp compare_range({:date, from}, {:date, to}) do
    if Date.compare(from, to) in [:lt, :eq], do: :ok, else: {:error, "from must be <= to"}
  end

  defp compare_range({:datetime, from}, {:datetime, to}) do
    if DateTime.compare(from, to) in [:lt, :eq], do: :ok, else: {:error, "from must be <= to"}
  end

  defp validate_limit(_params, nil), do: :ok

  defp validate_limit(params, max) when is_integer(max) and max > 0 do
    case Map.fetch(params, :limit) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, limit} when is_integer(limit) and limit >= 1 and limit <= max -> :ok
      {:ok, _limit} -> {:error, "limit must be an integer between 1 and #{max}"}
    end
  end

  defp invalid_date(field),
    do: {:error, "#{field} must be a valid YYYY-MM-DD date"}

  defp invalid_timestamp(field),
    do: {:error, "#{field} must be a valid YYYY-MM-DD date or ISO 8601 timestamp with an offset"}
end
