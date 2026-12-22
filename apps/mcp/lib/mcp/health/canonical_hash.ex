defmodule Mcp.Health.CanonicalHash do
  @moduledoc false

  def sha256(term) do
    term
    |> canonical_json()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def canonical_json(value) when is_map(value) do
    body =
      value
      |> Enum.map(fn {key, item} -> {to_string(key), item} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, item} ->
        Jason.encode!(key) <> ":" <> canonical_json(item)
      end)

    "{" <> body <> "}"
  end

  def canonical_json(value) when is_list(value) do
    "[" <> Enum.map_join(value, ",", &canonical_json/1) <> "]"
  end

  def canonical_json(value)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
      do: Jason.encode!(value)
end
