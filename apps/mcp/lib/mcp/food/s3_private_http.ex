defmodule Mcp.Food.S3PrivateHTTP do
  @moduledoc """
  Telemetry-private, byte-bounded S3 GET transport.

  Finch intentionally includes the complete request and streaming accumulator in
  its telemetry metadata. That is useful for ordinary API calls but unacceptable
  for Inspector photo reads: the request contains the object locator and signed
  headers, while the accumulator contains the photo bytes. This narrow Mint path
  emits no transport telemetry and returns at most `max_response_bytes + 1` bytes.

  When `:private_response_ref` is supplied, the body is handed back to the caller
  through the current process dictionary and the HTTP response body is replaced
  with an empty binary before ExAws can emit its own telemetry event.
  """

  @type response :: %{
          status_code: non_neg_integer(),
          headers: [{binary(), binary()}],
          body: binary(),
          body_too_large: boolean()
        }

  @doc false
  @spec request(atom(), binary(), iodata(), [{binary(), binary()}], keyword()) ::
          {:ok, response()} | {:error, %{reason: term()}}
  def request(:get, url, body, headers, opts) when body in [nil, ""] and is_list(opts) do
    with {:ok, uri} <- parse_url(url),
         {:ok, max_bytes} <- positive_option(opts, :max_response_bytes) do
      timeout = timeout(opts)
      deadline = monotonic_ms() + timeout

      case connect(uri, timeout) do
        {:ok, conn} -> request_connected(conn, uri, headers, max_bytes, deadline, opts)
        {:error, reason} -> {:error, %{reason: reason}}
      end
    else
      {:error, reason} -> {:error, %{reason: reason}}
    end
  rescue
    error -> {:error, %{reason: error}}
  catch
    kind, reason -> {:error, %{reason: {kind, reason}}}
  end

  def request(_method, _url, _body, _headers, _opts),
    do: {:error, %{reason: :unsupported_private_request}}

  @doc false
  def take_response_body(ref) when is_reference(ref),
    do: Process.delete({__MODULE__, :response_body, ref})

  def take_response_body(_ref), do: nil

  defp parse_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, uri}

      _ ->
        {:error, :invalid_url}
    end
  end

  defp parse_url(_url), do: {:error, :invalid_url}

  defp connect(%URI{scheme: scheme, host: host, port: configured_port}, timeout) do
    transport = if scheme == "https", do: :https, else: :http
    port = configured_port || if(transport == :https, do: 443, else: 80)
    base = [mode: :passive, timeout: timeout]

    options =
      if transport == :https do
        base ++ [transport_opts: [cacerts: :public_key.cacerts_get()]]
      else
        base
      end

    Mint.HTTP.connect(transport, host, port, options)
  end

  defp request_path(%URI{path: path, query: query}) do
    path = if is_binary(path) and path != "", do: path, else: "/"
    if is_binary(query) and query != "", do: path <> "?" <> query, else: path
  end

  defp request_connected(conn, uri, headers, max_bytes, deadline, opts) do
    if remaining_ms(deadline) > 0 do
      case Mint.HTTP.request(conn, "GET", request_path(uri), headers, nil) do
        {:ok, conn, request_ref} ->
          receive_response(conn, request_ref, max_bytes, deadline, opts)

        {:error, conn, reason} ->
          fail(conn, reason)
      end
    else
      fail(conn, :timeout)
    end
  end

  defp receive_response(conn, request_ref, max_bytes, deadline, opts) do
    acc = %{status: nil, headers: [], chunks: [], size: 0, too_large?: false}
    receive_loop(conn, request_ref, max_bytes, deadline, opts, acc)
  end

  defp receive_loop(conn, request_ref, max_bytes, deadline, opts, acc) do
    case remaining_ms(deadline) do
      remaining when remaining > 0 ->
        case Mint.HTTP.recv(conn, 0, remaining) do
          {:ok, conn, responses} ->
            case apply_responses(responses, request_ref, max_bytes, acc) do
              {:cont, acc} -> receive_loop(conn, request_ref, max_bytes, deadline, opts, acc)
              {:done, acc} -> finish(conn, acc, opts)
              {:halt, acc} -> finish(conn, acc, opts)
              {:error, reason} -> fail(conn, reason)
            end

          {:error, conn, reason, _responses} ->
            fail(conn, reason)
        end

      _ ->
        fail(conn, :timeout)
    end
  end

  defp apply_responses([], _request_ref, _max_bytes, acc), do: {:cont, acc}

  defp apply_responses([response | rest], request_ref, max_bytes, acc) do
    case response do
      {:status, ^request_ref, status} ->
        apply_responses(rest, request_ref, max_bytes, %{acc | status: status})

      {:headers, ^request_ref, headers} ->
        acc = %{acc | headers: acc.headers ++ headers}

        if declared_too_large?(headers, max_bytes) do
          {:halt, %{acc | too_large?: true}}
        else
          apply_responses(rest, request_ref, max_bytes, acc)
        end

      {:data, ^request_ref, data} ->
        case retain_data(acc, data, max_bytes) do
          {:cont, acc} -> apply_responses(rest, request_ref, max_bytes, acc)
          {:halt, acc} -> {:halt, acc}
        end

      {:done, ^request_ref} ->
        {:done, acc}

      {:error, ^request_ref, reason} ->
        {:error, reason}

      _other ->
        apply_responses(rest, request_ref, max_bytes, acc)
    end
  end

  defp retain_data(acc, data, max_bytes) do
    ceiling = max_bytes + 1
    remaining = max(ceiling - acc.size, 0)
    retained = if byte_size(data) > remaining, do: binary_part(data, 0, remaining), else: data
    size = acc.size + byte_size(retained)
    acc = %{acc | chunks: [retained | acc.chunks], size: size}

    if size >= ceiling or byte_size(data) > remaining do
      {:halt, %{acc | too_large?: true}}
    else
      {:cont, acc}
    end
  end

  defp finish(conn, %{status: status} = acc, opts) when is_integer(status) do
    close(conn)
    body = acc.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    response_body =
      case Keyword.get(opts, :private_response_ref) do
        ref when is_reference(ref) ->
          Process.put({__MODULE__, :response_body, ref}, body)
          ""

        _ ->
          body
      end

    {:ok,
     %{
       status_code: status,
       headers: acc.headers,
       body: response_body,
       body_too_large: acc.too_large?
     }}
  end

  defp finish(conn, _acc, _opts), do: fail(conn, :missing_status)

  defp fail(conn, reason) do
    close(conn)
    {:error, %{reason: reason}}
  end

  defp close(conn) do
    Mint.HTTP.close(conn)
    :ok
  rescue
    _ -> :ok
  end

  defp positive_option(opts, key) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _ -> {:error, {:invalid_option, key}}
    end
  end

  defp timeout(opts) do
    opts
    |> Keyword.take([:request_timeout, :receive_timeout, :pool_timeout])
    |> Keyword.values()
    |> Enum.filter(&(is_integer(&1) and &1 > 0))
    |> case do
      [] -> 30_000
      values -> Enum.min(values)
    end
  end

  defp remaining_ms(deadline), do: deadline - monotonic_ms()
  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp declared_too_large?(headers, max_bytes) do
    case header_integer(headers, "content-length") do
      length when is_integer(length) -> length > max_bytes
      _ -> false
    end
  end

  defp header_integer(headers, wanted) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(to_string(name)) == wanted do
        case Integer.parse(to_string(value)) do
          {integer, ""} when integer >= 0 -> integer
          _ -> nil
        end
      end
    end)
  end
end
