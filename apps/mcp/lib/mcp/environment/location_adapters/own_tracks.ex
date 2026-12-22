defmodule Mcp.Environment.LocationAdapters.OwnTracks do
  @moduledoc """
  Normalizes OwnTracks-compatible JSON into provider-neutral location
  observation attributes.

  This module owns the provider-specific field grammar, provenance value, and
  replay identity. Persistence and timeline precedence remain in the
  provider-neutral `Mcp.Environment` context.
  """

  @behaviour Mcp.Environment.LocationAdapters.Adapter

  @source "owntracks"

  @doc false
  def format, do: :owntracks

  @doc false
  def matches?(payload) when is_map(payload),
    do: value(payload, "_type") in ["location", "transition"]

  def matches?(_payload), do: false

  @doc false
  def normalize(payload, opts) when is_map(payload) and is_list(opts) do
    fallback_topic = Keyword.get(opts, :source_topic)
    source_identity = Keyword.get(opts, :source_identity, [])
    received_at = Keyword.get(opts, :received_at)
    type = payload |> value("_type") |> normalize_type()
    waypoint_value = value(payload, "desc") || value(payload, "inregions")

    with {:ok, raw_payload} <- encode_payload(payload),
         {:ok, payload_topic} <- text(value(payload, "topic"), 255),
         {:ok, fallback_topic} <- text(fallback_topic, 255),
         {:ok, tracker_id} <- text(value(payload, "tid"), 32),
         {:ok, connection} <- text(value(payload, "conn"), 32),
         {:ok, trigger} <- text(value(payload, "t"), 32),
         {:ok, waypoint} <- text(waypoint_value, 255),
         {:ok, event_type} <- type,
         {:ok, observed_at} <- timestamp(value(payload, "tst")),
         {:ok, received_at} <- timestamp(received_at),
         {:ok, latitude} <- coordinate(value(payload, "lat"), -90, 90),
         {:ok, longitude} <- coordinate(value(payload, "lon"), -180, 180),
         {:ok, accuracy} <- accuracy(value(payload, "acc")),
         {:ok, transition_event} <- transition(event_type, value(payload, "event")) do
      topic = payload_topic || fallback_topic

      # The payload topic is the publisher's stable identity. Proxy-provided
      # identity headers are only a fallback; including both would turn a
      # harmless proxy-header change into a second durable observation.
      event_source_identity = if topic, do: [], else: source_identity

      {:ok,
       %{
         event_uid:
           event_uid(
             topic,
             tracker_id,
             event_source_identity,
             event_type,
             observed_at,
             latitude,
             longitude,
             accuracy,
             transition_event,
             waypoint
           ),
         source: @source,
         source_topic: topic,
         tracker_id: tracker_id,
         event_type: event_type,
         observed_at: observed_at,
         received_at: received_at,
         latitude: latitude,
         longitude: longitude,
         accuracy_m: accuracy,
         altitude_m: optional_float(value(payload, "alt"), -10_000, 100_000),
         velocity_kmh: optional_float(value(payload, "vel"), 0, 10_000),
         vertical_accuracy_m: optional_float(value(payload, "vac"), 0, 100_000),
         battery_percent: optional_float(value(payload, "batt"), 0, 100),
         course_deg: optional_float(value(payload, "cog"), 0, 360),
         connection: connection,
         trigger: trigger,
         transition_event: transition_event,
         waypoint: waypoint,
         raw_payload: raw_payload
       }}
    end
  end

  def normalize(_payload, _opts), do: {:error, :invalid_payload}

  defp normalize_type("location"), do: {:ok, "location"}
  defp normalize_type("transition"), do: {:ok, "transition"}
  defp normalize_type(_), do: {:error, :unsupported_owntracks_type}

  defp timestamp(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp timestamp(value) when is_float(value) and value >= 0, do: {:ok, trunc(value)}

  defp timestamp(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _ -> {:error, :invalid_timestamp}
    end
  end

  defp timestamp(_value), do: {:error, :invalid_timestamp}

  defp float(value) when is_integer(value), do: {:ok, value / 1}
  defp float(value) when is_float(value), do: {:ok, value}

  defp float(value) when is_binary(value) do
    case Float.parse(value) do
      {parsed, ""} -> {:ok, parsed}
      _ -> {:error, :invalid_coordinate}
    end
  end

  defp float(_value), do: {:error, :invalid_coordinate}

  defp coordinate(value, min, max) do
    case float(value) do
      {:ok, parsed} when parsed >= min and parsed <= max -> {:ok, parsed}
      {:ok, _parsed} -> {:error, :coordinate_out_of_bounds}
      error -> error
    end
  end

  defp accuracy(nil), do: {:ok, nil}

  defp accuracy(value) do
    case float(value) do
      {:ok, parsed} when parsed >= 0 and parsed <= 100_000 -> {:ok, parsed}
      {:ok, _parsed} -> {:error, :invalid_accuracy}
      error -> error
    end
  end

  defp transition("location", _value), do: {:ok, nil}
  defp transition("transition", value) when value in ["enter", "leave"], do: {:ok, value}
  defp transition("transition", _value), do: {:error, :invalid_transition_event}

  defp encode_payload(payload) do
    case Jason.encode(payload) do
      {:ok, json} when byte_size(json) <= 65_536 -> {:ok, json}
      {:ok, _json} -> {:error, :payload_too_large}
      {:error, _reason} -> {:error, :invalid_payload}
    end
  end

  defp optional_float(nil, _min, _max), do: nil

  defp optional_float(value, min, max) do
    case float(value) do
      {:ok, parsed} when parsed >= min and parsed <= max -> parsed
      _ -> nil
    end
  end

  defp event_uid(
         topic,
         tracker_id,
         source_identity,
         event_type,
         observed_at,
         latitude,
         longitude,
         accuracy,
         transition_event,
         waypoint
       ) do
    identity = [
      @source,
      topic || "",
      tracker_id || "",
      normalize_source_identity(source_identity),
      event_type,
      Integer.to_string(observed_at),
      float_identity(latitude),
      float_identity(longitude),
      if(is_number(accuracy), do: float_identity(accuracy), else: ""),
      transition_event || "",
      waypoint || ""
    ]

    :crypto.hash(:sha256, Enum.join(identity, "\0")) |> Base.encode16(case: :lower)
  end

  defp normalize_source_identity(values) when is_list(values) do
    values
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&String.trim/1)
    |> Enum.join("\0")
  end

  defp normalize_source_identity(_values), do: ""

  defp float_identity(value) when is_float(value),
    do: :erlang.float_to_binary(value, [:short])

  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> atom_key_value(map, key)
    end
  end

  defp atom_key_value(map, "_type"), do: Map.get(map, :_type)
  defp atom_key_value(map, "acc"), do: Map.get(map, :acc)
  defp atom_key_value(map, "alt"), do: Map.get(map, :alt)
  defp atom_key_value(map, "batt"), do: Map.get(map, :batt)
  defp atom_key_value(map, "cog"), do: Map.get(map, :cog)
  defp atom_key_value(map, "conn"), do: Map.get(map, :conn)
  defp atom_key_value(map, "desc"), do: Map.get(map, :desc)
  defp atom_key_value(map, "event"), do: Map.get(map, :event)
  defp atom_key_value(map, "inregions"), do: Map.get(map, :inregions)
  defp atom_key_value(map, "lat"), do: Map.get(map, :lat)
  defp atom_key_value(map, "lon"), do: Map.get(map, :lon)
  defp atom_key_value(map, "tid"), do: Map.get(map, :tid)
  defp atom_key_value(map, "topic"), do: Map.get(map, :topic)
  defp atom_key_value(map, "t"), do: Map.get(map, :t)
  defp atom_key_value(map, "tst"), do: Map.get(map, :tst)
  defp atom_key_value(map, "vac"), do: Map.get(map, :vac)
  defp atom_key_value(map, "vel"), do: Map.get(map, :vel)
  defp atom_key_value(_map, _key), do: nil

  defp string(value, max) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, max)
    end
  end

  defp string(value, max) when is_number(value) or is_boolean(value),
    do: value |> to_string() |> string(max)

  defp text(nil, _max), do: {:ok, nil}

  defp text(values, max) when is_list(values) do
    case Enum.find(values, &is_binary/1) do
      nil when values == [] -> {:ok, nil}
      nil -> {:error, :invalid_string_field}
      value -> {:ok, string(value, max)}
    end
  end

  defp text(value, max) when is_binary(value) or is_number(value) or is_boolean(value),
    do: {:ok, string(value, max)}

  defp text(_value, _max), do: {:error, :invalid_string_field}
end
