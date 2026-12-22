defmodule Mcp.Providers.HTTPTest do
  @moduledoc """
  The shared provider HTTP helper: the SSRF guard (canonical home for review #2)
  and the IP classifier. Network-free — IP-literal hosts and bad schemes are
  refused before any socket is opened.
  """
  use ExUnit.Case, async: true

  alias Mcp.Providers.HTTP

  test "private_ip? blocks loopback/private/link-local/CGNAT, allows public" do
    for ip <- ~w(127.0.0.1 10.0.0.5 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0 172.16.0.1) do
      assert HTTP.private_ip?(ip), "expected #{ip} private"
    end

    for ip <- ~w(8.8.8.8 1.1.1.1 93.184.216.34) do
      refute HTTP.private_ip?(ip), "expected #{ip} public"
    end

    assert HTTP.private_ip?("::1")
    assert HTTP.private_ip?("::ffff:127.0.0.1")
    refute HTTP.private_ip?("2606:4700:4700::1111")
  end

  test "fetch_pinned refuses non-http(s) schemes" do
    assert {:error, msg} = HTTP.fetch_pinned("ftp://example.com/x")
    assert msg =~ "http"
  end

  test "fetch_pinned refuses private/reserved IP-literal targets (no DNS, no socket)" do
    for url <- [
          "http://127.0.0.1/x",
          "http://10.0.0.5/x",
          "http://192.168.1.20/x",
          "http://169.254.169.254/latest/meta-data",
          "https://100.64.0.1/x",
          "http://[::1]/x"
        ] do
      assert {:error, msg} = HTTP.fetch_pinned(url)
      assert msg =~ "private or reserved", "expected #{url} refused, got: #{msg}"
    end
  end
end
