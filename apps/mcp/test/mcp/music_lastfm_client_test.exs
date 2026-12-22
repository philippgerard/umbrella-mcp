defmodule Mcp.MusicLastfmClientTest do
  @moduledoc "Last.fm response normalization and error handling over the injected GET seam."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Mcp.Music.LastfmClient

  @env_keys [:lastfm_api_key, :lastfm_api_base, :lastfm_user_agent, :lastfm_api_get]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:mcp, &1)})

    Application.put_env(:mcp, :lastfm_api_key, "secret-test-key")

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:mcp, key)
        {key, value} -> Application.put_env(:mcp, key, value)
      end)
    end)

    :ok
  end

  test "fetches and normalizes exactly one recent-tracks page" do
    test_pid = self()
    Application.put_env(:mcp, :lastfm_user_agent, "umbrella-lastfm-test/1.0")

    stub(fn url, headers ->
      send(test_pid, {:request, url, headers})
      ok(recent_tracks_body())
    end)

    assert {:ok,
            %{
              page: 3,
              per_page: 2,
              total_pages: 50,
              total: 99,
              tracks: [completed]
            }} =
             LastfmClient.get_recent_tracks(" example_listener ",
               page: 3,
               limit: 2,
               from: 1_700_000_000,
               to: 1_700_003_600,
               extended: true
             )

    assert completed == %{
             track: "An Ending (Ascent)",
             track_mbid: nil,
             artist: "Brian Eno",
             artist_mbid: "artist-mbid",
             album: "Apollo",
             album_mbid: "album-mbid",
             url: "https://www.last.fm/music/Brian+Eno/_/An+Ending+(Ascent)",
             loved: true,
             played_at: 1_700_000_123,
             raw_payload: completed_track_payload()
           }

    assert_received {:request, url, headers}
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert URI.parse(url).host == "ws.audioscrobbler.com"
    assert query["method"] == "user.getRecentTracks"
    assert query["user"] == "example_listener"
    assert query["api_key"] == "secret-test-key"
    assert query["page"] == "3"
    assert query["limit"] == "2"
    assert query["from"] == "1700000000"
    assert query["to"] == "1700003600"
    assert query["extended"] == "1"
    assert {"accept", "application/json"} in headers
    assert {"user-agent", "umbrella-lastfm-test/1.0"} in headers
  end

  test "uses an installation-agnostic default user agent" do
    test_pid = self()
    Application.delete_env(:mcp, :lastfm_user_agent)

    stub(fn _url, headers ->
      send(test_pid, {:request_headers, headers})
      ok(recent_tracks_body())
    end)

    assert {:ok, _page} = LastfmClient.get_recent_tracks("example_listener")
    assert_received {:request_headers, headers}
    assert {"user-agent", "mcp-umbrella/0.2.0"} in headers
  end

  test "normalizes account metadata from user.getInfo" do
    test_pid = self()

    stub(fn url, _headers ->
      send(test_pid, {:request_url, url})

      ok(
        ~s({"user":{"name":"example_listener","realname":"Example Listener","url":"https://www.last.fm/user/example_listener","country":"Example Country","playcount":"1000","registered":{"unixtime":"1200000000"},"subscriber":"0"}})
      )
    end)

    assert {:ok,
            %{
              username: "example_listener",
              real_name: "Example Listener",
              url: "https://www.last.fm/user/example_listener",
              country: "Example Country",
              playcount: 1_000,
              registered_at: 1_200_000_000,
              subscriber: false
            }} = LastfmClient.get_user_info("example_listener")

    assert_received {:request_url, url}
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["method"] == "user.getInfo"
    assert query["user"] == "example_listener"
  end

  test "classifies Last.fm rate limits as retryable and preserves Retry-After" do
    stub(fn _url, _headers ->
      {:ok, 200, [{"Retry-After", "17"}], ~s({"error":29,"message":"Rate limit exceeded"})}
    end)

    assert {:error,
            %{
              kind: :api,
              code: 29,
              status: 200,
              retryable: true,
              retry_after: 17,
              message: "Rate limit exceeded"
            }} = LastfmClient.get_recent_tracks("example_listener")
  end

  test "classifies the Pro subscription requirement as its own permanent kind" do
    stub(fn _url, _headers ->
      {:ok, 403, [],
       ~s({"error":33,"message":"Pro Required - The owner of this API key must have an active Pro subscription"})}
    end)

    assert {:error, %{kind: :pro_required, code: 33, status: 403, retryable: false}} =
             LastfmClient.get_recent_tracks("example_listener")
  end

  test "classifies invalid API parameters as permanent" do
    stub(fn _url, _headers ->
      {:ok, 400, [], ~s({"error":"6","message":"Invalid parameters"})}
    end)

    assert {:error,
            %{
              kind: :api,
              code: 6,
              status: 400,
              retryable: false,
              retry_after: nil
            }} = LastfmClient.get_recent_tracks("example_listener")
  end

  test "classifies transient and permanent non-JSON HTTP failures" do
    stub(fn _url, _headers -> {:ok, 503, [{"retry-after", "9"}], "temporarily down"} end)

    assert {:error, %{kind: :http, status: 503, retryable: true, retry_after: 9, code: nil}} =
             LastfmClient.get_recent_tracks("example_listener")

    stub(fn _url, _headers -> {:ok, 404, [], "not found"} end)

    assert {:error, %{kind: :http, status: 404, retryable: false, retry_after: nil, code: nil}} =
             LastfmClient.get_recent_tracks("example_listener")
  end

  test "wraps transport failures without exposing the API-key URL" do
    stub(fn _url, _headers -> {:error, %RuntimeError{message: "connection refused"}} end)

    assert {:error,
            %{
              kind: :transport,
              retryable: true,
              message: "Last.fm request failed: connection refused"
            } = error} = LastfmClient.get_recent_tracks("example_listener")

    refute error.message =~ "secret-test-key"
  end

  test "rejects missing configuration and invalid pagination without making a request" do
    stub(fn _url, _headers -> flunk("transport must not be called") end)

    assert {:error, %{kind: :validation, retryable: false}} =
             LastfmClient.get_recent_tracks("example_listener", limit: 201)

    assert {:error, %{kind: :validation, retryable: false}} =
             LastfmClient.get_recent_tracks("example_listener", from: 20, to: 10)

    assert {:error, %{kind: :validation, retryable: false}} =
             LastfmClient.get_recent_tracks(" ")

    Application.delete_env(:mcp, :lastfm_api_key)

    assert {:error,
            %{
              kind: :configuration,
              retryable: false,
              message: "LASTFM_API_KEY is not set"
            }} = LastfmClient.get_user_info("example_listener")
  end

  test "fails closed on invalid JSON and malformed page structure" do
    stub(fn _url, _headers -> {:ok, 200, [], "not-json"} end)

    assert {:error, %{kind: :decode, retryable: false, status: 200}} =
             LastfmClient.get_recent_tracks("example_listener")

    body =
      Jason.encode!(%{
        "recenttracks" => %{
          "@attr" => %{
            "page" => "1",
            "perPage" => "1",
            "totalPages" => "1",
            "total" => "1"
          },
          "track" => "not-a-list"
        }
      })

    stub(fn _url, _headers -> ok(body) end)

    assert {:error, %{kind: :malformed_response, retryable: false, message: message}} =
             LastfmClient.get_recent_tracks("example_listener")

    assert message =~ "tracks payload is not a list"
  end

  test "skips malformed completed tracks without failing the page" do
    malformed =
      completed_track_payload()
      |> Map.put("name", "Deleted artist")
      |> Map.put("artist", %{"#text" => "", "mbid" => ""})

    body =
      Jason.encode!(%{
        "recenttracks" => %{
          "@attr" => %{
            "page" => "4",
            "perPage" => "3",
            "totalPages" => "10",
            "total" => "30"
          },
          "track" => [completed_track_payload(), malformed, "not-an-object"]
        }
      })

    stub(fn _url, _headers -> ok(body) end)

    log =
      capture_log(fn ->
        assert {:ok,
                %{
                  page: 4,
                  tracks: [%{track: "An Ending (Ascent)"}],
                  skipped_tracks: [
                    %{index: 2, reason: "Last.fm artist is missing"},
                    %{index: 3, reason: "Last.fm track entry is not an object"}
                  ]
                }} = LastfmClient.get_recent_tracks("example_listener")
      end)

    assert log =~ "Last.fm recent-tracks page 4: skipped 2 malformed tracks"
    assert log =~ "track 2: Last.fm artist is missing"
  end

  defp stub(fun), do: Application.put_env(:mcp, :lastfm_api_get, fun)
  defp ok(body), do: {:ok, 200, [], body}

  defp recent_tracks_body do
    Jason.encode!(%{
      "recenttracks" => %{
        "@attr" => %{
          "user" => "example_listener",
          "page" => "3",
          "perPage" => "2",
          "totalPages" => "50",
          "total" => "99"
        },
        "track" => [
          completed_track_payload(),
          %{
            "name" => "Spiegel im Spiegel",
            "mbid" => "track-mbid",
            "artist" => %{"name" => "Arvo Pärt", "mbid" => ""},
            "album" => %{"#text" => "", "mbid" => ""},
            "url" => "",
            "loved" => "0",
            "@attr" => %{"nowplaying" => "true"}
          }
        ]
      }
    })
  end

  defp completed_track_payload do
    %{
      "name" => "An Ending (Ascent)",
      "mbid" => "",
      "artist" => %{"#text" => "Brian Eno", "mbid" => "artist-mbid"},
      "album" => %{"#text" => "Apollo", "mbid" => "album-mbid"},
      "url" => "https://www.last.fm/music/Brian+Eno/_/An+Ending+(Ascent)",
      "loved" => "1",
      "date" => %{"uts" => "1700000123"}
    }
  end
end
