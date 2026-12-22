defmodule Mcp.Email.RecordingImapTransport do
  @moduledoc false
  # Like FakeImapTransport (replays canned server bytes) but also records every
  # client send, so tests can assert NEGATIVELY that no off-sandbox EXAMINE ever
  # reached the wire — the strongest form of the boundary claim. The transcript
  # is stashed in :email_imap_sent_lines on close (sessions are per-call).
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts) do
    bytes = Application.get_env(:mcp, :email_imap_fake_bytes, "")
    Agent.start_link(fn -> %{bytes: bytes, sent: []} end)
  end

  @impl true
  def send(sock, data) do
    Agent.update(sock, fn st -> %{st | sent: [IO.iodata_to_binary(data) | st.sent]} end)
    :ok
  end

  @impl true
  def recv(sock, _len, _timeout) do
    Agent.get_and_update(sock, fn
      %{bytes: ""} = st ->
        {{:error, :closed}, st}

      %{bytes: buf} = st ->
        take = min(48, byte_size(buf))
        <<chunk::binary-size(^take), rest::binary>> = buf
        {{:ok, chunk}, %{st | bytes: rest}}
    end)
  end

  @impl true
  def close(sock) do
    sent = Agent.get(sock, & &1.sent) |> Enum.reverse()
    prev = Application.get_env(:mcp, :email_imap_sent_lines, [])
    Application.put_env(:mcp, :email_imap_sent_lines, prev ++ sent)
    if Process.alive?(sock), do: Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.EmailReadScopeTest do
  # The opt-in read sandbox (:email_read_mailbox): every IMAP read confined to one
  # folder + its subtree, matched byte-exactly against the server's own LIST
  # output. Toggles global app env -> async: false.
  use ExUnit.Case, async: false

  alias Mcp.Email

  setup do
    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.RecordingImapTransport)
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
            :email_imap_sent_lines,
            :email_read_mailbox
          ],
          do: Application.delete_env(:mcp, k)
    end)

    :ok
  end

  defp restrict!(root), do: Application.put_env(:mcp, :email_read_mailbox, root)

  defp put_stream(bytes) do
    Application.delete_env(:mcp, :email_imap_sent_lines)
    Application.put_env(:mcp, :email_imap_fake_bytes, bytes)
  end

  defp wire, do: Enum.join(Application.get_env(:mcp, :email_imap_sent_lines, []), "")

  # ── canned server streams ──────────────────────────────────────────────────────

  @login "* OK ready\r\na0 OK LOGIN completed\r\n"

  # Slash-hierarchy account: a sandbox subtree, a prefix-confusable sibling
  # ("claude2"), and folders that must stay invisible. LIST is always the first
  # command after LOGIN (tag a1) on a sandboxed read.
  defp list_block_slash do
    ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\n| <>
      ~s|* LIST (\\HasChildren) "/" "claude"\r\n| <>
      ~s|* LIST (\\HasNoChildren) "/" "claude/receipts"\r\n| <>
      ~s|* LIST (\\HasNoChildren) "/" "claude2"\r\n| <>
      ~s|* LIST (\\HasNoChildren) "/" "Taxes"\r\n| <>
      "a1 OK LIST completed\r\n"
  end

  defp fetch_response(seq, uid, hblock) do
    ~s|* #{seq} FETCH (UID #{uid} FLAGS () INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE 512 BODY[HEADER.FIELDS (FROM TO SUBJECT DATE)] {#{byte_size(hblock)}}\r\n| <>
      hblock <> ")\r\n"
  end

  defp headers_block(from, subject),
    do: "From: #{from}\r\nSubject: #{subject}\r\n\r\n"

  # LIST(a1) EXAMINE(a2) SEARCH(a3) FETCH(a4) — a sandboxed list_messages.
  defp sandboxed_list_messages_stream(list_block) do
    @login <>
      list_block <>
      "* 3 EXISTS\r\na2 OK [READ-ONLY] EXAMINE completed\r\n" <>
      "* SEARCH 1 3\r\na3 OK SEARCH completed\r\n" <>
      fetch_response(1, 101, headers_block("Alice <alice@trusted.example>", "First")) <>
      fetch_response(3, 103, headers_block("Bob <bob@trusted.example>", "Second")) <>
      "a4 OK FETCH completed\r\n"
  end

  # ── opt-in contract: unset key = today's behavior, INBOX default ──────────────

  test "unrestricted (key unset): INBOX default, full mailbox list, no LIST on reads" do
    put_stream(
      @login <>
        "* 3 EXISTS\r\na1 OK [READ-ONLY] EXAMINE completed\r\n" <>
        "* SEARCH 1 3\r\na2 OK SEARCH completed\r\n" <>
        fetch_response(1, 101, headers_block("Alice <alice@trusted.example>", "First")) <>
        fetch_response(3, 103, headers_block("Bob <bob@trusted.example>", "Second")) <>
        "a3 OK FETCH completed\r\n"
    )

    assert {:ok, %{"mailbox" => "INBOX", "messages" => msgs}} = Email.list_messages(%{})
    assert length(msgs) == 2
    assert wire() =~ ~s|EXAMINE "INBOX"|
    refute wire() =~ ~s|LIST ""|

    put_stream(
      @login <>
        ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\n* LIST (\\HasNoChildren) "/" "Sent"\r\na1 OK LIST\r\n|
    )

    assert {:ok, result} = Email.list_mailboxes()
    assert result == %{"mailboxes" => ["INBOX", "Sent"]}
    refute Map.has_key?(result, "restricted")
  end

  # ── metadata containment ───────────────────────────────────────────────────────

  test "restricted list_mailboxes returns only the sandbox subtree + markers" do
    restrict!("claude")
    put_stream(@login <> list_block_slash())

    assert {:ok, result} = Email.list_mailboxes()
    assert result["mailboxes"] == ["claude", "claude/receipts"]
    assert result["restricted"] == true
    assert result["root"] == "claude"
    assert is_binary(result["note"])

    flat = inspect(result)
    refute flat =~ "INBOX"
    refute flat =~ "claude2"
    refute flat =~ "Taxes"
  end

  # ── default rebinding: omitted mailbox goes to the root, never INBOX ──────────

  test "restricted reads default to the sandbox root, not INBOX" do
    restrict!("claude")
    put_stream(sandboxed_list_messages_stream(list_block_slash()))

    assert {:ok, %{"mailbox" => "claude", "messages" => msgs}} = Email.list_messages(%{})
    assert length(msgs) == 2
    assert wire() =~ ~s|EXAMINE "claude"|
    refute wire() =~ ~s|EXAMINE "INBOX"|
  end

  test "restricted get_message defaults to the root and still redacts the body" do
    restrict!("claude")
    body = "Your one-time code is 123456 please use it.\r\n"

    put_stream(
      @login <>
        list_block_slash() <>
        "* 3 EXISTS\r\na2 OK EXAMINE completed\r\n" <>
        fetch_response(2, 102, headers_block("Bank <noreply@trusted.example>", "Code")) <>
        "a3 OK FETCH completed\r\n" <>
        ~s|* 2 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(body)} 1 NIL NIL NIL NIL))\r\na4 OK FETCH completed\r\n| <>
        ~s|* 2 FETCH (BODY[1]<0> {#{byte_size(body)}}\r\n| <>
        body <> ")\r\na5 OK FETCH completed\r\n"
    )

    assert {:ok, %{"message" => m}} = Email.get_message(%{"seq" => 2})
    refute m["body"] =~ "123456"
    assert m["body"] =~ "[redacted-code]"
    assert wire() =~ ~s|EXAMINE "claude"|
    refute wire() =~ ~s|EXAMINE "INBOX"|
  end

  # ── spoof battery: nothing off-list ever reaches EXAMINE ──────────────────────

  test "spoofed mailbox names are rejected before any EXAMINE reaches the wire" do
    restrict!("claude")

    for bad <- [
          "INBOX",
          "CLAUDE",
          "Claude",
          "claude2",
          "claude/../INBOX",
          "claude.",
          "claude/",
          "&AGM-laude",
          "claude/%",
          "Taxes"
        ] do
      put_stream(@login <> list_block_slash())

      result = Email.list_messages(%{"mailbox" => bad})

      assert match?({:error, _}, result),
             "expected #{inspect(bad)} to be rejected, got #{inspect(result)}"

      {:error, msg} = result
      assert msg =~ "restricted to the folder 'claude'"
      assert msg =~ "email_list_mailboxes"
      # The teaching message must reach the agent verbatim, not inspect-wrapped.
      refute msg =~ "IMAP error"
      refute wire() =~ "EXAMINE", "#{inspect(bad)} leaked to the wire"
    end
  end

  test "search and get_message reject off-sandbox mailboxes identically" do
    restrict!("claude")

    put_stream(@login <> list_block_slash())
    assert {:error, msg} = Email.search_messages(%{"query" => "tax", "mailbox" => "Taxes"})
    assert msg =~ "restricted to the folder 'claude'"
    refute wire() =~ "EXAMINE"

    put_stream(@login <> list_block_slash())
    assert {:error, msg} = Email.get_message(%{"seq" => 1, "mailbox" => "INBOX"})
    assert msg =~ "restricted to the folder 'claude'"
    refute wire() =~ "EXAMINE"
  end

  # ── delimiter variance: subtree matching keys off the server's delimiter ──────

  test "dot-hierarchy server: subtree matches via '.', prefix lookalikes do not" do
    restrict!("claude")

    dot_list =
      ~s|* LIST (\\HasChildren) "." "claude"\r\n| <>
        ~s|* LIST (\\HasNoChildren) "." "claude.receipts"\r\n| <>
        ~s|* LIST (\\HasNoChildren) "." "claude2"\r\n| <>
        "a1 OK LIST completed\r\n"

    put_stream(sandboxed_list_messages_stream(dot_list))

    assert {:ok, %{"mailbox" => "claude.receipts"}} =
             Email.list_messages(%{"mailbox" => "claude.receipts"})

    assert wire() =~ ~s|EXAMINE "claude.receipts"|

    put_stream(@login <> dot_list)
    assert {:error, _} = Email.list_messages(%{"mailbox" => "claude2"})
    refute wire() =~ "EXAMINE"

    # A slash-form name is not a subtree member on a dot-delimiter server.
    put_stream(@login <> dot_list)
    assert {:error, _} = Email.list_messages(%{"mailbox" => "claude/receipts"})
    refute wire() =~ "EXAMINE"
  end

  # ── fail closed: configured root missing on the server ────────────────────────

  test "a configured root missing from LIST disables reads (never falls back)" do
    restrict!("claude")

    no_claude =
      ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\na1 OK LIST completed\r\n|

    put_stream(@login <> no_claude)
    assert {:error, msg} = Email.list_messages(%{})
    assert msg =~ "does not exist on the IMAP server"
    refute wire() =~ "EXAMINE"

    put_stream(@login <> no_claude)
    assert {:error, msg} = Email.list_mailboxes()
    assert msg =~ "does not exist on the IMAP server"
  end

  test "a whitespace-only setting is the documented disabled state" do
    Application.put_env(:mcp, :email_read_mailbox, "   ")
    assert Email.read_mailbox_root() == nil

    Application.put_env(:mcp, :email_read_mailbox, " claude ")
    assert Email.read_mailbox_root() == "claude"
  end

  # ── \Noselect root: default to the first selectable child ─────────────────────

  test "a \\Noselect root defaults reads to the first selectable child" do
    restrict!("claude")

    noselect_list =
      ~s|* LIST (\\Noselect \\HasChildren) "/" "claude"\r\n| <>
        ~s|* LIST (\\HasNoChildren) "/" "claude/receipts"\r\n| <>
        "a1 OK LIST completed\r\n"

    put_stream(sandboxed_list_messages_stream(noselect_list))

    assert {:ok, %{"mailbox" => "claude/receipts"}} = Email.list_messages(%{})
    assert wire() =~ ~s|EXAMINE "claude/receipts"|
  end

  # ── drafts: the reply READ is gated; the APPEND write path is not ─────────────

  test "save_draft reply read is sandboxed; APPEND still targets Drafts" do
    restrict!("claude")

    # Off-sandbox reply source: denied before any EXAMINE.
    put_stream(@login <> list_block_slash())

    assert {:error, msg} =
             Email.save_draft(%{"reply_to_seq" => 5, "reply_mailbox" => "INBOX", "body" => "hi"})

    assert msg =~ "restricted to the folder 'claude'"
    refute wire() =~ "EXAMINE"

    # In-sandbox reply source: works, and the draft is APPENDed to Drafts (owner
    # config, a pure write) — not into the sandbox.
    hblock =
      "Message-ID: <orig-99@trusted.example>\r\nSubject: Update\r\n" <>
        "From: Alice <alice@trusted.example>\r\nDate: Sat, 21 Jun 2026 10:00:00 +0000\r\n\r\n"

    obody = "Original line.\r\n"

    put_stream(
      @login <>
        list_block_slash() <>
        "* 7 EXISTS\r\na2 OK [READ-ONLY] EXAMINE completed\r\n" <>
        ~s|* 5 FETCH (UID 105 FLAGS () INTERNALDATE "21-Jun-2026 10:00:00 +0000" RFC822.SIZE 100 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(hblock)}}\r\n| <>
        hblock <>
        ")\r\na3 OK FETCH completed\r\n" <>
        ~s|* 5 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" #{byte_size(obody)} 1 NIL NIL NIL NIL))\r\na4 OK FETCH completed\r\n| <>
        ~s|* 5 FETCH (BODY[1]<0> {#{byte_size(obody)}}\r\n| <>
        obody <>
        ")\r\na5 OK FETCH completed\r\n" <>
        "+ OK\r\na6 OK [APPENDUID 1 9] APPEND completed\r\n"
    )

    assert {:ok, res} =
             Email.save_draft(%{
               "reply_to_seq" => 5,
               "reply_mailbox" => "claude",
               "body" => "Sounds good."
             })

    assert res["status"] == "saved"
    assert res["mailbox"] == "Drafts"
    assert wire() =~ ~s|EXAMINE "claude"|
    assert wire() =~ ~s|APPEND "Drafts"|
  end

  test "plain (non-reply) save_draft works under the sandbox without any read" do
    restrict!("claude")

    put_stream(@login <> "+ OK\r\na1 OK [APPENDUID 1 5] APPEND completed\r\n")

    assert {:ok, %{"status" => "saved"}} =
             Email.save_draft(%{
               "to" => ["x@trusted.example"],
               "subject" => "Note",
               "body" => "hi"
             })

    refute wire() =~ "EXAMINE"
    refute wire() =~ ~s|LIST ""|
    assert wire() =~ ~s|APPEND "Drafts"|
  end

  # ── owner-configured system reads: exact Sent evidence ──────────────────────

  test "Sent evidence bypasses the agent sandbox but still requires an exact LIST entry" do
    restrict!("claude")
    message_id = "<unknown-1@example.com>"

    hblock =
      "From: owner@example.com\r\n" <>
        "Subject: Reconciled\r\nMessage-ID: #{message_id}\r\n\r\n"

    put_stream(
      @login <>
        ~s|* LIST (\\HasNoChildren) "/" "claude"\r\n| <>
        ~s|* LIST (\\HasNoChildren) "/" "Sent"\r\n| <>
        "a1 OK LIST completed\r\n" <>
        "* 1 EXISTS\r\na2 OK [READ-ONLY] EXAMINE completed\r\n" <>
        "* SEARCH 7\r\na3 OK SEARCH completed\r\n" <>
        fetch_response(7, 107, hblock) <>
        "a4 OK FETCH completed\r\n"
    )

    criteria = ~s(HEADER Message-ID "#{message_id}")

    assert {:ok, [%{"headers" => %{"message-id" => ^message_id}}]} =
             Email.sent_message_headers("Sent", criteria)

    assert wire() =~ ~s|LIST "" "*"|
    assert wire() =~ ~s|EXAMINE "Sent"|
    assert wire() =~ criteria
    assert wire() =~ "FETCH 7 "
    refute wire() =~ ~s|EXAMINE "claude"|
  end

  test "a missing exact Sent folder fails before EXAMINE" do
    put_stream(
      @login <>
        ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\n| <>
        ~s|* LIST (\\HasNoChildren) "/" "Sent Items"\r\n| <>
        "a1 OK LIST completed\r\n"
    )

    assert {:error, message} =
             Email.sent_message_headers(
               "Sent",
               ~s(HEADER Message-ID "<unknown-1@example.com>")
             )

    assert message =~ "configured system mailbox 'Sent'"
    refute wire() =~ "EXAMINE"
  end

  test "Sent evidence refuses an oversized candidate set before FETCH" do
    seqs = Enum.join(1..21, " ")

    put_stream(
      @login <>
        ~s|* LIST (\\HasNoChildren) "/" "Sent"\r\n| <>
        "a1 OK LIST completed\r\n" <>
        "* 21 EXISTS\r\na2 OK [READ-ONLY] EXAMINE completed\r\n" <>
        "* SEARCH #{seqs}\r\na3 OK SEARCH completed\r\n"
    )

    assert {:error, message} =
             Email.sent_message_headers(
               "Sent",
               ~s(HEADER Message-ID "<unknown-1@example.com>")
             )

    assert message =~ "too many candidates"
    refute wire() =~ "FETCH"
  end

  # ── structural invariant: one mailbox-selecting call site, the chokepoint ─────

  test "Imap.examine has exactly one call site in lib/ (the open_mailbox chokepoint)" do
    assert call_sites("Imap.examine(") == [{"mcp/email.ex", 1}],
           "every IMAP read must route through Mcp.Email.open_mailbox/2 — " <>
             "found Imap.examine call sites: #{inspect(call_sites("Imap.examine("))}"
  end

  test "Imap.select has no call sites in lib/ (it would bypass the chokepoint)" do
    assert call_sites("Imap.select(") == [],
           "Imap.select selects a mailbox without the sandbox gate — route reads " <>
             "through Mcp.Email.open_mailbox/2 instead. Found: " <>
             inspect(call_sites("Imap.select("))
  end

  defp call_sites(literal) do
    # Both umbrella apps: a read path added in mcp_web must not dodge the gate.
    for app <- ["mcp", "mcp_web"],
        lib = Path.expand("../../../#{app}/lib", __DIR__),
        file <- Path.wildcard(Path.join(lib, "**/*.ex")),
        count = file |> File.read!() |> String.split(literal) |> length() |> Kernel.-(1),
        count > 0 do
      {Path.relative_to(file, lib), count}
    end
  end
end
