# CRM tools — the personal-CRM relationship layer over the CardDAV contacts
# (Mcp.Crm): interaction log, per-contact notes, tags, keep-in-touch cadences.
# Records key off the CardDAV contact UID (from contacts_search / contacts_get)
# but live in the umbrella's own crm.db — identity stays in CardDAV, the
# relationship history stays here. All writes are LOCAL-TIER (no approval
# gate): nothing leaves the box. The CardDAV writes that do
# (contacts_update_contact / contacts_delete_contact) keep their own gate.

defmodule Mcp.Crm.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}
end

defmodule Mcp.Tools.CrmLogInteraction do
  @moduledoc "Log an interaction with a contact (met / call / video / email / message / event / gift / other) into the personal CRM. Mutates: appends one dated interaction record; never edits prior ones (fix mistakes with crm_delete_interaction + re-log). contact_uid is the CardDAV UID from contacts_search / contacts_get; pass contact_name on the FIRST reference of a uid (it pins the display name locally — later calls resolve it automatically, and passing a different name renames the tracked contact). occurred_on is YYYY-MM-DD, defaulting to today; source tags who logged it (default \"manual\"; use \"agent\" for automated capture). Read back with crm_list_interactions or crm_get_profile."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.log_interaction"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :contact_uid, :string,
      required: true,
      description: "CardDAV contact UID (from contacts_search / contacts_get)."

    field :contact_name, :string,
      required: false,
      description:
        "Display name; REQUIRED on the first reference of a uid, optional after (a different name renames the tracked contact)."

    field :kind, :string,
      required: true,
      description: "One of: met, call, video, email, message, event, gift, other."

    field :summary, :string,
      required: true,
      description:
        "What happened — free text, e.g. \"Dinner at Luigi's, talked about her new job\"."

    field :occurred_on, :string,
      required: false,
      description: "Date of the interaction (YYYY-MM-DD). Default: today."

    field :source, :string,
      required: false,
      description: "Who logged it, e.g. \"manual\" (default) or \"agent\"."
  end

  @impl true
  def execute(params, frame), do: Mcp.Crm.log_interaction(params) |> reply(frame)
end

defmodule Mcp.Tools.CrmListInteractions do
  @moduledoc "List logged CRM interactions, newest first — for one contact (contact_uid) or across everyone. Filter by kind and/or an inclusive occurred_on date window (from / to, YYYY-MM-DD). Use crm_get_profile for the full picture of one person (notes + tags + cadence included); use crm_search to find interactions by topic keywords. Returns {interactions: [...], count}."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.list_interactions"
  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
    field :contact_uid, :string,
      required: false,
      description: "Restrict to one contact (CardDAV UID). Default: all contacts."

    field :kind, :string,
      required: false,
      description: "Restrict to one kind: met, call, video, email, message, event, gift, other."

    field :from, :string,
      required: false,
      description: "Earliest occurred_on (YYYY-MM-DD, inclusive)."

    field :to, :string,
      required: false,
      description: "Latest occurred_on (YYYY-MM-DD, inclusive)."

    field :limit, :integer, required: false, description: "Max rows (default 50, max 500)."
  end

  @impl true
  def execute(params, frame) do
    params
    |> Mcp.Crm.list_interactions()
    |> case do
      {:ok, rows} -> {:ok, %{"interactions" => rows, "count" => length(rows)}}
      other -> other
    end
    |> reply(frame)
  end
end

defmodule Mcp.Tools.CrmDeleteInteraction do
  @moduledoc "Delete ONE logged CRM interaction by its id (from crm_list_interactions / crm_get_profile). Mutates: removes the record permanently — there is no undo; the usual fix for a wrong entry is delete + crm_log_interaction with corrected fields. To purge a whole person use crm_forget_contact instead."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.delete_interaction"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :id, :integer,
      required: true,
      description: "Interaction id (from crm_list_interactions)."
  end

  @impl true
  def execute(%{id: id}, frame), do: Mcp.Crm.delete_interaction(id) |> reply(frame)
end

defmodule Mcp.Tools.CrmAddNote do
  @moduledoc "Attach a durable free-text note to a contact in the personal CRM — background, preferences, family details, gift ideas, things to remember. Notes differ from interactions: an interaction is a dated event (\"had dinner\"), a note is standing knowledge (\"vegetarian; two kids: Mia and Ben\"). Pass pinned:true for the handful of facts that should always top the profile. contact_name is required on the first reference of a uid (see crm_log_interaction). Edit later with crm_update_note; read via crm_get_profile."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.add_note"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :contact_uid, :string,
      required: true,
      description: "CardDAV contact UID (from contacts_search / contacts_get)."

    field :contact_name, :string,
      required: false,
      description: "Display name; REQUIRED on the first reference of a uid, optional after."

    field :body, :string, required: true, description: "The note text."

    field :pinned, :boolean,
      required: false,
      description: "Pin the note to the top of the profile (default false)."
  end

  @impl true
  def execute(params, frame), do: Mcp.Crm.add_note(params) |> reply(frame)
