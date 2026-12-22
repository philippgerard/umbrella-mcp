defmodule Mcp.Email.VaultIngestFakeTransport do
  @moduledoc false
  # Same replay fake as the other email suites (own module name so the app-env
  # transport keys can't collide across concurrently-loaded test files).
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

defmodule Mcp.EmailVaultIngestTest do
  @moduledoc """
  Vault PR4 — the email → vault attachment sweep: BODYSTRUCTURE parsing (nested
  multiparts, dispositions, encoded filenames), transfer decoding, and the
  end-to-end sweep over the canned IMAP transport (extract → decode → vault
  ingest → idempotency log; the read sandbox deliberately does NOT confine the
  owner-configured ingest folder, while a nonexistent folder fails closed).
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Mcp.Email
  alias Mcp.Email.{Imap, VaultIngestedMessage}

  @env_keys [
    :email_imap_transport,
    :email_imap_host,
    :email_imap_username,
    :email_imap_password,
    :email_imap_fake_bytes,
    :email_read_mailbox,
    :email_vault_ingest_mailbox,
    :email_vault_ingest_sweeper,
    :sync_failures_record
  ]

  setup do
    pids =
      for repo <- [Mcp.Repos.Email, Mcp.Repos.Documents, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store = Path.join(System.tmp_dir!(), "vault_email_#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)
    prev_store = Application.get_env(:mcp, :document_store_path)
    Application.put_env(:mcp, :document_store_path, store)

    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.VaultIngestFakeTransport)
    Application.put_env(:mcp, :email_imap_host, "imap.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.com")
    Application.put_env(:mcp, :email_imap_password, "pw")
    Application.put_env(:mcp, :email_vault_ingest_mailbox, "Vault")

    on_exit(fn ->
      for k <- @env_keys, do: Application.delete_env(:mcp, k)

      if prev_store,
        do: Application.put_env(:mcp, :document_store_path, prev_store),
        else: Application.delete_env(:mcp, :document_store_path)

      Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  # ── BODYSTRUCTURE parsing (pure) ────────────────────────────────────────────

  @mixed_pdf ~s|* 1 FETCH (BODYSTRUCTURE (("text" "plain" ("charset" "utf-8") NIL NIL "quoted-printable" 345 12 NIL NIL NIL NIL)("application" "pdf" ("name" "scan.pdf") NIL NIL "base64" 12345 NIL ("attachment" ("filename" "scan.pdf")) NIL NIL) "mixed" ("boundary" "b1") NIL NIL NIL))|

  test "parses a multipart/mixed message into numbered leaf parts" do
    assert {:ok, [body, pdf]} = Imap.parse_bodystructure(@mixed_pdf)

    assert body["section"] == "1"
    assert body["type"] == "text"
    assert body["encoding"] == "quoted-printable"
    assert body["disposition"] == nil

    assert pdf["section"] == "2"
    assert pdf["type"] == "application"
    assert pdf["subtype"] == "pdf"
    assert pdf["size"] == 12345
    assert pdf["disposition"] == "attachment"
    assert Imap.part_filename(pdf) == "scan.pdf"
  end

  test "walks nested multiparts with dotted sections" do
    nested =
      ~s|* 7 FETCH (BODYSTRUCTURE ((("text" "plain" NIL NIL NIL "7bit" 10 1 NIL NIL NIL NIL)("text" "html" NIL NIL NIL "7bit" 20 1 NIL NIL NIL NIL) "alternative" NIL NIL NIL NIL)("image" "png" ("name" "chart.png") NIL NIL "base64" 900 NIL NIL NIL NIL) "mixed" NIL NIL NIL NIL))|

    assert {:ok, parts} = Imap.parse_bodystructure(nested)
    assert Enum.map(parts, & &1["section"]) == ["1.1", "1.2", "2"]

    png = List.last(parts)
    # no disposition — the type name param still names it
    assert Imap.part_filename(png) == "chart.png"
  end

  test "a single-part message is section 1; encoded-word filenames decode" do
    single =
      ~s|* 3 FETCH (BODYSTRUCTURE ("application" "pdf" ("name" "=?UTF-8?B?QmVmdW5kLnBkZg==?=") NIL NIL "base64" 555 NIL NIL NIL NIL))|

    assert {:ok, [part]} = Imap.parse_bodystructure(single)
    assert part["section"] == "1"
    assert Imap.part_filename(part) == "Befund.pdf"
  end

  test "disposition filename wins over the type name param" do
    line =
      ~s|* 4 FETCH (BODYSTRUCTURE ("application" "pdf" ("name" "inner.pdf") NIL NIL "base64" 5 NIL ("attachment" ("filename" "outer.pdf")) NIL NIL))|

    assert {:ok, [part]} = Imap.parse_bodystructure(line)
    assert Imap.part_filename(part) == "outer.pdf"
  end

  test "garbage structures fail cleanly" do
    assert {:error, _} = Imap.parse_bodystructure("* 1 FETCH (FLAGS ())")
    assert {:error, _} = Imap.parse_bodystructure(~s|* 1 FETCH (BODYSTRUCTURE ("text|)
  end

  # ── transfer decoding (pure) ────────────────────────────────────────────────

  test "decode_transfer handles base64 wrapping, QP, identity, and bad input" do
    wrapped = Base.encode64("%PDF-1.4 body") |> String.replace(~r/.{8}/, "\\0\r\n")
    assert {:ok, "%PDF-1.4 body"} = Imap.decode_transfer(wrapped, "base64")
    assert {:error, _} = Imap.decode_transfer("!!!not-base64!!!", "base64")

    assert {:ok, <<0xC3, 0xA9, ?!>>} = Imap.decode_transfer("=C3=A9=\r\n!", "quoted-printable")
    assert {:ok, "as-is"} = Imap.decode_transfer("as-is", "7bit")
  end

  # ── the sweep (canned transport) ────────────────────────────────────────────

  @pdf_bytes "%PDF-1.4 fake lab report"

  defp headers_block do
    "From: Example Lab <lab@example.org>\r\nSubject: Befund\r\nMessage-Id: <m-1@example.org>\r\n\r\n"
  end

  defp sweep_stream do
    hblock = headers_block()
    b64 = Base.encode64(@pdf_bytes)

    "* OK ready\r\n" <>
      "a0 OK LOGIN\r\n" <>
      ~s|* LIST (\\HasNoChildren) "/" "INBOX"\r\n| <>
      ~s|* LIST (\\HasNoChildren) "/" "Vault"\r\n| <>
      "a1 OK LIST\r\n" <>
      "a2 OK [READ-ONLY] EXAMINE\r\n" <>
      "* SEARCH 1\r\na3 OK SEARCH\r\n" <>
      ~s|* 1 FETCH (UID 101 FLAGS () INTERNALDATE "12-Jul-2026 09:00:00 +0000" RFC822.SIZE 9000 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(hblock)}}\r\n| <>
      hblock <>
      ")\r\n" <>
      "a4 OK FETCH\r\n" <>
      @mixed_pdf <>
      "\r\na5 OK FETCH\r\n" <>
      "* 1 FETCH (BODY[2] {#{byte_size(b64)}}\r\n" <>
      b64 <>
      ")\r\n" <>
      "a6 OK FETCH\r\n" <>
      "a7 OK LOGOUT\r\n"
  end

  # Run 2 stops after the headers fetch (the message is already logged).
  defp reswept_stream do
    hblock = headers_block()

    "* OK ready\r\n" <>
      "a0 OK LOGIN\r\n" <>
      ~s|* LIST (\\HasNoChildren) "/" "Vault"\r\n| <>
      "a1 OK LIST\r\n" <>
      "a2 OK [READ-ONLY] EXAMINE\r\n" <>
      "* SEARCH 1\r\na3 OK SEARCH\r\n" <>
      ~s|* 1 FETCH (UID 101 FLAGS () INTERNALDATE "12-Jul-2026 09:00:00 +0000" RFC822.SIZE 9000 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(hblock)}}\r\n| <>
      hblock <>
      ")\r\n" <>
      "a4 OK FETCH\r\n" <>
      "a5 OK LOGOUT\r\n"
  end

  test "sweeps an attachment into the vault once, then remembers the message" do
    Application.put_env(:mcp, :email_imap_fake_bytes, sweep_stream())

    assert {:ok, summary} = Email.sweep_vault_ingest()
    assert summary["mailbox"] == "Vault"
    assert summary["new_messages"] == 1
    assert summary["ingested"] == 1
    assert summary["errors"] == 0

    # the PDF landed in the vault with email provenance
    assert {:ok, [doc]} = Mcp.Documents.list(%{})
    assert doc["filename"] == "scan.pdf"
    assert doc["ingest_source"] == "email"
    assert doc["content_type"] == "application/pdf"

    # the idempotency log rows the message
    assert [row] = Mcp.Repos.Email.all(VaultIngestedMessage)
    assert row.message_key == "<m-1@example.org>"
    assert row.ingested == 1
    assert row.subject == "Befund"

    # run 2: same message — no bodystructure fetch, nothing new
    Application.put_env(:mcp, :email_imap_fake_bytes, reswept_stream())
    assert {:ok, summary2} = Email.sweep_vault_ingest()
    assert summary2["new_messages"] == 0
    assert [_only_one] = Mcp.Repos.Email.all(VaultIngestedMessage)
    assert {:ok, [_still_one]} = Mcp.Documents.list(%{})
  end

  test "the read sandbox does not confine the owner-configured ingest folder" do
    Application.put_env(:mcp, :email_read_mailbox, "Claude")
    Application.put_env(:mcp, :email_imap_fake_bytes, sweep_stream())

    assert {:ok, %{"ingested" => 1}} = Email.sweep_vault_ingest()
  end

  test "a folder the server does not list fails closed" do
    Application.put_env(:mcp, :email_vault_ingest_mailbox, "Nope")
    Application.put_env(:mcp, :email_imap_fake_bytes, sweep_stream())

    assert {:error, msg} = Email.sweep_vault_ingest()
    assert msg =~ "does not exist"
    assert Mcp.Repos.Email.aggregate(VaultIngestedMessage, :count) == 0
  end

  test "unconfigured folder or transport is a quiet no-op" do
    Application.delete_env(:mcp, :email_vault_ingest_mailbox)
    assert Email.sweep_vault_ingest() == :not_configured

    Application.put_env(:mcp, :email_vault_ingest_mailbox, "Vault")
    Application.delete_env(:mcp, :email_imap_host)
    assert Email.sweep_vault_ingest() == :not_configured
  end

  test "a message with no document attachments is logged and skipped thereafter" do
    hblock = headers_block()

    text_only =
      "* OK ready\r\n" <>
        "a0 OK LOGIN\r\n" <>
        ~s|* LIST (\\HasNoChildren) "/" "Vault"\r\n| <>
        "a1 OK LIST\r\n" <>
        "a2 OK EXAMINE\r\n" <>
        "* SEARCH 1\r\na3 OK SEARCH\r\n" <>
        ~s|* 1 FETCH (UID 101 FLAGS () INTERNALDATE "12-Jul-2026 09:00:00 +0000" RFC822.SIZE 900 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(hblock)}}\r\n| <>
        hblock <>
        ")\r\n" <>
        "a4 OK FETCH\r\n" <>
        ~s|* 1 FETCH (BODYSTRUCTURE ("text" "plain" ("charset" "utf-8") NIL NIL "7bit" 42 3 NIL NIL NIL NIL))\r\n| <>
        "a5 OK FETCH\r\n" <>
        "a6 OK LOGOUT\r\n"

    Application.put_env(:mcp, :email_imap_fake_bytes, text_only)

    assert {:ok, summary} = Email.sweep_vault_ingest()
    assert summary["new_messages"] == 1
    assert summary["ingested"] == 0

    assert [row] = Mcp.Repos.Email.all(VaultIngestedMessage)
    assert row.attachments == 0
    assert {:ok, []} = Mcp.Documents.list(%{})
  end

  test "an oversize part is skipped without fetching its bytes" do
    hblock = headers_block()

    huge =
      ~s|* 1 FETCH (BODYSTRUCTURE (("text" "plain" NIL NIL NIL "7bit" 10 1 NIL NIL NIL NIL)("application" "pdf" ("name" "huge.pdf") NIL NIL "base64" 999999999 NIL ("attachment" ("filename" "huge.pdf")) NIL NIL) "mixed" NIL NIL NIL NIL))|

    stream =
      "* OK ready\r\n" <>
        "a0 OK LOGIN\r\n" <>
        ~s|* LIST (\\HasNoChildren) "/" "Vault"\r\n| <>
        "a1 OK LIST\r\n" <>
        "a2 OK EXAMINE\r\n" <>
        "* SEARCH 1\r\na3 OK SEARCH\r\n" <>
        ~s|* 1 FETCH (UID 101 FLAGS () INTERNALDATE "12-Jul-2026 09:00:00 +0000" RFC822.SIZE 900 BODY[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES)] {#{byte_size(hblock)}}\r\n| <>
        hblock <>
        ")\r\n" <>
        "a4 OK FETCH\r\n" <>
        huge <>
        "\r\na5 OK FETCH\r\n" <>
        "a6 OK LOGOUT\r\n"

    Application.put_env(:mcp, :email_imap_fake_bytes, stream)

    assert {:ok, summary} = Email.sweep_vault_ingest()
    assert summary["skipped"] == 1
    assert summary["ingested"] == 0

    assert [row] = Mcp.Repos.Email.all(VaultIngestedMessage)
    assert row.skipped == 1
    assert row.errors == nil
  end

  test "the worker is a quiet no-op when unconfigured" do
    Application.delete_env(:mcp, :email_vault_ingest_mailbox)
    assert Mcp.Email.VaultIngestWorker.perform(%Oban.Job{args: %{}}) == :ok
  end

  test "the worker records a bounded diagnostic for a failed sweep without mailbox PII" do
    test_pid = self()

    private_transcript =
      "mailbox Private/Folder UID 42 subject Medical owner@example.com was unavailable"

    Application.put_env(:mcp, :email_vault_ingest_sweeper, fn ->
      {:error, private_transcript}
    end)

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    log =
      capture_log(fn ->
        assert Mcp.Email.VaultIngestWorker.perform(%Oban.Job{args: %{}}) == :ok
      end)

    assert_receive {:sync_failure, failure}
    assert failure.mcp == "email"
    assert failure.source_id == "vault-ingest"
    assert failure.resource == "mailbox_sweep"
    assert failure.outcome == "failed"
    assert [%{kind: "mailbox_unavailable", message: message}] = failure.errors
    assert message == "Configured IMAP mailbox is unavailable"
    assert failure.row_count == nil

    refute inspect(failure) =~ private_transcript
    refute inspect(failure) =~ "owner@example.com"
    refute inspect(failure) =~ "Private/Folder"
    refute inspect(failure) =~ "Medical"
    refute log =~ private_transcript
    refute log =~ "owner@example.com"
    refute log =~ "Private/Folder"
    refute log =~ "Medical"
    assert log =~ "email vault-ingest sweep failed (mailbox_unavailable)"
  end

  test "the worker records only exception class when a sweep crashes" do
    test_pid = self()
    private_message = "Private/Folder UID 42 Medical owner@example.com token=SECRET"

    Application.put_env(:mcp, :email_vault_ingest_sweeper, fn ->
      raise private_message
    end)

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    assert_raise RuntimeError, private_message, fn ->
      Mcp.Email.VaultIngestWorker.perform(%Oban.Job{args: %{}})
    end

    assert_receive {:sync_failure, failure}
    assert failure.row_count == nil

    assert [
             %{
               phase: "mailbox_sweep",
               kind: "unexpected_exception",
               code: "RuntimeError",
               message: "Email vault-ingest worker crashed",
               retryable: true
             }
           ] = failure.errors

    refute inspect(failure) =~ private_message
    refute inspect(failure) =~ "Private/Folder"
    refute inspect(failure) =~ "Medical"
    refute inspect(failure) =~ "owner@example.com"
    refute inspect(failure) =~ "SECRET"
  end

  test "swept? survives duplicate log inserts (on_conflict nothing)" do
    row = %VaultIngestedMessage{mailbox: "Vault", message_key: "<dup@x>"}
    Mcp.Repos.Email.insert!(row, on_conflict: :nothing)
    Mcp.Repos.Email.insert!(%{row | id: nil}, on_conflict: :nothing)

    assert Mcp.Repos.Email.aggregate(
             from(v in VaultIngestedMessage, where: v.message_key == "<dup@x>"),
             :count
           ) == 1
  end
end
