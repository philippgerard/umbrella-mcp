# Email tools (§10.3). v1 = the SEND tier — the sharpest capability in the
# umbrella. `email.send` does NOT transmit inline: it resolves a content-bound
# effect (From pinned, global recipient boundary checked, Bcc forbidden, headers
# injection-guarded) and routes it through the approval substrate. A delegated
# policy may auto-execute it within narrower recipient/cap/expiry bounds;
# otherwise it stages for a fresh Console passkey. The executor then re-validates
# + transmits via SMTP. With no EMAIL_* config the tools return a clear "not
# configured" error.

defmodule Mcp.Email.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)
  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}
end

defmodule Mcp.Tools.EmailSend do
  @moduledoc "Send an email. SENSITIVE and the highest-abuse tool in the umbrella: it does NOT transmit inline. Without a matching delegated auto-send policy, the message is staged in the Console for passkey confirmation and returns status \"pending_approval\" with a request_id to poll via email_check_approval_status. A delegated policy may instead auto-execute within its own recipient/cap/expiry bounds. The From address is pinned to the connected account (any from you pass is ignored), Bcc is rejected, and the global Console Settings recipient boundary always applies to the To+Cc union. An empty global list allows every syntactically valid recipient; a non-empty list permits only exact addresses or @domains. Delegated policies can narrow that boundary but cannot expand it. Call email_get_send_policy first."
  use Anubis.Server.Component, type: :tool, scopes: ["email:send"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.send"
  @impl Mcp.Tool
  def scopes, do: ["email:send"]

  # Sensitive, and auto-grantable through the SAME delegated framework as the
  # other contexts: the owner may grant a trusted connection bounded auto-send
  # (daily-count cap + recipient allow/deny + expiry), passkey-granted, audited,
  # notified. There is no notional dimension (amount_fn is nil ⇒ :not_applicable);
  # the allow/deny target is the recipient set (target_fn returns the LIST, so the
  # engine requires EVERY recipient in the allow-list / NONE in the deny-list). The
  # always-on tool-layer guards (From-pin, the global recipient boundary,
  # Bcc-forbidden, daily cap, notify-on-send) still apply to an auto-send too.
  @impl Mcp.Tool
  def policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "recipient",
      target_placeholder: "e.g. alice@example.com, ops@example.com",
      target_help: "Use complete recipient email addresses. Domain wildcards are not supported.",
      target_fn: &__MODULE__.policy_target/1
    }
  end

  @doc false
  # The allow/deny target is the resolved recipient union (To+Cc). A list ⇒ the
  # policy engine requires all-in-allow / none-in-deny.
  def policy_target(effect), do: effect["recipients"] || []

  schema do
    field :to, {:list, :string},
      required: true,
      description:
        "Recipient address(es), plain user@domain. Must satisfy the global Console Settings recipient boundary."

    field :cc, {:list, :string},
      required: false,
      description: "Cc address(es), same global recipient rules. Bcc is not supported."

    field :subject, :string, required: true, description: "Subject line (no newlines)."
    field :body, :string, required: true, description: "Plain-text body."
  end

  @impl true
  def execute(params, frame) do
    conn = Mcp.Tools.Conn.id(frame)
    p = s(params)

    args = %{"to" => p["to"], "cc" => p["cc"], "subject" => p["subject"], "body" => p["body"]}

    case Mcp.Email.prepare_send(args, conn) do
      {:ok, effect} ->
        result = Mcp.Approvals.submit("email.send", effect, connection_id: conn)
        Mcp.Tools.ApprovalReply.reply(result, frame, "email.check_approval_status")

      {:error, msg} ->
        {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.EmailGetSendPolicy do
  @moduledoc "Show the send policy for this connection BEFORE composing: the fixed From address, the global recipient boundary, whether that boundary currently permits every syntactically valid recipient, the Bcc prohibition, the daily send cap, and today's usage. This global boundary is separate from delegated Automation policies, which can only further restrict auto-execution."
  use Anubis.Server.Component, type: :tool, scopes: ["email:send"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.get_send_policy"
  @impl Mcp.Tool
  def scopes, do: ["email:send"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    {:reply, json(Mcp.Email.send_policy(Mcp.Tools.Conn.id(frame))), frame}
  end
end

defmodule Mcp.Tools.EmailCheckApprovalStatus do
  @moduledoc "Check the status of a staged email by its request_id. Returns status (pending|approved|denied|expired|executed) and, once executed, the outcome (message_id + recipients)."
  use Anubis.Server.Component, type: :tool, scopes: ["email:send"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["email:send"]

  schema do
    field :request_id, :string,
      required: true,
      description: "The request_id returned when the send was staged."
  end

  @impl true
  def execute(params, frame) do
    id = s(params)["request_id"]

    case Mcp.Approvals.public_status_for_connection(
           id,
           Mcp.Tools.Conn.id(frame),
           approval_tools()
         ) do
      nil -> {:reply, err("No such request_id: #{id}"), frame}
      status -> {:reply, json(status), frame}
    end
  end

  defp approval_tools,
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "email."))
end

# ── read tier (email:read) ───────────────────────────────────────────────────
# Metadata-first reads over IMAP. Bodies + subjects + sender names are passed
# through server-side redaction (OTP/2FA/reset-link stripping) before they reach
# the model — email:read is a secret-exfil vector. Not configured until EMAIL_IMAP_*.

defmodule Mcp.Tools.EmailListMailboxes do
  @moduledoc "List the mailboxes (folders) on the email account. The owner may restrict email reading to one folder and its subfolders; when that restriction is active this returns ONLY the readable folders plus restricted:true and the root folder name — call it first to discover what you can read."
  use Anubis.Server.Component, type: :tool, scopes: ["email:read"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.list_mailboxes"
  @impl Mcp.Tool
  def scopes, do: ["email:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: reply(Mcp.Email.list_mailboxes(), frame)
end

defmodule Mcp.Tools.EmailListMessages do
  @moduledoc "List the most recent messages in a mailbox (headers only: from, subject, date, flags — no bodies). Default mailbox INBOX, default 20 (max 50). Use the returned seq with email_get_message to read one. Subjects/sender names are server-redacted (secrets can hide in subject lines). The owner may restrict email reading to one folder and its subfolders; when active, the mailbox default becomes that folder (not INBOX) and other folders are unreadable — email_list_mailboxes shows exactly what you can read."
  use Anubis.Server.Component, type: :tool, scopes: ["email:read"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.list_messages"
  @impl Mcp.Tool
  def scopes, do: ["email:read"]

  schema do
    field :mailbox, :string,
      required: false,
      description:
        "Mailbox/folder name (default INBOX, or the restricted folder when the owner has enabled restricted reads)."

    field :limit, :integer, required: false, description: "Max messages (default 20, max 50)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Email.list_messages(s(params)), frame)
end

defmodule Mcp.Tools.EmailSearch do
  @moduledoc "Search a mailbox for messages matching a text query (IMAP TEXT search over the whole message). Returns matching headers only (use the returned seq with email_get_message to read one); default mailbox INBOX, default 20 results (max 50). Subjects/sender names in results are server-redacted. If the owner has restricted email reading to one folder, searches default to that folder and other folders are unreadable."
  use Anubis.Server.Component, type: :tool, scopes: ["email:read"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.search"
  @impl Mcp.Tool
  def scopes, do: ["email:read"]

  schema do
    field :query, :string, required: true, description: "Free-text query (IMAP TEXT search)."

    field :mailbox, :string,
      required: false,
      description:
        "Mailbox/folder name (default INBOX, or the restricted folder when the owner has enabled restricted reads)."

    field :limit, :integer, required: false, description: "Max results (default 20, max 50)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Email.search_messages(s(params)), frame)
end

defmodule Mcp.Tools.EmailGetMessage do
  @moduledoc "Read one message by its sequence number (from email_list_messages/email_search): headers plus one bounded, server-redacted MIME text representation. The result keeps the legacy body field and adds body_content_type, content_complete, omissions, and attachment metadata. Attachment bytes are never inlined; an oversized body is returned only as a bounded preview with content_complete:false. Secrets (OTP/2FA codes, reset links, high-entropy tokens) are stripped before you see them."
  use Anubis.Server.Component, type: :tool, scopes: ["email:read"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.get_message"
  @impl Mcp.Tool
  def scopes, do: ["email:read"]

  schema do
    field :seq, :integer,
      required: true,
      description: "Message sequence number (from list/search)."

    field :mailbox, :string,
      required: false,
      description:
        "Mailbox the seq belongs to (default INBOX, or the restricted folder when the owner has enabled restricted reads). Always pass the mailbox the seq came from."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Email.get_message(s(params)), frame)
end

# ── draft tier (email:write) ─────────────────────────────────────────────────

defmodule Mcp.Tools.EmailSaveDraft do
  @moduledoc "Compose an email and save it to the owner's Drafts mailbox (IMAP APPEND, flagged \\Draft). This is the PREFERRED way to write an email for the owner: a draft CANNOT be sent from here — the owner opens it in their own mail client, reviews it, and clicks Send. Use this (not email_send) whenever the owner will do the final send. To draft a REPLY that threads correctly, pass reply_to_seq (a seq from email_list_messages/email_search): it sets In-Reply-To/References, defaults the subject to \"Re: ...\", and quotes the original. From is fixed to the connected account; headers are injection-guarded. (email_send is the separate, approval-gated tier for when the agent must actually transmit.)"
  use Anubis.Server.Component, type: :tool, scopes: ["email:write"]
  use Mcp.Tool
  import Mcp.Email.ToolUtil
  @impl Mcp.Tool
  def name, do: "email.save_draft"
  @impl Mcp.Tool
  def scopes, do: ["email:write"]

  schema do
    field :to, {:list, :string},
      required: false,
      description:
        "Intended recipient(s), plain user@domain (stored in the draft only; not sent)."

    field :cc, {:list, :string}, required: false, description: "Cc recipient(s) for the draft."

    field :subject, :string,
      required: false,
      description:
        "Subject line (no newlines). Omit on a reply to auto-use \"Re: <original subject>\"."

    field :body, :string,
      required: true,
      description:
        "Plain-text body you compose. On a reply, the quoted original is appended below this automatically (unless quote_original:false)."

    field :reply_to_seq, :integer,
      required: false,
      description:
        "Make this a reply to the message with this sequence number (from email_list_messages/email_search): sets threading headers, the Re: subject, and quotes the original."

    field :reply_mailbox, :string,
      required: false,
      description:
        "Mailbox the reply_to_seq message lives in (default INBOX, or the restricted folder when the owner has enabled restricted reads — replying quotes a READ of the original, so it is subject to the same restriction)."

    field :quote_original, :boolean,
      required: false,
      description:
        "Append the quoted original beneath your reply body (default true). Only applies with reply_to_seq."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Email.save_draft(s(params)), frame)
end
