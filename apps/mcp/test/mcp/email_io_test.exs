defmodule Mcp.Email.IoFakeImapTransport do
  @moduledoc false
  # Replays a canned server byte stream (:email_imap_fake_bytes) in small chunks so
  # the literal-aware framing must reassemble across recvs. Ignores client writes —
  # the stream is authored with matching tags.
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts) do
    Agent.start_link(fn -> Application.get_env(:mcp, :email_imap_fake_bytes, "") end)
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

defmodule Mcp.Email.IoTest do
  @moduledoc """
  Read/draft (IMAP) + transmit (SMTP) coverage over the existing injection seams
  (:email_imap_transport / :email_smtp_sender). Exercises the error branches the
  send-safety + framing tests miss: login/search/fetch/append failures, bodiless +
  empty results, search_messages, seq/query validation, and transmit guards.
  """
  use ExUnit.Case, async: false

  alias Mcp.Email
  alias Mcp.Email.Imap

  @imap_keys [
    :email_imap_transport,
    :email_imap_host,
    :email_imap_username,
    :email_imap_password,
    :email_imap_fake_bytes
  ]

  setup do
    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.IoFakeImapTransport)
    Application.put_env(:mcp, :email_imap_host, "imap.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.com")
    Application.put_env(:mcp, :email_imap_password, "pw")

    on_exit(fn -> for k <- @imap_keys, do: Application.delete_env(:mcp, k) end)
    :ok
  end

  defp put_stream(bytes), do: Application.put_env(:mcp, :email_imap_fake_bytes, bytes)

  # ── pure parser branches the existing parser tests skip ────────────────────────

  describe "parser edge branches" do
    test "parse_search drops non-numeric tokens" do
      assert Imap.parse_search(["* SEARCH 1 x 3", "a2 OK SEARCH"]) == [1, 3]
    end

    test "parse_list skips non-matching lines and accepts a NIL delimiter" do
      lines = [
        "* LIST bogus",
        ~s|* LIST (\\Noselect) NIL "Root"|,
        ~s|* LIST (\\HasNoChildren) "/" "INBOX"|
      ]

      assert Imap.parse_list(lines) == [
               {"Root", nil, ["\\Noselect"]},
               {"INBOX", "/", ["\\HasNoChildren"]}
             ]
    end

    test "decode_words returns the raw text when base64 fails" do
      assert Imap.decode_words("=?UTF-8?B?@@?=") == "@@"
    end
  end

  # ── direct IMAP commands (examine/select/search) via with_session ──────────────

  describe "IMAP command results via with_session" do
    test "examine/select pass status through; search normalizes NO to an error" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "a1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          "a2 NO SELECT failed\r\n" <>
          "a3 NO SEARCH failed\r\n"
      )

      result =
        Imap.with_session(fn conn ->
          assert {:ok, conn, %{status: :ok}} = Imap.examine(conn, "INBOX")
          assert {:ok, conn, %{status: :no}} = Imap.select(conn, "Nope")
          assert {:error, {:no, line, _conn}} = Imap.search(conn, "ALL")
          assert line =~ "SEARCH failed"
          :ok
        end)

      assert result == :ok
    end
  end

  # ── list_messages error/empty branches ────────────────────────────────────────

  describe "list_messages error + empty branches" do
    test "surfaces a login failure" do
      put_stream("* OK ready\r\na0 NO LOGIN refused\r\n")

      assert {:error, msg} = Email.list_messages(%{"mailbox" => "INBOX"})
      assert msg =~ "login_failed"
    end

    test "surfaces a SEARCH failure" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 3 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          "a2 NO SEARCH denied\r\n"
      )

      assert {:error, msg} = Email.list_messages(%{"mailbox" => "INBOX"})
      assert msg =~ "IMAP error"
    end

    test "returns an empty list when SEARCH matches nothing (no FETCH issued)" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 0 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          "* SEARCH\r\na2 OK SEARCH completed\r\n"
      )

      assert {:ok, %{"mailbox" => "INBOX", "messages" => []}} =
               Email.list_messages(%{"mailbox" => "INBOX"})
    end

    test "surfaces a FETCH failure after a non-empty SEARCH" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 1 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          "* SEARCH 1\r\na2 OK SEARCH completed\r\n" <>
          "a3 NO FETCH denied\r\n"
      )

      assert {:error, msg} = Email.list_messages(%{"mailbox" => "INBOX"})
      assert msg =~ "IMAP error"
    end
  end

  # ── search_messages (criteria + flow, currently untested) ──────────────────────

  describe "search_messages" do
    test "runs a TEXT search and returns matching headers" do
      hblock = "From: Bob <bob@trusted.example>\r\nSubject: Found\r\n\r\n"

      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 5 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          "* SEARCH 2\r\na2 OK SEARCH completed\r\n" <>
          fetch_response(2, 102, "\\Seen", 512, hblock) <>
          "a3 OK FETCH completed\r\n"
      )

      assert {:ok, %{"mailbox" => "INBOX", "messages" => [msg]}} =
               Email.search_messages(%{"query" => "hello", "limit" => 5})

      assert msg["subject"] == "Found"
      assert msg["from"] == "Bob <bob@trusted.example>"
    end

    test "rejects a missing query" do
      assert {:error, msg} = Email.search_messages(%{})
      assert msg =~ "query is required"
    end

    test "rejects a query carrying a newline (injection guard)" do
      assert {:error, msg} = Email.search_messages(%{"query" => "a\r\nSEARCH ALL"})
      assert msg =~ "illegal newline"
    end
  end

  # ── get_message branches ──────────────────────────────────────────────────────

  describe "get_message branches" do
    test "returns an empty body when the TEXT fetch carries no literal" do
      hdr = "From: Bank <noreply@trusted.example>\r\nSubject: Plain\r\n\r\n"

      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 5 EXISTS\r\na1 OK EXAMINE completed\r\n" <>
          fetch_response(2, 102, "\\Seen", 512, hdr) <>
          "a2 OK FETCH completed\r\n" <>
          ~s|* 2 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" 0 0 NIL NIL NIL NIL))\r\na3 OK FETCH completed\r\n| <>
          ~s|* 2 FETCH (FLAGS (\\Seen))\r\na4 OK FETCH completed\r\n|
      )

      assert {:ok, %{"message" => m}} = Email.get_message(%{"seq" => 2})
      assert m["subject"] == "Plain"
      assert m["body"] == ""
      assert m["content_complete"] == true
    end

    test "reports a MIME text-part fetch failure as an explicit partial result" do
      hdr = "From: Bank <noreply@trusted.example>\r\nSubject: Plain\r\n\r\n"

      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "* 5 EXISTS\r\na1 OK EXAMINE completed\r\n" <>
          fetch_response(2, 102, "\\Seen", 512, hdr) <>
          "a2 OK FETCH completed\r\n" <>
          ~s|* 2 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" 5 1 NIL NIL NIL NIL))\r\na3 OK FETCH completed\r\n| <>
          "a4 NO FETCH text denied\r\n"
      )

      assert {:ok, %{"message" => message}} = Email.get_message(%{"seq" => 2})
      assert message["body"] == ""
      assert message["content_complete"] == false
      assert Enum.any?(message["omissions"], &(&1["reason"] == "part_fetch_failed"))
    end

    test "reports a missing message (no FETCH headers returned)" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "a1 OK EXAMINE completed\r\n" <>
          "a2 OK FETCH completed\r\n"
      )

      assert {:error, msg} = Email.get_message(%{"seq" => 3})
      assert msg =~ "No message"
    end

    test "rejects a missing seq" do
      assert {:error, msg} = Email.get_message(%{})
      assert msg =~ "seq is required"
    end

    test "rejects a non-numeric seq" do
      assert {:error, msg} = Email.get_message(%{"seq" => "abc"})
      assert msg =~ "positive integer"
    end
  end

  # ── list_mailboxes failure ────────────────────────────────────────────────────

  describe "list_mailboxes failure" do
    test "surfaces a LIST failure" do
      put_stream("* OK ready\r\na0 OK LOGIN completed\r\na1 NO LIST denied\r\n")

      assert {:error, msg} = Email.list_mailboxes()
      assert msg =~ "IMAP error"
    end
  end

  # ── save_draft branches ───────────────────────────────────────────────────────

  describe "save_draft branches" do
    test "refuses to draft when EMAIL_FROM is unset" do
      Application.delete_env(:mcp, :email_from)
      on_exit(fn -> Application.put_env(:mcp, :email_from, "owner@example.com") end)

      assert {:error, msg} = Email.save_draft(draft_args())
      assert msg =~ "EMAIL_FROM"
    end

    test "surfaces an APPEND failure after the literal continuation" do
      put_stream("* OK ready\r\na0 OK LOGIN completed\r\n+ OK\r\na1 NO APPEND rejected\r\n")

      assert {:error, msg} = Email.save_draft(draft_args())
      assert msg =~ "append_failed"
    end

    test "surfaces a missing literal continuation" do
      put_stream("* OK ready\r\na0 OK LOGIN completed\r\na1 NO APPEND rejected\r\n")

      assert {:error, msg} = Email.save_draft(draft_args())
      assert msg =~ "no_continuation"
    end

    test "reports when the reply target message is gone" do
      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "a1 OK EXAMINE completed\r\n" <>
          "a2 OK FETCH completed\r\n"
      )

      assert {:error, msg} = Email.save_draft(%{"reply_to_seq" => 5, "body" => "hi"})
      assert msg =~ "No message"
      assert msg =~ "reply to"
    end

    test "reply with quote_original=false threads headers without quoting the body" do
      hblock =
        "Message-ID: <orig-7@trusted.example>\r\n" <>
          "Subject: Re: Weekly sync\r\n" <>
          "From: bob@trusted.example\r\n" <>
          "Date: Sat, 21 Jun 2026 10:00:00 +0000\r\n\r\n"

      put_stream(
        "* OK ready\r\na0 OK LOGIN completed\r\n" <>
          "a1 OK [READ-ONLY] EXAMINE completed\r\n" <>
          fetch_response(5, 105, "", 100, hblock) <>
          "a2 OK FETCH completed\r\n" <>
          "+ OK\r\na3 OK [APPENDUID 1 9] APPEND completed\r\n"
      )

      assert {:ok, res} =
               Email.save_draft(%{
                 "reply_to_seq" => 5,
                 "quote_original" => false,
                 "body" => "Sounds good."
               })

      assert res["status"] == "saved"
      # leading "Re:" collapsed (strip_re recursion), bare-address From resolved
      assert res["subject"] == "Re: Weekly sync"
      assert res["in_reply_to"] == "<orig-7@trusted.example>"
      assert res["to"] == ["bob@trusted.example"]
    end
  end

  # ── transmit guard branches (SMTP path) ───────────────────────────────────────

  describe "transmit guard branches" do
    setup do
      pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Email, shared: true)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
      :ok
    end

    test "rejects an effect with no client_request_id" do
      assert {:error, :missing_client_request_id} = Email.transmit(%{"recipients" => []})
    end

    test "returns :not_configured when the SMTP relay is unset" do
      Application.delete_env(:mcp, :email_smtp_relay)
      on_exit(fn -> Application.put_env(:mcp, :email_smtp_relay, "smtp.example.test") end)

      effect = %{
        "client_request_id" => "mcp-io-" <> Integer.to_string(System.unique_integer([:positive])),
        "from" => "owner@example.com",
        "to" => ["owner@example.com"],
        "recipients" => ["owner@example.com"],
        "subject" => "x",
        "body" => "y"
      }

      assert {:error, :not_configured} = Email.transmit(effect)
    end
  end

  # ── canned server streams ─────────────────────────────────────────────────────

  defp draft_args, do: %{"to" => ["x@trusted.example"], "subject" => "Note", "body" => "hi"}

  defp fetch_response(seq, uid, flags, size, hblock) do
    ~s|* #{seq} FETCH (UID #{uid} FLAGS (#{flags}) INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE #{size} BODY[HEADER.FIELDS (FROM TO SUBJECT DATE)] {#{byte_size(hblock)}}\r\n| <>
      hblock <> ")\r\n"
  end
end
