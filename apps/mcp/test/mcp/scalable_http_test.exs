defmodule Mcp.Scalable.HTTPTest do
  use ExUnit.Case, async: false

  alias Mcp.Finch.PrivateHTTP
  alias Mcp.Scalable.{HTTP, OAuth}

  @finch_events [[:finch, :reused_connection]] ++
                  for(
                    operation <- [:request, :queue, :connect, :send, :recv],
                    phase <- [:start, :stop, :exception],
                    do: [:finch, operation, phase]
                  )

  test "uses the shared Finch pool without exposing secrets through telemetry" do
    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach_many(
               handler_id,
               @finch_events,
               &__MODULE__.forward_finch_event/4,
               self()
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    response_body = ~s({"access_token":"PRIVATE-RESPONSE-TOKEN"})

    response = fn connection ->
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(response_body)}\r\n" <>
        "Connection: #{connection}\r\n\r\n" <> response_body
    end

    with_reusable_http_server([response.("keep-alive"), response.("close")], fn url ->
      for connection <- ["keep-alive", "close"] do
        assert HTTP.request(
                 :post,
                 url,
                 [{"authorization", "Bearer PRIVATE-REQUEST-TOKEN"}],
                 ~s({"refresh_token":"PRIVATE-REFRESH-TOKEN"}),
                 timeout: 1_000,
                 max_response_bytes: 1_024
               ) ==
                 {:ok, 200,
                  [
                    {"content-type", "application/json"},
                    {"content-length", "41"},
                    {"connection", connection}
                  ], response_body}
      end

      pool_id = Finch.Pool.new(url)
      assert {:ok, pool} = Finch.find_pool(Mcp.Finch, pool_id)
      assert is_pid(pool)

      assert {:ok, [%Finch.HTTP1.PoolMetrics{pool_size: 16}]} =
               Finch.get_pool_status(Mcp.Finch, pool_id)
    end)

    events = collect_finch_events([])

    assert Enum.any?(events, fn
             {[:finch, :connect, :start], %{name: Mcp.Finch}} -> true
             _ -> false
           end)

    assert Enum.any?(events, fn
             {[:finch, :reused_connection], %{name: Mcp.Finch}} -> true
             _ -> false
           end)

    refute Enum.any?(events, fn
             {[:finch, operation, _phase], %{name: Mcp.Finch}}
             when operation in [:request, :queue, :send, :recv] ->
               true

             _ ->
               false
           end)

    inspected = inspect(events, limit: :infinity, printable_limit: :infinity)
    refute inspected =~ "PRIVATE-REQUEST-TOKEN"
    refute inspected =~ "PRIVATE-REFRESH-TOKEN"
    refute inspected =~ "PRIVATE-RESPONSE-TOKEN"
  end

  test "OAuth requests serialize native registration JSON and token forms on the wire" do
    response_body = "{}"

    response = fn connection ->
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(response_body)}\r\n" <>
        "Connection: #{connection}\r\n\r\n" <> response_body
    end

    registration = %{
      "application_type" => "native",
      "redirect_uris" => ["http://127.0.0.1:49179/oauth/scalable/callback"],
      "scope" => "openid profile offline_access"
    }

    token = %{
      "code" => "authorization-code",
      "redirect_uri" => "http://127.0.0.1:49179/oauth/scalable/callback"
    }

    with_captured_http_server([response.("keep-alive"), response.("close")], fn url ->
      assert OAuth.default_request(:json, url, registration) == {:ok, 200, response_body}
      assert OAuth.default_request(:form, url, token) == {:ok, 200, response_body}
    end)

    assert_receive {:scalable_raw_request, json_request}
    assert_receive {:scalable_raw_request, form_request}

    {json_headers, json_body} = split_request(json_request)
    assert json_headers =~ "POST /mcp HTTP/1.1"
    assert String.downcase(json_headers) =~ "accept: application/json"
    assert String.downcase(json_headers) =~ "content-type: application/json"
    assert Jason.decode!(json_body) == registration

    {form_headers, form_body} = split_request(form_request)
    assert form_headers =~ "POST /mcp HTTP/1.1"
    assert String.downcase(form_headers) =~ "accept: application/json"
    assert String.downcase(form_headers) =~ "content-type: application/x-www-form-urlencoded"
    assert URI.decode_query(form_body) == token
  end

  test "bounded streaming rejects an oversized declared response" do
    body = String.duplicate("x", 1_024)

    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body

    with_http_server(fn socket -> :gen_tcp.send(socket, response) end, fn url ->
      assert HTTP.request(:post, url, [{"content-type", "application/json"}], "{}",
               timeout: 1_000,
               max_response_bytes: 8
             ) == {:error, :response_too_large}
    end)
  end

  test "bounded streaming rejects a chunked response as soon as it crosses the limit" do
    body = "abcdefghi"

    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Transfer-Encoding: chunked\r\n" <>
        "Connection: close\r\n\r\n" <>
        Integer.to_string(byte_size(body), 16) <>
        "\r\n" <> body <> "\r\n0\r\n\r\n"

    with_http_server(fn socket -> :gen_tcp.send(socket, response) end, fn url ->
      assert HTTP.request(:post, url, [{"content-type", "application/json"}], "{}",
               timeout: 1_000,
               max_response_bytes: 8
             ) == {:error, :response_too_large}
    end)
  end

  test "the full request deadline stops a response that never completes" do
    response_headers =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Transfer-Encoding: chunked\r\n" <>
        "Connection: close\r\n\r\n"

    with_http_server(
      fn socket ->
        :ok = :gen_tcp.send(socket, response_headers)

        receive do
          :release -> :ok
        end
      end,
      fn url ->
        assert {:error, _reason} =
                 HTTP.request(:post, url, [{"content-type", "application/json"}], "{}",
                   timeout: 50,
                   max_response_bytes: 1_024
                 )
      end
    )
  end

  test "the outer deadline stops a request-body send to a server that does not read" do
    body = String.duplicate("x", 16 * 1024 * 1024)

    with_nonreading_http_server(fn url ->
      started_at = System.monotonic_time(:millisecond)

      assert HTTP.request(:post, url, [{"content-type", "application/json"}], body,
               timeout: 50,
               max_response_bytes: 1_024
             ) == {:error, :timeout}

      assert System.monotonic_time(:millisecond) - started_at < 500
    end)
  end

  for transport <- [:finch, :private] do
    @transport transport

    test "#{transport} discards a timed-out connection before the next pooled request" do
      with_timeout_then_success_server(fn url ->
        assert :ok =
                 Finch.start_pool(Mcp.Finch, Finch.Pool.new(url), size: 1, protocols: [:http1])

        request = fn timeout ->
          case @transport do
            :finch ->
              Finch.build(:post, url, [], "{}")
              |> Finch.request(Mcp.Finch, receive_timeout: timeout)

            :private ->
              PrivateHTTP.request(:post, url, [], "{}",
                timeout: timeout,
                max_response_bytes: 1_024
              )
          end
        end

        assert {:error, _reason} = request.(100)
        assert {:ok, %{status: 200, body: "fresh"}} = request.(1_000)
      end)
    end
  end

  test "private HTTP concurrency is bounded and saturation fails closed" do
    options = PrivateHTTP.task_supervisor_options()
    supervisor = Keyword.fetch!(options, :name)
    max_children = Keyword.fetch!(options, :max_children)
    test_pid = self()

    blockers =
      for _ <- 1..max_children do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(test_pid, {:private_http_blocker_ready, self()})

          receive do
            :release -> :ok
          end
        end)
      end

    try do
      for %{pid: pid} <- blockers do
        assert_receive {:private_http_blocker_ready, ^pid}
      end

      assert HTTP.request(:post, "http://127.0.0.1:1/mcp", [], "{}",
               timeout: 1_000,
               max_response_bytes: 1_024
             ) == {:error, :request_failed}
    after
      Enum.each(blockers, &send(&1.pid, :release))
      Enum.each(blockers, &Task.shutdown(&1, :brutal_kill))
    end
  end

  defp with_http_server(responder, fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           :ok = receive_request(socket, "")
           _ = responder.(socket)
           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/mcp")
    after
      send(server, :release)
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp with_timeout_then_success_server(fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    server =
      start_supervised!({Task,
       fn ->
         {:ok, stalled} = :gen_tcp.accept(listener)
         {:ok, ""} = receive_complete_request(stalled, "")

         :ok =
           :gen_tcp.send(
             stalled,
             "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\n"
           )

         # Mint 1.11 leaves receive-timeout sockets open; the pool must close
         # this one so its unfinished response cannot reach the next caller.
         {:error, :closed} = :gen_tcp.recv(stalled, 0, 2_000)
         {:ok, fresh} = :gen_tcp.accept(listener, 2_000)
         {:ok, ""} = receive_complete_request(fresh, "")

         :ok =
           :gen_tcp.send(
             fresh,
             "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nfresh"
           )

         :gen_tcp.close(fresh)
       end})

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/mcp")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 3_000
    end
  end

  defp with_nonreading_http_server(fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)

           receive do
             :release -> :ok
           end

           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/mcp")
    after
      send(server, :release)
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp with_reusable_http_server(responses, fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)

           Enum.reduce(responses, "", fn response, buffered ->
             {:ok, buffered} = receive_complete_request(socket, buffered)
             :ok = :gen_tcp.send(socket, response)
             buffered
           end)

           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/mcp")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp with_captured_http_server(responses, fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    test_pid = self()

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)

           Enum.reduce(responses, "", fn response, buffered ->
             {:ok, request, buffered} = receive_complete_request_bytes(socket, buffered)
             send(test_pid, {:scalable_raw_request, request})
             :ok = :gen_tcp.send(socket, response)
             buffered
           end)

           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/mcp")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp receive_complete_request_bytes(socket, received) do
    case :binary.match(received, "\r\n\r\n") do
      :nomatch ->
        receive_more(socket, received, &receive_complete_request_bytes/2)

      {header_end, 4} ->
        body_start = header_end + 4
        headers = binary_part(received, 0, body_start)
        request_bytes = body_start + request_content_length(headers)

        if byte_size(received) >= request_bytes do
          <<request::binary-size(^request_bytes), rest::binary>> = received
          {:ok, request, rest}
        else
          receive_more(socket, received, &receive_complete_request_bytes/2)
        end
    end
  end

  defp receive_complete_request(socket, received) do
    case :binary.match(received, "\r\n\r\n") do
      :nomatch ->
        receive_more(socket, received, &receive_complete_request/2)

      {header_end, 4} ->
        body_start = header_end + 4
        headers = binary_part(received, 0, body_start)
        request_bytes = body_start + request_content_length(headers)

        if byte_size(received) >= request_bytes do
          <<_request::binary-size(^request_bytes), rest::binary>> = received
          {:ok, rest}
        else
          receive_more(socket, received, &receive_complete_request/2)
        end
    end
  end

  defp receive_more(socket, received, continuation) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, chunk} -> continuation.(socket, received <> chunk)
      {:error, reason} -> {:error, reason}
    end
  end

  defp request_content_length(headers) do
    headers
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          if String.downcase(name) == "content-length" do
            case Integer.parse(String.trim(value)) do
              {length, ""} when length >= 0 -> length
              _ -> 0
            end
          end

        _ ->
          nil
      end
    end)
  end

  defp receive_request(socket, received) do
    case :binary.match(received, "\r\n\r\n") do
      :nomatch ->
        case :gen_tcp.recv(socket, 0, 2_000) do
          {:ok, chunk} -> receive_request(socket, received <> chunk)
          {:error, reason} -> {:error, reason}
        end

      {_header_end, 4} ->
        :ok
    end
  end

  defp split_request(request) do
    case String.split(request, "\r\n\r\n", parts: 2) do
      [headers, body] -> {headers, body}
      _ -> flunk("expected a complete HTTP request")
    end
  end

  defp collect_finch_events(events) do
    receive do
      {:finch_event, event, metadata} -> collect_finch_events([{event, metadata} | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  @doc false
  def forward_finch_event(event, _measurements, metadata, test_pid),
    do: send(test_pid, {:finch_event, event, metadata})
end
