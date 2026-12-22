defmodule Mcp.Music.LastfmClient do
  @moduledoc """
  Small read-only client for the public Last.fm API.

  It deliberately fetches one `user.getRecentTracks` page at a time so callers
  can own durable pagination and backoff. The HTTP GET is injectable through
  `:lastfm_api_get` for tests.
  """

  require Logger

  @default_api_base "https://ws.audioscrobbler.com/2.0/"
  @default_user_agent "mcp-umbrella/0.2.0"
  @retryable_api_codes [8, 11, 16, 29]
  # Since 2026-12-01 Last.fm refuses reads unless the key's account has Pro.
  @pro_required_code 33
  @retryable_http_statuses [408, 425, 429]

  @type error_kind ::
          :configuration
          | :validation
          | :api
          | :pro_required
          | :http
          | :transport
          | :decode
          | :malformed_response

  @type error :: %{
          kind: error_kind(),
          retryable: boolean(),
          code: integer() | nil,
          status: integer() | nil,
          retry_after: non_neg_integer() | nil,
          message: String.t()
        }

  @type track :: %{
          track: String.t(),
          track_mbid: String.t() | nil,
          artist: String.t(),
          artist_mbid: String.t() | nil,
          album: String.t() | nil,
          album_mbid: String.t() | nil,
          url: String.t() | nil,
          loved: boolean(),
          played_at: non_neg_integer(),
          raw_payload: map()
        }

  @type skipped_track :: %{
          index: pos_integer(),
          reason: String.t()
        }

  @type recent_tracks_page :: %{
          tracks: [track()],
          skipped_tracks: [skipped_track()],
          page: pos_integer(),
          per_page: pos_integer(),
          total_pages: non_neg_integer(),
          total: non_neg_integer()
        }

  @doc """
  Fetch one page of a user's scrobbles.

  Supported options are `:page` (default 1), `:limit` (default/max 200),
  optional UTC epoch-second `:from` and `:to` bounds, and boolean `:extended`.
  Last.fm's synthetic currently-playing row is discarded at the API boundary.
  Malformed individual rows are reported in `:skipped_tracks` and logged, while
  malformed page metadata still fails the request. This client therefore returns
  completed, timestamped scrobbles only without letting one corrupt row stall a
  paginated import.
  """
  @spec get_recent_tracks(String.t(), keyword()) ::
          {:ok, recent_tracks_page()} | {:error, error()}
  def get_recent_tracks(user, opts \\ [])

  def get_recent_tracks(user, opts) when is_binary(user) and is_list(opts) do
    with :ok <- validate_user(user),
         :ok <- validate_keyword_options(opts),
         {:ok, options} <- normalize_recent_tracks_options(opts),
         {:ok, key} <- api_key(),
         {:ok, json} <-
           request(
             %{
               "method" => "user.getRecentTracks",
               "user" => String.trim(user),
               "api_key" => key,
               "format" => "json",
               "page" => options.page,
               "limit" => options.limit,
               "extended" => if(options.extended, do: 1, else: 0)
             }
             |> maybe_put("from", options.from)
             |> maybe_put("to", options.to)
           ),
         {:ok, page} <- normalize_recent_tracks(json) do
      {:ok, page}
    end
  end

  def get_recent_tracks(_user, _opts),
    do: error(:validation, "Last.fm user must be a non-empty string")

  @doc "Return normalized public account metadata for a Last.fm user."
  @spec get_user_info(String.t()) :: {:ok, map()} | {:error, error()}
  def get_user_info(user) when is_binary(user) do
    with :ok <- validate_user(user),
         {:ok, key} <- api_key(),
         {:ok, json} <-
           request(%{
             "method" => "user.getInfo",
             "user" => String.trim(user),
             "api_key" => key,
             "format" => "json"
           }),
         {:ok, info} <- normalize_user_info(json) do
      {:ok, info}
    end
  end

  def get_user_info(_user),
    do: error(:validation, "Last.fm user must be a non-empty string")

  # -- request -----------------------------------------------------------------

  defp request(params) do
    with {:ok, base} <- api_base() do
      url = base <> query_separator(base) <> URI.encode_query(params)

      case api_get(url, request_headers()) do
        {:ok, status, headers, body} when is_integer(status) ->
          decode_response(status, headers, body)

        {:ok, status, body} when is_integer(status) ->
          decode_response(status, [], body)

        {:error, reason} ->
          error(:transport, "Last.fm request failed: #{reason_message(reason)}", retryable: true)

        _other ->
          error(:transport, "Last.fm transport returned an invalid response", retryable: true)
      end
    end
  end

  defp decode_response(status, headers, body) do
    retry_after = retry_after(headers)

    case Jason.decode(to_string(body)) do
      {:ok, %{"error" => raw_code} = envelope} ->
        code = integer_or_nil(raw_code)
        message = clean_text(envelope["message"]) || "Last.fm API error"

        error(if(code == @pro_required_code, do: :pro_required, else: :api), message,
          code: code,
          status: status,
          retryable: code in @retryable_api_codes,
          retry_after: retry_after
        )

      {:ok, json} when status in 200..299 ->
        {:ok, json}

      {:ok, json} ->
        message =
          if is_map(json),
            do: clean_text(json["message"]) || "Last.fm returned HTTP #{status}",
            else: "Last.fm returned HTTP #{status}"

        http_error(status, retry_after, message)

      {:error, _decode_error} when status in 200..299 ->
        error(:decode, "Last.fm returned invalid JSON", status: status)

      {:error, _decode_error} ->
        http_error(status, retry_after, "Last.fm returned HTTP #{status}")
    end
  end

  defp http_error(status, retry_after, message) do
    error(:http, message,
      status: status,
      retryable: retryable_http_status?(status),
      retry_after: retry_after
    )
  end

  defp retryable_http_status?(status),
    do: status in @retryable_http_statuses or status >= 500

  defp api_get(url, headers) do
    getter = Application.get_env(:mcp, :lastfm_api_get, &__MODULE__.default_get/2)
    getter.(url, headers)
  end

  @doc false
  def default_get(url, headers) do
    request = Finch.build(:get, url, headers)

    case Finch.request(request, Mcp.Finch, receive_timeout: 20_000) do
      {:ok, %Finch.Response{status: status, headers: response_headers, body: body}} ->
        {:ok, status, response_headers, body}

      {:error, reason} ->
        {:error, reason_message(reason)}
    end
  end

  defp request_headers do
    user_agent =
      case Application.get_env(:mcp, :lastfm_user_agent) do
        value when is_binary(value) -> clean_text(value) || @default_user_agent
        _ -> @default_user_agent
      end

    [{"accept", "application/json"}, {"user-agent", user_agent}]
  end

  defp api_key do
    case Application.get_env(:mcp, :lastfm_api_key) do
      key when is_binary(key) ->
        case String.trim(key) do
          "" -> error(:configuration, "LASTFM_API_KEY is not set")
          configured -> {:ok, configured}
        end

      _ ->
        error(:configuration, "LASTFM_API_KEY is not set")
    end
  end

  defp api_base do
    case Application.get_env(:mcp, :lastfm_api_base, @default_api_base) do
      base when is_binary(base) ->
        case String.trim(base) do
          "" -> error(:configuration, "Last.fm API base URL is empty")
          configured -> {:ok, configured}
        end

      _ ->
        error(:configuration, "Last.fm API base URL is invalid")
    end
  end

  defp query_separator(base), do: if(String.contains?(base, "?"), do: "&", else: "?")

  # -- normalization -----------------------------------------------------------

  defp normalize_recent_tracks(%{"recenttracks" => %{"@attr" => attrs} = recent})
       when is_map(attrs) do
    with {:ok, page} <- response_integer(attrs, "page", 1),
         {:ok, per_page} <- response_integer(attrs, "perPage", 1),
         {:ok, total_pages} <- response_integer(attrs, "totalPages", 0),
         {:ok, total} <- response_integer(attrs, "total", 0),
         {:ok, tracks, skipped_tracks} <- normalize_tracks(recent["track"]) do
      log_skipped_tracks(page, skipped_tracks)

      {:ok,
       %{
         tracks: tracks,
         skipped_tracks: skipped_tracks,
         page: page,
         per_page: per_page,
         total_pages: total_pages,
         total: total
       }}
    end
  end

  defp normalize_recent_tracks(_json),
    do: malformed("Last.fm recent-tracks response is missing pagination metadata")

  defp normalize_tracks(nil), do: {:ok, [], []}
  defp normalize_tracks(track) when is_map(track), do: normalize_tracks([track])

  defp normalize_tracks(tracks) when is_list(tracks) do
    tracks
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {track, index}, {normalized, skipped} ->
      case normalize_track(track) do
        {:ok, normalized_track} ->
          {[normalized_track | normalized], skipped}

        :skip ->
          {normalized, skipped}

        {:error, error} ->
          warning = %{index: index + 1, reason: error.message}
          {normalized, [warning | skipped]}
      end
    end)
    |> then(fn {normalized, skipped} ->
      {:ok, Enum.reverse(normalized), Enum.reverse(skipped)}
    end)
  end

  defp normalize_tracks(_tracks), do: malformed("Last.fm tracks payload is not a list")

  defp normalize_track(track) when is_map(track) do
    if truthy?(get_in(track, ["@attr", "nowplaying"])),
      do: :skip,
      else: normalize_completed_track(track)
  end

  defp normalize_track(_track), do: malformed("Last.fm track entry is not an object")

  defp log_skipped_tracks(_page, []), do: :ok

  defp log_skipped_tracks(page, skipped_tracks) do
    count = length(skipped_tracks)

    details =
      skipped_tracks
      |> Enum.take(3)
      |> Enum.map_join("; ", fn skipped ->
        "track #{skipped.index}: #{skipped.reason}"
      end)

    remainder = if count > 3, do: "; #{count - 3} more", else: ""
    noun = if count == 1, do: "track", else: "tracks"

    Logger.warning(
      "Last.fm recent-tracks page #{page}: skipped #{count} malformed #{noun} " <>
        "(#{details}#{remainder})"
    )
  end

  defp normalize_completed_track(track) do
    with {:ok, name} <- required_text(track["name"], "track name"),
         {:ok, artist} <- required_entity_text(track["artist"], "artist"),
         {:ok, played_at} <- played_at(track["date"]) do
      {:ok,
       %{
         track: name,
         track_mbid: clean_text(track["mbid"]),
         artist: artist,
         artist_mbid: entity_mbid(track["artist"]),
         album: entity_text(track["album"]),
         album_mbid: entity_mbid(track["album"]),
         url: clean_text(track["url"]),
         loved: truthy?(track["loved"]),
         played_at: played_at,
         raw_payload: track
       }}
    end
  end

  defp normalize_user_info(%{"user" => user}) when is_map(user) do
    with {:ok, username} <- required_text(user["name"], "username"),
         {:ok, playcount} <- required_integer(user["playcount"], "playcount", 0),
         {:ok, registered_at} <-
           required_integer(get_in(user, ["registered", "unixtime"]), "registration time", 0) do
      {:ok,
       %{
         username: username,
         real_name: clean_text(user["realname"]),
         url: clean_text(user["url"]),
         country: clean_text(user["country"]),
         playcount: playcount,
         registered_at: registered_at,
         subscriber: truthy?(user["subscriber"])
       }}
    end
  end

  defp normalize_user_info(_json),
    do: malformed("Last.fm user-info response is missing user metadata")

  defp played_at(%{"uts" => uts}),
    do: required_integer(uts, "scrobble timestamp", 0)

  defp played_at(_date),
    do: malformed("completed Last.fm track is missing its scrobble timestamp")

  defp required_entity_text(value, label) do
    case entity_text(value) do
      nil -> malformed("Last.fm #{label} is missing")
      text -> {:ok, text}
    end
  end

  defp entity_text(value) when is_binary(value), do: clean_text(value)

  defp entity_text(value) when is_map(value),
    do: clean_text(value["#text"] || value["name"] || value["title"])

  defp entity_text(_value), do: nil

  defp entity_mbid(value) when is_map(value), do: clean_text(value["mbid"])
  defp entity_mbid(_value), do: nil

  defp required_text(value, label) do
    case clean_text(value) do
      nil -> malformed("Last.fm #{label} is missing")
      text -> {:ok, text}
    end
  end

  defp clean_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp clean_text(_value), do: nil

  defp required_integer(value, label, minimum) do
    case integer_or_nil(value) do
      number when is_integer(number) and number >= minimum -> {:ok, number}
      _ -> malformed("Last.fm #{label} is invalid")
    end
  end

  defp response_integer(attrs, key, minimum),
    do: required_integer(attrs[key], "pagination field #{key}", minimum)

  defp integer_or_nil(value) when is_integer(value), do: value

  defp integer_or_nil(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp integer_or_nil(_value), do: nil

  defp truthy?(value), do: value in [true, 1, "1", "true", "TRUE"]

  # -- option validation -------------------------------------------------------

  defp validate_user(user) do
    if String.trim(user) == "",
      do: error(:validation, "Last.fm user must be a non-empty string"),
      else: :ok
  end

  defp validate_keyword_options(opts) do
    if Keyword.keyword?(opts),
      do: :ok,
      else: error(:validation, "Last.fm recent-track options must be a keyword list")
  end

  defp normalize_recent_tracks_options(opts) do
    page = Keyword.get(opts, :page, 1)
    limit = Keyword.get(opts, :limit, 200)
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    extended = Keyword.get(opts, :extended, false)

    with :ok <- validate_integer_option(:page, page, 1, nil),
         :ok <- validate_integer_option(:limit, limit, 1, 200),
         :ok <- validate_integer_option(:from, from, 0, nil, optional: true),
         :ok <- validate_integer_option(:to, to, 0, nil, optional: true),
         :ok <- validate_extended(extended),
         :ok <- validate_time_range(from, to) do
      {:ok, %{page: page, limit: limit, from: from, to: to, extended: extended}}
    end
  end

  defp validate_integer_option(name, value, minimum, maximum, opts \\ [])

  defp validate_integer_option(_name, nil, _min, _max, optional: true), do: :ok

  defp validate_integer_option(name, value, minimum, maximum, _opts) do
    valid? =
      is_integer(value) and value >= minimum and (is_nil(maximum) or value <= maximum)

    if valid?,
      do: :ok,
      else: error(:validation, "Last.fm #{name} option is invalid")
  end

  defp validate_extended(value) when is_boolean(value), do: :ok

  defp validate_extended(_value),
    do: error(:validation, "Last.fm extended option must be boolean")

  defp validate_time_range(from, to)
       when is_integer(from) and is_integer(to) and from > to,
       do: error(:validation, "Last.fm from option must not be after to")

  defp validate_time_range(_from, _to), do: :ok

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # -- Retry-After + error helpers --------------------------------------------

  defp retry_after(headers) do
    headers
    |> header_value("retry-after")
    |> parse_retry_after()
  end

  defp header_value(headers, wanted) when is_list(headers) do
    Enum.find_value(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == wanted, do: value

      _ ->
        nil
    end)
  end

  defp header_value(headers, wanted) when is_map(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if is_binary(name) and String.downcase(name) == wanted, do: to_string(value)
    end)
  end

  defp header_value(_headers, _wanted), do: nil

  defp parse_retry_after(nil), do: nil

  defp parse_retry_after(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> seconds
      _ -> retry_after_http_date(value)
    end
  end

  defp retry_after_http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{year, month, day}, {hour, minute, second}} ->
        with {:ok, date} <- Date.new(year, month, day),
             {:ok, time} <- Time.new(hour, minute, second),
             {:ok, naive} <- NaiveDateTime.new(date, time) do
          deadline = DateTime.from_naive!(naive, "Etc/UTC")
          max(DateTime.diff(deadline, DateTime.utc_now(), :second), 0)
        else
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp reason_message(reason) when is_binary(reason), do: reason

  defp reason_message(%{__exception__: true} = exception),
    do: Exception.message(exception)

  defp reason_message(reason), do: inspect(reason)

  defp malformed(message), do: error(:malformed_response, message)

  defp error(kind, message, opts \\ []) do
    {:error,
     %{
       kind: kind,
       retryable: Keyword.get(opts, :retryable, false),
       code: Keyword.get(opts, :code),
       status: Keyword.get(opts, :status),
       retry_after: Keyword.get(opts, :retry_after),
       message: message
     }}
  end
end
