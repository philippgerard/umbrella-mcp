defmodule Mcp.Email.Imap do
  @moduledoc """
  A minimal, hand-rolled IMAP client over TLS (§10.3 read + draft tiers). There is
  no mature Elixir IMAP library, so this implements just the
  operations we need — LOGIN, EXAMINE/SELECT, SEARCH, FETCH (headers + text body +
  BODYSTRUCTURE + single MIME parts for the vault-ingest sweep), LIST, APPEND
  (drafts), and safe session close — with literal-aware response framing.

  The socket is behind the `Transport` behaviour so the framing/parsing is fully
  unit-testable with a fake that replays recorded server bytes; the default is
  `Mcp.Email.Imap.Ssl`. Server lines and aggregate command responses are
  size-bounded before framing retains them. Reads use EXAMINE (read-only — never
  sets `\\Seen`).

  IMPORTANT: this cannot always be validated off the deploy host — a provider may
  throttle unfamiliar IPs (IMAP and CalDAV alike). Treat live behaviour as
  confirmed only on the deploy host.
  """

  defmodule Transport do
    @moduledoc "Socket seam so IMAP framing is testable without a real network."
    @callback connect(charlist(), non_neg_integer(), keyword()) ::
                {:ok, term()} | {:error, term()}
    @callback send(term(), iodata()) :: :ok | {:error, term()}
    @callback recv(term(), non_neg_integer(), timeout()) :: {:ok, binary()} | {:error, term()}
    @callback close(term()) :: :ok | {:error, term()}
  end

  defmodule Ssl do
    @moduledoc false
    @behaviour Mcp.Email.Imap.Transport

    @impl true
    def connect(host, port, opts) do
      timeout = Keyword.get(opts, :timeout, 15_000)
      :ssl.connect(host, port, ssl_opts(host, opts), timeout)
    end

    @impl true
    def send(sock, data), do: :ssl.send(sock, data)

    @impl true
    def recv(sock, len, timeout), do: :ssl.recv(sock, len, timeout)

    @impl true
    def close(sock), do: :ssl.close(sock)

    # verify_peer against the OS CA store by default (these are credentials over
    # the wire); EMAIL_IMAP_TLS_VERIFY=none downgrades if a host's chain misbehaves.
    defp ssl_opts(host, _opts) do
      base = [:binary, active: false, server_name_indication: host]

      case Application.get_env(:mcp, :email_imap_tls_verify, "peer") do
        "none" ->
          base ++ [verify: :verify_none]

        _ ->
          base ++
            [
              verify: :verify_peer,
              depth: 3,
              cacerts: :public_key.cacerts_get(),
              customize_hostname_check: [
                match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
              ]
            ]
      end
    end
  end

  defstruct [:transport, :sock, tag: 0, buf: ""]

  @recv_timeout 20_000
  @default_max_line_bytes 64 * 1024
  @default_max_response_bytes 80 * 1024 * 1024
  @default_max_response_lines 100_000
  @preview_framing_bytes 16 * 1024
  @preview_max_response_lines 32

  # ── connection lifecycle ──────────────────────────────────────────────────────

  @doc """
  Open + log in, run `fun.(conn)`, then always close the socket. Returns whatever
  `fun` returns, or `{:error, reason}` on connect/login failure.

  Cleanup deliberately does not send or parse LOGOUT. A command may have failed
  after rejecting an oversized declaration while unread attacker-controlled
  bytes remain on the socket; parsing those bytes during cleanup would bypass
  the rejected command's tighter local bound.
  """
  def with_session(fun) when is_function(fun, 1) do
    case connect_and_login() do
      {:ok, conn} ->
        try do
          fun.(conn)
        after
          _ = conn.transport.close(conn.sock)
        end

      {:error, _} = err ->
        err
    end
  end

  defp connect_and_login do
    cfg = config()

    if cfg == :not_configured do
      {:error, :not_configured}
    else
      transport = Application.get_env(:mcp, :email_imap_transport, Ssl)
      host = String.to_charlist(cfg.host)

      case transport.connect(host, cfg.port, timeout: @recv_timeout) do
        {:ok, sock} ->
          conn = %__MODULE__{transport: transport, sock: sock}

          case complete_login(conn, cfg) do
            {:ok, conn} ->
              {:ok, conn}

            {:error, _reason} = error ->
              _ = transport.close(sock)
              error
          end

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp complete_login(conn, cfg) do
    with {:ok, conn} <- read_greeting(conn),
         {:ok, conn, response} <- login(conn, cfg.username, cfg.password) do
      case response do
        %{status: :ok} ->
          {:ok, conn}

        %{status: status, status_line: line} ->
          {:error, {:login_failed, status, line}}
      end
    end
  end

  # ── commands ──────────────────────────────────────────────────────────────────

  def login(conn, user, pass) do
    command(conn, ["LOGIN ", quote_str(user), " ", quote_str(pass)])
  end

  @doc "Read-only mailbox select (never sets \\Seen). Returns {:ok, conn, info}."
  def examine(conn, mailbox), do: command(conn, ["EXAMINE ", quote_str(mailbox)])

  def select(conn, mailbox), do: command(conn, ["SELECT ", quote_str(mailbox)])

  @doc "IMAP SEARCH; returns {:ok, conn, [seq_or_uid_integers]}."
  def search(conn, criteria) do
    case command(conn, ["SEARCH ", criteria]) do
      {:ok, conn, %{status: :ok} = resp} -> {:ok, conn, parse_search(resp.lines)}
      other -> normalize_err(other)
    end
  end

  @doc "FETCH header fields for a sequence set; returns {:ok, conn, [message_map]}."
  def fetch_headers(conn, seqset) do
    items =
      "(UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)])"

    case command(conn, ["FETCH ", seqset, " ", items]) do
      {:ok, conn, %{status: :ok} = resp} -> {:ok, conn, parse_fetch(resp)}
      other -> normalize_err(other)
    end
  end

  @doc "FETCH the decoded text body of one message; returns {:ok, conn, binary}."
  def fetch_text(conn, seq) do
    case command(conn, ["FETCH ", to_string(seq), " (BODY.PEEK[TEXT])"]) do
      {:ok, conn, %{status: :ok, literals: [body | _]}} -> {:ok, conn, body}
      {:ok, conn, %{status: :ok}} -> {:ok, conn, ""}
      other -> normalize_err(other)
    end
  end

  @doc """
  FETCH the MIME structure of one message; returns {:ok, conn, [part_map]} —
  the flattened leaf parts with their IMAP section numbers (see
  `parse_bodystructure/1`). A structure this client cannot parse is an error,
  not a crash.
  """
  def fetch_bodystructure(conn, seq) do
    case command(conn, ["FETCH ", to_string(seq), " (BODYSTRUCTURE)"]) do
      {:ok, conn, %{status: :ok} = resp} ->
        case parse_bodystructure(Enum.join(resp.lines, " ")) do
          {:ok, parts} -> {:ok, conn, parts}
          # The response was fully consumed — carry the conn so the caller can
          # keep the session (record the parse failure, move on).
          {:error, msg} -> {:error, {:bodystructure, msg, conn}}
        end

      other ->
        normalize_err(other)
    end
  end

  @doc """
  FETCH one MIME part's raw (still transfer-encoded) bytes by section number
  ("2", "2.1", …); returns {:ok, conn, binary}. The section must come from
  `fetch_bodystructure/2` — digits and dots only reach the wire.
  """
  def fetch_part(conn, seq, section) do
    if is_binary(section) and Regex.match?(~r/^\d+(\.\d+)*$/, section) do
      case command(conn, ["FETCH ", to_string(seq), " (BODY.PEEK[", section, "])"]) do
        {:ok, conn, %{status: :ok, literals: [body | _]}} -> {:ok, conn, body}
        {:ok, conn, %{status: :ok}} -> {:ok, conn, ""}
        other -> normalize_err(other)
      end
    else
      {:error, {:bad_section, section}}
    end
  end

  @doc """
  FETCH at most `max_bytes` raw bytes from one MIME part, starting at byte zero.

  This is the agent-read primitive: unlike `fetch_part/3`, the IMAP command uses
  a partial BODY fetch and applies the same value as a command-local literal
  ceiling. A buggy or hostile server therefore cannot turn a declared small
  text part into a large retained literal. Attachment bytes are never fetched
  through this function.
  """
  def fetch_part_preview(conn, seq, section, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    if is_binary(section) and Regex.match?(~r/^\d+(\.\d+)*$/, section) do
      case command(
             conn,
             [
               "FETCH ",
               to_string(seq),
               " (BODY.PEEK[",
               section,
               "]<0.",
               to_string(max_bytes),
               ">)"
             ],
             max_literal_bytes: max_bytes,
             max_total_literal_bytes: max_bytes,
             max_response_bytes: min(max_response_bytes(), max_bytes + @preview_framing_bytes),
             max_response_lines: min(max_response_lines(), @preview_max_response_lines)
           ) do
        {:ok, conn, %{status: :ok, literals: [body | _]}} -> {:ok, conn, body}
        {:ok, conn, %{status: :ok}} -> {:ok, conn, ""}
        other -> normalize_err(other)
      end
    else
      {:error, {:bad_section, section}}
    end
  end

  def fetch_part_preview(_conn, _seq, section, max_bytes),
    do: {:error, {:bad_preview, section, max_bytes}}

  @doc """
  LIST mailboxes; returns {:ok, conn, [{name, delimiter_or_nil, flags}]}. The
  hierarchy delimiter and flags come from the server's own LIST response — the
  read-sandbox subtree matching in `Mcp.Email` depends on them being server-truth,
  never guessed.
  """
  def list_mailboxes(conn) do
    case command(conn, ~s(LIST "" "*")) do
      {:ok, conn, %{status: :ok} = resp} -> {:ok, conn, parse_list(resp.lines)}
      other -> normalize_err(other)
    end
  end

  @doc """
  APPEND a message to a mailbox (drafts). Uses the literal continuation handshake.
  `message` is the full RFC 5322 bytes. Returns {:ok, conn, info}.
  """
  def append(conn, mailbox, flags, message) do
    flagstr = if flags == [], do: "", else: " (" <> Enum.join(flags, " ") <> ")"
    size = byte_size(message)
    tag = next_tag(conn)
    line = [tag, " APPEND ", quote_str(mailbox), flagstr, " {", to_string(size), "}\r\n"]

    with :ok <- transport_send(conn, line),
         {:ok, conn} <- read_continuation(%{conn | tag: bump(conn)}),
         :ok <- transport_send(conn, [message, "\r\n"]),
         {:ok, conn, resp} <- read_tagged(conn, tag) do
      case resp.status do
        :ok -> {:ok, conn, resp}
        _ -> {:error, {:append_failed, resp.status, resp.status_line}}
      end
    end
  end

  def logout(conn) do
    conn.transport.close(conn.sock)
  end

  # ── command/response framing ──────────────────────────────────────────────────

  defp command(conn, command_iodata), do: command(conn, command_iodata, [])

  defp command(conn, command_iodata, opts) do
    tag = next_tag(conn)
    conn = %{conn | tag: bump(conn)}

    case transport_send(conn, [tag, " ", command_iodata, "\r\n"]) do
      :ok -> read_tagged(conn, tag, opts)
      {:error, _} = err -> err
    end
  end

  # Read untagged lines (collecting literals) until the line tagged `tag`.
  defp read_tagged(conn, tag, opts \\ []) do
    global_max_response_bytes = max_response_bytes()
    global_max_response_lines = max_response_lines()

    max_response_bytes =
      min(
        Keyword.get(opts, :max_response_bytes, global_max_response_bytes),
        global_max_response_bytes
      )

    max_response_lines =
      min(
        Keyword.get(opts, :max_response_lines, global_max_response_lines),
        global_max_response_lines
      )

    limits = %{
      bytes: 0,
      literal_bytes: 0,
      lines: 0,
      max_line_bytes: max_line_bytes(),
      max_response_bytes: max_response_bytes,
      max_response_lines: max_response_lines,
      max_literal_bytes:
        min(Keyword.get(opts, :max_literal_bytes, max_response_bytes), max_response_bytes),
      max_total_literal_bytes:
        min(
          Keyword.get(opts, :max_total_literal_bytes, max_response_bytes),
          max_response_bytes
        )
    }

    read_loop(conn, tag, [], [], limits)
  end

  defp read_loop(conn, tag, lines, literals, limits) do
    case take_line(conn, limits.max_line_bytes) do
      {:ok, line, conn} ->
        limits = %{
          limits
          | bytes: limits.bytes + byte_size(line) + 2,
            lines: limits.lines + 1
        }

        cond do
          limits.lines > limits.max_response_lines ->
            {:error, {:response_too_large, :lines, limits.lines, limits.max_response_lines}}

          limits.bytes > limits.max_response_bytes ->
            {:error, {:response_too_large, :response, limits.bytes, limits.max_response_bytes}}

          true ->
            read_response_line(conn, tag, line, lines, literals, limits)
        end

      {:error, _} = err ->
        err
    end
  end

  defp read_response_line(conn, tag, line, lines, literals, limits) do
    case literal_size(line, limits.max_literal_bytes) do
      {:ok, n} ->
        literal_bytes = limits.literal_bytes + n
        response_bytes = limits.bytes + n

        cond do
          literal_bytes > limits.max_total_literal_bytes ->
            {:error,
             {:response_too_large, :literal_total, literal_bytes, limits.max_total_literal_bytes}}

          response_bytes > limits.max_response_bytes ->
            {:error, {:response_too_large, :response, response_bytes, limits.max_response_bytes}}

          true ->
            limits = %{
              limits
              | bytes: response_bytes,
                literal_bytes: literal_bytes
            }

            case take_bytes(conn, n) do
              {:ok, lit, conn} ->
                read_loop(conn, tag, [line | lines], [lit | literals], limits)

              {:error, _} = error ->
                error
            end
        end

      :none ->
        if tagged?(line, tag) do
          {:ok, conn,
           %{
             status: status_atom(line, tag),
             status_line: line,
             lines: Enum.reverse(lines),
             literals: Enum.reverse(literals)
           }}
        else
          read_loop(conn, tag, [line | lines], literals, limits)
        end

      {:error, _} = error ->
        error
    end
  end

  # The server greeting is a single untagged line ("* OK ...").
  defp read_greeting(conn) do
    case take_line(conn, max_line_bytes()) do
      {:ok, _line, conn} -> {:ok, conn}
      {:error, _} = err -> err
    end
  end

  # APPEND continuation: the server answers "+ ..." to request the literal.
  defp read_continuation(conn) do
    case take_line(conn, max_line_bytes()) do
      {:ok, "+" <> _, conn} -> {:ok, conn}
      {:ok, line, _conn} -> {:error, {:no_continuation, line}}
      {:error, _} = err -> err
    end
  end

  # Pull one CRLF-terminated line from the buffer, recv'ing more bytes as needed.
  defp take_line(%__MODULE__{buf: buf} = conn, max_line_bytes) do
    case :binary.match(buf, "\r\n") do
      {line_bytes, 2} when line_bytes <= max_line_bytes ->
        <<line::binary-size(^line_bytes), "\r\n", rest::binary>> = buf
        {:ok, line, %{conn | buf: rest}}

      {line_bytes, 2} ->
        {:error, {:response_too_large, :line, line_bytes, max_line_bytes}}

      :nomatch when byte_size(buf) > max_line_bytes ->
        {:error, {:response_too_large, :line, byte_size(buf), max_line_bytes}}

      :nomatch ->
        with {:ok, conn} <- fill(conn), do: take_line(conn, max_line_bytes)
    end
  end

  # Pull exactly n raw bytes (an IMAP literal), recv'ing more as needed.
  defp take_bytes(conn, n), do: take_bytes(conn, n, [])

  defp take_bytes(%__MODULE__{buf: buf} = conn, n, acc) when byte_size(buf) >= n do
    <<lit::binary-size(^n), rest::binary>> = buf
    literal = [lit | acc] |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, literal, %{conn | buf: rest}}
  end

  defp take_bytes(%__MODULE__{buf: ""} = conn, n, acc) do
    case conn.transport.recv(conn.sock, 0, @recv_timeout) do
      {:ok, ""} -> {:error, {:recv, :empty}}
      {:ok, data} -> take_bytes(%{conn | buf: data}, n, acc)
      {:error, reason} -> {:error, {:recv, reason}}
    end
  end

  defp take_bytes(%__MODULE__{buf: buf} = conn, n, acc) do
    take_bytes(%{conn | buf: ""}, n - byte_size(buf), [buf | acc])
  end

  defp fill(%__MODULE__{} = conn) do
    case conn.transport.recv(conn.sock, 0, @recv_timeout) do
      {:ok, data} -> {:ok, %{conn | buf: conn.buf <> data}}
      {:error, reason} -> {:error, {:recv, reason}}
    end
  end

  defp transport_send(conn, data), do: conn.transport.send(conn.sock, data)

  # ── response parsing ──────────────────────────────────────────────────────────

  # `* SEARCH 1 2 3` (possibly across several untagged lines).
  def parse_search(lines) do
    lines
    |> Enum.filter(&String.starts_with?(&1, "* SEARCH"))
    |> Enum.flat_map(fn line ->
      line
      |> String.replace_prefix("* SEARCH", "")
      |> String.split(~r/\s+/, trim: true)
      |> Enum.map(&Integer.parse/1)
      |> Enum.flat_map(fn
        {n, _} -> [n]
        :error -> []
      end)
    end)
  end

  # `* LIST (\HasNoChildren) "/" "INBOX"` -> {"INBOX", "/", ["\\HasNoChildren"]}.
  # A NIL (or empty-quoted) delimiter parses as nil: the mailbox can have no
  # hierarchy, so no subtree matching is possible against it.
  def parse_list(lines) do
    lines
    |> Enum.filter(&String.starts_with?(&1, "* LIST"))
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^\* LIST \(([^)]*)\) (?:"([^"]*)"|NIL) (.+)$/, line) do
        [_, flags, delim, name] ->
          [
            {unquote_str(String.trim(name)), delim_or_nil(delim),
             String.split(flags, ~r/\s+/, trim: true)}
          ]

        _ ->
          []
      end
    end)
  end

  defp delim_or_nil(""), do: nil
  defp delim_or_nil(d), do: d

  # Stitch the non-literal line fragments back together and pull per-message
  # metadata (UID/FLAGS/INTERNALDATE/RFC822.SIZE) + pair each `* n FETCH` with its
  # header literal (the FETCH order matches the literal order).
  def parse_fetch(%{lines: lines, literals: literals}) do
    joined = Enum.join(lines, " ")
    fetch_blocks = Regex.scan(~r/\* (\d+) FETCH /, joined) |> Enum.map(fn [_, n] -> n end)

    fetch_blocks
    |> Enum.with_index()
    |> Enum.map(fn {seq, idx} ->
      header_block = Enum.at(literals, idx, "")
      meta = fetch_meta(joined, seq)

      Map.merge(
        %{
          "seq" => String.to_integer(seq),
          "headers" => parse_headers(header_block)
        },
        meta
      )
    end)
  end

  defp fetch_meta(joined, seq) do
    %{}
    |> put_match("uid", Regex.run(~r/\* #{seq} FETCH \(.*?UID (\d+)/, joined))
    |> put_match("size", Regex.run(~r/\* #{seq} FETCH \(.*?RFC822\.SIZE (\d+)/, joined))
    |> put_flags(Regex.run(~r/\* #{seq} FETCH \(.*?FLAGS \(([^)]*)\)/, joined))
    |> put_internaldate(Regex.run(~r/\* #{seq} FETCH \(.*?INTERNALDATE "([^"]*)"/, joined))
  end

  defp put_match(map, _k, nil), do: map
  defp put_match(map, k, [_, v]), do: Map.put(map, k, String.to_integer(v))
  defp put_flags(map, nil), do: map

  defp put_flags(map, [_, flags]),
    do: Map.put(map, "flags", String.split(flags, ~r/\s+/, trim: true))

  defp put_internaldate(map, nil), do: map
  defp put_internaldate(map, [_, d]), do: Map.put(map, "internal_date", d)

  # Parse an RFC822 header block into a lowercased-key map, unfolding continuation
  # lines and decoding MIME encoded-words in the common header values.
  def parse_headers(block) do
    block
    |> unfold()
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] -> [{String.downcase(String.trim(k)), decode_words(String.trim(v))}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  # RFC822 folding: a line starting with whitespace continues the previous one.
  defp unfold(block) do
    block
    |> String.replace("\r\n", "\n")
    |> String.replace(~r/\n[ \t]+/, " ")
  end

  # Minimal RFC 2047 encoded-word decoding (=?charset?B/Q?text?=) for UTF-8/Latin-1.
  def decode_words(value) do
    Regex.replace(~r/=\?([^?]+)\?([BbQq])\?([^?]*)\?=/, value, fn _, _cs, enc, text ->
      case String.upcase(enc) do
        "B" ->
          case Base.decode64(text) do
            {:ok, bin} -> bin
            :error -> text
          end

        "Q" ->
          q_decode(text)

        _ ->
          text
      end
    end)
  end

  defp q_decode(text) do
    text
    |> String.replace("_", " ")
    |> then(fn s ->
      Regex.replace(~r/=([0-9A-Fa-f]{2})/, s, fn _, hex ->
        <<String.to_integer(hex, 16)>>
      end)
    end)
  end

  # ── BODYSTRUCTURE (vault-ingest attachment discovery) ─────────────────────────

  @doc """
  Parse an untagged BODYSTRUCTURE response into the flattened LEAF parts, each
  with its fetchable IMAP section number:

      %{"section" => "2", "type" => "application", "subtype" => "pdf",
        "params" => %{"name" => "scan.pdf"}, "encoding" => "base64",
        "size" => 12345, "disposition" => "attachment",
        "disposition_params" => %{"filename" => "scan.pdf"}}

  Multipart containers are walked, not returned; message/rfc822 parts are
  returned as leaves (attachments inside forwarded messages are out of scope).
  Filenames as IMAP literals (rare — servers quote them) fail the parse cleanly.
  """
  def parse_bodystructure(joined) do
    case :binary.match(joined, "BODYSTRUCTURE (") do
      {pos, len} ->
        rest = binary_part(joined, pos + len - 1, byte_size(joined) - pos - len + 1)

        case parse_value(rest) do
          {:ok, tree, _rest} when is_list(tree) -> {:ok, walk_structure(tree, [])}
          {:ok, _other, _rest} -> {:error, "unexpected BODYSTRUCTURE shape"}
          {:error, msg} -> {:error, msg}
        end

      :nomatch ->
        {:error, "no BODYSTRUCTURE in response"}
    end
  end

  # Recursive-descent parser for the IMAP parenthesized list: nested groups,
  # quoted strings (backslash escapes), NIL -> nil, integers, bare atoms.
  defp parse_value("(" <> rest), do: parse_group(skip_ws(rest), [])
  defp parse_value("\"" <> rest), do: parse_quoted(rest, [])
  defp parse_value(""), do: {:error, "unexpected end of structure"}
  defp parse_value(bin), do: parse_atom(bin, [])

  defp parse_group(")" <> rest, acc), do: {:ok, Enum.reverse(acc), rest}
  defp parse_group("", _acc), do: {:error, "unterminated group"}

  defp parse_group(bin, acc) do
    case parse_value(bin) do
      {:ok, val, rest} -> parse_group(skip_ws(rest), [val | acc])
      {:error, _} = err -> err
    end
  end

  defp parse_quoted("\\" <> <<c, rest::binary>>, acc), do: parse_quoted(rest, [<<c>> | acc])

  defp parse_quoted("\"" <> rest, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp parse_quoted("", _acc), do: {:error, "unterminated quoted string"}
  defp parse_quoted(<<c, rest::binary>>, acc), do: parse_quoted(rest, [<<c>> | acc])

  defp parse_atom(bin, acc) do
    case bin do
      <<c, rest::binary>> when c not in [?\s, ?(, ?), ?"] ->
        parse_atom(rest, [<<c>> | acc])

      rest ->
        atom = acc |> Enum.reverse() |> IO.iodata_to_binary()

        cond do
          atom == "" -> {:error, "empty token"}
          atom == "NIL" -> {:ok, nil, rest}
          atom =~ ~r/^\d+$/ -> {:ok, String.to_integer(atom), rest}
          true -> {:ok, atom, rest}
        end
    end
  end

  defp skip_ws(" " <> rest), do: skip_ws(rest)
  defp skip_ws(bin), do: bin

  # Multipart: ([part]+ "subtype" [extensions…]) — recurse with dotted sections.
  defp walk_structure([first | _] = group, path) when is_list(first) do
    {children, _rest} = Enum.split_while(group, &is_list/1)

    children
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {child, i} -> walk_structure(child, path ++ [i]) end)
  end

  # Leaf: (type subtype params id description encoding size [extensions…]).
  defp walk_structure([type, subtype, params, _id, _desc, encoding, size | rest], path)
       when is_binary(type) do
    {dispo, dispo_params} = find_disposition(rest)

    [
      %{
        "section" => if(path == [], do: "1", else: Enum.join(path, ".")),
        "type" => String.downcase(type),
        "subtype" => String.downcase(to_string(subtype || "")),
        "params" => param_map(params),
        "encoding" => String.downcase(to_string(encoding || "7bit")),
        "size" => if(is_integer(size), do: size, else: 0),
        "disposition" => dispo,
        "disposition_params" => dispo_params
      }
    ]
  end

  defp walk_structure(_other, _path), do: []

  # The disposition extension is exactly (dispo-string params-or-NIL); its
  # position after the 7 basic fields varies by part type, so scan for shape.
  defp find_disposition(rest) do
    rest
    |> Enum.find(fn
      [d, p] when is_binary(d) and (is_list(p) or is_nil(p)) -> true
      _ -> false
    end)
    |> case do
      [d, p] -> {String.downcase(d), param_map(p)}
      _ -> {nil, %{}}
    end
  end

  # ("name" "a.pdf" "charset" "utf-8") -> %{"name" => "a.pdf", …}, keys lowercased.
  defp param_map(params) when is_list(params) do
    params
    |> Enum.chunk_every(2)
    |> Enum.flat_map(fn
      [k, v] when is_binary(k) and is_binary(v) -> [{String.downcase(k), v}]
      _ -> []
    end)
    |> Map.new()
  end

  defp param_map(_), do: %{}

  @doc """
  The display filename of a parsed part: Content-Disposition filename first,
  then the Content-Type name param, RFC 2047 encoded-words decoded. nil when
  the part carries no name.
  """
  def part_filename(%{"disposition_params" => dp, "params" => p}) do
    case dp["filename"] || p["name"] do
      name when is_binary(name) and name != "" -> decode_words(name)
      _ -> nil
    end
  end

  @doc """
  Decode a MIME content-transfer-encoding. base64 tolerates line wrapping;
  quoted-printable handles soft breaks + =XX; identity encodings pass through.
  An unknown encoding passes through too (the vault's magic-byte sniff decides).
  """
  def decode_transfer(bytes, "base64") do
    case Base.decode64(String.replace(bytes, ~r/[\s\r\n]/, "")) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, "invalid base64 body"}
    end
  end

  def decode_transfer(bytes, "quoted-printable"), do: {:ok, qp_decode_binary(bytes)}
  def decode_transfer(bytes, _identity), do: {:ok, bytes}

  # QP for binary payloads: drop soft line breaks, decode =XX byte-wise.
  defp qp_decode_binary(bytes) do
    bytes
    |> String.replace(~r/=\r?\n/, "")
    |> then(fn s ->
      Regex.replace(~r/=([0-9A-Fa-f]{2})/, s, fn _, hex -> <<String.to_integer(hex, 16)>> end)
    end)
  end

  # ── helpers ───────────────────────────────────────────────────────────────────

  defp literal_size(line, max_response_bytes) do
    case Regex.run(~r/\{(\d+)\+?\}$/, line) do
      [_, digits] ->
        max_digits = max_response_bytes |> Integer.to_string() |> byte_size()

        if byte_size(digits) > max_digits do
          {:error,
           {:response_too_large, :literal, :declared_size_exceeds_limit, max_response_bytes}}
        else
          n = String.to_integer(digits)

          if n > max_response_bytes,
            do: {:error, {:response_too_large, :literal, n, max_response_bytes}},
            else: {:ok, n}
        end

      _ ->
        :none
    end
  end

  defp tagged?(line, tag), do: String.starts_with?(line, tag <> " ")

  defp status_atom(line, tag) do
    case line |> String.replace_prefix(tag <> " ", "") |> String.split(" ", parts: 2) do
      ["OK" | _] -> :ok
      ["NO" | _] -> :no
      ["BAD" | _] -> :bad
      _ -> :unknown
    end
  end

  defp next_tag(conn), do: "a" <> to_string(conn.tag)
  defp bump(conn), do: conn.tag + 1

  defp quote_str(s) do
    # Strip CR/LF FIRST: a mailbox/argument carrying "\r\n" could otherwise
    # terminate the current IMAP line and inject a second tagged command on the
    # authenticated session (command injection). Quoted strings never legitimately
    # contain CR/LF.
    escaped =
      s
      |> to_string()
      |> String.replace(["\r", "\n"], "")
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    ["\"", escaped, "\""]
  end

  defp unquote_str("\"" <> rest) do
    rest |> String.replace_suffix("\"", "") |> String.replace("\\\"", "\"")
  end

  defp unquote_str(s), do: s

  defp normalize_err({:ok, conn, %{status: status, status_line: line}}),
    do: {:error, {status, line, conn}}

  defp normalize_err(other), do: other

  @doc "IMAP client options from app env, or :not_configured (fail-closed)."
  def config do
    host = Application.get_env(:mcp, :email_imap_host)
    user = Application.get_env(:mcp, :email_imap_username)
    pass = Application.get_env(:mcp, :email_imap_password)

    if blank?(host) or blank?(user) or blank?(pass) do
      :not_configured
    else
      %{
        host: host,
        port: Application.get_env(:mcp, :email_imap_port, 993),
        username: user,
        password: pass
      }
    end
  end

  @doc false
  def max_line_bytes do
    case Application.get_env(:mcp, :email_imap_max_line_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_line_bytes
    end
  end

  @doc false
  def max_response_bytes do
    case Application.get_env(:mcp, :email_imap_max_response_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_response_bytes
    end
  end

  @doc false
  def max_response_lines do
    case Application.get_env(:mcp, :email_imap_max_response_lines) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_response_lines
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(v) when is_binary(v), do: false
  defp blank?(_), do: true
end
