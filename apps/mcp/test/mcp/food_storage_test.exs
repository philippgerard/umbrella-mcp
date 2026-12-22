defmodule Mcp.Food.StorageTest.RequestStub do
  @moduledoc false

  def request(_operation, overrides) do
    send(Application.fetch_env!(:mcp, :food_storage_test_pid), {:request, overrides})
    Application.fetch_env!(:mcp, :food_storage_test_response)
  end
end

defmodule Mcp.Food.StorageTest do
  @moduledoc "Storage gating, bounded proxy reads, and the legacy-continuous key scheme."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Mcp.Food.{S3Finch, S3PrivateHTTP, Storage}

  test "configured? is false without a bucket + credentials" do
    refute Storage.configured?()
  end

  test "key_for uses the legacy images/ prefix (archive continuity)" do
    assert Storage.key_for("2026-06/abc.jpg") == "images/2026-06/abc.jpg"
  end

  test "bounded GET returns structured missing, oversized, unavailable, and locator errors" do
    configure_request_stub()

    assert {:error, :invalid_locator} = Storage.get_object("../secret", 10, timeout: 5)

    Application.put_env(
      :mcp,
      :food_storage_test_response,
      {:ok, %{status_code: 200, headers: [], body: "", body_too_large: true}}
    )

    assert {:error, :too_large} = Storage.get_object("images/photo.jpg", 10, timeout: 5)
    assert_receive {:request, overrides}
    assert get_in(overrides, [:http_opts, :max_response_bytes]) == 10
    assert get_in(overrides, [:http_opts, :receive_timeout]) == 250
    assert get_in(overrides, [:retries, :max_attempts]) == 1

    Application.put_env(
      :mcp,
      :food_storage_test_response,
      {:error, {:http_error, 404, %{body: "not found"}}}
    )

    assert {:error, :missing} = Storage.get_object("images/missing.jpg", 10)

    Application.put_env(:mcp, :food_storage_test_response, {:error, :timeout})
    assert {:error, :unavailable} = Storage.get_object("images/unavailable.jpg", 10)
  end

  test "bounded GET validates full and ranged response lengths" do
    configure_request_stub()

    Application.put_env(
      :mcp,
      :food_storage_test_response,
      {:ok, %{status_code: 200, headers: [{"content-length", "3"}], body: "abc"}}
    )

    assert {:ok, "abc"} = Storage.get_object("images/full.jpg", 10)

    Application.put_env(
      :mcp,
      :food_storage_test_response,
      {:ok,
       %{
         status_code: 206,
         headers: [{"content-length", "3"}, {"content-range", "bytes 0-2/3"}],
         body: "abc"
       }}
    )

    assert {:ok, "abc"} = Storage.get_object("images/ranged.jpg", 10)

    Application.put_env(
      :mcp,
      :food_storage_test_response,
      {:ok,
       %{
         status_code: 206,
         headers: [{"content-length", "3"}, {"content-range", "bytes 0-2/30"}],
         body: "abc"
       }}
    )

    assert {:error, :too_large} = Storage.get_object("images/partial.jpg", 10)

    Application.put_env(
      :mcp,
      :food_storage_test_response,
      {:ok, %{status_code: 200, headers: [{"content-length", "4"}], body: "abc"}}
    )

    assert {:error, :unavailable} = Storage.get_object("images/truncated.jpg", 10)
  end

  test "archived GET keeps the object and signed request out of transport telemetry" do
    photo = "private-photo-bytes"
    object_key = "images/private-photo.jpg"
    access_key = "telemetry-access-key"
    secret_key = "telemetry-secret-key"

    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: image/jpeg\r\n" <>
        "Content-Length: #{byte_size(photo)}\r\n" <>
        "Connection: close\r\n\r\n" <> photo

    telemetry_events =
      [
        [:ex_aws, :request, :start],
        [:ex_aws, :request, :stop],
        [:ex_aws, :request, :exception]
      ] ++
        for event <- [:request, :queue, :connect, :send, :recv],
            phase <- [:start, :stop, :exception],
            do: [:finch, event, phase]

    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        telemetry_events,
        fn event, measurements, metadata, test_pid ->
          send(test_pid, {:storage_telemetry, event, measurements, metadata})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    with_http_response(response, fn url ->
      configure_real_s3(url, access_key, secret_key)

      assert {:ok, ^photo} = Storage.get_object(object_key, byte_size(photo), timeout: 1_000)

      events = collect_storage_telemetry()
      ex_aws_events = Enum.filter(events, &match?({[:ex_aws | _], _, _}, &1))

      assert Enum.any?(ex_aws_events, fn
               {[:ex_aws, :request, :stop], _, %{result: :ok, response_body: ""}} -> true
               _ -> false
             end)

      serialized = inspect(ex_aws_events, limit: :infinity, printable_limit: :infinity)

      for private_value <- [photo, object_key, access_key, secret_key, "authorization"] do
        refute String.contains?(String.downcase(serialized), String.downcase(private_value))
      end

      refute Enum.any?(events, &match?({[:finch | _], _, _}, &1))
    end)
  end

  test "archived GET transport failures never log the private object key" do
    object_key = "images/private-failure-sentinel.jpg"
    url = closed_local_url()
    configure_real_s3(url, "failure-access-key", "failure-secret-key")

    log =
      capture_log(fn ->
        assert {:error, :unavailable} = Storage.get_object(object_key, 32, timeout: 250)
      end)

    refute log =~ object_key
    refute log =~ "private-failure-sentinel"
  end

  test "private transport halts an ignored-Range response after retaining max plus one bytes" do
    oversized = String.duplicate("x", 1_024)

    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Transfer-Encoding: chunked\r\n" <>
        "Connection: close\r\n\r\n" <>
        Integer.to_string(byte_size(oversized), 16) <>
        "\r\n" <> oversized <> "\r\n0\r\n\r\n"

    with_http_response(response, fn url ->
      assert {:ok, result} =
               S3Finch.request(
                 :get,
                 url,
                 "",
                 [{"range", "bytes=0-16"}],
                 max_response_bytes: 16,
                 receive_timeout: 1_000,
                 request_timeout: 1_000
               )

      assert result.status_code == 200
      assert result.body_too_large
      assert byte_size(result.body) == 17
    end)
  end

  test "private archived GET enforces one absolute deadline across slow body chunks" do
    body = "abcdef"

    response_headers =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: image/jpeg\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n"

    with_slow_http_response(response_headers, :binary.bin_to_list(body), 100, fn url ->
      assert {:error, %{reason: %Mint.TransportError{reason: :timeout}}} =
               S3PrivateHTTP.request(:get, url, "", [],
                 max_response_bytes: 16,
                 receive_timeout: 250,
                 request_timeout: 250
               )
    end)
  end

  defp configure_request_stub do
    keys = [
      {:mcp, :s3_bucket},
      {:mcp, :food_s3_requester},
      {:mcp, :food_storage_test_pid},
      {:mcp, :food_storage_test_response},
      {:ex_aws, :access_key_id},
      {:ex_aws, :secret_access_key}
    ]

    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    Application.put_env(:mcp, :s3_bucket, "test-bucket")
    Application.put_env(:mcp, :food_s3_requester, Mcp.Food.StorageTest.RequestStub)
    Application.put_env(:mcp, :food_storage_test_pid, self())
    Application.put_env(:ex_aws, :access_key_id, "test-access")
    Application.put_env(:ex_aws, :secret_access_key, "test-secret")

    on_exit(fn ->
      Enum.each(previous, fn
        {{app, key}, nil} -> Application.delete_env(app, key)
        {{app, key}, value} -> Application.put_env(app, key, value)
      end)
    end)
  end

  defp configure_real_s3(url, access_key, secret_key) do
    uri = URI.parse(url)

    keys = [
      {:mcp, :s3_bucket},
      {:mcp, :food_s3_requester},
      {:ex_aws, :access_key_id},
      {:ex_aws, :secret_access_key},
      {:ex_aws, :s3}
    ]

    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    Application.put_env(:mcp, :s3_bucket, "test-bucket")
    Application.delete_env(:mcp, :food_s3_requester)
    Application.put_env(:ex_aws, :access_key_id, access_key)
    Application.put_env(:ex_aws, :secret_access_key, secret_key)

    Application.put_env(:ex_aws, :s3,
      scheme: "#{uri.scheme}://",
      host: uri.host,
      port: uri.port,
      region: "us-east-1"
    )

    on_exit(fn ->
      Enum.each(previous, fn
        {{app, key}, nil} -> Application.delete_env(app, key)
        {{app, key}, value} -> Application.put_env(app, key, value)
      end)
    end)
  end

  defp collect_storage_telemetry(acc \\ []) do
    receive do
      {:storage_telemetry, event, measurements, metadata} ->
        collect_storage_telemetry([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp with_http_response(response, fun) do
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
           :ok = receive_headers(socket, "")
           :ok = :gen_tcp.send(socket, response)
           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/object")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp with_slow_http_response(response_headers, bytes, interval_ms, fun) do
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
           :ok = receive_headers(socket, "")
           :ok = :gen_tcp.send(socket, response_headers)
           send_slow_bytes(socket, bytes, interval_ms)
           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/slow-object")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp closed_local_url do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    :ok = :gen_tcp.close(listener)
    "http://127.0.0.1:#{port}/object"
  end

  defp send_slow_bytes(_socket, [], _interval_ms), do: :ok

  defp send_slow_bytes(socket, [byte | rest], interval_ms) do
    Process.send_after(self(), {:send_slow_byte, byte}, interval_ms)

    receive do
      {:send_slow_byte, ^byte} ->
        case :gen_tcp.send(socket, <<byte>>) do
          :ok -> send_slow_bytes(socket, rest, interval_ms)
          {:error, _reason} -> :ok
        end
    end
  end

  defp receive_headers(socket, received) do
    if String.contains?(received, "\r\n\r\n") do
      :ok
    else
      case :gen_tcp.recv(socket, 0, 2_000) do
        {:ok, chunk} -> receive_headers(socket, received <> chunk)
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
