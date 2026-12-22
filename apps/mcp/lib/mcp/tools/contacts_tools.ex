# Contacts tools — CardDAV reads (contacts:read) plus the approval-gated
# writes (contacts:write). All calls go to the configured CardDAV server via
# Mcp.Contacts; with no CARDDAV_* config they return a clear "not configured"
# error. The writes (update/delete) NEVER execute inline: they stage a
# content-bound effect through the §13.5 approval gate (Mcp.Approvals.submit),
# and Mcp.Approvals.Executor runs exactly the staged bytes after the owner's
# passkey ceremony (or a delegated auto-policy).

defmodule Mcp.Contacts.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}

  # A user-supplied positive-integer limit, clamped to [1, max]; anything else
  # (absent, nil, non-integer) takes the default.
  def clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  def clamp(_, default, _max), do: default

  # Build a partial-change map: skip nil values so absent fields keep their value.
  def put_if(map, _k, nil), do: map
  def put_if(map, k, v), do: Map.put(map, k, v)
end

defmodule Mcp.Tools.ContactsListAddressbooks do
  @moduledoc "List the addressbooks on the CardDAV server. Use this first to discover the addressbook name or URL/ID to pass as the `addressbook` arg of contacts_list. Takes no parameters."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:read"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.list_addressbooks"
  @impl Mcp.Tool
  def scopes, do: ["contacts:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    case Mcp.Contacts.list_addressbooks() do
      {:ok, books} -> {:reply, json(%{"addressbooks" => books}), frame}
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.ContactsList do
  @moduledoc "List contacts from the CardDAV server, sorted by name — across all addressbooks or one named/identified addressbook (from contacts_list_addressbooks). Use contacts_search when you are looking for a specific person; use this to browse. Each contact carries its uid + href (pass either to contacts_get), emails, phones, and any parsed IMPP/social-profile endpoints. Default limit 50 (max 500). Results may come from a short-lived server-side cache (about 5 minutes); a confirmed contact write refreshes it immediately."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:read"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.list"
  @impl Mcp.Tool
  def scopes, do: ["contacts:read"]

  schema do
    field :addressbook, :string,
      required: false,
      description: "Addressbook name or URL/ID (from contacts_list_addressbooks). Default: all."

    field :limit, :integer,
      required: false,
      description: "Max contacts to return (default 50, max 500)."
  end

  @impl true
  def execute(params, frame) do
    limit = Mcp.Contacts.ToolUtil.clamp(Map.get(params, :limit), 50, 500)

    Mcp.Contacts.list_contacts(%{addressbook: Map.get(params, :addressbook), limit: limit})
    |> wrap()
    |> reply(frame)
  end

  defp wrap({:ok, contacts}), do: {:ok, %{"contacts" => contacts, "count" => length(contacts)}}
  defp wrap(other), do: other
end

defmodule Mcp.Tools.ContactsSearch do
  @moduledoc "Search contacts by a case-insensitive substring matched over name (FN), email addresses, and organization. Use this to find a specific person (e.g. before writing an email); use contacts_list to browse. The match is a plain substring, not fuzzy — IMPP/social handles are returned on hits but are not search evidence here. Each hit carries its uid + href (pass either to contacts_get), phones, and parsed messaging/social endpoints. Results may come from a short-lived server-side cache (about 5 minutes); a confirmed contact write refreshes it immediately."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:read"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.search"
  @impl Mcp.Tool
  def scopes, do: ["contacts:read"]

  schema do
    field :query, :string,
      required: true,
      description: "Substring to match (case-insensitive) against name, emails, and org."

    field :limit, :integer,
      required: false,
      description: "Max matches to return (default 25, max 200)."
  end

  @impl true
  def execute(params, frame) do
    limit = Mcp.Contacts.ToolUtil.clamp(Map.get(params, :limit), 25, 200)

    Mcp.Contacts.search(Map.get(params, :query) || "", %{limit: limit})
    |> wrap()
    |> reply(frame)
  end

  defp wrap({:ok, contacts}), do: {:ok, %{"contacts" => contacts, "count" => length(contacts)}}
  defp wrap(other), do: other
end

defmodule Mcp.Tools.ContactsGet do
  @moduledoc "Fetch one contact's full details by uid OR href (from contacts_list / contacts_search — pass exactly one). An href must point at the configured CardDAV server; any other origin is refused before a request is made. Returns name, given/family name, all emails and phone numbers, parsed IMPP and social-profile endpoints, org, note, and birthday when set. A uid lookup may come from a short-lived server-side cache (about 5 minutes); an href lookup always fetches the live card."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:read"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.get"
  @impl Mcp.Tool
  def scopes, do: ["contacts:read"]

  schema do
    field :uid, :string,
      required: false,
      description: "Contact UID (from contacts_list / contacts_search)."

    field :href, :string,
      required: false,
      description:
        "Contact href (from contacts_list / contacts_search). Must be on the configured CardDAV server."
  end

  @impl true
  def execute(params, frame) do
    Mcp.Contacts.get(%{uid: Map.get(params, :uid), href: Map.get(params, :href)})
    |> wrap()
    |> reply(frame)
  end

  defp wrap({:ok, contact}), do: {:ok, %{"contact" => contact}}
  defp wrap(other), do: other
end

defmodule Mcp.Tools.ContactsBirthdays do
  @moduledoc "Upcoming birthdays within the next N days (default 30, max 366), from the BDAY field of the CardDAV contacts. Year-agnostic — a contact with a year-less birthday (--MMDD) is included too — and wraps correctly over the year end. Sorted by next occurrence; each entry has next_birthday (ISO date), in_days, and turns (the age they turn, only when the birth year is known). Results may come from a short-lived server-side cache (about 5 minutes)."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:read"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.birthdays"
  @impl Mcp.Tool
  def scopes, do: ["contacts:read"]

  schema do
    field :days, :integer,
      required: false,
      description: "Look-ahead window in days (default 30, max 366)."
  end

  @impl true
  def execute(params, frame) do
    Mcp.Contacts.upcoming_birthdays(Map.get(params, :days))
    |> wrap()
    |> reply(frame)
  end

  defp wrap({:ok, entries}), do: {:ok, %{"birthdays" => entries, "count" => length(entries)}}
  defp wrap(other), do: other
end

# ── write tools (gated by the §13.5 approval substrate) ───────────────────────

defmodule Mcp.Tools.ContactsCreateContact do
  @moduledoc "Create a NEW contact on the CardDAV server. Direct (NOT approval-gated), unlike contacts_update_contact / contacts_delete_contact: a create cannot destroy or modify existing data, and the write is create-only (If-None-Match: *) so it can never overwrite an existing card — the same create-direct / mutate-gated split the calendar uses. Requires a name (or given_name / family_name — the display name is derived). Optional: emails, phones, org, note, birthday (YYYY-MM-DD, or --MMDD for year-less). addressbook (name or URL from contacts_list_addressbooks) is REQUIRED when more than one addressbook exists. Returns the new contact's uid + href, immediately usable with contacts_get and the crm_* tools; the contacts read cache is refreshed."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:write"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.create_contact"
  @impl Mcp.Tool
  def scopes, do: ["contacts:write"]

  schema do
    field :name, :string,
      required: false,
      description: "Display name (FN). Required unless given_name / family_name is passed."

    field :given_name, :string, required: false, description: "Given (first) name."
    field :family_name, :string, required: false, description: "Family (last) name."
    field :emails, {:list, :string}, required: false, description: "Email addresses."
    field :phones, {:list, :string}, required: false, description: "Phone numbers."
    field :org, :string, required: false, description: "Organization."
    field :note, :string, required: false, description: "Free-text note on the card."

    field :birthday, :string,
      required: false,
      description: "Birthday (BDAY): YYYY-MM-DD, or --MMDD for a year-less birthday."

    field :addressbook, :string,
      required: false,
      description:
        "Target addressbook name or URL (from contacts_list_addressbooks). Required when more than one addressbook exists."
  end

  @impl true
  def execute(params, frame) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    fields =
      %{}
      |> put_if(:name, p["name"])
      |> put_if(:given_name, p["given_name"])
      |> put_if(:family_name, p["family_name"])
      |> put_if(:emails, p["emails"])
      |> put_if(:phones, p["phones"])
      |> put_if(:org, p["org"])
      |> put_if(:note, p["note"])
      |> put_if(:birthday, p["birthday"])

    Mcp.Contacts.create_contact(fields, %{addressbook: p["addressbook"]})
    |> reply(frame)
  end
end

defmodule Mcp.Tools.ContactsUpdateContact do
  @moduledoc "Update an existing contact (partial — omitted fields keep their current value; unmodeled data like photos, addresses, and custom fields survives untouched). MUTATES data and is SENSITIVE / approval-gated: it does NOT update inline — it routes through the owner approval gate, returning a pending_approval status with a request_id; the owner confirms via passkey (or it auto-executes under a delegated policy). Poll contacts_check_approval_status with that request_id. Pass the href from contacts_list / contacts_search / contacts_get; it must be on the configured CardDAV server. Providing emails or phones replaces the FULL list (an empty list clears it); an empty string clears a text field. The update is bound to the contact's state at staging time (ETag If-Match), so a concurrent change fails safely instead of overwriting."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:write"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.update_contact"
  @impl Mcp.Tool
  def scopes, do: ["contacts:write"]

  # No notional dimension (amount_fn nil ⇒ :not_applicable for $-caps); the
  # allow/deny target is the contact identity (UID, else the pinned href), so a
  # delegated policy can gate WHICH contacts a connection may touch.
  @impl Mcp.Tool
  def policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "vCard UID",
      target_placeholder: "e.g. contact-uid-1, contact-uid-2",
      target_help:
        "Use uid from contacts.list/search/get and copy it exactly; matching is case-sensitive. UID-less cards use their full href; this is not an address-book scope.",
      target_fn: &__MODULE__.policy_target/1,
      target_match: :case_sensitive,
      approval_ttl: 86_400
    }
  end

  @doc false
  def policy_target(effect), do: effect["uid"] || effect["href"]

  schema do
    field :href, :string,
      required: true,
      description:
        "Contact href from contacts_list / contacts_search / contacts_get. Must be on the configured CardDAV server."

    field :name, :string, required: false, description: "New display name (FN)."
    field :given_name, :string, required: false, description: "New given (first) name."
    field :family_name, :string, required: false, description: "New family (last) name."

    field :emails, {:list, :string},
      required: false,
      description:
        "Full replacement list of email addresses — replaces ALL existing emails; [] clears them."

    field :phones, {:list, :string},
      required: false,
      description:
        "Full replacement list of phone numbers — replaces ALL existing phones; [] clears them."

    field :org, :string, required: false, description: "New organization."
    field :note, :string, required: false, description: "New note."

    field :birthday, :string,
      required: false,
      description: "New birthday (BDAY): YYYY-MM-DD, or --MMDD for a year-less birthday."
  end

  @impl true
  def execute(params, frame) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    changes =
      %{}
      |> put_if(:name, p["name"])
      |> put_if(:given_name, p["given_name"])
      |> put_if(:family_name, p["family_name"])
      |> put_if(:emails, p["emails"])
      |> put_if(:phones, p["phones"])
      |> put_if(:org, p["org"])
      |> put_if(:note, p["note"])
      |> put_if(:birthday, p["birthday"])

    if changes == %{} do
      {:reply, err("no changes provided (pass at least one field to update)"), frame}
    else
      case Mcp.Contacts.prepare_update(p["href"], changes) do
        {:ok, effect} ->
          result =
            Mcp.Approvals.submit("contacts.update_contact", effect,
              connection_id: Mcp.Tools.Conn.id(frame)
            )

          Mcp.Tools.ApprovalReply.reply(result, frame, "contacts.check_approval_status")

        {:error, msg} ->
          {:reply, err(msg), frame}
      end
    end
  end
