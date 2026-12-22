defmodule Mcp.Providers.HTTP do
  @moduledoc """
  Shared outbound HTTP for provider adapters. Two primitives:

  * `post_form/3` — a form-encoded POST via Finch (`Mcp.Finch`), used by the OAuth
    token endpoints (Whoop/Withings/Parqet).
  * `fetch_pinned/2` — an SSRF-safe GET that resolves the host, rejects any
    private/reserved address, and PINS the connection to one validated address so
    the HTTP client never re-resolves (closing the DNS-rebinding resolve≠connect
    TOCTOU hole). This is the canonical home for that guard (review finding #2);
    `Mcp.Food.Image` delegates here.

  TLS trust uses OTP's system CA store (`:public_key.cacerts_get/0`), matching
  `Mcp.Finch`. `private_ip?/1` is exposed so callers can reuse the classifier.
  """

  @post_timeout_ms 15_000
  @fetch_timeout_ms 10_000
  @fetch_max_bytes 25 * 1024 * 1024

  # ── form-encoded POST (Finch) ─────────────────────────────────────────────────

  @doc """
  POST `params` as `application/x-www-form-urlencoded` to `url` via `Mcp.Finch`.
  Returns `{:ok, status, body} | {:error, message}`. `opts[:timeout_ms]` overrides
  the 15s receive timeout.
  """
  def post_form(url, params, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @post_timeout_ms)
    request_fun = Application.get_env(:mcp, :http_request, &__MODULE__.default_request/3)
    request_fun.(url, params, timeout)
  end

  @doc false
  def default_request(url, params, timeout) do
    body = URI.encode_query(params)
    req = Finch.build(:post, url, [{"content-type", "application/x-www-form-urlencoded"}], body)

    case Finch.request(req, Mcp.Finch, receive_timeout: timeout) do
      {:ok, %Finch.Response{status: s, body: b}} -> {:ok, s, b}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end

  # ── SSRF-safe address-pinned GET (Mint) ───────────────────────────────────────

  @doc """
  Fetch `raw_url` behind an SSRF guard: http(s) only, every resolved address must
  be public, and the connection is pinned to one validated address (no
  re-resolution). SNI + the Host header stay the original hostname; redirects are
  refused (non-2xx → error); the body is size-capped while streaming.

  Returns `{:ok, %{status, headers, body}}` (2xx only) | `{:error, message}`.
  Opts: `:headers` (extra request headers), `:max_bytes`, `:timeout_ms`.
  """
  def fetch_pinned(raw_url, opts \\ []) when is_binary(raw_url) do
    with {:ok, uri} <- parse_http_url(raw_url),
         {:ok, host} <- host_of(uri),
         {:ok, addrs} <- resolve_public(host) do
      pinned_fetch(uri, host, addrs, opts)
    end
  end

  @doc "True for loopback / private / link-local / CGNAT / multicast / reserved IPs."
  def private_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, addr} -> private_ip?(addr)
      _ -> true
    end
  end

  def private_ip?({a, b, _c, _d}) do
    cond do
      a in [0, 127, 10] -> true
      a == 169 and b == 254 -> true
      a == 172 and b >= 16 and b <= 31 -> true
      a == 192 and b == 168 -> true
      a == 100 and b >= 64 and b <= 127 -> true
      a >= 224 -> true
      true -> false
    end
  end

  def private_ip?({0, 0, 0, 0, 0, 0xFFFF, g, h}),
    do: private_ip?({div(g, 256), rem(g, 256), div(h, 256), rem(h, 256)})

  def private_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def private_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  # link-local fe80::/10 and unique-local fc00::/7 (range checks, no bitmasking)
  def private_ip?({a, _, _, _, _, _, _, _}) when a >= 0xFE80 and a <= 0xFEBF, do: true
  def private_ip?({a, _, _, _, _, _, _, _}) when a >= 0xFC00 and a <= 0xFDFF, do: true
  def private_ip?({_, _, _, _, _, _, _, _}), do: false

  @doc false
  def parse_http_url(raw) do
    case URI.parse(raw) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, URI.parse(raw)}

      _ ->
        {:error, "only http(s) URLs are allowed"}
    end
  end

  @doc false
  def host_of(%URI{host: h}) do
    host =
      if String.starts_with?(h, "[") and String.ends_with?(h, "]"),
        do: String.slice(h, 1..-2//1),
        else: h

    {:ok, host}
  end

  @doc false
  def resolve_public(host) do
    addrs =
      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, addr} -> [addr]
        _ -> resolve(host, :inet) ++ resolve(host, :inet6)
      end

    cond do
      addrs == [] ->
        {:error, "DNS resolution failed"}

      Enum.any?(addrs, &private_ip?/1) ->
        {:error, "refusing to fetch a private or reserved address"}

      true ->
        {:ok, addrs}
    end
  end

  defp resolve(host, family) do
    case :inet.getaddrs(String.to_charlist(host), family) do
      {:ok, addrs} -> addrs
      _ -> []
    end
  end

  # Connect to a VALIDATED address (no re-resolution), using the original hostname
  # only for SNI + the Host header. Mint, not Finch, because Finch re-resolves the
  # hostname at connect time — the rebinding hole.
  defp pinned_fetch(uri, host, addrs, opts) do
    scheme = scheme_atom(uri.scheme)
    port = uri.port || default_port(scheme)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    headers = Keyword.get(opts, :headers, [])
    max_bytes = Keyword.get(opts, :max_bytes, @fetch_max_bytes)
    timeout = Keyword.get(opts, :timeout_ms, @fetch_timeout_ms)
    addr = addrs |> choose_addr() |> :inet.ntoa() |> List.to_string()

    case Mint.HTTP.connect(scheme, addr, port, connect_opts(scheme, host, timeout)) do
      {:ok, conn} -> stream_get(conn, path, headers, max_bytes, timeout)
      {:error, reason} -> {:error, "fetch failed: #{fmt_err(reason)}"}
    end
  end

  defp connect_opts(scheme, host, timeout) do
    base = [hostname: host, mode: :passive, timeout: timeout]

    if scheme == :https,
      do: base ++ [transport_opts: [cacerts: :public_key.cacerts_get()]],
      else: base
  end

  # Both families were validated public; prefer IPv4 (broadest reachability).
  defp choose_addr(addrs), do: Enum.find(addrs, &match?({_, _, _, _}, &1)) || hd(addrs)

  defp scheme_atom("https"), do: :https
  defp scheme_atom("http"), do: :http
  defp default_port(:https), do: 443
  defp default_port(:http), do: 80

  defp stream_get(conn, path, headers, max_bytes, timeout) do
    case Mint.HTTP.request(conn, "GET", path, headers, nil) do
      {:ok, conn, ref} ->
        recv_loop(conn, ref, timeout, max_bytes, %{status: nil, headers: [], body: [], size: 0})

      {:error, conn, reason} ->
        close(conn)
        {:error, "fetch failed: #{fmt_err(reason)}"}
    end
  end

  defp recv_loop(conn, ref, timeout, max_bytes, acc) do
    case Mint.HTTP.recv(conn, 0, timeout) do
      {:ok, conn, responses} ->
        case apply_responses(responses, ref, max_bytes, acc) do
          {:done, acc} ->
            close(conn)
            finish(acc)

          {:error, msg} ->
            close(conn)
            {:error, msg}

          {:cont, acc} ->
            recv_loop(conn, ref, timeout, max_bytes, acc)
        end

      {:error, conn, reason, _responses} ->
        close(conn)
        {:error, "fetch failed: #{fmt_err(reason)}"}
    end
  end

  @doc false
  def apply_responses([], _ref, _max_bytes, acc), do: {:cont, acc}

  def apply_responses([resp | rest], ref, max_bytes, acc) do
    case resp do
      {:status, ^ref, status} ->
        apply_responses(rest, ref, max_bytes, %{acc | status: status})

      {:headers, ^ref, hs} ->
        apply_responses(rest, ref, max_bytes, %{acc | headers: acc.headers ++ hs})

      {:data, ^ref, data} ->
        size = acc.size + byte_size(data)

        # Abort streaming the moment the cap is exceeded (don't buffer the rest).
        if size > max_bytes do
          {:error, "response exceeds size cap"}
        else
          apply_responses(rest, ref, max_bytes, %{acc | body: [acc.body, data], size: size})
        end

      {:done, ^ref} ->
        {:done, acc}

      {:error, ^ref, reason} ->
        {:error, "fetch failed: #{fmt_err(reason)}"}

      _other ->
        apply_responses(rest, ref, max_bytes, acc)
    end
  end

  # Non-2xx (incl. a 3xx redirect, which Mint does not follow) is refused.
  @doc false
  def finish(%{status: s}) when s not in 200..299, do: {:error, "fetch failed: HTTP #{s}"}

  def finish(acc),
    do: {:ok, %{status: acc.status, headers: acc.headers, body: IO.iodata_to_binary(acc.body)}}

  defp close(conn) do
    Mint.HTTP.close(conn)
    :ok
  rescue
    _ -> :ok
  end

  defp fmt_err(%{__exception__: true} = e), do: Exception.message(e)
  defp fmt_err(other), do: inspect(other)
end
