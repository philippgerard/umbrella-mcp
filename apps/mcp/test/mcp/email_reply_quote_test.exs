defmodule Mcp.Email.ReplyQuoteFakeTransport do
  @moduledoc false
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts) do
    bytes = Application.get_env(:mcp, :email_reply_quote_fake_bytes, "")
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
    Application.put_env(:mcp, :email_reply_quote_sent, sent)
    Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.Email.ReplyQuoteTest do
  use ExUnit.Case, async: false

  alias Mcp.Email

  @env_keys [
    :email_imap_transport,
    :email_imap_host,
    :email_imap_username,
    :email_imap_password,
    :email_imap_max_response_bytes,
    :email_from,
    :email_drafts_mailbox,
    :email_read_mailbox,
    :email_reply_quote_fake_bytes,
    :email_reply_quote_sent
  ]

  setup do
    original_env =
      Map.new(@env_keys, fn key ->
        {key, Application.fetch_env(:mcp, key)}
      end)

    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.ReplyQuoteFakeTransport)
    Application.put_env(:mcp, :email_imap_host, "imap.example.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.test")
    Application.put_env(:mcp, :email_imap_password, "password")
    Application.put_env(:mcp, :email_from, "owner@example.test")
    Application.put_env(:mcp, :email_drafts_mailbox, "Drafts")
    Application.delete_env(:mcp, :email_read_mailbox)
    Application.delete_env(:mcp, :email_imap_max_response_bytes)

    on_exit(fn ->
      Enum.each(original_env, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)
    end)

    :ok
  end

  test "reply quoting fetches only the bounded text part and never a huge attachment" do
    body =
      "The private code is 123456.\r\n" <>
        String.duplicate("a", 10_000) <> "AFTER_QUOTE_LIMIT"

    attachment_size = 200 * 1024 * 1024

    structure =
      ~s|(("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(body)} 250 NIL NIL NIL NIL)("application" "pdf" ("name" "huge.pdf") NIL NIL "base64" #{attachment_size} NIL ("attachment" ("filename" "huge.pdf")) NIL NIL) "mixed" NIL NIL NIL NIL)|

    put_stream(reply_base_stream() <> successful_quote_stream(structure, body))

    assert {:ok, result} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "body" => "My reply."
             })

    assert result["status"] == "saved"
    assert result["subject"] == "Re: Project update"
    assert result["to"] == ["alice@example.test"]

    assert wire() =~ "BODYSTRUCTURE"
    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    refute wire() =~ "BODY.PEEK[2]"
    refute wire() =~ "BODY.PEEK[TEXT]"
    assert wire() =~ "The private code is 123456."
    refute wire() =~ "AFTER_QUOTE_LIMIT"
  end

  test "malformed BODYSTRUCTURE aborts before APPEND and offers the explicit no-quote retry" do
    put_stream(
      reply_base_stream() <>
        ~s|* 5 FETCH (BODYSTRUCTURE ("text"\r\na3 OK FETCH completed\r\n|
    )

    assert {:error, message} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "body" => "My reply."
             })

    assert message =~ "draft was not saved"
    assert message =~ "quote_original=false"
    assert wire() =~ "BODYSTRUCTURE"
    refute wire() =~ "BODY.PEEK[1]"
    refute wire() =~ "BODY.PEEK[TEXT]"
    refute wire() =~ "APPEND"
  end

  test "attachment-only MIME fails instead of silently saving without the requested quote" do
    structure =
      ~s|("application" "pdf" ("name" "only-attachment.pdf") NIL NIL "base64" 209715200 NIL ("attachment" ("filename" "only-attachment.pdf")) NIL NIL)|

    put_stream(
      reply_base_stream() <>
        "* 5 FETCH (BODYSTRUCTURE #{structure})\r\na3 OK FETCH completed\r\n" <>
        "+ Ready for draft\r\na4 OK [APPENDUID 1 9] APPEND completed\r\n"
    )

    assert {:error, message} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "body" => "My reply."
             })

    assert message =~ "draft was not saved"
    assert message =~ "quote_original=false"
    assert wire() =~ "BODYSTRUCTURE"
    refute wire() =~ "BODY.PEEK[1]"
    refute wire() =~ "BODY.PEEK[TEXT]"
    refute wire() =~ "APPEND"
  end

  test "a whitespace-only text leaf is not treated as a usable requested quote" do
    body = " \r\n\t"

    structure =
      ~s|("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(body)} 2 NIL NIL NIL NIL)|

    put_stream(reply_base_stream() <> successful_quote_stream(structure, body))

    assert {:error, message} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "body" => "My reply."
             })

    assert message =~ "draft was not saved"
    assert message =~ "quote_original=false"
    assert wire() =~ "BODY.PEEK[1]<0.262144>"
    refute wire() =~ "APPEND"
  end

  test "over-limit BODYSTRUCTURE aborts without reusing the session for APPEND" do
    Application.put_env(:mcp, :email_imap_max_response_bytes, 512)
    oversized_filename = String.duplicate("a", 2_000) <> ".pdf"

    structure =
      ~s|("application" "pdf" ("name" "#{oversized_filename}") NIL NIL "base64" 10 NIL ("attachment" ("filename" "#{oversized_filename}")) NIL NIL)|

    put_stream(
      reply_base_stream() <>
        "* 5 FETCH (BODYSTRUCTURE #{structure})\r\na3 OK FETCH completed\r\n"
    )

    assert {:error, message} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "body" => "My reply."
             })

    assert message =~ "draft was not saved"
    assert message =~ "quote_original=false"
    assert wire() =~ "BODYSTRUCTURE"
    refute wire() =~ "BODY.PEEK[1]"
    refute wire() =~ "BODY.PEEK[TEXT]"
    refute wire() =~ "APPEND"
  end

  test "quote_original=false preserves reply threading without any MIME body read" do
    put_stream(
      reply_base_stream() <>
        "+ Ready for draft\r\na3 OK [APPENDUID 1 9] APPEND completed\r\n"
    )

    assert {:ok, result} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "quote_original" => false,
               "body" => "My reply."
             })

    assert result["status"] == "saved"
    assert result["in_reply_to"] == "<original@example.test>"
    refute wire() =~ "BODYSTRUCTURE"
    refute wire() =~ "BODY.PEEK[1]"
    refute wire() =~ "BODY.PEEK[TEXT]"
    assert wire() =~ "APPEND"
  end

  defp put_stream(bytes) do
    Application.delete_env(:mcp, :email_reply_quote_sent)
    Application.put_env(:mcp, :email_reply_quote_fake_bytes, bytes)
  end

  defp wire, do: Application.get_env(:mcp, :email_reply_quote_sent, "")

  defp reply_base_stream do
    header =
      "Message-ID: <original@example.test>\r\n" <>
        "References: <root@example.test>\r\n" <>
        "Subject: Project update\r\n" <>
        "From: Alice <alice@example.test>\r\n" <>
        "Date: Tue, 29 Jul 2026 12:00:00 +0000\r\n\r\n"

    "* OK ready\r\n" <>
      "a0 OK LOGIN completed\r\n" <>
      "* 5 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
      ~s|* 5 FETCH (UID 205 FLAGS () INTERNALDATE "29-Jul-2026 12:00:00 +0000" RFC822.SIZE 999 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(header)}}\r\n| <>
      header <>
      ")\r\na2 OK FETCH completed\r\n"
  end

  defp successful_quote_stream(structure, body) do
    "* 5 FETCH (BODYSTRUCTURE #{structure})\r\na3 OK FETCH completed\r\n" <>
      "* 5 FETCH (BODY[1]<0> {#{byte_size(body)}}\r\n" <>
      body <>
      ")\r\na4 OK FETCH completed\r\n" <>
      "+ Ready for draft\r\na5 OK [APPENDUID 1 9] APPEND completed\r\n"
  end
end
