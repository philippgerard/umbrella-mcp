defmodule McpWeb.Plugs.BodyParsers do
  @moduledoc """
  Endpoint-level body parsing with a per-path size override. An 8 MB cap is
  right for the JSON/OAuth surfaces, but the out-of-band document upload
  accepts files up to 50 MB (the vault ingest / OCR ceiling). Instead of
  widening the DoS surface of /mcp and /oauth, the raised limit is confined to
  exactly one path — and that path parses multipart ONLY (no oversized JSON
  bodies either). Every limit is explicit, because Plug's own defaults are lower.

  For multipart bodies Plug limits uploaded files, which it streams to disk,
  with `:file_length`, and the parts it keeps in memory with `:length`. The
  document path raises only the file limit.

  Plug decodes a JSON body larger than a sixteenth of its heap limit (in
  words) in a separate process with that limit, and answers 413 when decoding
  needs more. Its default of 4,000,000 words (32 MB, applied above 250 kB) is
  kept for every route except the two that legitimately take dense JSON close
  to the 8 MB length limit: `POST /health/apple/batches` and `/mcp`. Those
  decode with a 64,000,000-word limit, applied above 4 MB. Both are
  authenticated by `McpWeb.Plugs.PreBodyGate` before any body is read; other
  methods on the batch path are not, so they keep the default.
  """

  @upload_document "/upload-document"
  @upload_document_path_info ["upload-document"]
  @default_max_bytes 8_000_000
  # Form fields and part headers sent next to an uploaded document.
  @upload_fields_max_bytes 1_000_000
  # Eight words per body byte (512 MB at the length limit). Measured with bodies
  # just under 8 MB: the densest batch the Health wire schema allows needs under
  # 2 words per byte, a tool argument with many escaped characters about 5, and
  # non-Latin text written entirely as \uXXXX escapes about 7. A value that is
  # too small makes the companion quarantine a valid batch, so this leaves
  # room; a body built only from short escapes still exceeds it.
  @large_json_heap_words @default_max_bytes * 8
  @apple_series_max_bytes 1_000_000
  @apple_scan_status_max_bytes 16_000
  @scalable_completion_max_bytes 32_000

  @doc "Heap limit, in words, for decoding JSON on the Apple Health batch and `/mcp` routes."
  def large_json_heap_words, do: @large_json_heap_words

  @doc "Maximum parsed request-body bytes for a public path."
  def max_bytes(%Plug.Conn{path_info: @upload_document_path_info}),
    do: Mcp.Documents.max_bytes()

  def max_bytes(%Plug.Conn{
        path_info: ["health", "apple", "series", "chunks"]
      }),
      do: @apple_series_max_bytes

  def max_bytes(%Plug.Conn{path_info: ["health", "apple", "scan-status"]}),
    do: @apple_scan_status_max_bytes

  def max_bytes(%Plug.Conn{path_info: ["oauth", "scalable", "complete"]}),
    do: @scalable_completion_max_bytes

  def max_bytes(%Plug.Conn{path_info: ["crm", "chat-activity", "batches"]}),
    do: Mcp.Crm.ChatActivity.max_batch_bytes()

  def max_bytes(%Plug.Conn{path_info: ["crm", "chat-activity", "preflight"]}),
    do: Mcp.Crm.ChatActivity.max_preflight_bytes()

  def max_bytes(%Plug.Conn{path_info: ["crm", "chat-activity", "writer-lease"]}),
    do: Mcp.Crm.ChatActivity.max_writer_lease_bytes()

  def max_bytes(%Plug.Conn{}), do: @default_max_bytes
  def max_bytes(@upload_document), do: Mcp.Documents.max_bytes()
  def max_bytes("/health/apple/series/chunks"), do: @apple_series_max_bytes
  def max_bytes("/health/apple/scan-status"), do: @apple_scan_status_max_bytes
  def max_bytes("/oauth/scalable/complete"), do: @scalable_completion_max_bytes
  def max_bytes("/crm/chat-activity/batches"), do: Mcp.Crm.ChatActivity.max_batch_bytes()

  def max_bytes("/crm/chat-activity/preflight"),
    do: Mcp.Crm.ChatActivity.max_preflight_bytes()

  def max_bytes("/crm/chat-activity/writer-lease"),
    do: Mcp.Crm.ChatActivity.max_writer_lease_bytes()

  def max_bytes(_path), do: @default_max_bytes

  def init(_opts) do
    %{
      default:
        Plug.Parsers.init(
          parsers: [:urlencoded, :multipart, :json],
          pass: ["*/*"],
          length: @default_max_bytes,
          file_length: @default_max_bytes,
          json_decoder: Phoenix.json_library()
        ),
      large_json:
        Plug.Parsers.init(
          parsers: [:urlencoded, :multipart, :json],
          pass: ["*/*"],
          length: @default_max_bytes,
          file_length: @default_max_bytes,
          max_parse_heap_size: @large_json_heap_words,
          json_decoder: Phoenix.json_library()
        ),
      upload:
        Plug.Parsers.init(
          parsers: [:multipart],
          pass: ["*/*"],
          length: @upload_fields_max_bytes,
          file_length: max_bytes(@upload_document)
        ),
      apple_series:
        Plug.Parsers.init(
          parsers: [:json],
          pass: ["application/json"],
          length: @apple_series_max_bytes,
          json_decoder: Phoenix.json_library()
        ),
      beeper_chat:
        Plug.Parsers.init(
          parsers: [:json],
          pass: ["application/json"],
          length: Mcp.Crm.ChatActivity.max_batch_bytes(),
          json_decoder: Phoenix.json_library()
        ),
      beeper_preflight:
        Plug.Parsers.init(
          parsers: [:json],
          pass: ["application/json"],
          length: Mcp.Crm.ChatActivity.max_preflight_bytes(),
          json_decoder: Phoenix.json_library()
        ),
      beeper_writer_lease:
        Plug.Parsers.init(
          parsers: [:json],
          pass: ["application/json"],
          length: Mcp.Crm.ChatActivity.max_writer_lease_bytes(),
          json_decoder: Phoenix.json_library()
        ),
      scalable_completion:
        Plug.Parsers.init(
          parsers: [:urlencoded],
          pass: ["application/x-www-form-urlencoded"],
          length: @scalable_completion_max_bytes
        )
    }
  end

  def call(%Plug.Conn{path_info: @upload_document_path_info} = conn, %{upload: opts}),
    do: Plug.Parsers.call(conn, opts)

  def call(
        %Plug.Conn{
          path_info: ["health", "apple", "series", "chunks"]
        } = conn,
        %{apple_series: opts}
      ),
      do: Plug.Parsers.call(conn, opts)

  def call(
        %Plug.Conn{method: "POST", path_info: ["crm", "chat-activity", "batches"]} = conn,
        %{beeper_chat: opts}
      ),
      do: Plug.Parsers.call(conn, opts)

  def call(
        %Plug.Conn{method: "POST", path_info: ["crm", "chat-activity", "preflight"]} = conn,
        %{beeper_preflight: opts}
      ),
      do: Plug.Parsers.call(conn, opts)

  def call(
        %Plug.Conn{method: "POST", path_info: ["crm", "chat-activity", "writer-lease"]} = conn,
        %{beeper_writer_lease: opts}
      ),
      do: Plug.Parsers.call(conn, opts)

  def call(
        %Plug.Conn{method: "POST", path_info: ["oauth", "scalable", "complete"]} = conn,
        %{scalable_completion: opts}
      ),
      do: Plug.Parsers.call(conn, opts)

  def call(
        %Plug.Conn{path_info: ["crm", "chat-activity", "batches"]} = conn,
        _opts
      ),
      do: conn

  def call(
        %Plug.Conn{path_info: ["crm", "chat-activity", "preflight"]} = conn,
        _opts
      ),
      do: conn

  def call(
        %Plug.Conn{path_info: ["crm", "chat-activity", "writer-lease"]} = conn,
        _opts
      ),
      do: conn

  # POST only: the gate authenticates no other method on this path.
  def call(
        %Plug.Conn{method: "POST", path_info: ["health", "apple", "batches"]} = conn,
        %{large_json: opts}
      ),
      do: Plug.Parsers.call(conn, opts)

  def call(%Plug.Conn{path_info: ["mcp" | _rest]} = conn, %{large_json: opts}),
    do: Plug.Parsers.call(conn, opts)

  def call(conn, %{default: opts}), do: Plug.Parsers.call(conn, opts)
end