end

defmodule Mcp.Tools.CrmUpdateNote do
  @moduledoc "Edit an existing CRM note by id (from crm_get_profile): replace its body and/or toggle pinned. Pass at least one of the two; an omitted field keeps its current value. Mutates the note in place (updated_at is refreshed). Use crm_add_note for new knowledge and crm_delete_note to remove one."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.update_note"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :id, :integer, required: true, description: "Note id (from crm_get_profile)."
    field :body, :string, required: false, description: "New note text (omit to keep)."
    field :pinned, :boolean, required: false, description: "New pinned state (omit to keep)."
  end

  @impl true
  def execute(%{id: id} = params, frame), do: Mcp.Crm.update_note(id, params) |> reply(frame)
end

defmodule Mcp.Tools.CrmDeleteNote do
  @moduledoc "Delete ONE CRM note by its id (from crm_get_profile). Mutates: removes the note permanently — no undo. To purge a whole person use crm_forget_contact instead."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.delete_note"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :id, :integer, required: true, description: "Note id (from crm_get_profile)."
  end

  @impl true
  def execute(%{id: id}, frame), do: Mcp.Crm.delete_note(id) |> reply(frame)
end

defmodule Mcp.Tools.CrmGetProfile do
  @moduledoc "Everything the CRM knows about one contact: display name, tags, keep-in-touch cadence, all notes (pinned first), recent manual interactions, and up to 10 owner-confirmed metadata-only chat days. It reports separate manual-interaction/chat-day counts; last_contacted_on is the newer of a manual interaction or confirmed outbound direct chat, while inbound-only chat never advances it. THE tool for meeting prep — combine with cal_get_upcoming and email_search for a full brief. Errors when the uid has no CRM records yet (start with crm_log_interaction or crm_add_note, or confirm a chat identity in Console). Pass include_contact_details:true to also fetch the live CardDAV card (emails, phone, birthday — remote and slower; degrades to a contact_skipped marker when CardDAV is unreachable)."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.get_profile"
  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
    field :contact_uid, :string,
      required: true,
      description: "CardDAV contact UID (from contacts_search / crm_list_contacts)."

    field :interaction_limit, :integer,
      required: false,
      description: "How many recent interactions to include (default 10, max 50)."

    field :include_contact_details, :boolean,
      required: false,
      description: "Also fetch the live CardDAV card (remote — slower). Default false."
  end

  @impl true
  def execute(%{contact_uid: uid} = params, frame),
    do: Mcp.Crm.get_profile(uid, params) |> reply(frame)
end

defmodule Mcp.Tools.CrmListContacts do
  @moduledoc "The tracked-contacts index of the personal CRM: everyone with CRM records, alphabetically, each with manual-interaction, note, and owner-confirmed chat-day counts plus last_contacted_on, tags, and cadence. last_contacted_on includes confirmed outbound direct chat; inbound-only chat is visible in the count but does not advance it. This lists only contacts the CRM knows about — for the full CardDAV addressbook use contacts_list. Filter with q (case-insensitive substring on the name) and/or tag (exact, normalized lowercase). Returns {contacts: [...], count}."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.list_contacts"
  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
    field :q, :string,
      required: false,
      description: "Case-insensitive substring to match against the display name."

    field :tag, :string, required: false, description: "Only contacts carrying this tag."
    field :limit, :integer, required: false, description: "Max rows (default 50, max 500)."
  end

  @impl true
  def execute(params, frame) do
    params
    |> Mcp.Crm.list_contacts()
    |> case do
      {:ok, rows} -> {:ok, %{"contacts" => rows, "count" => length(rows)}}
      other -> other
    end
    |> reply(frame)
  end
end

defmodule Mcp.Tools.CrmSearch do
  @moduledoc "Keyword-search the personal CRM across note bodies AND interaction summaries (BM25-ranked FTS; terms are stemmed and prefix-matched). Use this to answer \"who did I talk to about X\" or \"what do I know about Y\"; use crm_list_interactions for a chronological dump and crm_get_profile for one person. Each hit carries type (note | interaction), its id, the contact, a text excerpt, and a date. Returns {results: [...], best match first}."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.search"
  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
    field :query, :string,
      required: true,
      description: "Keyword(s) to match; stemmed and prefix-matched."

    field :limit, :integer, required: false, description: "Max results (default 20, max 100)."
  end

  @impl true
  def execute(%{query: query} = params, frame) do
    query
    |> Mcp.Crm.search(Map.get(params, :limit, 20))
    |> case do
      {:ok, rows} -> {:ok, %{"results" => rows, "count" => length(rows)}}
      other -> other
    end
    |> reply(frame)
  end
