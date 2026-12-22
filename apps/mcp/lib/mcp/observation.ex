defmodule Mcp.Observation do
  @moduledoc false

  alias Anubis.Server.Frame

  def caller(frame) do
    auth = Frame.authorization(frame) || %{}
    client_id = value(auth, :client_id)
    subject = value(auth, :sub)
    principal = client_id || subject || "unknown"

    %{
      "source" => "mcp:#{principal}",
      "recorded_by" => subject || "unknown",
      "connection_id" => client_id
    }
  end

  def timestamp(nil), do: {:ok, now_iso()}

  def timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, datetime |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()}

      _ ->
        {:error, "observed_at must be an ISO 8601 timestamp with an offset"}
    end
  end

  def timestamp(_), do: {:error, "observed_at must be an ISO 8601 timestamp with an offset"}

  def request_id(nil), do: {:ok, Ecto.UUID.generate()}

  def request_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, "client_request_id must not be blank"}
      id when byte_size(id) <= 200 -> {:ok, id}
      _ -> {:error, "client_request_id must be at most 200 bytes"}
    end
  end

  def request_id(_), do: {:error, "client_request_id must be a string"}

  def required_text(value, field) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, "#{field} must not be blank"}
      text -> {:ok, text}
    end
  end

  def required_text(_value, field), do: {:error, "#{field} is required"}

  def optional_text(nil), do: nil

  def optional_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  def optional_text(value), do: to_string(value)

  def enum(value, allowed, default, field) do
    value = value || default

    if value in allowed,
      do: {:ok, value},
      else: {:error, "#{field} must be one of: #{Enum.join(allowed, ", ")}"}
  end

  def number(value, min, max, field, opts \\ [])

  def number(nil, _min, _max, field, opts) do
    if opts[:required], do: {:error, "#{field} is required"}, else: {:ok, nil}
  end

  def number(value, min, max, field, _opts) when is_number(value) do
    value = value * 1.0

    if value >= min and value <= max,
      do: {:ok, value},
      else: {:error, "#{field} must be between #{min} and #{max}"}
  end

  def number(_value, _min, _max, field, _opts), do: {:error, "#{field} must be a number"}

  def normalize_key(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.trim()
    |> String.replace(~r/\s+/u, " ")
  end

  def now_iso do
    DateTime.utc_now()
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  def query_maps(repo, sql, params) do
    %{columns: columns, rows: rows} = repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end

  def limit(value, default \\ 100, max \\ 500)
  def limit(value, _default, max) when is_integer(value) and value > 0, do: min(value, max)
  def limit(_value, default, _max), do: default

  defp value(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
