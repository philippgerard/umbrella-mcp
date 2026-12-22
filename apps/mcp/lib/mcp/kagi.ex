defmodule Mcp.Kagi do
  @moduledoc """
  Kagi context (ported from the earlier TypeScript server): a thin client over the official Kagi API
  v1 — POST /search and POST /extract, `Authorization: Bearer KAGI_API_KEY`.
  Stateless (no repo). Requests go out via `Mcp.Finch`. The API key comes from
  `:mcp, :kagi_api_key` (KAGI_API_KEY env); when unset, tools return a clear
  "not set" error rather than calling out.
  """
  @base "https://kagi.com/api/v1"
  @timeout 30_000

  defp api_key, do: Application.get_env(:mcp, :kagi_api_key)

  # ── public entry points ───────────────────────────────────────────────────────

  @doc "Run a Kagi search. `args` is a string-keyed map of the curated tool params."
  def search(args), do: post("/search", build_search_body(args))

  @doc "Extract clean markdown for 1-10 HTTPS URLs. `args` is string-keyed."
  def extract(args) do
    case validate_extract_urls(args["urls"]) do
      {:error, msg} ->
        {:error, msg}

      {:ok, urls} ->
        body = %{"pages" => Enum.map(urls, &%{"url" => &1})}
        body = if args["timeout"], do: Map.put(body, "timeout", args["timeout"]), else: body
        post("/extract", body)
    end
  end

  # ── request bodies (pure, testable) ───────────────────────────────────────────

  @doc "Map the curated search params to the Kagi /search request body."
  def build_search_body(args) do
    lens =
      drop_empty(%{
        "sites_included" => args["include_domains"],
        "sites_excluded" => args["exclude_domains"],
        "file_type" => args["file_type"],
        "time_relative" => args["recency"]
      })

    filters =
      drop_empty(%{
        "region" => args["region"],
        "after" => args["published_after"],
        "before" => args["published_before"]
      })

    extract = if args["extract_top_n"], do: %{"count" => args["extract_top_n"]}

    %{"query" => args["query"]}
    |> put_if("workflow", args["workflow"])
    |> put_if("limit", args["limit"])
    |> put_if("page", args["page"])
    |> put_if("lens", if(map_size(lens) > 0, do: lens))
    |> put_if("filters", if(map_size(filters) > 0, do: filters))
    |> put_if("extract", extract)
    |> put_if("lens_id", args["lens_id"])
    |> put_if("safe_search", args["safe_search"])
  end

  @doc "Validate the extract URL list (1-10, all HTTPS). Returns {:ok, urls} | {:error, msg}."
  def validate_extract_urls(urls) when is_list(urls) and urls != [] do
    cond do
      length(urls) > 10 ->
        {:error, "kagi_extract accepts at most 10 URLs per call"}

      bad = Enum.find(urls, &(not https?(&1))) ->
        {:error, "kagi_extract requires HTTPS URLs; got: #{bad}"}

      true ->
        {:ok, urls}
    end
  end

  def validate_extract_urls(_), do: {:error, "kagi_extract requires at least one URL"}

  defp https?(u) when is_binary(u), do: Regex.match?(~r/^https:\/\//i, String.trim(u))
  defp https?(_), do: false

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp drop_empty(map) do
    map
    |> Enum.reject(fn {_k, v} -> v == nil or v == [] or v == "" end)
    |> Map.new()
  end

  # ── HTTP + error shaping ──────────────────────────────────────────────────────

  defp post(path, body) do
    case api_key() do
      key when is_binary(key) and key != "" ->
        headers = [
          {"authorization", "Bearer #{key}"},
          {"accept", "application/json"},
          {"content-type", "application/json"}
        ]

        case request(:post, @base <> path, headers, Jason.encode!(body)) do
          {:ok, %Finch.Response{status: s, body: rb, headers: rh}} ->
            parsed =
              case Jason.decode(rb) do
                {:ok, v} -> v
                _ -> rb
              end

            if s in 200..299 do
              {:ok, parsed}
            else
              trace = header(rh, "x-kagi-trace") || trace_from_body(parsed)
              suffix = if trace, do: " (trace #{trace})", else: ""
              {:error, "Kagi #{path} #{s}#{suffix}: #{format_kagi_error(parsed)}"}
            end

          {:error, e} ->
            {:error, "Kagi #{path} request failed: #{Exception.message(e)}"}
        end

      _ ->
        {:error, "KAGI_API_KEY is not set"}
    end
  end

  # Injectable HTTP — stubbed in tests via :kagi_request; default keeps prod identical.
  defp request(method, url, headers, body) do
    fun = Application.get_env(:mcp, :kagi_request, &__MODULE__.default_request/4)
    fun.(method, url, headers, body)
  end

  @doc false
  def default_request(method, url, headers, body) do
    Finch.request(Finch.build(method, url, headers, body), Mcp.Finch, receive_timeout: @timeout)
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  defp trace_from_body(%{"meta" => %{"trace" => t}}) when t != nil, do: to_string(t)
  defp trace_from_body(_), do: nil

  @doc "Format a Kagi error envelope ({meta, data, error:[{code,message,location}]}) compactly."
  def format_kagi_error(%{"error" => errors}) do
    cond do
      is_list(errors) and errors != [] ->
        errors |> Enum.map(&format_error_detail/1) |> Enum.join("; ")

      is_binary(errors) and errors != "" ->
        errors

      is_map(errors) ->
        format_error_detail(errors)

      true ->
        "error"
    end
  end

  def format_kagi_error(body) when is_binary(body), do: body
  def format_kagi_error(body), do: Jason.encode!(body)

  defp format_error_detail(%{} = e) do
    code = e["code"] |> blank("?")
    msg = e["message"] |> blank("error")
    loc = if e["location"], do: " @ #{e["location"]}", else: ""
    "[#{code}] #{msg}#{loc}"
  end

  defp format_error_detail(e), do: to_string(e)

  defp blank(nil, default), do: default
  defp blank(v, _default), do: to_string(v)
end