end

defmodule Mcp.Tools.ContactsDeleteContact do
  @moduledoc "Delete a contact. MUTATES data and is SENSITIVE / approval-gated: it does NOT delete inline — it routes through the owner approval gate, returning a pending_approval status with a request_id; the owner confirms via passkey (or it auto-executes under a delegated policy). Poll contacts_check_approval_status with that request_id for the outcome. Pass the href from contacts_list / contacts_search / contacts_get; it must be on the configured CardDAV server. The current contact is fetched at staging time so the approval shows WHO will be deleted, and the delete is bound to that state (ETag If-Match) — a concurrent change fails safely."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:write"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.delete_contact"
  @impl Mcp.Tool
  def scopes, do: ["contacts:write"]

  # Same profile as contacts.update_contact: no notional dimension; allow/deny
  # by contact identity (UID, else the pinned href).
  @impl Mcp.Tool
  def policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "vCard UID",
      target_placeholder: "e.g. contact-uid-1, contact-uid-2",
      target_help:
        "Use uid from contacts.list/search/get and copy it exactly; matching is case-sensitive. UID-less cards use their full href; this is not an address-book scope.",
      target_fn: &__MODULE__.policy_target/1,
      target_match: :case_sensitive,
      approval_ttl: 86_400
    }
  end

  @doc false
  def policy_target(effect), do: effect["uid"] || effect["href"]

  schema do
    field :href, :string,
      required: true,
      description:
        "Contact href from contacts_list / contacts_search / contacts_get. Must be on the configured CardDAV server."
  end

  @impl true
  def execute(params, frame) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    case Mcp.Contacts.prepare_delete(p["href"]) do
      {:ok, effect} ->
        result =
          Mcp.Approvals.submit("contacts.delete_contact", effect,
            connection_id: Mcp.Tools.Conn.id(frame)
          )

        Mcp.Tools.ApprovalReply.reply(result, frame, "contacts.check_approval_status")

      {:error, msg} ->
        {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.ContactsCheckApprovalStatus do
  @moduledoc "Check the status of a staged sensitive contacts action by its request_id. Returns status (pending|approved|denied|expired|executed) and, once executed, the outcome."
  use Anubis.Server.Component, type: :tool, scopes: ["contacts:read"]
  use Mcp.Tool
  import Mcp.Contacts.ToolUtil
  @impl Mcp.Tool
  def name, do: "contacts.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["contacts:read"]

  schema do
    field :request_id, :string,
      required: true,
      description: "The request_id returned when the action was staged."
  end

  @impl true
  def execute(params, frame) do
    id = Map.new(params, fn {k, v} -> {to_string(k), v} end)["request_id"]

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
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "contacts."))
end
