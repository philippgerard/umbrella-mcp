defmodule Mcp.Email.MimeReadFakeTransport do
  @moduledoc false
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts) do
    bytes = Application.get_env(:mcp, :email_mime_read_fake_bytes, "")
    Agent.start_link(fn -> %{bytes: bytes, sent: []} end)
  end

  @impl true
  def send(sock, data) do
    Agent.update(sock, fn state ->
      %{state | sent: [IO.iodata_to_binary(data) | state.sent]}
    end)

    :ok
  end

  @impl true
  def recv(sock, _len, _timeout) do
    Agent.get_and_update(sock, fn
      %{bytes: ""} = state ->
        {{:error, :closed}, state}

      %{bytes: bytes} = state ->
        count = min(97, byte_size(bytes))
        <<chunk::binary-size(^count), rest::binary>> = bytes
        {{:ok, chunk}, %{state | bytes: rest}}
    end)
  end

  @impl true
  def close(sock) do
    sent = Agent.get(sock, &(&1.sent |> Enum.reverse() |> Enum.join()))
    Application.put_env(:mcp, :email_mime_read_sent, sent)
    Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.Email.MimeReadTest do
  use ExUnit.Case, async: false

  alias Mcp.Email
  alias Mcp.Email.Imap

  @env_keys [
    :email_imap_transport,
    :email_imap_host,
    :email_imap_username,
    :email_imap_password,
    :email_imap_max_response_bytes,
    :email_mime_read_fake_bytes,
    :email_mime_read_sent
  ]

  setup do
    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.MimeReadFakeTransport)
    Application.put_env(:mcp, :email_imap_host, "imap.example.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.test")
    Application.put_env(:mcp, :email_imap_password, "password")
    Application.delete_env(:mcp, :email_imap_max_response_bytes)

    on_exit(fn -> Enum.each(@env_keys, &Application.delete_env(:mcp, &1)) end)
    :ok
  end

  test "keeps the legacy body shape while adding complete MIME metadata" do
    body = "Hello from the bounded part reader."
    put_stream(message_stream(single_text_structure(body), [{1, body}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})

    assert message["from"] == "Alice <alice@example.test>"
    assert message["subject"] == "Project update"
    assert message["body"] == body
    assert message["body_content_type"] == "text/plain"
    assert message["content_complete"] == true
    assert message["omissions"] == []
    assert message["attachments"] == []
    assert message["attachments_complete"] == true

    assert wire() =~ "BODYSTRUCTURE"
    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    refute wire() =~ "BODY.PEEK[TEXT]"
  end

  test "an oversized attachment cannot hide the normal message body" do
    body = "The report is attached."
    attachment_size = 90 * 1024 * 1024

    structure =
      ~s|(("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(body)} 1 NIL NIL NIL NIL)("application" "pdf" ("name" "large-report.pdf") NIL NIL "base64" #{attachment_size} NIL ("attachment" ("filename" "large-report.pdf")) NIL NIL) "mixed" NIL NIL NIL NIL)|

    put_stream(message_stream(structure, [{1, body}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == body
    assert message["content_complete"] == true

    assert [
             %{
               "part_id" => "2",
               "filename" => "large-report.pdf",
               "content_type" => "application/pdf",
               "declared_size" => ^attachment_size,
               "available" => false,
               "reason" => "over_limit"
             } = attachment
           ] = message["attachments"]

    assert attachment["disposition"] == "attachment"
    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    refute wire() =~ "BODY.PEEK[2]"
    refute wire() =~ "large-report.pdf"
  end

  test "multipart alternative prefers plain text and does not fetch the HTML representation" do
    plain = "Readable text"
    html = "<p>Readable <strong>text</strong></p>"

    structure =
      ~s|(("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(plain)} 1 NIL NIL NIL NIL)("text" "html" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(html)} 1 NIL NIL NIL NIL) "alternative" NIL NIL NIL NIL)|

    put_stream(message_stream(structure, [{1, plain}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == plain
    assert message["body_content_type"] == "text/plain"
    assert message["content_complete"] == true
    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    refute wire() =~ "BODY.PEEK[2]"
  end

  test "an incomplete unlabeled plain leaf cannot hide a complete HTML representation" do
    plain_preview = "Beginning of an oversized unlabeled plain leaf."
    html = "<p>The usable message body.</p>"

    structure =
      ~s|(("text" "plain" ("charset" "utf-8") NIL NIL "7bit" 2000000 50000 NIL NIL NIL NIL)("text" "html" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(html)} 1 NIL NIL NIL NIL) "alternative" NIL NIL NIL NIL)|

    put_stream(message_stream(structure, [{1, plain_preview}, {2, html}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == html
    assert message["body_content_type"] == "text/html"
    assert message["content_complete"] == false
    assert message["attachments"] == []

    assert message["omissions"] == [
             %{
               "kind" => "body",
               "part_id" => "1",
               "reason" => "truncated_at_read_limit"
             }
           ]

    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    assert wire() =~ "BODY.PEEK[2]<0.262144>"
    refute wire() =~ "BODY.PEEK[TEXT]"
  end

  test "an empty preferred plain leaf falls through to a usable HTML representation" do
    plain = "  \r\n"
    html = "<p>The non-empty message body.</p>"

    structure =
      ~s|(("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(plain)} 1 NIL NIL NIL NIL)("text" "html" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(html)} 1 NIL NIL NIL NIL) "alternative" NIL NIL NIL NIL)|

    put_stream(message_stream(structure, [{1, plain}, {2, html}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == html
    assert message["body_content_type"] == "text/html"
    assert message["content_complete"] == false

    assert message["omissions"] == [
             %{
               "kind" => "body",
               "part_id" => "1",
               "reason" => "empty_text_part"
             }
           ]

    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    assert wire() =~ "BODY.PEEK[2]<0.262144>"
  end

  test "falls back to a transfer-decoded HTML body when plain text is absent" do
    html = "<p>Hello from <strong>HTML</strong>.</p>"
    encoded = Base.encode64(html)

    structure =
      ~s|("text" "html" ("charset" "utf-8") NIL NIL "base64" #{byte_size(encoded)} 1 NIL NIL NIL NIL)|

    put_stream(message_stream(structure, [{1, encoded}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == html
    assert message["body_content_type"] == "text/html"
    assert message["content_complete"] == true
  end

  test "an oversized text part returns only a bounded preview and declares the omission" do
    preview = "Beginning of a very large body."
    declared_size = 2_000_000

    structure =
      ~s|("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{declared_size} 50000 NIL NIL NIL NIL)|

    put_stream(message_stream(structure, [{1, preview}]))

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == preview
    assert message["content_complete"] == false

    assert message["omissions"] == [
             %{
               "kind" => "body",
               "part_id" => "1",
               "reason" => "truncated_at_read_limit"
             }
           ]

    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    refute wire() =~ "BODY.PEEK[TEXT]"
  end

  test "a malformed MIME structure returns headers with explicit incompleteness" do
    put_stream(base_stream() <> ~s|* 2 FETCH (BODYSTRUCTURE ("text"\r\na3 OK FETCH completed\r\n|)

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["subject"] == "Project update"
    assert message["body"] == ""
    assert message["content_complete"] == false
    assert message["attachments_complete"] == false
    assert message["omissions"] == [%{"kind" => "body", "reason" => "bodystructure_invalid"}]
    refute wire() =~ "BODY.PEEK[TEXT]"
  end

  test "a provider BODYSTRUCTURE rejection returns headers with explicit incompleteness" do
    put_stream(base_stream() <> "a3 NO FETCH bodystructure unavailable\r\n")

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["body"] == ""
    assert message["content_complete"] == false
    assert message["attachments_complete"] == false

    assert message["omissions"] == [
             %{"kind" => "body", "reason" => "bodystructure_unavailable"}
           ]

    refute wire() =~ "BODY.PEEK[TEXT]"
  end

  test "an oversized BODYSTRUCTURE returns headers with explicit incompleteness" do
    Application.put_env(:mcp, :email_imap_max_response_bytes, 1_024)
    oversized_filename = String.duplicate("a", 2_000) <> ".pdf"

    structure =
      ~s|("application" "pdf" ("name" "#{oversized_filename}") NIL NIL "base64" 10 NIL ("attachment" ("filename" "#{oversized_filename}")) NIL NIL)|

    put_stream(
      base_stream() <>
        "* 2 FETCH (BODYSTRUCTURE #{structure})\r\na3 OK FETCH completed\r\n"
    )

    assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
    assert message["subject"] == "Project update"
    assert message["body"] == ""
    assert message["content_complete"] == false
    assert message["attachments_complete"] == false

    assert message["omissions"] == [
             %{"kind" => "body", "reason" => "bodystructure_over_limit"}
           ]

    refute wire() =~ "BODY.PEEK[TEXT]"
  end

  test "the preview primitive rejects a server literal above its local ceiling" do
    put_stream("* 1 FETCH (BODY[1]<0> {6}\r\n")
    {:ok, sock} = Mcp.Email.MimeReadFakeTransport.connect(~c"imap.example.test", 993, [])
    conn = %Imap{transport: Mcp.Email.MimeReadFakeTransport, sock: sock}

    assert {:error, {:response_too_large, :literal, 6, 5}} =
             Imap.fetch_part_preview(conn, 1, "1", 5)

    :ok = conn.transport.close(conn.sock)
    assert wire() =~ "BODY.PEEK[1]<0.5>"
  end

  defp put_stream(bytes) do
    Application.delete_env(:mcp, :email_mime_read_sent)
    Application.put_env(:mcp, :email_mime_read_fake_bytes, bytes)
  end

  defp wire, do: Application.get_env(:mcp, :email_mime_read_sent, "")

  defp base_stream do
    header =
      "From: Alice <alice@example.test>\r\n" <>
        "To: Owner <owner@example.test>\r\n" <>
        "Subject: Project update\r\n" <>
        "Date: Tue, 29 Jul 2026 12:00:00 +0000\r\n\r\n"

    "* OK ready\r\n" <>
      "a0 OK LOGIN completed\r\n" <>
      "* 2 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
      ~s|* 2 FETCH (UID 202 FLAGS (\\Seen) INTERNALDATE "29-Jul-2026 12:00:00 +0000" RFC822.SIZE 999 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(header)}}\r\n| <>
      header <>
      ")\r\na2 OK FETCH completed\r\n"
  end

  defp message_stream(structure, part_responses) do
    base_stream() <>
      "* 2 FETCH (BODYSTRUCTURE #{structure})\r\na3 OK FETCH completed\r\n" <>
      (part_responses
       |> Enum.with_index(4)
       |> Enum.map_join(fn {{section, body}, tag} ->
         "* 2 FETCH (BODY[#{section}]<0> {#{byte_size(body)}}\r\n" <>
           body <> ")\r\na#{tag} OK FETCH completed\r\n"
       end))
  end

  defp single_text_structure(body) do
    ~s|("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(body)} 1 NIL NIL NIL NIL)|
  end
end
