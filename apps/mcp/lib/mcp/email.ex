defmodule Mcp.Email do
  @moduledoc """
  The Email context (§10.3) — greenfield, three tiers (`email:read` / `email:write`
  / `email:send`), of which **send is the sharpest edge in the umbrella**. This
  module is the send safety core; the SMTP transport is isolated in
  `Mcp.Email.Smtp`.

  Every non-negotiable from the locked design lives here, enforced at the tool /
  stage boundary (never trusting agent input):

    * **Approval-gated transmit** — `email.send` is `sensitive` and may execute
      automatically only when a passkey-granted delegated policy authorizes the
      connection, recipient union, and configured bounds. Otherwise it stages
      for a fresh Console passkey. This module only *resolves + records*;
      `Mcp.Approvals` gates.
    * **From is pinned** to the connected account — an agent-supplied `from` is
      ignored entirely (anti phishing-as-owner).
    * **Global recipient boundary** over the To+Cc union. An empty list allows
      every syntactically valid recipient; a non-empty list restricts exact
      addresses or whole domains. Console → Settings owns this boundary.
      Delegated Automation policies can narrow auto-execution inside it but
      cannot expand it. Enforced at resolve AND re-validated at execute
      (drift ⇒ `:drift`).
    * **Bcc is forbidden** for agent sends (the cleanest exfil channel).
    * **CRLF / header-injection guard** on every agent-supplied header value.
    * **Per-connection daily cap** (volume control — NOT exfil control).
    * **Exactly-once** transmit via the `sent_messages` idempotency key.
    * **Real-time owner notification on every send** (success or failure).

  `email:read` is itself a secret-exfil vector (2FA/OTP/reset links), so
  `redact/1` strips high-entropy / OTP / reset-link patterns before any inbound
  body enters model context — used by the read path (next slice).

  **The read sandbox (opt-in):** setting `:email_read_mailbox` confines every
  IMAP read to that folder + its subtree, enforced at the single `open_mailbox/2`
  chokepoint against the server's own LIST output (byte-exact; no agent input
  reaches the wire unmatched). Orthogonal to `redact/1` — it narrows WHICH mail
  is readable, not what is stripped. Unset = full read access (the default).
  """

  import Ecto.Query
  alias Mcp.Repos.Email, as: Repo
  alias Mcp.Email.{Imap, SendClaim, SentMessage, Smtp, VaultIngestedMessage}

  @default_daily_cap 20
  @max_sent_evidence_candidates 20
  @max_text_part_bytes 256 * 1024
  @max_body_chars 10_000
  @max_quote_chars 10_000
  @addr_re ~r/\A[^\s@,;:<>"]+@[^\s@,;:<>"]+\.[^\s@,;:<>"]+\z/

  # ── config ──────────────────────────────────────────────────────────────────

  @doc "The pinned From address (the connected account). Sends are impossible without it."
  def from_address, do: present(Application.get_env(:mcp, :email_from))

  @doc """
  The normalized global recipient boundary. Entries are exact addresses
  (`a@b.example`) or whole domains (`@b.com`). Missing or empty configuration is
  represented by `[]` and allows every syntactically valid recipient.

  Returns `nil` for malformed configuration so callers cannot confuse an invalid
  non-list or invalid entry with the unrestricted empty list.
  """
  def allowed_recipients do
    case Application.fetch_env(:mcp, :email_allowed_recipients) do
      :error -> []
      {:ok, nil} -> []
      {:ok, list} when is_list(list) -> normalize_allowed_recipients(list)
      {:ok, _malformed} -> nil
    end
  end

  def daily_cap, do: Application.get_env(:mcp, :email_daily_send_cap, @default_daily_cap)

  @doc "True only when both the SMTP transport and the pinned From are configured."
  def configured?, do: Smtp.config() != :not_configured and from_address() != nil

  @doc "The agent-facing send policy (no secrets): who you may send to, the cap, usage."
  def send_policy(connection_id) do
    allowed = allowed_recipients()
    unrestricted? = allowed == []

    %{
      "configured" => configured?(),
      "from" => from_address(),
      "allowed_recipients" => allowed,
      "all_recipients_allowed" => unrestricted?,
      "bcc_allowed" => false,
      "daily_cap" => daily_cap(),
      "sent_today" => today_count(connection_id),
      "note" => send_policy_note(allowed)
    }
  end

  # ── resolve a send into a content-bound effect (the stage input) ─────────────

  @doc """
  Validate + resolve agent args into the FULLY-RESOLVED effect map staged for
  approval. Returns `{:ok, effect}` | `{:error, message}`. The effect is what the
  approval hash covers and what the executor transmits verbatim.

  `args` is a string-keyed map: `to` (string | list), `cc` (optional), `bcc`
  (must be absent/empty), `subject`, `body`. Any `from` is ignored (pinned).
  """
  def prepare_send(args, connection_id) when is_map(args) do
    with :ok <- ensure_configured(),
         :ok <- ensure_no_bcc(args),
         {:ok, to} <- parse_addr_list(args["to"], "to", required: true),
         {:ok, cc} <- parse_addr_list(args["cc"], "cc", required: false),
         {:ok, subject} <- clean_header(args["subject"] || "", "subject"),
         {:ok, body} <- ensure_body(args["body"]),
         recipients = dedup(to ++ cc),
         :ok <- ensure_recipients(recipients),
         {:ok, allowed} <- configured_allowed_recipients(),
         :ok <- check_allowed(recipients, allowed),
         :ok <- check_daily_cap(connection_id) do
      from = from_address()

      {:ok,
       %{
         "from" => from,
         "to" => to,
         "cc" => cc,
         "recipients" => recipients,
         "subject" => subject,
         "body" => body,
         "date" => rfc2822_now(),
         "message_id" => message_id(from),
         "client_request_id" => client_request_id(),
         "connection_id" => connection_id,
         "allowlist_snapshot" => allowed
       }}
    end
  end

  # ── transmit (the executor side, after passkey approval) ─────────────────────

  @doc """
  Send a resolved+approved effect. Called only by `Mcp.Approvals.Executor` with the
  bytes read from the staged row. Before SMTP, an immediate transaction
  atomically claims both the live per-connection daily-cap slot and the
  `client_request_id`. This makes concurrent approvals cap-safe and exactly-once.

  A definite SMTP result replaces the claim with a `sent_messages` row. A claim
  that survives an exception has an indeterminate transport outcome and fails
  closed on every retry. The same transaction also re-validates the allow-list
  against the LIVE config; any drift returns `{:error, :drift}` so the staged
  bytes are consumed without a silent stale send (the caller re-stages).
  """
  def transmit(%{"client_request_id" => crid} = effect) when is_binary(crid) do
    caller = self()
    result_ref = make_ref()

    {attempt_pid, monitor_ref} =
      spawn_monitor(fn ->
        result = do_transmit(effect)
        send(caller, {result_ref, result})
      end)

    receive do
      {^result_ref, result} ->
        Process.demonitor(monitor_ref, [:flush])
        result

      {:DOWN, ^monitor_ref, :process, ^attempt_pid, _reason} ->
        case Mcp.Email.UnknownSendReconciliation.recover_abandoned_send(crid) do
          {:ok, %SendClaim{state: "outcome_unknown"}} ->
            {:error, {:send_outcome_unknown, :attempt_process_terminated}}

          _other ->
            {:error, :send_attempt_process_terminated}
        end
    end
  end

  def transmit(_), do: {:error, :missing_client_request_id}

  defp do_transmit(%{"client_request_id" => _crid} = effect) do
    case claim_send(effect) do
      {:already_sent, row} ->
        {:ok, sent_outcome(row, idempotent: true)}

      {:previous_send_failed, row} ->
        {:error, {:previous_send_failed, row.error || "unknown SMTP failure"}}

      {:claimed, claim} ->
        deliver_claimed(effect, claim)

      {:error, _reason} = error ->
        error
    end
  end

  defp claim_send(%{"client_request_id" => crid} = effect) do
    connection_id = effect["connection_id"]

    {:ok, result} =
      Repo.transaction(
        fn ->
          case existing_send(crid) do
            %SentMessage{status: "sent"} = row ->
              {:already_sent, row}

            %SentMessage{status: "failed"} = row ->
              {:previous_send_failed, row}

            %SentMessage{} ->
              {:error, :send_outcome_unknown}

            nil ->
              case Repo.get(SendClaim, crid) do
                %SendClaim{} ->
                  {:error, :send_outcome_unknown}

                nil ->
                  claimed_at = now()

                  with :ok <- validate_live_send(effect),
                       :ok <- check_daily_capacity(connection_id, claimed_at) do
                    claim =
                      Repo.insert!(SendClaim.from_effect(effect, claimed_at))

                    {:claimed, claim}
                  end
              end
          end
        end,
        mode: :immediate
      )

    result
  end

  defp validate_live_send(effect) do
    recipients = effect["recipients"] || []
    allowed = allowed_recipients()

    cond do
      not configured?() ->
        {:error, :not_configured}

      not is_list(allowed) or not recipients_allowed?(recipients, allowed) ->
        # The global boundary narrowed or became malformed since staging — never
        # silently send to a now-disallowed recipient; consume the row and force
        # a re-stage (§13.5.1).
        {:error, :drift}

      true ->
        :ok
    end
  end

  defp deliver_claimed(effect, claim) do
    case Smtp.deliver(effect) do
      {:ok, receipt} ->
        row =
          complete_claim(
            claim,
            effect,
            status: "sent",
            smtp_response: trunc_bin(receipt)
          )

        notify_sent(effect, :ok)
        {:ok, sent_outcome(row, idempotent: false)}

      {:error, reason} ->
        case Smtp.failure_disposition(reason) do
          :definite ->
            complete_claim(claim, effect, status: "failed", error: trunc_bin(inspect(reason)))
            notify_sent(effect, :failed)
            {:error, reason}

          :indeterminate ->
            case Mcp.Email.UnknownSendReconciliation.mark_outcome_unknown(claim) do
              {:ok, _claim} ->
                notify_sent(effect, :outcome_unknown)
                {:error, {:send_outcome_unknown, reason}}

              {:error, transition_reason} ->
                notify_sent(effect, :outcome_unknown)

                {:error,
                 {:send_outcome_unknown, {reason, {:claim_transition_failed, transition_reason}}}}
            end
        end
    end
  end

  @doc "Privacy-safe metadata for SMTP sends whose transport outcome is indeterminate."
  defdelegate list_unknown_sends(), to: Mcp.Email.UnknownSendReconciliation

  @doc "Total SMTP sends whose transport outcome is indeterminate."
  defdelegate unknown_send_count(), to: Mcp.Email.UnknownSendReconciliation

  @doc "Check one indeterminate send against exact evidence in the configured Sent mailbox."
  defdelegate check_unknown_send(client_request_id), to: Mcp.Email.UnknownSendReconciliation

  @doc "Prepare a content-bound, owner-approved resolution for one indeterminate send."
  defdelegate prepare_unknown_send_resolution(client_request_id, resolution, created_by),
    to: Mcp.Email.UnknownSendReconciliation

  # ── read tier (email:read) — IMAP via Mcp.Email.Imap ─────────────────────────

  @doc "True when IMAP (the read/draft transport) is configured."
  def read_configured?, do: Imap.config() != :not_configured

  @doc """
  The opt-in read-sandbox root (`:email_read_mailbox`), or nil (unrestricted).
  When set, every IMAP read is confined to this folder and its subtree — see
  `open_mailbox/2`. Read at call time so a Console save applies immediately.
  """
  def read_mailbox_root do
    case Application.get_env(:mcp, :email_read_mailbox) do
      v when is_binary(v) ->
        case String.trim(v) do
          "" -> nil
          root -> root
        end

      _ ->
        nil
    end
  end

  @doc false
  def sent_message_headers(mailbox, criteria)
      when is_binary(mailbox) and is_binary(criteria) do
    if valid_sent_search_criteria?(criteria) do
      with_imap(fn conn ->
        with {:ok, conn, _mailbox} <- open_mailbox(conn, mailbox, :system_exact),
             {:ok, conn, seqs} <- Imap.search(conn, criteria) do
          cond do
            seqs == [] ->
              {:ok, []}

            length(seqs) > @max_sent_evidence_candidates ->
              {:error,
               "Sent evidence search returned too many candidates; no send claim was changed."}

            true ->
              case Imap.fetch_headers(conn, Enum.join(seqs, ",")) do
                {:ok, _conn, messages} -> {:ok, messages}
                error -> imap_error(error)
              end
          end
        else
          error -> imap_error(error)
        end
      end)
    else
      {:error, :invalid_sent_search_criteria}
    end
  end

  def sent_message_headers(_mailbox, _criteria), do: {:error, :invalid_sent_search_criteria}

  @doc """
  List the mailboxes (folders) available on the account. With the read sandbox
  active, only the sandbox subtree is returned (folder names are themselves
  metadata) plus `restricted`/`root` markers — this is the agent's discovery
  surface for what it may read.
  """
  def list_mailboxes do
    with_imap(fn conn ->
      case Imap.list_mailboxes(conn) do
        {:ok, _conn, entries} ->
          case read_mailbox_root() do
            nil ->
              {:ok, %{"mailboxes" => Enum.map(entries, &elem(&1, 0))}}

            root ->
              case allowed_entries(entries, root) do
                [] ->
                  {:error, sandbox_missing_error(root)}

                allowed ->
                  {:ok,
                   %{
                     "mailboxes" => Enum.map(allowed, &elem(&1, 0)),
                     "restricted" => true,
                     "root" => root,
                     "note" => "Reads are restricted to this folder and its subfolders."
                   }}
              end
          end

        err ->
          imap_error(err)
      end
    end)
  end

  @doc "The most recent messages in a mailbox (headers only; default INBOX, ≤50)."
  def list_messages(opts) when is_map(opts) do
    limit = clamp(opts["limit"], 20, 50)

    with_imap(fn conn ->
      with {:ok, conn, mailbox} <- open_mailbox(conn, opts["mailbox"]),
           {:ok, conn, seqs} <- Imap.search(conn, "ALL") do
        fetch_summaries(conn, recent_seqset(seqs, limit), mailbox)
      else
        err -> imap_error(err)
      end
    end)
  end

  @doc "Search a mailbox (IMAP TEXT search over the query); returns matching headers."
  def search_messages(opts) when is_map(opts) do
    limit = clamp(opts["limit"], 20, 50)

    with {:ok, criteria} <- search_criteria(opts["query"]) do
      with_imap(fn conn ->
        with {:ok, conn, mailbox} <- open_mailbox(conn, opts["mailbox"]),
             {:ok, conn, seqs} <- Imap.search(conn, criteria) do
          fetch_summaries(conn, recent_seqset(seqs, limit), mailbox)
        else
          err -> imap_error(err)
        end
      end)
    end
  end

  @doc """
  One message by sequence number: headers plus one bounded, redacted MIME text
  representation and attachment metadata.

  The read is metadata-first: BODYSTRUCTURE identifies the MIME leaves, then
  only the preferred non-attachment text/plain part (falling back to text/html)
  is fetched through a partial BODY request. Attachment bytes never enter the
  agent response. `content_complete`, `attachments_complete`, and `omissions`
  make every partial result explicit.
  """
  def get_message(opts) when is_map(opts) do
    with {:ok, seq} <- message_seq(opts["seq"]) do
      with_imap(fn conn ->
        case open_mailbox(conn, opts["mailbox"]) do
          {:ok, conn, mailbox} ->
            case Imap.fetch_headers(conn, to_string(seq)) do
              {:ok, _conn, []} ->
                {:error, "No message #{seq} in #{mailbox}."}

              {:ok, conn, [msg | _]} ->
                get_message_content(conn, seq, summarize(msg))

              err ->
                imap_error(err)
            end

          err ->
            imap_error(err)
        end
      end)
    end
  end

  # ── draft tier (email:write) — IMAP APPEND, cannot transmit ──────────────────

  @doc """
  Save a draft (IMAP APPEND to the Drafts mailbox with the \\Draft flag). The safe
  tier — a draft cannot be sent, so there is no recipient allow-list here; but From
  is still pinned and headers are injection-guarded. Sending later goes through the
  gated `email.send`.
  """
  def save_draft(args) when is_map(args) do
    with :ok <- ensure_from_pinned(),
         {:ok, to} <- parse_addr_list(args["to"], "to", required: false),
         {:ok, cc} <- parse_addr_list(args["cc"], "cc", required: false),
         {:ok, body_in} <- ensure_body(args["body"]),
         {:ok, subject_opt} <- clean_subject_opt(args["subject"]) do
      from = from_address()

      with_imap(fn conn ->
        with {:ok, conn, reply} <- reply_context(conn, args) do
          subject = subject_opt || reply[:subject] || ""
          # On a reply with no explicit recipient, address it to the original sender
          # so the draft is ready to send as-is.
          to_final = if to == [], do: List.wrap(reply[:to_default]), else: to

          effect = %{
            "from" => from,
            "to" => to_final,
            "cc" => cc,
            "subject" => subject,
            "body" => body_in <> (reply[:quoted] || ""),
            "date" => rfc2822_now(),
            "message_id" => message_id(from),
            "in_reply_to" => reply[:in_reply_to],
            "references" => reply[:references]
          }

          case Imap.append(conn, drafts_mailbox(), ["\\Draft"], Smtp.build_mime(effect)) do
            {:ok, _conn, _} ->
              {:ok,
               %{
                 "status" => "saved",
                 "mailbox" => drafts_mailbox(),
                 "subject" => subject,
                 "to" => to_final,
                 "in_reply_to" => reply[:in_reply_to]
               }
               |> Enum.reject(fn {_k, v} -> is_nil(v) end)
               |> Map.new()}

            err ->
              imap_error(err)
          end
        end
      end)
    end
  end

  # Resolve reply threading + an optional quoted original. With no reply_to_seq
  # this is a plain compose ({}); otherwise fetch the original (read-only EXAMINE)
  # and derive In-Reply-To / References / a "Re:" subject / a quoted body. Threads
  # the IMAP conn so the subsequent APPEND reuses the same session.
  defp reply_context(conn, args) do
    case parse_reply_seq(args["reply_to_seq"]) do
      nil ->
        {:ok, conn, %{}}

      seq ->
        with {:ok, conn, mailbox} <- open_mailbox(conn, args["reply_mailbox"]),
             {:ok, conn, msgs} <- Imap.fetch_headers(conn, to_string(seq)) do
          case msgs do
            [orig | _] ->
              with {:ok, conn, raw} <- fetch_quote_body(conn, seq, args) do
                {:ok, conn, reply_from(orig, raw)}
              end

            [] ->
              {:error, "No message #{seq} in #{mailbox} to reply to."}
          end
        end
    end
  end

  defp fetch_quote_body(conn, seq, args) do
    if quote_original?(args) do
      with {:ok, conn, parts} <- Imap.fetch_bodystructure(conn, seq),
           {:ok, conn, content} <-
             read_mime_content(conn, seq, parts, redact?: false) do
        case content["body"] do
          body when is_binary(body) ->
            if String.trim(body) == "" do
              quote_body_error()
            else
              {:ok, conn, String.slice(body, 0, @max_quote_chars)}
            end

          _other ->
            quote_body_error()
        end
      else
        _error -> quote_body_error()
      end
    else
      {:ok, conn, ""}
    end
  end

  defp quote_body_error do
    {:error,
     "Could not safely quote the original message, so the draft was not saved. " <>
       "Retry with quote_original=false to save the reply without a quote."}
  end

  defp reply_from(orig, raw_body) do
    h = orig["headers"] || %{}
    msgid = trimmed(h["message-id"])

    refs =
      [h["references"], msgid] |> Enum.map(&trimmed/1) |> Enum.reject(&is_nil/1) |> Enum.join(" ")

    %{
      in_reply_to: msgid,
      references: if(refs == "", do: nil, else: refs),
      subject: re_subject(h["subject"]),
      quoted: quote_block(h, raw_body),
      to_default: extract_addr(h["from"])
    }
  end

  # Pull a bare address out of a From header ("Alice <a@x>" -> "a@x"; "a@x" -> "a@x").
  defp extract_addr(nil), do: nil

  defp extract_addr(v) when is_binary(v) do
    case Regex.run(~r/<([^>]+)>/, v) do
      [_, addr] ->
        String.trim(addr)

      _ ->
        t = String.trim(v)
        if t =~ ~r/@/, do: t, else: nil
    end
  end

  defp extract_addr(_), do: nil

  defp parse_reply_seq(n) when is_integer(n) and n > 0, do: n

  defp parse_reply_seq(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_reply_seq(_), do: nil

  defp quote_original?(args), do: args["quote_original"] not in [false, "false"]

  defp trimmed(nil), do: nil

  defp trimmed(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> t
    end
  end

  defp re_subject(nil), do: nil
  defp re_subject(subj) when is_binary(subj), do: "Re: " <> strip_re(String.trim(subj))

  # Collapse any leading Re:/Aw:/Fwd: prefixes so replies don't stack "Re: Re:".
  defp strip_re(s) do
    stripped = Regex.replace(~r/^\s*(re|aw|fwd)\s*:\s*/i, s, "")
    if stripped == s, do: s, else: strip_re(stripped)
  end

  defp quote_block(_h, ""), do: ""

  defp quote_block(h, raw) do
    text = raw |> best_effort_text() |> String.slice(0, @max_quote_chars)
    quoted = text |> String.split(~r/\r?\n/) |> Enum.map_join("\n", &("> " <> &1))
    attrib = "On #{h["date"] || "an earlier date"}, #{h["from"] || "the sender"} wrote:"
    "\n\n" <> attrib <> "\n" <> quoted
  end

  defp clean_subject_opt(nil), do: {:ok, nil}
  defp clean_subject_opt(""), do: {:ok, nil}
  defp clean_subject_opt(s) when is_binary(s), do: clean_header(s, "subject")
  defp clean_subject_opt(_), do: {:ok, nil}

  # ── read/draft internals ─────────────────────────────────────────────────────

  # ── vault-ingest sweep (owner-configured folder → documents vault) ────────────

  @vault_ingest_batch 25
  # BODYSTRUCTURE sizes are the still-encoded bytes (base64 ≈ +33%); this bound
  # refuses to even fetch a part that could not fit the vault's 50 MB cap.
  @max_encoded_part 70_000_000
  @max_document_bytes 52_428_800

  @doc "The owner-configured vault-ingest folder, or nil (sweep disabled)."
  def vault_ingest_mailbox do
    case Application.get_env(:mcp, :email_vault_ingest_mailbox) do
      v when is_binary(v) ->
        case String.trim(v) do
          "" -> nil
          m -> m
        end

      _ ->
        nil
    end
  end

  @doc """
  Sweep the vault-ingest folder once: for each message not seen before, extract
  its document attachments (BODYSTRUCTURE → per-part BODY.PEEK → transfer
  decode) and hand the bytes to `Mcp.Documents.ingest/1` (sha256 dedup makes
  re-ingest harmless). Read-only on the mailbox (EXAMINE, never \\Seen, no
  moves) — idempotency comes from the `vault_ingested_messages` log, keyed by
  Message-ID (UID fallback). Attachment bytes go to the encrypted vault, never
  into model context, so the read-path redaction stays untouched.

  Returns `{:ok, summary}`, `:not_configured`, or `{:error, msg}`.
  """
  def sweep_vault_ingest do
    case vault_ingest_mailbox() do
      nil ->
        :not_configured

      folder ->
        if read_configured?(),
          do: with_imap(fn conn -> do_vault_sweep(conn, folder) end),
          else: :not_configured
    end
  end

  defp do_vault_sweep(conn, folder) do
    with {:ok, conn, mailbox} <- open_mailbox(conn, folder, :system_exact),
         {:ok, conn, seqs} <- Imap.search(conn, "ALL") do
      case recent_seqset(seqs, @vault_ingest_batch) do
        nil ->
          {:ok, sweep_summary(mailbox, [])}

        seqset ->
          case Imap.fetch_headers(conn, seqset) do
            {:ok, conn, msgs} -> sweep_messages(conn, mailbox, msgs)
            err -> imap_error(err)
          end
      end
    else
      err -> imap_error(err)
    end
  end

  defp sweep_messages(conn, mailbox, msgs) do
    msgs
    |> Enum.reduce_while({:ok, conn, []}, fn msg, {:ok, conn, results} ->
      case sweep_message(conn, mailbox, msg) do
        {:ok, conn, result} -> {:cont, {:ok, conn, [result | results]}}
        # Session-level failures abort the sweep (per-part problems don't).
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, _conn, results} -> {:ok, sweep_summary(mailbox, results)}
      err -> imap_error(err)
    end
  end

  defp sweep_message(conn, mailbox, msg) do
    case message_key(msg) do
      nil ->
        {:ok, conn, :unkeyed}

      key ->
        if swept?(mailbox, key),
          do: {:ok, conn, :already_swept},
          else: sweep_new_message(conn, mailbox, msg, key)
    end
  end

  defp sweep_new_message(conn, mailbox, msg, key) do
    case Imap.fetch_bodystructure(conn, msg["seq"]) do
      {:ok, conn, parts} ->
        candidates = Enum.filter(parts, &attachment_candidate?/1)

        case ingest_parts(conn, msg["seq"], candidates) do
          {:ok, conn, outcomes} ->
            record_swept(mailbox, key, msg, length(candidates), outcomes)
            {:ok, conn, {:swept, outcomes}}

          {:error, _} = err ->
            err
        end

      # An unparseable structure is recorded (so the message is not re-scanned
      # forever); the session stays usable.
      {:error, {:bodystructure, why, conn}} ->
        record_swept(mailbox, key, msg, 0, [{:error, "bodystructure: #{why}"}])
        {:ok, conn, {:swept, [{:error, why}]}}

      # A server NO/BAD on one message is recorded; the session stays usable.
      {:error, {status, _line, conn}} when status in [:no, :bad] ->
        record_swept(mailbox, key, msg, 0, [{:error, "bodystructure fetch: #{status}"}])
        {:ok, conn, {:swept, [{:error, to_string(status)}]}}

      # Transport-level failure: abort the whole sweep (nothing recorded, so
      # the message is retried next tick).
      {:error, _} = err ->
        err
    end
  end

  defp ingest_parts(conn, seq, candidates) do
    Enum.reduce_while(candidates, {:ok, conn, []}, fn part, {:ok, conn, acc} ->
      case ingest_part(conn, seq, part) do
        {:ok, conn, outcome} ->
          {:cont, {:ok, conn, [outcome | acc]}}

        # A server NO/BAD on one part is recorded, not fatal (the message row
        # still lands, so a poison part cannot wedge the sweep). The conn
        # inside the error tuple carries the consumed buffer — reuse it.
        {:error, {status, _line, conn}} when status in [:no, :bad] ->
          {:cont, {:ok, conn, [{:error, "fetch #{part["section"]}: #{status}"} | acc]}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp ingest_part(conn, seq, part) do
    cond do
      part["size"] > @max_encoded_part ->
        {:ok, conn, {:skipped, "#{part_name(part)}: larger than the vault cap"}}

      true ->
        with {:ok, conn, raw} <- Imap.fetch_part(conn, seq, part["section"]),
             {:ok, bytes} <- Imap.decode_transfer(raw, part["encoding"]) do
          ingest_decoded(conn, part, bytes)
        else
          {:error, msg} when is_binary(msg) -> {:ok, conn, {:error, "#{part_name(part)}: #{msg}"}}
          {:error, _} = err -> err
        end
    end
  end

  defp ingest_decoded(conn, part, bytes) do
    if byte_size(bytes) > @max_document_bytes do
      {:ok, conn, {:skipped, "#{part_name(part)}: decoded past the vault cap"}}
    else
      case Mcp.Documents.ingest(%{
             bytes: bytes,
             filename: part_name(part),
             content_type: "#{part["type"]}/#{part["subtype"]}",
             source: "email"
           }) do
        {:ok, %{"duplicate" => true} = doc} -> {:ok, conn, {:duplicate, doc["id"]}}
        {:ok, %{"restored" => true} = doc} -> {:ok, conn, {:duplicate, doc["id"]}}
        {:ok, doc} -> {:ok, conn, {:ingested, doc["id"]}}
        {:error, msg} -> {:ok, conn, {:error, "#{part_name(part)}: #{msg}"}}
      end
    end
  end

  # A part worth pulling: it carries a filename and is a document/image type.
  # The vault's magic-byte sniff is the real gate — this only avoids fetching
  # bodies, signatures, and forwarded messages.
  defp attachment_candidate?(part) do
    Imap.part_filename(part) != nil and part["type"] in ["application", "image"]
  end

  defp part_name(part), do: Imap.part_filename(part) || "attachment-#{part["section"]}"

  # Message-ID is stable across UID renumbering; UID is the fallback. A message
  # with neither is retried next sweep (vault sha-dedup keeps that harmless).
  defp message_key(msg) do
    case trimmed(msg["headers"]["message-id"]) do
      nil -> if msg["uid"], do: "uid:#{msg["uid"]}"
      mid -> mid
    end
  end

  defp swept?(mailbox, key) do
    Repo.exists?(
      from(v in VaultIngestedMessage, where: v.mailbox == ^mailbox and v.message_key == ^key)
    )
  end

  defp record_swept(mailbox, key, msg, candidates, outcomes) do
    errors =
      for {:error, e} <- outcomes, do: e

    doc_ids = for {tag, id} <- outcomes, tag in [:ingested, :duplicate], do: id

    Repo.insert!(
      %VaultIngestedMessage{
        mailbox: mailbox,
        message_key: key,
        subject: msg["headers"]["subject"] |> to_string() |> String.slice(0, 200),
        from_addr: msg["headers"]["from"] |> to_string() |> String.slice(0, 200),
        attachments: candidates,
        ingested: Enum.count(outcomes, &match?({:ingested, _}, &1)),
        duplicates: Enum.count(outcomes, &match?({:duplicate, _}, &1)),
        skipped: Enum.count(outcomes, &match?({:skipped, _}, &1)),
        errors: if(errors != [], do: errors |> Enum.join("; ") |> String.slice(0, 500)),
        doc_ids: Jason.encode!(doc_ids)
      },
      on_conflict: :nothing
    )
  end

  defp sweep_summary(mailbox, results) do
    swept = for {:swept, outcomes} <- results, do: outcomes

    %{
      "mailbox" => mailbox,
      "messages" => length(results),
      "new_messages" => length(swept),
      "ingested" => count_outcomes(swept, :ingested),
      "duplicates" => count_outcomes(swept, :duplicate),
      "skipped" => count_outcomes(swept, :skipped),
      "errors" => count_outcomes(swept, :error)
    }
  end

  defp count_outcomes(swept, tag),
    do: swept |> List.flatten() |> Enum.count(&match?({^tag, _}, &1))

  defp with_imap(fun) do
    case Imap.with_session(fun) do
      {:error, :not_configured} ->
        {:error,
         "Email reading is not configured (set EMAIL_IMAP_HOST, EMAIL_IMAP_USERNAME, EMAIL_IMAP_PASSWORD)."}

      # Already-human-readable errors (sandbox teaching messages, "No message N")
      # reach the agent verbatim — never wrapped as `IMAP error: "..."`.
      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, "IMAP error: #{inspect(reason)}"}

      other ->
        other
    end
  end

  # Human-readable errors (the sandbox's teaching messages) pass through untouched.
  defp imap_error({:error, msg}) when is_binary(msg), do: {:error, msg}
  defp imap_error({:error, reason, _conn}), do: {:error, "IMAP error: #{inspect(reason)}"}
  defp imap_error({:error, reason}), do: {:error, "IMAP error: #{inspect(reason)}"}
  defp imap_error(other), do: {:error, "IMAP error: #{inspect(other)}"}

  # ── the read sandbox (opt-in; :email_read_mailbox) ───────────────────────────
  #
  # The ONLY function in the codebase allowed to choose a mailbox and EXAMINE it
  # (a structural invariant asserted by a test — any new IMAP read entry point
  # must route through here). Unrestricted: today's behavior, bit-identical.
  # Restricted: the requested name must be BYTE-EQUAL to a name the server itself
  # returned from LIST inside the sandbox subtree — agent input is never
  # normalized, decoded, or sent to the wire otherwise, which closes case /
  # delimiter / traversal / UTF-7-alias spoofing in one move. The LIST runs in
  # the same session as the EXAMINE (no TOCTOU).
  defp open_mailbox(conn, requested, policy \\ :sandboxed) do
    case resolve_mailbox(conn, requested, policy) do
      {:ok, conn, mailbox} ->
        # The sole Imap.examine call site in lib/ (asserted by a test).
        with {:ok, conn, _} <- Imap.examine(conn, mailbox), do: {:ok, conn, mailbox}

      err ->
        err
    end
  end

  defp resolve_mailbox(conn, requested, :sandboxed) do
    case read_mailbox_root() do
      nil ->
        {:ok, conn, mailbox_or_default(requested)}

      root ->
        with {:ok, conn, allowed} <- sandbox_entries(conn, root),
             {:ok, mailbox} <- resolve_sandboxed(requested, allowed, root) do
          {:ok, conn, mailbox}
        end
    end
  end

  # System policy (vault ingest and Sent-evidence reconciliation): the
  # OWNER-configured folder name must be byte-equal to a name the server itself
  # returned from LIST — the same server-truth anti-spoofing property as the
  # sandbox — but the agent READ sandbox does not apply.
  defp resolve_mailbox(conn, requested, :system_exact) when is_binary(requested) do
    case Imap.list_mailboxes(conn) do
      {:ok, conn, entries} ->
        if Enum.any?(entries, fn {name, _, _} -> name == requested end) do
          {:ok, conn, requested}
        else
          {:error,
           "The configured system mailbox '#{requested}' does not exist on the IMAP server. " <>
             "The operation is disabled until the owner creates it or fixes the setting in Console -> Settings."}
        end

      err ->
        err
    end
  end

  defp sandbox_entries(conn, root) do
    case Imap.list_mailboxes(conn) do
      {:ok, conn, entries} ->
        case allowed_entries(entries, root) do
          [] -> {:error, sandbox_missing_error(root)}
          allowed -> {:ok, conn, allowed}
        end

      err ->
        err
    end
  end

  # The sandbox subtree: the root itself plus names under it PER THE SERVER'S OWN
  # per-entry hierarchy delimiter (never a guessed "/" or "." — a sibling named
  # "agent.2024" on a "/"-delimiter server must not match).
  defp allowed_entries(entries, root) do
    Enum.filter(entries, fn {name, delim, _flags} ->
      name == root or (is_binary(delim) and String.starts_with?(name, root <> delim))
    end)
  end

  defp resolve_sandboxed(requested, allowed, root) do
    case requested do
      m when is_binary(m) and m != "" ->
        if Enum.any?(allowed, fn {name, _, _} -> name == m end),
          do: {:ok, m},
          else: {:error, sandbox_denied_error(m, root)}

      _ ->
        default_sandbox_mailbox(allowed, root)
    end
  end

  # No mailbox named: default to the root — unless the root is a pure \Noselect
  # hierarchy container (rules filing into subfolders only), then the first
  # selectable entry in server LIST order.
  defp default_sandbox_mailbox(allowed, root) do
    root_entry = Enum.find(allowed, fn {name, _, _} -> name == root end)

    cond do
      root_entry != nil and selectable?(root_entry) ->
        {:ok, root}

      entry = Enum.find(allowed, &selectable?/1) ->
        {:ok, elem(entry, 0)}

      true ->
        {:error,
         "Email reading is restricted to '#{root}', but no selectable folder exists under it. " <>
           "Reads are disabled until the owner fixes the folder or the setting in Console -> Settings."}
    end
  end

  defp selectable?({_name, _delim, flags}),
    do: not Enum.any?(flags, &(String.downcase(&1) == "\\noselect"))

  defp sandbox_denied_error(requested, root) do
    "Email reading is restricted to the folder '#{root}' and its subfolders. " <>
      "'#{requested}' is not readable. Call email_list_mailboxes to see readable folders."
  end

  defp sandbox_missing_error(root) do
    "Email reading is restricted to '#{root}', but that folder does not exist on the IMAP server. " <>
      "Reads are disabled until the owner creates it or fixes the setting in Console -> Settings."
  end

  defp ensure_from_pinned do
    if from_address(),
      do: :ok,
      else: {:error, "EMAIL_FROM is not set (needed to pin the draft sender)."}
  end

  defp fetch_summaries(_conn, nil, mailbox), do: {:ok, %{"mailbox" => mailbox, "messages" => []}}

  defp fetch_summaries(conn, seqset, mailbox) do
    case Imap.fetch_headers(conn, seqset) do
      {:ok, _conn, msgs} ->
        {:ok,
         %{"mailbox" => mailbox, "messages" => msgs |> Enum.map(&summarize/1) |> Enum.reverse()}}

      err ->
        imap_error(err)
    end
  end

  # A compact, redaction-aware summary (headers can carry secrets in subjects too).
  defp summarize(msg) do
    h = msg["headers"] || %{}

    %{
      "seq" => msg["seq"],
      "uid" => msg["uid"],
      "from" => redact(h["from"]),
      "to" => redact(h["to"]),
      "subject" => redact(h["subject"]),
      "date" => h["date"],
      "flags" => msg["flags"] || [],
      "size" => msg["size"]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # Take the last `limit` sequence numbers (SEARCH returns ascending) as "a,b,c".
  defp recent_seqset([], _limit), do: nil
  defp recent_seqset(seqs, limit), do: seqs |> Enum.take(-limit) |> Enum.join(",")

  defp mailbox_or_default(m) when is_binary(m) and m != "", do: m
  defp mailbox_or_default(_), do: "INBOX"

  defp drafts_mailbox, do: Application.get_env(:mcp, :email_drafts_mailbox, "Drafts")

  defp clamp(n, default, max) do
    cond do
      is_integer(n) and n > 0 -> min(n, max)
      true -> default
    end
  end

  defp message_seq(seq) when is_integer(seq) and seq > 0, do: {:ok, seq}

  defp message_seq(seq) when is_binary(seq) do
    case Integer.parse(seq) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "seq must be a positive integer (a message sequence number)."}
    end
  end

  defp message_seq(_),
    do: {:error, "seq is required (a message sequence number from list_messages)."}

  # Build a safe IMAP SEARCH criteria from a user query: quoted TEXT, no injection.
  defp search_criteria(q) when is_binary(q) and q != "" do
    if has_crlf?(q) do
      {:error, "query contains an illegal newline."}
    else
      {:ok, ["TEXT ", "\"", String.replace(q, "\"", "\\\""), "\""]}
    end
  end

  defp search_criteria(_), do: {:error, "query is required."}

  defp valid_sent_search_criteria?(criteria) do
    Regex.match?(
      ~r/\AHEADER Message-ID "<[^<>\x00-\x20\x7F"\\]+@[^<>\x00-\x20\x7F"\\]+>"\z/u,
      criteria
    )
  end

  defp get_message_content(conn, seq, summary) do
    case Imap.fetch_bodystructure(conn, seq) do
      {:ok, conn, parts} ->
        case read_mime_content(conn, seq, parts) do
          {:ok, _conn, content} -> {:ok, %{"message" => Map.merge(summary, content)}}
          {:error, _} = error -> imap_error(error)
        end

      {:error, {:bodystructure, _why, _conn}} ->
        {:ok,
         %{
           "message" => Map.merge(summary, unavailable_mime_content("bodystructure_invalid"))
         }}

      {:error, {status, _line, _conn}} when status in [:no, :bad] ->
        {:ok,
         %{
           "message" => Map.merge(summary, unavailable_mime_content("bodystructure_unavailable"))
         }}

      {:error, {:response_too_large, _kind, _actual, _limit}} ->
        {:ok,
         %{
           "message" => Map.merge(summary, unavailable_mime_content("bodystructure_over_limit"))
         }}

      error ->
        imap_error(error)
    end
  end

  defp read_mime_content(conn, seq, parts, opts \\ []) do
    attachments = parts |> Enum.reject(&body_candidate?/1) |> Enum.map(&attachment_summary/1)
    candidates = parts |> Enum.filter(&body_candidate?/1) |> Enum.sort_by(&body_rank/1)
    redact? = Keyword.get(opts, :redact?, true)

    case read_body_candidate(conn, seq, candidates, [], nil, redact?) do
      {:ok, conn, body} ->
        {:ok, conn,
         %{
           "body" => body.text,
           "body_content_type" => body.content_type,
           "content_complete" => body.omissions == [],
           "omissions" => body.omissions,
           "attachments" => attachments,
           "attachments_complete" => true
         }}

      {:none, conn, omissions} ->
        {:ok, conn,
         %{
           "body" => "",
           "content_complete" => false,
           "omissions" =>
             omissions ++
               [
                 %{
                   "kind" => "body",
                   "reason" => "no_readable_text_part"
                 }
               ],
           "attachments" => attachments,
           "attachments_complete" => true
         }}

      {:error, _} = error ->
        error
    end
  end

  defp read_body_candidate(conn, _seq, [], omissions, nil, _redact?),
    do: {:none, conn, omissions}

  defp read_body_candidate(conn, _seq, [], omissions, fallback, _redact?),
    do: {:ok, conn, Map.put(fallback, :omissions, omissions)}

  defp read_body_candidate(conn, seq, [part | rest], omissions, fallback, redact?) do
    preview_limit = text_part_preview_limit()

    case Imap.fetch_part_preview(conn, seq, part["section"], preview_limit) do
      {:ok, conn, raw} ->
        source_complete? = source_complete?(part["size"], raw, preview_limit)

        case decode_body_preview(raw, part["encoding"], source_complete?) do
          {:ok, decoded} ->
            {text, output_complete?} =
              bounded_text(decoded, part["params"]["charset"], redact?)

            candidate_omissions =
              []
              |> maybe_add_source_omission(part, source_complete?)
              |> maybe_add_output_omission(part, output_complete?)
              |> maybe_add_empty_omission(
                part,
                text,
                rest,
                source_complete? and output_complete?
              )

            candidate = %{
              text: text,
              content_type: "#{part["type"]}/#{part["subtype"]}"
            }

            if source_complete? and output_complete? and
                 (meaningful_text?(text) or rest == []) do
              all_omissions =
                omissions
                |> add_unselected_body_omissions(part, rest)

              {:ok, conn, Map.put(candidate, :omissions, all_omissions)}
            else
              # An incomplete preferred leaf must not make a complete alternate
              # representation unreachable. Keep the first bounded preview as a
              # fallback, but continue looking (plain → HTML) and conservatively
              # retain the incomplete-part omission if a later part succeeds.
              read_body_candidate(
                conn,
                seq,
                rest,
                omissions ++ candidate_omissions,
                fallback || candidate,
                redact?
              )
            end

          {:error, _reason} ->
            read_body_candidate(
              conn,
              seq,
              rest,
              omissions ++ [body_part_omission(part, "transfer_decode_failed")],
              fallback,
              redact?
            )
        end

      {:error, {status, _line, conn}} when status in [:no, :bad] ->
        read_body_candidate(
          conn,
          seq,
          rest,
          omissions ++ [body_part_omission(part, "part_fetch_failed")],
          fallback,
          redact?
        )

      {:error, _} = error ->
        error
    end
  end

  defp body_candidate?(part) do
    part["type"] == "text" and part["subtype"] in ["plain", "html"] and
      part["disposition"] != "attachment" and is_nil(Imap.part_filename(part))
  end

  defp body_rank(%{"subtype" => "plain"}), do: 0
  defp body_rank(%{"subtype" => "html"}), do: 1

  defp attachment_summary(part) do
    size = part["size"] || 0

    %{
      "part_id" => part["section"],
      "filename" => part |> Imap.part_filename() |> redact(),
      "content_type" => "#{part["type"]}/#{part["subtype"]}",
      "declared_size" => size,
      "disposition" => part["disposition"],
      "available" => false,
      "reason" => if(size >= Imap.max_response_bytes(), do: "over_limit", else: "not_inlined")
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp source_complete?(declared_size, raw, preview_limit)
       when is_integer(declared_size) and declared_size > 0,
       do: byte_size(raw) >= declared_size and declared_size <= preview_limit

  defp source_complete?(_declared_size, raw, preview_limit),
    do: byte_size(raw) < preview_limit

  # Leave room in an unusually small operator-configured aggregate response
  # budget for the FETCH framing and tagged status line. The ordinary 80 MiB
  # command ceiling therefore keeps the 256 KiB text-preview ceiling.
  defp text_part_preview_limit,
    do: min(@max_text_part_bytes, max(div(Imap.max_response_bytes(), 2), 1))

  defp decode_body_preview(raw, encoding, true), do: Imap.decode_transfer(raw, encoding)

  defp decode_body_preview(raw, "base64", false) do
    compact = String.replace(raw, ~r/[\s\r\n]/, "")
    usable_bytes = div(byte_size(compact), 4) * 4

    case binary_part(compact, 0, usable_bytes) do
      "" ->
        {:ok, ""}

      prefix ->
        case Base.decode64(prefix, padding: false) do
          {:ok, decoded} -> {:ok, decoded}
          :error -> {:error, :invalid_base64}
        end
    end
  end

  defp decode_body_preview(raw, encoding, false), do: Imap.decode_transfer(raw, encoding)

  defp bounded_text(decoded, charset, redact?) do
    text = normalize_text_charset(decoded, charset)
    complete? = String.length(text) <= @max_body_chars
    output = if redact?, do: redact(text), else: text
    {String.slice(output, 0, @max_body_chars), complete?}
  end

  defp normalize_text_charset(bytes, charset)
       when charset in ["iso-8859-1", "ISO-8859-1", "latin1", "LATIN1"] do
    :unicode.characters_to_binary(bytes, :latin1, :utf8)
  end

  defp normalize_text_charset(bytes, _charset), do: String.replace_invalid(bytes)

  defp maybe_add_source_omission(omissions, _part, true), do: omissions

  defp maybe_add_source_omission(omissions, part, false),
    do: omissions ++ [body_part_omission(part, "truncated_at_read_limit")]

  defp maybe_add_output_omission(omissions, _part, true), do: omissions

  defp maybe_add_output_omission(omissions, part, false),
    do: omissions ++ [body_part_omission(part, "truncated_at_output_limit")]

  defp maybe_add_empty_omission(omissions, part, text, [_next | _], true) do
    if meaningful_text?(text),
      do: omissions,
      else: omissions ++ [body_part_omission(part, "empty_text_part")]
  end

  defp maybe_add_empty_omission(omissions, _part, _text, _remaining, _complete?),
    do: omissions

  defp meaningful_text?(text), do: String.trim(text) != ""

  defp add_unselected_body_omissions(omissions, selected, remaining) do
    additional_same_representation =
      Enum.filter(remaining, &(&1["subtype"] == selected["subtype"]))

    omissions ++
      Enum.map(
        additional_same_representation,
        &body_part_omission(&1, "additional_text_part_not_selected")
      )
  end

  defp body_part_omission(part, reason) do
    %{
      "kind" => "body",
      "part_id" => part["section"],
      "reason" => reason
    }
  end

  defp unavailable_mime_content(reason) do
    %{
      "body" => "",
      "content_complete" => false,
      "omissions" => [%{"kind" => "body", "reason" => reason}],
      "attachments" => [],
      "attachments_complete" => false
    }
  end

  # Both reply quoting and agent-facing reads are already normalized and bounded
  # by the selected MIME-part path above. Keep this final guard at the draft
  # boundary so the historical quote ceiling cannot drift.
  defp best_effort_text(body) when is_binary(body),
    do: String.slice(body, 0, @max_quote_chars)

  defp best_effort_text(_), do: ""

  # ── redaction (read path, §10.3 — email:read is a secret-exfil vector) ────────

  @doc """
  Strip secrets from an inbound body before it enters model context: OTP/2FA
  codes, high-entropy tokens, and reset/verify/magic links. Best-effort defense
  in depth — `email:read` should never be the agent's own 2FA channel.
  """
  def redact(text) when is_binary(text) do
    text
    # Normalize quoted-printable first so a code/token split across QP soft breaks
    # (e.g. "12=\n3456" or "=41=42") can't slip past the scanners below.
    |> dequote_printable()
    # Keyword magic/verify/reset links.
    |> String.replace(
      ~r/https?:\/\/\S*(verify|reset|confirm|magic|login|sign[- ]?in|token|auth|otp|activate|invite|unlock)\S*/i,
      "[redacted-link]"
    )
    # Opaque links: a query string, or a long opaque path segment (magic links
    # like /s/Ab12Cd… or ?signin=… that carry no keyword).
    |> String.replace(~r/https?:\/\/\S*[?&]\S{8,}/i, "[redacted-link]")
    |> String.replace(~r/https?:\/\/\S*\/[A-Za-z0-9._~-]{16,}\S*/i, "[redacted-link]")
    # JWTs (header.payload.signature).
    |> String.replace(~r/\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/, "[redacted-token]")
    # Labelled OTP/2FA codes (3–10 digits, optional separators/hash).
    |> String.replace(
      ~r/\b(one[- ]?time|otp|verification|2fa|two[- ]?factor|security|passcode|access)\s*(code|pin)?[:\s#-]*\d{3,10}\b/i,
      "[redacted-code]"
    )
    # Bare numeric OTPs (4–8 digits — covers the common 4/5/6/7/8-digit codes).
    |> String.replace(~r/\b\d{4,8}\b/, "[redacted-code]")
    # High-entropy tokens incl. base64 (+/=) and url-safe variants.
    |> String.replace(~r/\b[A-Za-z0-9_\-+\/=]{24,}\b/, "[redacted-token]")
  end

  def redact(other), do: other

  # Decode quoted-printable soft line breaks + =XX escapes so encoding can't be
  # used to evade redaction. Best-effort; mirrors the IMAP header decoder.
  defp dequote_printable(text) do
    text
    |> String.replace(~r/=\r?\n/, "")
    |> then(fn s ->
      Regex.replace(~r/=([0-9A-Fa-f]{2})/, s, fn _, hex -> <<String.to_integer(hex, 16)>> end)
    end)
  end

  # ── daily usage ──────────────────────────────────────────────────────────────

  @doc "Count of successful transmits today (local tz) for a connection."
  def today_count(connection_id) do
    connection_id
    |> sent_count_since(start_of_day(now()))
  end

  defp sent_count_since(connection_id, start_at) do
    from(s in SentMessage,
      where:
        s.connection_id == ^maybe(connection_id) and s.status == "sent" and
          s.sent_at >= ^start_at
    )
    |> Repo.aggregate(:count, :id)
  end

  # ── internals: validation ────────────────────────────────────────────────────

  defp ensure_configured do
    if configured?(), do: :ok, else: {:error, not_configured_message()}
  end

  defp not_configured_message do
    "Email is not configured (set EMAIL_SMTP_RELAY, EMAIL_SMTP_USERNAME, EMAIL_SMTP_PASSWORD, EMAIL_FROM)."
  end

  defp ensure_no_bcc(args) do
    case args["bcc"] do
      nil -> :ok
      "" -> :ok
      [] -> :ok
      _ -> {:error, "Bcc is not allowed for agent sends. Put recipients in to or cc."}
    end
  end

  defp ensure_body(body) when is_binary(body) and body != "", do: {:ok, body}
  defp ensure_body(_), do: {:error, "body is required and must be a non-empty string."}

  defp ensure_recipients([]), do: {:error, "At least one recipient (to) is required."}
  defp ensure_recipients(_), do: :ok

  # Accept a single address or a list; validate each as a bare addr-spec with no
  # header-injection (CR/LF/comma); lowercase + trim.
  defp parse_addr_list(nil, _field, required: true), do: {:error, "to is required."}
  defp parse_addr_list(nil, _field, _opts), do: {:ok, []}
  defp parse_addr_list("", _field, required: true), do: {:error, "to is required."}
  defp parse_addr_list("", _field, _opts), do: {:ok, []}

  defp parse_addr_list(value, field, _opts) do
    list = value |> List.wrap() |> Enum.map(&to_string/1) |> Enum.map(&String.trim/1)

    Enum.reduce_while(list, {:ok, []}, fn raw, {:ok, acc} ->
      cond do
        has_crlf?(raw) ->
          {:halt, {:error, "#{field} contains an illegal newline (header injection)."}}

        not Regex.match?(@addr_re, raw) ->
          {:halt,
           {:error, "#{field} has an invalid address: #{inspect(raw)} (plain user@domain only)."}}

        true ->
          {:cont, {:ok, acc ++ [String.downcase(raw)]}}
      end
    end)
  end

  defp clean_header(value, field) do
    v = to_string(value)

    if has_crlf?(v),
      do: {:error, "#{field} contains an illegal newline (header injection)."},
      else: {:ok, v}
  end

  defp check_allowed(recipients, allowed) do
    case Enum.reject(recipients, &allowed?(&1, allowed)) do
      [] ->
        :ok

      disallowed ->
        {:error,
         "These recipients are outside the global recipient boundary: " <>
           "#{Enum.join(disallowed, ", ")}. Allowed: #{Enum.join(allowed, ", ")}. " <>
           "Ask the owner to update Email → Allowed send recipients in Console Settings."}
    end
  end

  defp configured_allowed_recipients do
    case allowed_recipients() do
      allowed when is_list(allowed) -> {:ok, allowed}
      nil -> {:error, "The global email recipient setting is malformed; sending is disabled."}
    end
  end

  defp recipients_allowed?(recipients, []) when is_list(recipients),
    do: recipients != [] and Enum.all?(recipients, &valid_send_recipient?/1)

  defp recipients_allowed?(recipients, allowed) when is_list(recipients) and is_list(allowed),
    do:
      recipients != [] and Enum.all?(recipients, &valid_send_recipient?/1) and
        Enum.all?(recipients, &allowed?(&1, allowed))

  defp recipients_allowed?(_recipients, _allowed), do: false

  defp allowed?(_recipient, []), do: true

  defp allowed?(recipient, allowed) do
    r = String.downcase(recipient)

    Enum.any?(allowed, fn entry ->
      cond do
        String.starts_with?(entry, "@") -> String.ends_with?(r, entry)
        true -> r == entry
      end
    end)
  end

  defp normalize_allowed_recipients(list) do
    if Enum.all?(list, &is_binary/1) do
      normalized =
        list
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.downcase/1)
        |> Enum.uniq()

      if Enum.all?(normalized, &valid_allowed_recipient?/1), do: normalized, else: nil
    end
  end

  defp valid_allowed_recipient?("@" <> _domain = entry),
    do: Regex.match?(@addr_re, "recipient" <> entry)

  defp valid_allowed_recipient?(entry), do: Regex.match?(@addr_re, entry)

  defp valid_send_recipient?(recipient) when is_binary(recipient),
    do: Regex.match?(@addr_re, recipient)

  defp valid_send_recipient?(_recipient), do: false

  defp send_policy_note(nil) do
    "Sending is disabled because the global recipient setting is malformed. " <>
      "Fix it in Console Settings. From remains fixed and Bcc remains forbidden."
  end

  defp send_policy_note([]) do
    "The global recipient boundary is unrestricted: every syntactically valid recipient is allowed. " <>
      "A delegated Automation policy may still narrow auto-execution; otherwise the message requires manual approval. " <>
      "From is fixed and Bcc is not allowed."
  end

  defp send_policy_note(_allowed) do
    "Recipients must match the global allowed_recipients list. A delegated Automation policy may " <>
      "further narrow auto-execution but cannot expand this boundary; otherwise the message requires manual approval. " <>
      "From is fixed and Bcc is not allowed."
  end

  defp check_daily_cap(connection_id) do
    check_daily_cap_usage(today_count(connection_id))
  end

  # The executor-side authority check. Outstanding claims from the current local
  # day count alongside completed sends, and the caller holds an IMMEDIATE
  # transaction while this function runs and inserts its own claim.
  defp check_daily_capacity(connection_id, claimed_at) do
    start_at = start_of_day(claimed_at)

    claimed =
      from(c in SendClaim,
        where: c.connection_id == ^maybe(connection_id) and c.claimed_at >= ^start_at
      )
      |> Repo.aggregate(:count, :client_request_id)

    check_daily_cap_usage(sent_count_since(connection_id, start_at) + claimed)
  end

  defp check_daily_cap_usage(usage) do
    cap = daily_cap()

    cond do
      not is_integer(cap) or cap <= 0 -> :ok
      usage < cap -> :ok
      true -> {:error, "Daily send cap reached (#{cap}). Try again tomorrow or raise the cap."}
    end
  end

  defp has_crlf?(s), do: String.contains?(s, "\r") or String.contains?(s, "\n")

  # ── internals: persistence ───────────────────────────────────────────────────

  defp existing_send(crid), do: Repo.get_by(SentMessage, client_request_id: crid)

  defp complete_claim(%SendClaim{} = claim, effect, opts) do
    {:ok, row} =
      Repo.transaction(
        fn ->
          row = record(effect, Keyword.put(opts, :sent_at, claim.claimed_at))
          Repo.delete!(claim)
          row
        end,
        mode: :immediate
      )

    row
  end

  defp record(effect, opts) do
    Repo.insert!(%SentMessage{
      client_request_id: effect["client_request_id"],
      connection_id: effect["connection_id"],
      from_addr: effect["from"],
      to_json: Jason.encode!(effect["to"] || []),
      cc_json: Jason.encode!(effect["cc"] || []),
      recipients_json: Jason.encode!(effect["recipients"] || []),
      subject: effect["subject"],
      message_id: effect["message_id"],
      status: Keyword.fetch!(opts, :status),
      smtp_response: opts[:smtp_response],
      error: opts[:error],
      sent_at: Keyword.fetch!(opts, :sent_at)
    })
  end

  defp sent_outcome(%SentMessage{} = row, opts) do
    %{
      "message_id" => row.message_id,
      "recipients" => Jason.decode!(row.recipients_json),
      "from" => row.from_addr,
      "subject" => row.subject,
      "sent_at" => row.sent_at,
      "idempotent" => Keyword.get(opts, :idempotent, false)
    }
  end

  defp notify_sent(effect, disposition) do
    status =
      case disposition do
        :ok -> "SENT"
        :failed -> "FAILED"
        :outcome_unknown -> "OUTCOME UNKNOWN"
      end

    rcpts = Enum.join(effect["recipients"] || [], ", ")
    Mcp.Approvals.Notifier.notify("[mcp] email #{status}: \"#{effect["subject"]}\" -> #{rcpts}")
  end

  # ── internals: small helpers ─────────────────────────────────────────────────

  defp now do
    case Application.get_env(:mcp, :email_clock) do
      clock when is_function(clock, 0) -> clock.()
      _ -> System.system_time(:second)
    end
  end

  defp maybe(nil), do: nil
  defp maybe(v), do: v
  defp dedup(list), do: Enum.uniq(list)
  defp present(""), do: nil
  defp present(v) when is_binary(v), do: v
  defp present(_), do: nil
  defp trunc_bin(b) when is_binary(b), do: String.slice(b, 0, 500)
  defp trunc_bin(b), do: b |> inspect() |> String.slice(0, 500)

  defp client_request_id,
    do: "mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp message_id(from) do
    domain =
      case String.split(to_string(from), "@", parts: 2) do
        [_, d] -> d
        _ -> "localhost"
      end

    "<" <>
      Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false) <> "@" <> domain <> ">"
  end

  defp rfc2822_now do
    Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S +0000")
  end

  defp start_of_day(at) do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    with {:ok, utc} <- DateTime.from_unix(at),
         {:ok, dt} <- DateTime.shift_zone(utc, tz) do
      dt
      |> DateTime.to_date()
      |> DateTime.new!(~T[00:00:00], tz)
      |> DateTime.to_unix()
    else
      _ ->
        at - 86_400
    end
  end
end