end

defmodule Mcp.Tools.CrmSetCadence do
  @moduledoc "Set (or clear) a keep-in-touch cadence for a contact: \"I want to be in touch with this person every N days.\" Once set, the contact appears in crm_get_overdue when the latest manual interaction or owner-confirmed outbound direct-chat day is older than interval_days; inbound-only chat does not reset it. snoozed_until (YYYY-MM-DD) suppresses the nudge until that date. Pass clear:true to remove the cadence entirely (interval_days is then ignored). Upserts: calling again replaces the previous cadence. contact_name is required on the first reference of a uid (see crm_log_interaction)."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.set_cadence"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :contact_uid, :string,
      required: true,
      description: "CardDAV contact UID (from contacts_search / crm_list_contacts)."

    field :contact_name, :string,
      required: false,
      description: "Display name; REQUIRED on the first reference of a uid, optional after."

    field :interval_days, :integer,
      required: false,
      description: "Desired contact interval in days (1-3650). Required unless clear:true."

    field :snoozed_until, :string,
      required: false,
      description: "Suppress overdue nudges until this date (YYYY-MM-DD). Omit for none."

    field :clear, :boolean,
      required: false,
      description: "Remove the cadence for this contact instead of setting one."
  end

  @impl true
  def execute(params, frame) do
    if Map.get(params, :clear, false) == true do
      Mcp.Crm.clear_cadence(params[:contact_uid]) |> reply(frame)
    else
      Mcp.Crm.set_cadence(params) |> reply(frame)
    end
  end
end

defmodule Mcp.Tools.CrmGetOverdue do
  @moduledoc "Keep-in-touch nudges: every contact whose cadence (crm_set_cadence) is due — the latest manual interaction or owner-confirmed outbound direct-chat day is at least interval_days old, or neither exists. Inbound-only chat does not reset cadence. Skips contacts snoozed past today. Never-contacted entries come first, then most-overdue first; each row carries days_overdue, last_contacted_on, and due_since. Resolve a nudge by actually reaching out (a future bridge upload can record outbound chat), logging it with crm_log_interaction, snoozing, or clearing the cadence. Returns {overdue: [...], count}."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.get_overdue"
  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
    field :limit, :integer, required: false, description: "Max rows (default 50, max 200)."
  end

  @impl true
  def execute(params, frame) do
    {:ok, rows} = Mcp.Crm.overdue(params)
    {:reply, json(%{"overdue" => rows, "count" => length(rows)}), frame}
  end
end

defmodule Mcp.Tools.CrmTagContact do
  @moduledoc "Add a tag to a contact in the personal CRM (e.g. family, friends, work, book-club). Tags are normalized to trimmed lowercase, so \"Family\" and \"family\" are the same tag; commas are not allowed. Tagging an already-tagged contact is a no-op (added:false). Filter the index by tag with crm_list_contacts; remove with crm_untag_contact. contact_name is required on the first reference of a uid (see crm_log_interaction)."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.tag_contact"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :contact_uid, :string,
      required: true,
      description: "CardDAV contact UID (from contacts_search / crm_list_contacts)."

    field :contact_name, :string,
      required: false,
      description: "Display name; REQUIRED on the first reference of a uid, optional after."

    field :tag, :string,
      required: true,
      description: "The tag (max 50 chars, no commas; stored lowercase)."
  end

  @impl true
  def execute(params, frame), do: Mcp.Crm.tag_contact(params) |> reply(frame)
end

defmodule Mcp.Tools.CrmUntagContact do
  @moduledoc "Remove a tag from a contact in the personal CRM. The tag is matched after the same normalization crm_tag_contact applies (trimmed lowercase). Errors when the contact does not carry the tag. Returns the contact's remaining tags."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.untag_contact"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :contact_uid, :string, required: true, description: "CardDAV contact UID."
    field :tag, :string, required: true, description: "The tag to remove."
  end

  @impl true
  def execute(%{contact_uid: uid, tag: tag}, frame),
    do: Mcp.Crm.untag_contact(uid, tag) |> reply(frame)
end

