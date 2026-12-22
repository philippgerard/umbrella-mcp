defmodule Mcp.Email.FakeImapTransport do
  @moduledoc false
  # Replays a canned server byte stream (set via :email_imap_fake_bytes) in small
  # chunks, so the literal-aware framing must reassemble across recvs. Ignores what
  # the client sends — the canned stream is authored with matching tags.
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts) do
    bytes = Application.get_env(:mcp, :email_imap_fake_bytes, "")
    Agent.start_link(fn -> bytes end)
  end

  @impl true
  def send(_sock, _data), do: :ok

  @impl true
  def recv(sock, _len, _timeout) do
    Agent.get_and_update(sock, fn
      "" ->
        {{:error, :closed}, ""}

      buf ->
        take = min(48, byte_size(buf))
        <<chunk::binary-size(^take), rest::binary>> = buf
        {{:ok, chunk}, rest}
    end)
  end

  @impl true
  def close(sock) do
    if Process.alive?(sock), do: Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.Email.ImapTest do
  use ExUnit.Case, async: false

  alias Mcp.Email.Imap

  setup do
    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.FakeImapTransport)
    Application.put_env(:mcp, :email_imap_host, "imap.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.com")
    Application.put_env(:mcp, :email_imap_password, "pw")

    on_exit(fn ->
      for k <- [
            :email_imap_transport,
            :email_imap_host,
            :email_imap_username,
            :email_imap_password,
            :email_imap_fake_bytes,
            :email_imap_max_line_bytes,
            :email_imap_max_response_bytes,
            :email_imap_max_response_lines
          ],
          do: Application.delete_env(:mcp, k)
    end)

    :ok
  end

  # ── pure parsers ──────────────────────────────────────────────────────────────

  describe "parsers" do
    test "parse_search collects sequence numbers" do
      assert Imap.parse_search(["* SEARCH 1 2 3", "a2 OK SEARCH"]) == [1, 2, 3]
      assert Imap.parse_search(["* SEARCH", "a2 OK"]) == []
    end

    test "parse_list extracts mailbox names with delimiter and flags" do
      lines = [
        ~s|* LIST (\\HasNoChildren) "/" "INBOX"|,
        ~s|* LIST (\\Noselect \\HasChildren) "/" "Archive"|,
        "a1 OK LIST"
      ]

      assert Imap.parse_list(lines) == [
               {"INBOX", "/", ["\\HasNoChildren"]},
               {"Archive", "/", ["\\Noselect", "\\HasChildren"]}
             ]
    end

    test "parse_headers unfolds and lowercases keys" do
      block = "From: a@b.example\r\nSubject: Hello\r\n there\r\nDate: today\r\n\r\n"
      h = Imap.parse_headers(block)
      assert h["from"] == "a@b.example"
      assert h["subject"] == "Hello there"
      assert h["date"] == "today"
    end

    test "decode_words handles B and Q encoded-words" do
      assert Imap.decode_words("=?UTF-8?B?SGVsbG8=?=") == "Hello"
      assert Imap.decode_words("=?UTF-8?Q?H=C3=A9llo?=") == "Héllo"
      assert Imap.decode_words("plain text") == "plain text"
    end

    test "parse_fetch pairs each FETCH with its header literal + metadata" do
      h1 = "From: Alice <alice@trusted.example>\r\nSubject: Hi\r\n\r\n"

      resp = %{
        lines: [
          ~s|* 1 FETCH (UID 101 FLAGS (\\Seen) INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE 1024 BODY[HEADER.FIELDS (FROM SUBJECT)] {#{byte_size(h1)}}|,
          ")",
          "a3 OK FETCH"
        ],
        literals: [h1]
      }

      [msg] = Imap.parse_fetch(resp)
      assert msg["seq"] == 1
      assert msg["uid"] == 101
      assert msg["size"] == 1024
      assert msg["flags"] == ["\\Seen"]
      assert msg["headers"]["from"] == "Alice <alice@trusted.example>"
      assert msg["headers"]["subject"] == "Hi"
    end
  end

  # ── end-to-end through the fake transport (framing + literals) ─────────────────

  describe "Mcp.Email read via IMAP (fake transport)" do
    test "list_messages parses recent headers, newest first" do
      Application.put_env(:mcp, :email_imap_fake_bytes, list_messages_stream())

      assert {:ok, %{"messages" => msgs, "mailbox" => "INBOX"}} =
               Mcp.Email.list_messages(%{"mailbox" => "INBOX"})

      assert length(msgs) == 2
      # newest (seq 3) first
      assert hd(msgs)["seq"] == 3
      assert hd(msgs)["subject"] == "Second"
      assert List.last(msgs)["from"] == "Alice <alice@trusted.example>"
    end

    test "get_message redacts secrets in the body" do
      Application.put_env(:mcp, :email_imap_fake_bytes, get_message_stream())

      assert {:ok, %{"message" => m}} = Mcp.Email.get_message(%{"seq" => 2})
      assert m["subject"] == "Code"
      refute m["body"] =~ "123456"
      assert m["body"] =~ "[redacted-code]"
    end

    test "list_mailboxes returns folder names" do
      Application.put_env(
        :mcp,
        :email_imap_fake_bytes,
        "* OK ready\r\na0 OK LOGIN\r\n" <>
          ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\n* LIST (\\HasNoChildren) "/" "Sent"\r\na1 OK LIST\r\n|
      )

      assert {:ok, %{"mailboxes" => ["INBOX", "Sent"]}} = Mcp.Email.list_mailboxes()
    end

    test "save_draft APPENDs and reports saved" do
      stream =
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "+ OK\r\n" <>
          "a1 OK [APPENDUID 1 5] APPEND completed\r\n"

      Application.put_env(:mcp, :email_imap_fake_bytes, stream)

      assert {:ok, %{"status" => "saved", "subject" => "Note"}} =
               Mcp.Email.save_draft(%{
                 "to" => ["x@trusted.example"],
                 "subject" => "Note",
                 "body" => "hi"
               })
    end

    test "save_draft reply threads, defaults the Re: subject, and quotes the original" do
      hblock =
        "Message-ID: <orig-99@trusted.example>\r\n" <>
          "References: <root-1@trusted.example>\r\n" <>
          "Subject: Project update\r\n" <>
          "From: Alice <alice@trusted.example>\r\n" <>
          "Date: Sat, 21 Jun 2026 10:00:00 +0000\r\n\r\n"

      obody = "Original line one.\r\nOriginal line two.\r\n"

      stream =
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 7 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          ~s|* 5 FETCH (UID 105 FLAGS () INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE 100 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(hblock)}}\r\n| <>
          hblock <>
          ")\r\na2 OK FETCH completed\r\n" <>
          ~s|* 5 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(obody)} 2 NIL NIL NIL NIL))\r\na3 OK FETCH completed\r\n| <>
          ~s|* 5 FETCH (BODY[1]<0> {#{byte_size(obody)}}\r\n| <>
          obody <>
          ")\r\na4 OK FETCH completed\r\n" <>
          "+ OK\r\na5 OK [APPENDUID 1 9] APPEND completed\r\n"

      Application.put_env(:mcp, :email_imap_fake_bytes, stream)

      assert {:ok, res} = Mcp.Email.save_draft(%{"reply_to_seq" => 5, "body" => "Sounds good."})
      assert res["status"] == "saved"
      assert res["subject"] == "Re: Project update"
      assert res["in_reply_to"] == "<orig-99@trusted.example>"
      # no explicit "to" ⇒ addressed back to the original sender
      assert res["to"] == ["alice@trusted.example"]
    end

    test "fails clearly when IMAP is not configured" do
      Application.delete_env(:mcp, :email_imap_host)
      assert {:error, msg} = Mcp.Email.list_messages(%{})
      assert msg =~ "not configured"
    end
  end

  describe "bounded response framing" do
    test "rejects an unterminated server line as soon as the line budget is exceeded" do
      Application.put_env(:mcp, :email_imap_max_line_bytes, 32)
      conn = fake_conn("* " <> String.duplicate("x", 31))

      assert {:error, {:response_too_large, :line, 33, 32}} =
               Imap.list_mailboxes(conn)

      :ok = conn.transport.close(conn.sock)
    end

    test "preserves a tagged response exactly at the line ceiling" do
      Application.put_env(:mcp, :email_imap_max_line_bytes, 32)
      conn = fake_conn("a0 OK " <> String.duplicate("x", 26) <> "\r\n")

      assert {:ok, _conn, []} = Imap.list_mailboxes(conn)

      :ok = conn.transport.close(conn.sock)
    end

    test "rejects an oversized literal declaration before reading its bytes" do
      Application.put_env(:mcp, :email_imap_max_response_bytes, 64)
      conn = fake_conn("* 1 FETCH (BODY[TEXT] {65}\r\n")

      assert {:error, {:response_too_large, :literal, 65, 64}} =
               Imap.fetch_text(conn, 1)

      :ok = conn.transport.close(conn.sock)
    end

    test "rejects a literal that would exceed the aggregate command-response budget" do
      Application.put_env(:mcp, :email_imap_max_response_bytes, 64)
      conn = fake_conn("* 1 FETCH (BODY[TEXT] {40}\r\n" <> String.duplicate("x", 40))

      assert {:error, {:response_too_large, :response, size, 64}} =
               Imap.fetch_text(conn, 1)

      assert size > 64
      :ok = conn.transport.close(conn.sock)
    end

    test "a part preview rejects multiple literals whose sum exceeds its local ceiling" do
      conn =
        fake_conn(
          "* 1 FETCH (BODY[1]<0> {4}\r\nabcd)\r\n" <>
            "* 2 FETCH (BODY[1]<0> {4}\r\nefgh)\r\na0 OK FETCH completed\r\n"
        )

      assert {:error, {:response_too_large, :literal_total, 8, 5}} =
               Imap.fetch_part_preview(conn, 1, "1", 5)

      :ok = conn.transport.close(conn.sock)
    end

    test "rejects excessive tiny response lines before list overhead dominates the byte budget" do
      Application.put_env(:mcp, :email_imap_max_response_lines, 2)
      conn = fake_conn("* OK one\r\n* OK two\r\n* OK three\r\n")

      assert {:error, {:response_too_large, :lines, 3, 2}} =
               Imap.list_mailboxes(conn)

      :ok = conn.transport.close(conn.sock)
    end

    test "preserves a normal literal response within the line and aggregate budgets" do
      Application.put_env(:mcp, :email_imap_max_line_bytes, 64)
      Application.put_env(:mcp, :email_imap_max_response_bytes, 128)
      conn = fake_conn("* 1 FETCH (BODY[TEXT] {5}\r\nhello)\r\na0 OK FETCH completed\r\n")

      assert {:ok, _conn, "hello"} = Imap.fetch_text(conn, 1)

      :ok = conn.transport.close(conn.sock)
    end
  end

  describe "build_mime threading headers" do
    test "emits In-Reply-To/References when present, omits them otherwise" do
      base = %{
        "from" => "owner@example.com",
        "to" => ["a@x.example"],
        "subject" => "Re: Hi",
        "body" => "ok",
        "date" => "Sat, 21 Jun 2026 10:00:00 +0000",
        "message_id" => "<new@example.com>"
      }

      plain = Mcp.Email.Smtp.build_mime(base)
      refute plain =~ "In-Reply-To:"
      refute plain =~ "References:"

      threaded =
        Mcp.Email.Smtp.build_mime(
          Map.merge(base, %{
            "in_reply_to" => "<orig@x.example>",
            "references" => "<root@x.example> <orig@x.example>"
          })
        )

      assert threaded =~ "In-Reply-To: <orig@x.example>"
      assert threaded =~ "References: <root@x.example> <orig@x.example>"
    end
  end

  # ── canned server streams ──────────────────────────────────────────────────────

  defp fetch_response(seq, uid, flags, size, hblock) do
    ~s|* #{seq} FETCH (UID #{uid} FLAGS (#{flags}) INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE #{size} BODY[HEADER.FIELDS (FROM TO SUBJECT DATE)] {#{byte_size(hblock)}}\r\n| <>
      hblock <> ")\r\n"
  end

  defp list_messages_stream do
    h1 = "From: Alice <alice@trusted.example>\r\nSubject: First\r\n\r\n"
    h3 = "From: Bob <bob@trusted.example>\r\nSubject: Second\r\n\r\n"

    "* OK ready\r\n" <>
      "a0 OK LOGIN completed\r\n" <>
      "* 3 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
      "* SEARCH 1 3\r\na2 OK SEARCH completed\r\n" <>
      fetch_response(1, 101, "\\Seen", 1024, h1) <>
      fetch_response(3, 103, "", 2048, h3) <>
      "a3 OK FETCH completed\r\n"
  end

  defp get_message_stream do
    hdr = "From: Bank <noreply@trusted.example>\r\nSubject: Code\r\n\r\n"
    body = "Your one-time code is 123456 please use it.\r\n"

    "* OK ready\r\n" <>
      "a0 OK LOGIN completed\r\n" <>
      "* 5 EXISTS\r\na1 OK EXAMINE completed\r\n" <>
      fetch_response(2, 102, "\\Seen", 512, hdr) <>
      "a2 OK FETCH completed\r\n" <>
      ~s|* 2 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(body)} 1 NIL NIL NIL NIL))\r\na3 OK FETCH completed\r\n| <>
      ~s|* 2 FETCH (BODY[1]<0> {#{byte_size(body)}}\r\n| <>
      body <> ")\r\na4 OK FETCH completed\r\n"
  end

  defp fake_conn(bytes) do
    Application.put_env(:mcp, :email_imap_fake_bytes, bytes)
    {:ok, sock} = Mcp.Email.FakeImapTransport.connect(~c"imap.test", 993, [])
    %Imap{transport: Mcp.Email.FakeImapTransport, sock: sock}
  end
end
