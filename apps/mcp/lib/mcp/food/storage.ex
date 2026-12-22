defmodule Mcp.Food.Storage do
  @moduledoc """
  S3-compatible object storage for the food-photo archiver. Reuses the earlier
  TypeScript server's bucket + credentials (the `S3_*` env) and the `images/<rel_path>` key
  scheme, so archived photos stay continuous across the migration. Gated: every
  call is a no-op path unless the S3 env is configured (`configured?/0`), exactly
  like the legacy archiver — ships dormant until the owner sets the env.
  """

  @doc "True iff a bucket + credentials are configured (else the archiver self-disables)."
  def configured? do
    present(bucket()) and present(Application.get_env(:ex_aws, :access_key_id)) and
      present(Application.get_env(:ex_aws, :secret_access_key))
  end

  def bucket, do: Application.get_env(:mcp, :s3_bucket)

  @doc "The archive key for a stored image's rel_path (continuous with the legacy scheme)."
  def key_for(rel_path), do: "images/" <> rel_path

  @doc "PUT bytes to the bucket. `:ok | {:error, message}`."
  def put_object(key, body, content_type) do
    case ExAws.S3.put_object(bucket(), key, body, content_type: content_type)
         |> ExAws.request() do
      {:ok, %{status_code: s}} when s in 200..299 -> :ok
      {:ok, %{status_code: s}} -> {:error, "S3 PUT -> HTTP #{s}"}
      {:error, e} -> {:error, "S3 PUT failed: #{inspect(e)}"}
    end
  end

  @doc "HEAD an object: `{:ok, content_length} | {:error, message}` (for archive verification)."
  def head_object(key) do
    case ExAws.S3.head_object(bucket(), key) |> ExAws.request() do
      {:ok, %{status_code: 200, headers: headers}} -> {:ok, content_length(headers)}
      {:ok, %{status_code: s}} -> {:error, "S3 HEAD -> HTTP #{s}"}
      {:error, e} -> {:error, "S3 HEAD failed: #{inspect(e)}"}
    end
  end

  @doc "Bounded GET for an archived food image. Returns raw bytes; never a public URL."
  def get_object(key, max_bytes, opts \\ [])

  def get_object(key, max_bytes, opts)
      when is_binary(key) and is_integer(max_bytes) and max_bytes > 0 and is_list(opts) do
    cond do
      not safe_image_key?(key) ->
        {:error, :invalid_locator}

      not configured?() ->
        {:error, :unavailable}

      true ->
        # Range is inclusive. Asking for one byte beyond the limit lets us
        # distinguish an exact-size object from a truncated oversized one while
        # the Finch client also enforces the bound when an S3-compatible server
        # ignores Range. Inspector callers supply a short, non-retrying timeout.
        timeout = timeout(opts)

        ExAws.S3.get_object(bucket(), key, range: "bytes=0-#{max_bytes}")
        |> request(
          http_opts: [
            max_response_bytes: max_bytes,
            private_response_ref: make_ref(),
            pool_timeout: timeout,
            receive_timeout: timeout,
            request_timeout: timeout
          ],
          debug_requests: false,
          retries: [max_attempts: 1, base_backoff_in_ms: 10, max_backoff_in_ms: 10]
        )
        |> normalize_get_response(max_bytes)
    end
  end

  def get_object(_key, _max_bytes, _opts), do: {:error, :invalid_locator}

  defp normalize_get_response({:ok, %{body_too_large: true}}, _max_bytes),
    do: {:error, :too_large}

  defp normalize_get_response(
         {:ok, %{status_code: 200, headers: headers, body: body}},
         max_bytes
       )
       when is_binary(body) do
    with :ok <- validate_content_length(headers, body),
         true <- byte_size(body) <= max_bytes do
      {:ok, body}
    else
      false -> {:error, :too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_get_response(
         {:ok, %{status_code: 206, headers: headers, body: body}},
         max_bytes
       )
       when is_binary(body) do
    with :ok <- validate_content_length(headers, body),
         {:ok, total} <- validate_content_range(headers, body),
         true <- byte_size(body) <= max_bytes,
         true <- total <= max_bytes do
      {:ok, body}
    else
      false -> {:error, :too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_get_response({:error, reason}, _max_bytes) do
    if missing_error?(reason), do: {:error, :missing}, else: {:error, :unavailable}
  end

  defp normalize_get_response(_response, _max_bytes), do: {:error, :unavailable}

  defp validate_content_length(headers, body) do
    case header(headers, "content-length") do
      nil ->
        :ok

      value ->
        case Integer.parse(value) do
          {length, ""} when length >= 0 and length == byte_size(body) -> :ok
          _ -> {:error, :unavailable}
        end
    end
  end

  defp validate_content_range(headers, body) do
    case header(headers, "content-range") do
      nil ->
        {:error, :unavailable}

      value ->
        case Regex.run(~r/\Abytes 0-(\d+)\/(\d+)\z/, value, capture: :all_but_first) do
          [last, total] ->
            with {last, ""} <- Integer.parse(last),
                 {total, ""} <- Integer.parse(total),
                 true <- total > 0 and last + 1 == byte_size(body) and last < total do
              {:ok, total}
            else
              _ -> {:error, :unavailable}
            end

          _ ->
            {:error, :unavailable}
        end
    end
  end

  defp missing_error?({:http_error, 404, _}), do: true
  defp missing_error?({:http_error, 404, _, _}), do: true
  defp missing_error?({:error, reason}), do: missing_error?(reason)
  defp missing_error?(_), do: false

  defp header(headers, wanted) when is_list(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(to_string(name)) == wanted, do: to_string(value)
    end)
  end

  defp header(_, _), do: nil

  defp timeout(opts) do
    case Keyword.get(opts, :timeout, 30_000) do
      timeout when is_integer(timeout) -> timeout |> max(250) |> min(30_000)
      _ -> 30_000
    end
  end

  defp request(operation, overrides) do
    requester = Application.get_env(:mcp, :food_s3_requester, ExAws)
    response_ref = get_in(overrides, [:http_opts, :private_response_ref])

    try do
      result = requester.request(operation, overrides)

      case Mcp.Food.S3PrivateHTTP.take_response_body(response_ref) do
        body when is_binary(body) -> restore_response_body(result, body)
        nil -> result
      end
    after
      Mcp.Food.S3PrivateHTTP.take_response_body(response_ref)
    end
  end

  defp restore_response_body({:ok, response}, body) when is_map(response),
    do: {:ok, Map.put(response, :body, body)}

  defp restore_response_body(result, _body), do: result

  defp content_length(headers) do
    headers
    |> Enum.find_value(fn {k, v} ->
      if String.downcase(to_string(k)) == "content-length", do: v
    end)
    |> case do
      nil ->
        nil

      v ->
        case Integer.parse(to_string(v)),
          do: (
            {n, _} -> n
            :error -> nil
          )
    end
  end

  defp present(v), do: is_binary(v) and v != ""

  defp safe_image_key?("images/" <> rel) do
    rel != "" and Path.type(rel) == :relative and ".." not in Path.split(rel)
  end

  defp safe_image_key?(_), do: false
end
