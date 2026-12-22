defmodule Mcp.KagiTest do
  use ExUnit.Case, async: true

  alias Mcp.Kagi

  test "build_search_body maps curated params into lens/filters/extract" do
    body =
      Kagi.build_search_body(%{
        "query" => "elixir oban",
        "workflow" => "news",
        "limit" => 5,
        "include_domains" => ["elixir-lang.org"],
        "recency" => "week",
        "region" => "DE",
        "published_after" => "2026-01-01",
        "extract_top_n" => 3,
        "safe_search" => true
      })

    assert body["query"] == "elixir oban"
    assert body["workflow"] == "news"
    assert body["limit"] == 5
    assert body["lens"] == %{"sites_included" => ["elixir-lang.org"], "time_relative" => "week"}
    assert body["filters"] == %{"region" => "DE", "after" => "2026-01-01"}
    assert body["extract"] == %{"count" => 3}
    assert body["safe_search"] == true
    # absent optionals are omitted, not nil
    refute Map.has_key?(body, "page")
    refute Map.has_key?(body, "lens_id")
  end

  test "build_search_body omits empty lens/filters" do
    body = Kagi.build_search_body(%{"query" => "q"})
    assert body == %{"query" => "q"}
  end

  test "validate_extract_urls enforces count + https" do
    assert {:ok, ["https://a.example"]} =
             Kagi.validate_extract_urls(["https://a.example"])

    assert {:error, msg} = Kagi.validate_extract_urls(["http://insecure.com"])
    assert msg =~ "HTTPS"
    assert {:error, "kagi_extract requires at least one URL"} = Kagi.validate_extract_urls([])
    assert {:error, "kagi_extract requires at least one URL"} = Kagi.validate_extract_urls(nil)
    eleven = for i <- 1..11, do: "https://x#{i}.com"
    assert {:error, msg2} = Kagi.validate_extract_urls(eleven)
    assert msg2 =~ "at most 10"
  end

  test "search/extract fail closed when no API key is configured" do
    # test env sets no :kagi_api_key
    assert {:error, "KAGI_API_KEY is not set"} = Kagi.search(%{"query" => "q"})

    assert {:error, "KAGI_API_KEY is not set"} =
             Kagi.extract(%{"urls" => ["https://a.example"]})
  end

  test "format_kagi_error handles the Kagi error envelope shapes" do
    assert Kagi.format_kagi_error(%{"error" => [%{"code" => 401, "message" => "Unauthorized"}]}) ==
             "[401] Unauthorized"

    assert Kagi.format_kagi_error(%{
             "error" => [%{"code" => 1, "message" => "bad", "location" => "query"}]
           }) == "[1] bad @ query"

    assert Kagi.format_kagi_error(%{"error" => "rate limited"}) == "rate limited"
    assert Kagi.format_kagi_error("plain text") == "plain text"
  end
end
