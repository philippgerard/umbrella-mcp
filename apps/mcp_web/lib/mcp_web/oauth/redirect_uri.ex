defmodule McpWeb.OAuth.RedirectUri do
  @moduledoc false

  def success(redirect_uri, code, state) do
    append_query(redirect_uri, %{"code" => code, "state" => state})
  end

  def error(redirect_uri, error, state) do
    append_query(redirect_uri, %{"error" => error, "state" => state})
  end

  defp append_query(uri, values) do
    parsed = URI.parse(uri)

    appended =
      values
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> URI.encode_query()

    query =
      [parsed.query, appended]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("&")

    parsed
    |> Map.put(:query, query)
    |> URI.to_string()
  end
end
