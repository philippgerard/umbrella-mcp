defmodule Mcp.Finch.PrivateHTTP do
  @moduledoc """
  Telemetry-private HTTP transport for secret-bearing provider traffic.

  Finch includes the complete request and streaming accumulator in its telemetry
  metadata. OAuth credentials, bearer headers, tool arguments, and provider
  responses must not enter that channel. This transport therefore checks out an
  HTTP/1 connection from the named `Mcp.Finch` pool, but performs the
  secret-bearing Mint exchange without invoking Finch's request telemetry.
  Finch still emits safe connection lifecycle telemetry and owns pooling,
  connection reuse, and back-pressure. Requests retain one monotonic deadline
  and a strict response-byte ceiling, and redirects are returned to the caller
  rather than followed.

  The checkout state and fresh-connection ownership transfer mirror Finch
  0.25's HTTP/1 pool implementation. Keep the Finch constraint in `mix.exs`
  pinned to that compatibility line and re-audit this seam before upgrading.
  """

  alias Finch.HTTP1.Conn

  @finch Mcp.Finch
  @task_supervisor Mcp.Finch.PrivateHTTP.TaskSupervisor
  @max_concurrency 16

  @type response :: %{
          status: non_neg_integer(),
          headers: [{binary(), binary()}],
          body: binary(),
          body_too_large: boolean()
        }

  @doc false
  @spec request(:post | :delete, binary(), [{binary(), binary()}], iodata() | nil, keyword()) ::
          {:ok, response()} | {:error, term()}
  def request(method, url, headers, body, opts)
      when method in [:post, :delete] and is_binary(url) and is_list(headers) and
             is_list(opts) do
    with {:ok, uri} <- parse_url(url),
         {:ok, timeout} <- positive_option(opts, :timeout),
         {:ok, max_bytes} <- positive_option(opts, :max_response_bytes) do
      deadline = monotonic_ms() + timeout

      run_with_deadline(deadline, fn ->
        safe_request(uri, method, headers, body, max_bytes, deadline)
      end)
    end
  rescue
    _ -> {:error, :request_failed}
  catch
    _, _ -> {:error, :request_failed}
  end

  def request(_method, _url, _headers, _body, _opts), do: {:error, :invalid_request}

  @doc false
  def task_supervisor_options,
    do: [name: @task_supervisor, max_children: @max_concurrency]

  @doc false
  def pool_options,
    do: [size: @max_concurrency, protocols: [:http1], start_pool_metrics?: true]

  defp run_with_deadline(deadline, fun) do
    case remaining_ms(deadline) do
      remaining when remaining > 0 ->
        task = Task.Supervisor.async_nolink(@task_supervisor, fun)
        await_task(task, deadline)

      _ ->
        {:error, :timeout}
    end
  end

  defp await_task(task, deadline) do
    case remaining_ms(deadline) do
      remaining when remaining > 0 ->
        case Task.yield(task, remaining) do
          {:ok, result} -> result
          {:exit, _reason} -> {:error, :request_failed}
          nil -> stop_timed_out_task(task)
        end

      _ ->
        stop_timed_out_task(task)
    end
  end

  defp stop_timed_out_task(task) do
    _ = Task.shutdown(task, :brutal_kill)
    {:error, :timeout}
  end

  defp safe_request(uri, method, headers, body, max_bytes, deadline) do
    pool_id = pool_id(uri)

    with :ok <- Finch.start_pool(@finch, pool_id, pool_options()),
         {:ok, pool} <- Finch.find_pool(@finch, pool_id) do
      checkout_request(pool, method, uri, headers, body, max_bytes, deadline)
    else
      _ -> {:error, :request_failed}
    end
  rescue
    _ -> {:error, :request_failed}
  catch
    _, _ -> {:error, :request_failed}
  end

  defp parse_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, uri}

      _ ->
        {:error, :invalid_url}
    end
  end

  defp pool_id(%URI{scheme: scheme, host: host, port: configured_port}) do
    scheme = if scheme == "https", do: :https, else: :http
    port = configured_port || if(scheme == :https, do: 443, else: 80)
    %Finch.Pool{scheme: scheme, host: host, port: port}
  end

  defp checkout_request(pool, method, uri, headers, body, max_bytes, deadline) do
    case remaining_ms(deadline) do
      remaining when remaining > 0 ->
        # Compatibility seam with Finch.HTTP1.Pool.request/6. The public Finch
        # request path cannot be used here because its telemetry metadata owns
        # the complete request and response accumulator.
        NimblePool.checkout!(
          pool,
          :checkout,
          fn from, {state, conn, _idle_time} ->
            {result, conn} =
              request_checked_out(conn, method, uri, headers, body, max_bytes, deadline)

            {result, transfer_if_open(conn, state, from)}
          end,
          remaining
        )

      _ ->
        {:error, :timeout}
    end
  end

  defp request_checked_out(conn, method, uri, headers, body, max_bytes, deadline) do
    case Conn.connect(conn, @finch) do
      {:ok, conn} ->
        try do
          request_connected(conn, method, uri, headers, body, max_bytes, deadline)
        rescue
          _ -> fail(conn, :request_failed)
        catch
          _, _ -> fail(conn, :request_failed)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  defp request_connected(conn, method, uri, headers, body, max_bytes, deadline) do
    if remaining_ms(deadline) > 0 do
      method = method |> Atom.to_string() |> String.upcase()

      case Mint.HTTP.request(conn.mint, method, request_path(uri), headers, body) do
        {:ok, mint, request_ref} ->
          conn = %{conn | mint: mint}
          receive_response(conn, request_ref, max_bytes, deadline)

        {:error, mint, reason} ->
          fail(%{conn | mint: mint}, reason)
      end
    else
      fail(conn, :timeout)
    end
  end

  defp request_path(%URI{path: path, query: query}) do
    path = if is_binary(path) and path != "", do: path, else: "/"
    if is_binary(query) and query != "", do: path <> "?" <> query, else: path
  end

  defp receive_response(conn, request_ref, max_bytes, deadline) do
    acc = %{status: nil, headers: [], chunks: [], size: 0, body_too_large: false}
    receive_loop(conn, request_ref, max_bytes, deadline, acc)
  end

  defp receive_loop(conn, request_ref, max_bytes, deadline, acc) do
    case remaining_ms(deadline) do
      remaining when remaining > 0 ->
        case Mint.HTTP.recv(conn.mint, 0, remaining) do
          {:ok, mint, responses} ->
            conn = %{conn | mint: mint}

            case apply_responses(responses, request_ref, max_bytes, acc) do
              {:cont, acc} -> receive_loop(conn, request_ref, max_bytes, deadline, acc)
              {:done, acc} -> finish(conn, acc)
              {:halt, acc} -> finish(conn, acc)
              {:error, reason} -> fail(conn, reason)
            end

          {:error, mint, reason, _responses} ->
            fail(%{conn | mint: mint}, reason)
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

        if declared_too_large?(headers, max_bytes),
          do: {:halt, %{acc | body_too_large: true}},
          else: apply_responses(rest, request_ref, max_bytes, acc)

      {:data, ^request_ref, data} ->
        case retain_data(acc, data, max_bytes) do
          {:cont, acc} -> apply_responses(rest, request_ref, max_bytes, acc)
          {:halt, acc} -> {:halt, acc}
        end

      {:done, ^request_ref} ->
        {:done, acc}

      {:error, ^request_ref, reason} ->
        {:error, reason}

      _ ->
        apply_responses(rest, request_ref, max_bytes, acc)
    end
  end

  defp retain_data(acc, data, max_bytes) do
    ceiling = max_bytes + 1
    remaining = max(ceiling - acc.size, 0)
    retained = if byte_size(data) > remaining, do: binary_part(data, 0, remaining), else: data
    size = acc.size + byte_size(retained)
    acc = %{acc | chunks: [retained | acc.chunks], size: size}

    if size >= ceiling or byte_size(data) > remaining,
      do: {:halt, %{acc | body_too_large: true}},
      else: {:cont, acc}
  end

  defp finish(conn, %{status: status} = acc) when is_integer(status) do
    conn = if acc.body_too_large, do: close(conn), else: conn

    {{:ok,
      %{
        status: status,
        headers: acc.headers,
        body: acc.chunks |> Enum.reverse() |> IO.iodata_to_binary(),
        body_too_large: acc.body_too_large
      }}, conn}
  end

  defp finish(conn, _acc), do: fail(conn, :missing_status)

  defp fail(conn, reason) do
    {{:error, reason}, close(conn)}
  end

  defp close(conn) do
    Conn.close(conn)
  rescue
    _ -> %{conn | mint: nil}
  catch
    _, _ -> %{conn | mint: nil}
  end

  # Fresh sockets are created by the checkout caller and must be transferred
  # back to the pool before checkin. Reused sockets are already pool-owned.
  #
  # Adapted from `transfer_if_open/3` in Finch 0.25.0 (lib/finch/http1/pool.ex,
  # https://github.com/sneako/finch), MIT License,
  # Copyright (c) 2020 Christopher Jon Keathley & Nico Daniel Piderman.
  defp transfer_if_open(conn, state, {pool, _ref} = from) do
    if Conn.open?(conn) do
      if state == :fresh do
        :ok = NimblePool.update(from, conn)

        case Conn.transfer(conn, pool) do
          {:ok, conn} -> {:ok, conn}
          {:error, _, _} -> :closed
        end
      else
        {:ok, conn}
      end
    else
      :closed
    end
  end

  defp positive_option(opts, key) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _ -> {:error, {:invalid_option, key}}
    end
  end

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

  defp remaining_ms(deadline), do: deadline - monotonic_ms()
  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
