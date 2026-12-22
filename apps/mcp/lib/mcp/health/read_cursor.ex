defmodule Mcp.Health.ReadCursor do
  @moduledoc """
  Opaque, fail-closed keyset cursors for bounded Health reads.

  A cursor carries the traversal position, the read watermark that freezes the
  candidate set for the whole traversal, and a fingerprint of every filter that
  changes the result set. Decoding rejects anything that does not match the
  current request, so a cursor can never be replayed against different filters
  or a different tool.

  The cursor is opaque by convention, not by authentication: it encodes only
  values the caller already supplied or already received.
  """

  alias Mcp.Health.CanonicalHash

  @version 1
  @max_bytes 2_048

  @doc """
  Stable fingerprint over the filters that define the result set.

  `limit` is deliberately never part of the fingerprint: changing page size
  mid-traversal is safe under keyset pagination.
  """
  def fingerprint(tool, filters) when is_binary(tool) and is_map(filters) do
    CanonicalHash.sha256(%{
      "tool" => tool,
      "version" => @version,
      "filters" => normalize(filters)
    })
  end

  @doc "Encode the next-page cursor. Returns nil when there is no next page."
  def encode(_tool, _fingerprint, _watermark, nil), do: nil

  def encode(tool, fingerprint, watermark, keyset)
      when is_binary(tool) and is_binary(fingerprint) and is_list(keyset) and
             (is_integer(watermark) or is_nil(watermark)) do
    %{"v" => @version, "t" => tool, "fp" => fingerprint, "wm" => watermark, "k" => keyset}
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Decode a caller-supplied cursor.

  Returns `{:ok, nil}` for an absent cursor, `{:ok, %{watermark: ..., keyset: [...]}}`
  for a valid one, and `{:error, "invalid_cursor"}` for everything else. There is
  no partial acceptance: a cursor either matches this exact request or it fails.
  """
  def decode(cursor, tool, fingerprint, keyset_spec)

  def decode(nil, _tool, _fingerprint, _keyset_spec), do: {:ok, nil}
  def decode("", _tool, _fingerprint, _keyset_spec), do: {:ok, nil}

  def decode(cursor, tool, fingerprint, keyset_spec) when is_binary(cursor) do
    spec = List.wrap(keyset_spec)

    with true <- byte_size(cursor) <= @max_bytes,
         {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         {:ok, decoded} <- Jason.decode(raw),
         %{"v" => @version, "t" => ^tool, "fp" => ^fingerprint, "wm" => watermark, "k" => keyset} <-
           decoded,
         true <- is_nil(watermark) or (is_integer(watermark) and watermark >= 0),
         true <- is_list(keyset) and length(keyset) == length(spec),
         true <-
           keyset |> Enum.zip(spec) |> Enum.all?(fn {value, kind} -> valid?(value, kind) end) do
      {:ok, %{watermark: watermark, keyset: keyset}}
    else
      _ -> {:error, "invalid_cursor"}
    end
  end

  def decode(_cursor, _tool, _fingerprint, _keyset_spec), do: {:error, "invalid_cursor"}

  # A cursor is unsigned by design, so a caller can edit its keyset and keep the
  # fingerprint valid. Each position therefore declares the type it is used at,
  # and anything else fails closed here rather than reaching arithmetic or a
  # query and raising outside the tool's error envelope.
  defp valid?(value, :string), do: is_binary(value) and byte_size(value) <= 256
  defp valid?(value, :instant), do: is_nil(value) or is_number(value)
  defp valid?(value, :offset), do: is_integer(value) and value >= 0

  defp normalize(filters) do
    filters
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
  end
end
