defmodule Mcp.Providers.HTTPSSRFTest do
  @moduledoc """
  The SSRF guard internals (URL/host/resolution validation), the streamed
  response handling (size cap, non-2xx, accumulation), and `post_form/3` through
  its injectable `:http_request` seam. Network-free: real DNS is only hit for
  loopback names resolved from the hosts file.
  """
  use ExUnit.Case, async: false

  alias Mcp.Providers.HTTP

  setup do
    on_exit(fn -> Application.delete_env(:mcp, :http_request) end)
    :ok
  end

  # ── post_form via the :http_request seam ───────────────────────────────────────

  test "post_form returns {:ok, status, body} from the request seam" do
    Application.put_env(:mcp, :http_request, fn url, params, timeout ->
      assert url == "https://idp/token"
      assert params == %{grant_type: "refresh_token"}
      assert timeout == 15_000
      {:ok, 200, "tok"}
    end)

    assert HTTP.post_form("https://idp/token", %{grant_type: "refresh_token"}) ==
             {:ok, 200, "tok"}
  end

  test "post_form passes :timeout_ms override and propagates seam errors" do
    Application.put_env(:mcp, :http_request, fn _url, _params, timeout ->
      assert timeout == 2_000
      {:error, "timed out"}
    end)

    assert HTTP.post_form("https://idp/token", %{a: 1}, timeout_ms: 2_000) ==
             {:error, "timed out"}
  end

  test "the WHOOP origin discards connections idle between scheduled syncs" do
    assert {Finch, finch_opts} =
             Enum.find(Mcp.Application.children(), fn
               {Finch, opts} -> opts[:name] == Mcp.Finch
               _ -> false
             end)

    assert get_in(finch_opts, [:pools, "https://api.prod.whoop.com", :conn_max_idle_time]) ==
             5 * 60_000
  end

  test "default_request emits one correctly encoded form over the real Finch wire" do
    params = %{
      "client_id" => "client-id",
      "client_secret" => "secret +&=%/?",
      "grant_type" => "refresh_token",
      "refresh_token" => "refresh +&=%/?",
      "scope" => "offline"
    }

    with_http_request_capture(fn url ->
      assert HTTP.default_request(url, params, 2_000) == {:ok, 200, ~s({"ok":true})}
    end)

    assert_receive {:captured_http_request, raw}
    [head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    downcased_head = String.downcase(head)

    assert head =~ "POST /oauth/oauth2/token HTTP/1.1"
    assert downcased_head =~ "content-type: application/x-www-form-urlencoded"
    assert URI.decode_query(body) == params

    fields = String.split(body, "&")
    assert length(fields) == 5

    assert fields
           |> Enum.map(&(String.split(&1, "=", parts: 2) |> hd()))
           |> Enum.uniq()
           |> length() == 5
  end

  # ── parse_http_url / host_of ───────────────────────────────────────────────────

  test "parse_http_url accepts http(s), rejects everything else" do
    assert {:ok, %URI{scheme: "http"}} = HTTP.parse_http_url("http://example.com/x")
    assert {:ok, %URI{scheme: "https"}} = HTTP.parse_http_url("https://example.com/x")

    for bad <- ["ftp://example.com/x", "ws://example.com", "/relative", "example.com"] do
      assert {:error, msg} = HTTP.parse_http_url(bad)
      assert msg =~ "http"
    end
  end

  test "host_of strips IPv6 brackets, passes plain hosts through" do
    assert HTTP.host_of(%URI{host: "[::1]"}) == {:ok, "::1"}
    assert HTTP.host_of(%URI{host: "[2606:4700:4700::1111]"}) == {:ok, "2606:4700:4700::1111"}
    assert HTTP.host_of(%URI{host: "example.com"}) == {:ok, "example.com"}
  end

  # ── resolve_public ─────────────────────────────────────────────────────────────

  test "resolve_public allows a public IP literal" do
    assert HTTP.resolve_public("8.8.8.8") == {:ok, [{8, 8, 8, 8}]}
  end

  test "resolve_public rejects a private/reserved IP literal without DNS" do
    assert {:error, msg} = HTTP.resolve_public("127.0.0.1")
    assert msg =~ "private or reserved"
  end

  test "resolve_public rejects a hostname that resolves to a private IP" do
    assert {:error, msg} = HTTP.resolve_public("localhost")
    assert msg =~ "private or reserved"
  end

  test "resolve_public reports DNS failure for an unresolvable name" do
    assert HTTP.resolve_public("no-such-host.invalid") == {:error, "DNS resolution failed"}
  end

  # ── full fetch_pinned guard for a hostname → private target (no socket) ─────────

  test "fetch_pinned refuses a hostname that resolves to loopback" do
    assert {:error, msg} = HTTP.fetch_pinned("http://localhost/x")
    assert msg =~ "private or reserved"
  end

  # ── streamed response handling (apply_responses / finish) ──────────────────────

  defp acc0, do: %{status: nil, headers: [], body: [], size: 0}

  test "apply_responses accumulates status and headers" do
    ref = make_ref()
    assert {:cont, %{status: 200}} = HTTP.apply_responses([{:status, ref, 200}], ref, 100, acc0())

    assert {:cont, %{headers: [{"content-type", "text/plain"}]}} =
             HTTP.apply_responses(
               [{:headers, ref, [{"content-type", "text/plain"}]}],
               ref,
               100,
               acc0()
             )
  end

  test "apply_responses buffers data under the cap and aborts over it" do
    ref = make_ref()

    assert {:cont, %{size: 3}} = HTTP.apply_responses([{:data, ref, "abc"}], ref, 100, acc0())

    assert HTTP.apply_responses([{:data, ref, "abcdef"}], ref, 3, acc0()) ==
             {:error, "response exceeds size cap"}
  end

  test "apply_responses signals done, surfaces errors, ignores other refs" do
    ref = make_ref()
    other = make_ref()

    assert {:done, _} = HTTP.apply_responses([{:done, ref}], ref, 100, acc0())

    assert {:error, msg} =
             HTTP.apply_responses(
               [{:error, ref, %Mint.TransportError{reason: :closed}}],
               ref,
               100,
               acc0()
             )

    assert msg =~ "fetch failed"

    # A frame tagged with a different ref falls through to the catch-all clause.
    assert {:cont, %{status: nil}} =
             HTTP.apply_responses([{:status, other, 500}], ref, 100, acc0())
  end

  test "apply_responses + finish yields the 2xx body" do
    ref = make_ref()

    frames = [
      {:status, ref, 200},
      {:headers, ref, [{"content-type", "text/plain"}]},
      {:data, ref, "he"},
      {:data, ref, "llo"},
      {:done, ref}
    ]

    assert {:done, acc} = HTTP.apply_responses(frames, ref, 100, acc0())

    assert HTTP.finish(acc) ==
             {:ok, %{status: 200, headers: [{"content-type", "text/plain"}], body: "hello"}}
  end

  test "finish refuses non-2xx (incl. redirects)" do
    assert HTTP.finish(%{status: 404, headers: [], body: [], size: 0}) ==
             {:error, "fetch failed: HTTP 404"}

    assert HTTP.finish(%{status: 302, headers: [], body: [], size: 0}) ==
             {:error, "fetch failed: HTTP 302"}
  end

  defp with_http_request_capture(fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    owner = self()

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           {:ok, request} = receive_http_request(socket, "")
           send(owner, {:captured_http_request, request})

           :ok =
             :gen_tcp.send(
               socket,
               "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 11\r\nconnection: close\r\n\r\n{\"ok\":true}"
             )

           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/oauth/oauth2/token")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp receive_http_request(socket, received) do
    case :binary.match(received, "\r\n\r\n") do
      :nomatch ->
        receive_http_request_chunk(socket, received)

      {header_end, 4} ->
        header_size = header_end + 4
        headers = binary_part(received, 0, header_size)
        content_length = content_length(headers)
        request_size = header_size + content_length

        if byte_size(received) >= request_size do
          {:ok, binary_part(received, 0, request_size)}
        else
          receive_http_request_chunk(socket, received)
        end
    end
  end

  defp receive_http_request_chunk(socket, received) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, chunk} -> receive_http_request(socket, received <> chunk)
      {:error, reason} -> {:error, reason}
    end
  end

  defp content_length(headers) do
    case Regex.run(~r/\r\ncontent-length:\s*(\d+)\r\n/i, headers) do
      [_, length] -> String.to_integer(length)
      _ -> 0
    end
  end
end