defmodule Mcp.Tools.CrmListOrphans do
  @moduledoc "CRM hygiene: list tracked contacts whose CardDAV uid no longer exists on the server (the contact was deleted or merged upstream, orphaning its CRM records). Dials CardDAV (remote) and errors when it is unreachable/unconfigured rather than mislabeling everyone as orphaned. Resolve each orphan with crm_relink_contact (records belong to a surviving contact under a new uid) or crm_forget_contact (the person is gone for good). Returns {orphans: [...], count} — each row is a crm_list_contacts entry."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.list_orphans"
  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    Mcp.Crm.orphans()
    |> case do
      {:ok, rows} -> {:ok, %{"orphans" => rows, "count" => length(rows)}}
      other -> other
    end
    |> reply(frame)
  end
end

defmodule Mcp.Tools.CrmRelinkContact do
  @moduledoc "Move EVERY CRM record (interactions, notes, tags, cadence, and confirmed external chat-identity links) from one contact uid to another — the fix when a CardDAV merge or re-creation changed a contact's UID and crm_list_orphans flagged the old one. Merging into an already-tracked uid de-duplicates tags and keeps the target's existing cadence; new_name (or the old tracked name) becomes the target's display name. The old uid's CRM entry disappears. Mutates permanently — double-check both uids (contacts_search shows the live one)."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.relink_contact"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  schema do
    field :old_uid, :string,
      required: true,
      description: "The tracked uid to move records away from (e.g. an orphan)."

    field :new_uid, :string,
      required: true,
      description: "The live CardDAV uid to move records to (from contacts_search)."

    field :new_name, :string,
      required: false,
      description: "Display name for the target (default: the old tracked name)."
  end

  @impl true
  def execute(%{old_uid: old_uid, new_uid: new_uid} = params, frame),
    do: Mcp.Crm.relink(old_uid, new_uid, params[:new_name]) |> reply(frame)
end

defmodule Mcp.Tools.CrmForgetContact do
  @moduledoc "Purge EVERY CRM record for one contact: the tracked entry, interactions, notes, tags, cadence, confirmed external chat-identity links, and chat activity. Minimal HMAC tombstones suppress those provider identities if a later bridge replay sees them again. Irreversible — there is no undo and no approval gate (the data is local-tier). Use for orphans of people who are truly gone, or to honor a \"delete what you know about me\". This does NOT touch the CardDAV contact itself — that is contacts_delete_contact (approval-gated). Returns deletion counts plus the name."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:write"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil
  @impl Mcp.Tool
  def name, do: "crm.forget_contact"
  @impl Mcp.Tool
  def scopes, do: ["crm:write"]

  # "forget" is not one of the derive_annotations destructive verbs, but this
  # IS a bulk permanent delete — say so to clients.
  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => true, "idempotentHint" => false}

  schema do
    field :contact_uid, :string, required: true, description: "The tracked contact uid to purge."
  end

  @impl true
  def execute(%{contact_uid: uid}, frame), do: Mcp.Crm.forget(uid) |> reply(frame)
end

defmodule Mcp.Tools.CrmListChatActivity do
  @moduledoc "List owner-confirmed, metadata-only direct-chat daily aggregates from the local Beeper bridge. Returns contact, network, a privacy-safe stable account_ref, local date, first/last UTC timestamps, and inbound/outbound counts; never message content, chat titles, raw provider identifiers, candidates, or ignored identities. Filter by CardDAV contact_uid, network (signal | telegram | whatsapp), and inclusive YYYY-MM-DD from/to bounds. The response is bounded to 500 newest rows; count is the returned-row count and truncated=true means older matching rows exist, so narrow the filters. Only days with outbound_count > 0 influence crm_get_overdue; inbound-only activity remains visible here but does not reset cadence."
  use Anubis.Server.Component, type: :tool, scopes: ["crm:read"]
  use Mcp.Tool
  import Mcp.Crm.ToolUtil

  @impl Mcp.Tool
  def name, do: "crm.list_chat_activity"

  @impl Mcp.Tool
  def scopes, do: ["crm:read"]

  schema do
    field :contact_uid, :string,
      required: false,
      description: "Restrict to one owner-confirmed CardDAV contact UID."

    field :network, :string,
      required: false,
      description: "Restrict to signal, telegram, or whatsapp."

    field :from, :string,
      required: false,
      description: "Earliest local_date (YYYY-MM-DD, inclusive)."

    field :to, :string,
      required: false,
      description: "Latest local_date (YYYY-MM-DD, inclusive)."

    field :limit, :integer, required: false, description: "Max rows (default/max 500)."
  end

  @impl true
  def execute(params, frame) do
    params
    |> Mcp.Crm.ChatActivity.list_activity_page()
    |> case do
      {:ok, %{activity: rows, truncated: truncated}} ->
        {:ok, %{"activity" => rows, "count" => length(rows), "truncated" => truncated}}

      other ->
        other
    end
    |> reply(frame)
  end
end
