defmodule Mcp.Contacts do
  @moduledoc """
  Contacts context — a CardDAV (RFC 6352) client, the addressbook sibling of
  `Mcp.Caldav`. A hand-rolled client: Basic-auth PROPFIND (addressbook
  discovery/listing) + a two-step vCard fetch (a cheap Depth-1 getetag
  PROPFIND lists the member hrefs, then REPORT addressbook-multiget pulls
  the cards in bounded concurrent batches) + GET (single vCard) + PUT/DELETE
  (the §13.5 approval-gated writes) over `Mcp.Finch`, with `Mcp.Contacts.Xml`
  (multistatus) and `Mcp.Contacts.Vcard` parsing.
  Stateless (no repo), except for a short TTL read-cache over the full vCard
  fetch (`Mcp.Contacts.Cache`, `CARDDAV_CACHE_TTL_MS`, default 5 minutes,
  0 disables): only a FULLY successful fetch is cached, the addressbook
  listing is never cached, and every successful write flushes it.

  Writes never run inline: `prepare_update/2` / `prepare_delete/1` resolve the
  full effect (the surgically patched vCard bytes + the current ETag) at STAGE
  time, and `put_contact/3` / `delete_contact/2` are only ever called from
  `Mcp.Approvals.Executor` with the staged bytes, sending the staged ETag as
  `If-Match` — a concurrent change (HTTP 412/404) is `{:error, :drift}`, the
  re-stage signal.

  Config comes from `:mcp, :carddav_*` (CARDDAV_BASE_URL/USERNAME/PASSWORD,
  optional CARDDAV_REQUEST_TIMEOUT_MS, CARDDAV_MAX_RESPONSE_BYTES,
  CARDDAV_XML_MAX_TEXT_BYTES, CARDDAV_XML_MAX_HEAP_WORDS,
  CARDDAV_XML_PARSE_TIMEOUT_MS, and CARDDAV_MULTIGET_BATCH); when unset, calls
  return a clear "not configured" error. Agent-supplied hrefs are pinned to the
  configured base origin BEFORE any request goes out, so the Basic-auth
  credentials can never be sent to a foreign host.
  """
  alias Mcp.Contacts.Vcard
  alias Mcp.Contacts.Xml

  @default_timeout 15_000
  @default_max_response_bytes 25 * 1024 * 1024
  @default_max_xml_text_bytes 256 * 1024
  @default_max_xml_heap_words 4_000_000
  @default_xml_parse_timeout_ms 5_000
  @default_multiget_batch 50
  @multiget_concurrency 4
  @task_scheduling_margin_ms 1_000
  @not_configured "CardDAV is not configured (set CARDDAV_BASE_URL, CARDDAV_USERNAME, CARDDAV_PASSWORD)."

  # ── public API ────────────────────────────────────────────────────────────────

  @doc "List the addressbooks. Returns {:ok, [%{id,name,url}]} | {:error, msg}."
  def list_addressbooks do
    with {:ok, home} <- addressbook_home(:resilient),
         {:ok, xml} <- propfind(home, "1", addressbooks_propfind_body()),
         {:ok, responses} <- Xml.parse_multistatus_strict(xml) do
      {:ok, addressbooks_from(home, responses)}
    end
  end

  @doc """
  List contacts across all (or one) addressbook, sorted by display name.
  `opts`: %{addressbook: name|url|nil, limit: pos_integer|nil}.
  """
  def list_contacts(opts \\ %{}) do
    with {:ok, books} <- target_books(opts[:addressbook]),
         {:ok, contacts} <- fetch_all_contacts(books) do
      {:ok, sort_and_limit(contacts, opts[:limit])}
    end
  end

  @doc """
  Fetch a complete CardDAV contact set for identity-review decisions.

  Unlike `list_contacts/1`, any failed addressbook or multiget batch is an
  error. Callers must not confirm or reject an external identity against a
  partial addressbook snapshot.
  """
  def list_contacts_complete(opts \\ %{}) do
    with {:ok, books} <- target_books_complete(opts[:addressbook]),
         {:ok, contacts} <- fetch_all_contacts_complete(books) do
      {:ok, sort_and_limit(contacts, opts[:limit])}
    end
  end

  @doc """
  Case-insensitive substring search over name (FN), emails, and org. Fetches
  the addressbooks and filters client-side (fine at personal-addressbook
  scale). `opts`: %{limit: pos_integer|nil}.
  """
  def search(query, opts \\ %{}) when is_binary(query) do
    q = query |> String.trim() |> String.downcase()

    if q == "" do
      {:error, "search query must not be empty"}
    else
      with {:ok, contacts} <- list_contacts(%{}) do
        found = Enum.filter(contacts, &matches?(&1, q))

        case opts[:limit] do
          n when is_integer(n) and n > 0 -> {:ok, Enum.take(found, n)}
          _ -> {:ok, found}
        end
      end
    end
  end

  @doc """
  Fetch one contact by `%{uid: ...}` or `%{href: ...}`. An href is pinned to
  the configured CardDAV base origin — a foreign-origin href is refused
  BEFORE any request is dialed (the GET carries Basic-auth credentials).
  """
  def get(%{} = opts) do
    href = opts[:href]
    uid = opts[:uid]

    cond do
      is_binary(href) and String.trim(href) != "" -> get_by_href(href)
      is_binary(uid) and String.trim(uid) != "" -> get_by_uid(uid)
      true -> {:error, "pass a uid or an href (from contacts.list / contacts.search)"}
    end
  end

  @doc """
  Contacts whose birthday (BDAY) falls within the next `days` days, year-
  agnostic (a year-less --MMDD birthday works the same as a full date) and
  wrapping correctly over the year end. Sorted by next occurrence. `today`
  is injectable for tests; defaults to today in the local timezone.
  """
  def upcoming_birthdays(days, today \\ nil) do
    days = normalize_days(days)
    today = today || local_today()

    with {:ok, contacts} <- list_contacts(%{}) do
      upcoming =
        contacts
        |> Enum.flat_map(fn c ->
          case Vcard.parse_bday(c["birthday"]) do
            {:ok, bday} -> birthday_entry(c, bday, today, days)
            :error -> []
          end
        end)
        |> Enum.sort_by(&{&1["in_days"], &1["name"] || ""})

      {:ok, upcoming}
    end
  end

  # ── writes (contacts:write; create is DIRECT, update/delete are SENSITIVE —
  #    staged through the §13.5 gate) ─────────────────────────────────────────────

  @doc """
  Create a NEW contact — direct, NOT approval-gated: unlike update/delete a
  create cannot destroy or alter existing data, and the PUT carries
  `If-None-Match: *` so it can never overwrite an existing card (the same
  create-direct / mutate-gated split the calendar context uses).

  Builds a fresh vCard (VERSION:3.0, generated UID) by patching a minimal
  skeleton through `Mcp.Contacts.Vcard.patch/2` — the exact writer the gated
  update uses, so escaping/folding behave identically. `fields`:
  `name`/`given_name`/`family_name` (at least one required; FN is derived from
  given+family when absent), `emails`, `phones`, `org`, `note`, `birthday`.
  `opts.addressbook` (name or URL) picks the target book — required when more
  than one exists. Returns `{:ok, %{"created","uid","href","name","etag"}}` |
  `{:error, msg}`.
  """
  def create_contact(fields, opts \\ %{}) when is_map(fields) do
    with {:ok, changes} <- creatable_changes(fields),
         {:ok, book} <- create_target_book(opts[:addressbook]) do
      uid = Ecto.UUID.generate()

      case Vcard.patch(new_vcard_skeleton(uid), changes) do
        {:ok, vcard} ->
          href = String.trim_trailing(book["url"], "/") <> "/" <> uid <> ".vcf"
          put_new_contact(href, vcard, uid)

        {:error, msg} ->
          {:error, msg}
      end
    end
  end

  # The creatable subset of the Vcard.patch change keys, with FN derived from
  # given+family when no explicit display name is passed (FN is mandatory).
  defp creatable_changes(fields) do
    changes =
      [:name, :given_name, :family_name, :emails, :phones, :org, :note, :birthday]
      |> Enum.reduce(%{}, fn key, acc ->
        case fields[key] do
          nil -> acc
          v -> Map.put(acc, key, v)
        end
      end)

    derived_fn =
      [changes[:given_name], changes[:family_name]]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")

    cond do
      changes[:name] not in [nil, ""] ->
        {:ok, changes}

      derived_fn != "" ->
        {:ok, Map.put(changes, :name, derived_fn)}

      true ->
        {:error, "pass a name (or given_name / family_name) — a contact needs a display name"}
    end
  end

  defp create_target_book(selector) do
    with {:ok, books} <- target_books(selector) do
      case books do
        [book] ->
          {:ok, book}

        [] ->
          {:error, "no addressbook matches #{inspect(selector)} (see contacts_list_addressbooks)"}

        many ->
          names = Enum.map_join(many, ", ", & &1["name"])

          {:error,
           "multiple addressbooks — pass addressbook to pick one of: #{names} " <>
             "(names/URLs from contacts_list_addressbooks)"}
      end
    end
  end

  defp new_vcard_skeleton(uid),
    do: Enum.join(["BEGIN:VCARD", "VERSION:3.0", "UID:" <> uid, "END:VCARD"], "\r\n") <> "\r\n"

  # PUT a brand-new card create-only: `If-None-Match: *` makes an existing
  # resource at the href a hard 412, never an overwrite.
  defp put_new_contact(href, vcard, uid) do
    with {:ok, url} <- pin_href(href),
         {:ok, user, pass} <- credentials_or_error() do
      headers = [
        {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")},
        {"content-type", "text/vcard; charset=utf-8"},
        {"if-none-match", "*"}
      ]

      case carddav_request(:put, url, headers, vcard) do
        {:ok, %Finch.Response{status: s, headers: h}} when s in 200..299 ->
          # A write changed the server state: the read cache must not serve
          # the pre-write fetch.
          flush_contact_caches()

          {:ok,
           Map.merge(identity(vcard), %{
             "created" => true,
             "uid" => uid,
             "href" => url,
             "etag" => etag_header(h)
           })}

        {:ok, %Finch.Response{status: 412}} ->
          {:error, "a contact already exists at #{url} (uid collision) — retry"}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CardDAV PUT #{url} -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CardDAV PUT failed: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  GET one raw vCard by href: the current bytes + ETag a gated write binds to.
  The href is pinned to the configured base origin BEFORE dialing (same rule
  as the read path). Returns `{:ok, %{vcard: raw_text, etag: etag}}` |
  `{:error, msg}`.
  """
  def fetch_raw(href) do
    with {:ok, url} <- pin_href(href),
         {:ok, user, pass} <- credentials_or_error() do
      headers = [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]

      case carddav_request(:get, url, headers, nil) do
        {:ok, %Finch.Response{status: s, body: body, headers: h}} when s in 200..299 ->
          {:ok, %{vcard: body, etag: etag_header(h)}}

        {:ok, %Finch.Response{status: 404}} ->
          {:error, "contact not found: #{href}"}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CardDAV GET #{href} -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CardDAV GET failed: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  Resolve the full effect for a gated contact update at STAGE time: pin the
  href, fetch the CURRENT raw vCard, apply the surgical line-level patch
  (`Mcp.Contacts.Vcard.patch/2` — unmodeled properties like PHOTO/ADR/X-*
  survive byte-identical), and capture the ETag for the execute-time
  `If-Match`. Returns `{:ok, %{"href","etag","vcard","uid","name"}}` (the
  resolved effect to stage) | `{:error, msg}`. Drift between stage and execute
  is caught at PUT (`put_contact/3` → `{:error, :drift}`).
  """
  def prepare_update(href, changes) when is_map(changes) do
    with {:ok, url} <- pin_href(href),
         {:ok, %{vcard: raw, etag: etag}} <- fetch_raw(url),
         {:ok, patched} <- Vcard.patch(raw, changes) do
      {:ok, Map.merge(%{"href" => url, "etag" => etag, "vcard" => patched}, identity(patched))}
    end
  end

  @doc """
  Resolve a CardDAV messaging-endpoint addition by the contact's stable UID.

  This is a staging operation only; it never writes. It performs a fresh,
  strict, complete CardDAV directory read and requires exactly one matching
  UID, then GETs that resource again to bind the exact current raw vCard and
  ETag. The raw UID must still match and the GET must carry a non-empty ETag.
  `Mcp.Contacts.Vcard.add_messaging_identity/2` then prepares only missing
  properties while preserving every existing property. A phone-backed handle
  produces one service-labelled grouped IMPP and no duplicate TEL. A genuinely
  distinct username produces its grouped IMPP plus a service-labelled TEL only
  when the supplied phone is otherwise absent. Exact global, plus-prefixed E.164
  equivalence covers supported URI escaping, visual separators, and `tel:` URI
  forms without national-number or suffix inference; conflicting phone-shaped
  username and phone hints fail closed for Signal and Telegram.

  Returns an exact string-keyed effect suitable for content-bound approval:
  `{:ok, %{"href", "etag", "vcard", "uid", "name", "network",
  "additions", "changed"}}`. A no-op has `"changed" => false`, no additions,
  and the original vCard bytes. Missing, duplicate, drifting, or unversioned
  contacts fail closed.
  """
  def prepare_add_messaging_identity(contact_uid, messaging_identity)
      when is_binary(contact_uid) and is_map(messaging_identity) do
    with :ok <- validate_review_uid(contact_uid),
         {:ok, contacts} <- list_contacts_complete(%{}),
         {:ok, contact} <- unique_contact_by_uid(contacts, contact_uid),
         href when is_binary(href) and href != "" <- contact["href"] do
      prepare_add_messaging_identity_at_href(contact_uid, href, messaging_identity)
    else
      nil -> {:error, "CardDAV contact has no usable href"}
      false -> {:error, "CardDAV contact has no usable href"}
      {:error, _reason} = error -> error
      _invalid -> {:error, "CardDAV contact could not be prepared safely"}
    end
  end

  def prepare_add_messaging_identity(_contact_uid, _messaging_identity),
    do: {:error, "contact UID and messaging identity must be valid values"}

  @doc """
  Prepare a messaging-endpoint addition at a server-resolved CardDAV href.

  This narrow staging path avoids rediscovering and downloading the entire
  directory when a complete strict CRM snapshot has already established that
  the UID maps to exactly one same-origin resource. It still pins the href,
  GETs the current raw card, requires a non-empty ETag, revalidates the UID,
  and prepares the exact approval-bound bytes. Browser input must never call
  this function directly.
  """
  def prepare_add_messaging_identity_at_href(contact_uid, href, messaging_identity)
      when is_binary(contact_uid) and is_binary(href) and is_map(messaging_identity) do
    with :ok <- validate_review_uid(contact_uid),
         {:ok, url} <- pin_href(href),
         {:ok, %{vcard: raw, etag: etag}} <- fetch_raw(url),
         :ok <- require_etag(etag),
         {:ok, current_identity} <- exact_raw_identity(raw),
         :ok <- require_same_uid(current_identity["uid"], contact_uid),
         {:ok, prepared} <- Vcard.add_messaging_identity(raw, messaging_identity) do
      {:ok,
       %{
         "href" => url,
         "etag" => etag,
         "vcard" => prepared.vcard,
         "uid" => contact_uid,
         "name" => current_identity["name"],
         "network" => prepared.network,
         "additions" => prepared.additions,
         "changed" => prepared.changed
       }}
    else
      {:error, _reason} = error -> error
    end
  end

  def prepare_add_messaging_identity_at_href(_contact_uid, _href, _messaging_identity),
    do: {:error, "contact UID and messaging identity must be valid values"}

  @doc """
  Prepare several additive messaging endpoints against one exact CardDAV card.

  The card is fetched and ETag-bound once, then each identity is folded over
  the preceding exact vCard bytes. This keeps endpoints for several external
  identities targeting the same contact in one independent approval/write and
  lets the normal vCard deduplication see additions made earlier in the fold.
  Browser input must never call this function directly.
  """
  def prepare_add_messaging_identities_at_href(contact_uid, href, messaging_identities)
      when is_binary(contact_uid) and is_binary(href) and is_list(messaging_identities) and
             messaging_identities != [] do
    with :ok <- validate_review_uid(contact_uid),
         {:ok, url} <- pin_href(href),
         {:ok, %{vcard: raw, etag: etag}} <- fetch_raw(url),
         :ok <- require_etag(etag),
         {:ok, current_identity} <- exact_raw_identity(raw),
         :ok <- require_same_uid(current_identity["uid"], contact_uid),
         {:ok, prepared} <- fold_messaging_identities(raw, messaging_identities) do
      {:ok,
       %{
         "href" => url,
         "etag" => etag,
         "vcard" => prepared.vcard,
         "uid" => contact_uid,
         "name" => current_identity["name"],
         "additions" => prepared.additions,
         "changed" => prepared.additions != []
       }}
    else
      {:error, _reason} = error -> error
    end
  end

  def prepare_add_messaging_identities_at_href(_contact_uid, _href, _messaging_identities),
    do: {:error, "contact UID and messaging identities must be valid values"}

  defp fold_messaging_identities(raw, messaging_identities) do
    Enum.reduce_while(
      messaging_identities,
      {:ok, %{vcard: raw, additions: []}},
      fn messaging_identity, {:ok, acc} ->
        case Vcard.add_messaging_identity(acc.vcard, messaging_identity) do
          {:ok, prepared} ->
            {:cont,
             {:ok,
              %{
                vcard: prepared.vcard,
                additions: acc.additions ++ prepared.additions
              }}}

          {:error, _reason} = error ->
            {:halt, error}
        end
      end
    )
  end

  defp validate_review_uid(uid) do
    if String.valid?(uid) and reviewable_uid?(uid) and String.trim(uid) != "",
      do: :ok,
      else: {:error, "contact UID is invalid"}
  end

  defp unique_contact_by_uid(contacts, uid) do
    case Enum.filter(contacts, &(&1["uid"] == uid)) do
      [contact] -> {:ok, contact}
      [] -> {:error, "CardDAV contact UID was not found"}
      _many -> {:error, "CardDAV contact UID is ambiguous across addressbooks"}
    end
  end

  defp require_etag(etag) when is_binary(etag) do
    cond do
      String.trim(etag) == "" ->
        {:error, "CardDAV contact has no ETag; refusing an unbound update"}

      not String.valid?(etag) or byte_size(etag) > 1_024 or
          Regex.match?(~r/[\p{Cc}\p{Cf}]/u, etag) ->
        {:error, "CardDAV contact returned an invalid ETag"}

      true ->
        :ok
    end
  end

  defp require_etag(_etag),
    do: {:error, "CardDAV contact has no ETag; refusing an unbound update"}

  defp exact_raw_identity(raw) when is_binary(raw) do
    if String.valid?(raw) do
      case Vcard.parse(raw) do
        [vc] -> {:ok, %{"uid" => vc["uid"], "name" => vc["fn"] || compose_name(vc)}}
        _ -> {:error, "CardDAV GET did not return exactly one vCard"}
      end
    else
      {:error, "CardDAV GET did not return a valid UTF-8 vCard"}
    end
  end

  defp exact_raw_identity(_raw),
    do: {:error, "CardDAV GET did not return exactly one vCard"}

  defp require_same_uid(uid, expected) when uid == expected, do: :ok

  defp require_same_uid(_uid, _expected),
    do: {:error, "CardDAV contact UID changed during preparation"}

  @doc """
  Resolve the full effect for a gated contact delete at STAGE time: pin the
  href and fetch the current card to bind the ETag and echo WHAT will be
  deleted (uid + name) in the approval prompt. Returns
  `{:ok, %{"href","etag","uid","name"}}` | `{:error, msg}`.
  """
  def prepare_delete(href) do
    with {:ok, url} <- pin_href(href),
         {:ok, %{vcard: raw, etag: etag}} <- fetch_raw(url) do
      {:ok, Map.merge(%{"href" => url, "etag" => etag}, identity(raw))}
    end
  end

  @doc """
  Execute a staged update: PUT the resolved `vcard` bytes with
  `If-Match: etag` (content-type text/vcard). The href is RE-pinned to the
  configured base origin before dialing. A 412/404 (the contact changed or
  vanished since staging) is `{:error, :drift}` — the §13.5 re-stage signal.
  Only ever called from the approved-action executor, never inline.
  """
  def put_contact(href, etag, vcard) when is_binary(vcard) do
    with {:ok, url} <- pin_href(href),
         {:ok, user, pass} <- credentials_or_error() do
      base = [
        {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")},
        {"content-type", "text/vcard; charset=utf-8"}
      ]

      headers = if etag in [nil, ""], do: base, else: [{"if-match", quote_etag(etag)} | base]

      case carddav_request(:put, url, headers, vcard) do
        {:ok, %Finch.Response{status: s, headers: h}} when s in 200..299 ->
          # A write changed the server state: the read cache must not serve
          # the pre-write fetch.
          flush_contact_caches()
          {:ok, %{"updated" => true, "href" => url, "etag" => etag_header(h)}}

        {:ok, %Finch.Response{status: s}} when s in [404, 412] ->
          {:error, :drift}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CardDAV PUT #{url} -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CardDAV PUT failed: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  Execute a staged delete: DELETE with `If-Match: etag`. The href is RE-pinned
  to the configured base origin before dialing. A 412 (changed) or 404
  (already gone) is `{:error, :drift}`. Only ever called from the
  approved-action executor, never inline.
  """
  def delete_contact(href, etag) do
    with {:ok, url} <- pin_href(href),
         {:ok, user, pass} <- credentials_or_error() do
      base = [{"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}]
      headers = if etag in [nil, ""], do: base, else: [{"if-match", quote_etag(etag)} | base]

      case carddav_request(:delete, url, headers, nil) do
        {:ok, %Finch.Response{status: s}} when s in 200..299 ->
          # A write changed the server state: the read cache must not serve
          # the pre-write fetch.
          flush_contact_caches()
          {:ok, %{"deleted" => true, "href" => url, "status" => s}}

        {:ok, %Finch.Response{status: s}} when s in [404, 412] ->
          {:error, :drift}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CardDAV DELETE #{url} -> HTTP #{s}: #{String.slice(rb || "", 0, 200)}"}

        {:error, e} ->
          {:error, "CardDAV DELETE failed: #{Exception.message(e)}"}
      end
    end
  end

  # The staged effect's human echo-back + allow/deny target: the card's UID and
  # display name (FN, or given+family when FN is absent).
  defp identity(vcard_text) do
    case Vcard.parse(vcard_text) do
      [vc | _] -> %{"uid" => vc["uid"], "name" => vc["fn"] || compose_name(vc)}
      [] -> %{"uid" => nil, "name" => nil}
    end
  end

  defp quote_etag(etag) do
    t = String.trim(etag)
    if String.starts_with?(t, "\"") or String.starts_with?(t, "W/"), do: t, else: "\"#{t}\""
  end

  # ── birthdays ─────────────────────────────────────────────────────────────────

  defp birthday_entry(contact, bday, today, days) do
    next = next_occurrence(bday, today)
    in_days = Date.diff(next, today)

    if in_days <= days do
      entry =
        %{
          "uid" => contact["uid"],
          "name" => contact["name"],
          "href" => contact["href"],
          "addressbook" => contact["addressbook"],
          "birthday" => contact["birthday"],
          "next_birthday" => Date.to_iso8601(next),
          "in_days" => in_days,
          "turns" => bday.year && next.year - bday.year
        }
        |> drop_nils()

      [entry]
    else
      []
    end
  end

  # Next calendar occurrence of {month, day} on or after `today` (year-agnostic;
  # Feb 29 falls back to Feb 28 in a non-leap year).
  defp next_occurrence(%{month: m, day: d}, today) do
    this_year = safe_date(today.year, m, d)

    if Date.compare(this_year, today) == :lt,
      do: safe_date(today.year + 1, m, d),
      else: this_year
  end

  defp safe_date(year, month, day) do
    case Date.new(year, month, day) do
      {:ok, date} -> date
      {:error, _} -> Date.new!(year, month, Date.days_in_month(Date.new!(year, month, 1)))
    end
  end

  defp normalize_days(days) when is_integer(days) and days > 0, do: min(days, 366)
  defp normalize_days(_), do: 30

  defp local_today do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")
    DateTime.utc_now() |> DateTime.shift_zone!(tz) |> DateTime.to_date()
  end

  # ── fetch + shape ─────────────────────────────────────────────────────────────

  defp target_books(nil), do: list_addressbooks()
  defp target_books(""), do: list_addressbooks()

  defp target_books(selector) do
    list_addressbooks() |> select_books(selector)
  end

  defp target_books_complete(nil), do: list_addressbooks_complete()
  defp target_books_complete(""), do: list_addressbooks_complete()

  defp target_books_complete(selector),
    do: list_addressbooks_complete() |> select_books(selector)

  defp select_books({:error, _reason} = error, _selector), do: error
  defp select_books({:ok, books}, selector) when selector in [nil, ""], do: {:ok, books}

  defp select_books({:ok, books}, selector) do
    case Enum.filter(books, &(&1["url"] == selector or &1["name"] == selector)) do
      [] ->
        {:error,
         "addressbook not found: #{selector}. Available: #{Enum.map_join(books, ", ", & &1["name"])}"}

      found ->
        {:ok, found}
    end
  end

  # The expensive full-vCard pull behind every read, fronted by the TTL cache
  # (`Mcp.Contacts.Cache`, keyed by the sorted addressbook URLs). ONLY a fully
  # successful fetch is stored — an error or a partial result (some book
  # failed) stays a miss so the next read retries. The addressbook listing
  # that produced `books` is never cached.
  defp fetch_all_contacts(books) do
    key = cache_key(books)

    with :miss <- Mcp.Contacts.Cache.get(key) do
      case do_fetch_all_contacts(books, :resilient) do
        {:ok, contacts, :complete} ->
          Mcp.Contacts.Cache.put(key, contacts)
          {:ok, contacts}

        {:ok, contacts, :partial} ->
          {:ok, contacts}

        {:error, _} = err ->
          err
      end
    end
  end

  defp fetch_all_contacts_complete(books) do
    # Identity decisions require a current provider read. The ordinary cache
    # may contain a still-valid but no-longer-current snapshot, or a resilient
    # read that deliberately tolerated malformed provider data.
    case do_fetch_all_contacts(books, :strict) do
      {:ok, contacts, :complete} ->
        {:ok, contacts}

      {:ok, _contacts, :partial} ->
        {:error, "carddav: identity review requires a complete addressbook fetch"}

      {:error, _} = error ->
        error
    end
  end

  defp cache_key(books), do: books |> Enum.map(& &1["url"]) |> Enum.sort()

  # Per-book resilience: one broken addressbook degrades to partial results.
  # But when EVERY book's fetch fails — e.g. bad credentials, or a server
  # refusing the REPORT — surface an error instead of a silently empty
  # addressbook (which reads as "no contacts", masking the misconfiguration).
  #
  # NEVER a single monolithic addressbook-query per book: one response
  # carrying every card inline outruns the per-request receive_timeout on a
  # large book (observed as provider timeouts). Instead two FLAT
  # fan-outs — the per-book Depth-1 getetag PROPFINDs, then EVERY book's
  # addressbook-multiget batches in one stream — so each async task is
  # exactly ONE bounded HTTP request and no task budget compounds with book
  # size (the failure mode this replaces).
  defp do_fetch_all_contacts(books, mode) do
    results = books |> list_all_members(mode) |> multiget_all(mode)

    errors = for {:error, e} <- results, do: e

    if books != [] and length(errors) == length(books) do
      {:error,
       "carddav: every addressbook query failed (#{length(books)} of #{length(books)}; first: #{List.first(errors)})"}
    else
      contacts = for {:ok, contacts} <- results, c <- contacts, do: c
      {:ok, contacts, if(errors == [], do: :complete, else: :partial)}
    end
  end

  # Phase 1 — one bounded PROPFIND per book: [{book, {:ok, hrefs} | {:error, e}}].
  defp list_all_members(books, mode) do
    books
    |> Task.async_stream(fn book -> {book, member_hrefs_for(book, mode)} end,
      max_concurrency: @multiget_concurrency,
      timeout: dav_task_budget_ms(),
      on_timeout: :kill_task
    )
    |> Enum.zip(books)
    |> Enum.map(fn
      {{:ok, pair}, _book} -> pair
      {{:exit, _}, book} -> {book, {:error, "addressbook member listing timed out"}}
    end)
  end

  defp member_hrefs_for(book, :resilient), do: safe_member_hrefs(book)

  defp member_hrefs_for(book, :strict) do
    member_hrefs(book["url"], :strict)
  rescue
    _ -> {:error, "addressbook member listing failed"}
  catch
    :exit, _ -> {:error, "addressbook member listing exited"}
  end

  # Phase 2 — every book's multiget batches in ONE flat stream, then
  # reassembled per book. A book with any failed batch fails WHOLE (a book
  # missing a batch must never be cached / served as complete), independent
  # of its siblings; a book with no members lists empty without a REPORT.
  defp multiget_all(book_members, mode) do
    batches =
      for {book, {:ok, hrefs}} <- book_members,
          chunk <- Enum.chunk_every(hrefs, multiget_batch_size()),
          do: {book, chunk}

    batch_results =
      batches
      |> Task.async_stream(fn {book, chunk} -> {book, multiget_batch(book, chunk, mode)} end,
        max_concurrency: @multiget_concurrency,
        timeout: dav_task_budget_ms(),
        on_timeout: :kill_task
      )
      |> Enum.zip(batches)
      |> Enum.map(fn
        {{:ok, pair}, _batch} -> pair
        {{:exit, _}, {book, _chunk}} -> {book, {:error, "addressbook multiget timed out"}}
      end)
      |> Enum.group_by(fn {book, _res} -> book["url"] end, fn {_book, res} -> res end)

    Enum.map(book_members, fn
      {_book, {:error, e}} ->
        {:error, e}

      {book, {:ok, _hrefs}} ->
        results = Map.get(batch_results, book["url"], [])

        case Enum.find(results, &match?({:error, _}, &1)) do
          nil -> {:ok, results |> Enum.map(fn {:ok, contacts} -> contacts end) |> List.flatten()}
          error -> error
        end
    end)
  end

  # Phase-1 task body: a REACHABLE book whose member-listing XML is malformed
  # degrades to empty — a parse problem must never crash the request or fail
  # the whole listing. Exits (pool checkout, xmerl fatals) must be caught
  # HERE: an abnormal task exit would propagate out of the stream and crash
  # the whole request.
  defp safe_member_hrefs(book) do
    member_hrefs(book["url"], :resilient)
  rescue
    _ -> {:ok, []}
  catch
    :exit, _ -> {:error, "addressbook query exited"}
  end

  # The member hrefs of an addressbook: every Depth-1 child carrying a
  # getetag, minus the collection itself (some servers stamp an etag on the
  # collection too).
  defp member_hrefs(book_url, mode) do
    with {:ok, xml} <- propfind(book_url, "1", etag_propfind_body()),
         {:ok, responses} <- Xml.parse_multistatus_strict(xml),
         :ok <- validate_member_listing(book_url, responses, mode) do
      book_path = href_path(book_url)

      hrefs =
        responses
        |> Enum.filter(&(is_binary(&1.href) and is_binary(&1.etag)))
        |> Enum.map(& &1.href)
        |> Enum.reject(&(href_path(&1) == book_path))
        |> Enum.uniq()

      {:ok, hrefs}
    end
  end

  defp validate_member_listing(_book_url, _responses, :resilient), do: :ok

  defp validate_member_listing(book_url, responses, :strict) do
    book_href = canonical_href(book_url, book_url)

    complete? =
      Enum.all?(responses, fn response ->
        if is_binary(response.href) and canonical_href(book_url, response.href) == book_href do
          true
        else
          is_binary(response.href) and response.href != "" and is_binary(response.etag) and
            response.etag != ""
        end
      end)

    if complete?,
      do: :ok,
      else: {:error, "addressbook member listing returned an incomplete contact set"}
  end

  defp href_path(href) do
    case URI.parse(href) do
      %URI{path: path} when is_binary(path) -> String.trim_trailing(path, "/")
      _ -> String.trim_trailing(href, "/")
    end
  end

  defp multiget_batch(book, hrefs, mode) do
    case report(book["url"], "0", multiget_report_body(hrefs)) do
      {:ok, xml} ->
        with {:ok, responses} <- Xml.parse_multistatus_strict(xml),
             :ok <- validate_multiget_completeness(book, hrefs, responses, mode) do
          contacts =
            Enum.flat_map(responses, fn r ->
              if r.address_data do
                r.address_data
                |> Vcard.parse()
                |> Enum.map(&shape_contact(&1, r, book))
              else
                []
              end
            end)

          {:ok, contacts}
        end

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    # Same rule as the member listing: a batch whose XML/vCards are malformed
    # degrades to empty for ordinary reads. Identity review requires a complete
    # set so hidden duplicate identifiers cannot produce a false unique match.
    _ -> multiget_exception(mode, "addressbook multiget failed")
  catch
    :exit, _ -> {:error, "addressbook multiget exited"}
  end

  defp multiget_exception(:resilient, _message), do: {:ok, []}
  defp multiget_exception(:strict, message), do: {:error, message}

  defp validate_multiget_completeness(_book, _hrefs, _responses, :resilient), do: :ok

  defp validate_multiget_completeness(book, hrefs, responses, :strict) do
    by_href =
      responses
      |> Enum.filter(&(is_binary(&1.href) and &1.href != ""))
      |> Enum.group_by(&canonical_href(book["url"], &1.href))

    complete? =
      Enum.all?(hrefs, fn href ->
        case Map.get(by_href, canonical_href(book["url"], href)) do
          [%{address_data: address_data}] when is_binary(address_data) ->
            case Vcard.parse(address_data) do
              [%{"uid" => uid}] -> reviewable_uid?(uid)
              _ -> false
            end

          _ ->
            false
        end
      end)

    if complete?,
      do: :ok,
      else: {:error, "addressbook multiget returned an incomplete contact set"}
  end

  defp canonical_href(base, href) do
    uri = base |> resolve(href) |> URI.parse()
    (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
  end

  defp reviewable_uid?(uid) when is_binary(uid) and byte_size(uid) in 1..512//1,
    do: not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, uid)

  defp reviewable_uid?(_uid), do: false

  defp shape_contact(vc, response, book) do
    %{
      "uid" => vc["uid"],
      "href" => resolve(book["url"], response.href),
      "etag" => strip_quotes(response.etag),
      "name" => vc["fn"] || compose_name(vc),
      "given_name" => vc["given_name"],
      "family_name" => vc["family_name"],
      "emails" => vc["emails"],
      "phones" => vc["phones"],
      "impps" => vc["impps"],
      "social_profiles" => vc["social_profiles"],
      "org" => vc["org"],
      "note" => vc["note"],
      "birthday" => vc["bday"],
      "addressbook" => book["name"]
    }
    |> drop_empty()
  end

  defp compose_name(vc) do
    [vc["given_name"], vc["family_name"]]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " ")
    end
  end

  defp sort_key(contact), do: String.downcase(contact["name"] || contact["uid"] || "")

  defp sort_and_limit(contacts, limit) do
    contacts = Enum.sort_by(contacts, &sort_key/1)

    case limit do
      n when is_integer(n) and n > 0 -> Enum.take(contacts, n)
      _ -> contacts
    end
  end

  defp flush_contact_caches do
    Mcp.Contacts.Cache.flush()
    Mcp.Crm.DirectorySnapshot.invalidate()
  end

  defp matches?(contact, q) do
    haystack =
      [contact["name"], contact["org"] | contact["emails"] || []]
      |> Enum.reject(&is_nil/1)

    Enum.any?(haystack, &String.contains?(String.downcase(&1), q))
  end

  # ── get (by href / uid) ───────────────────────────────────────────────────────

  defp get_by_href(href) do
    with {:ok, url} <- pin_href(href),
         {:ok, %{vcard: body, etag: etag}} <- fetch_raw(url) do
      case Vcard.parse(body) do
        [vc | _] ->
          contact = shape_contact(vc, %{href: nil, etag: etag}, %{"url" => url, "name" => nil})
          {:ok, Map.put(contact, "href", url)}

        [] ->
          {:error, "no vCard found at #{href}"}
      end
    end
  end

  defp get_by_uid(uid) do
    with {:ok, contacts} <- list_contacts(%{}) do
      case Enum.find(contacts, &(&1["uid"] == uid)) do
        nil -> {:error, "no contact with uid #{uid}"}
        contact -> {:ok, contact}
      end
    end
  end

  # An agent-supplied href is dialed WITH our CardDAV Basic-auth credentials
  # attached, so it MUST target the configured server. A legitimate href from
  # contacts.list/search always does; an off-origin one is an attempt to leak
  # those credentials / SSRF an internal host (e.g. the loopback Console,
  # cloud metadata), so refuse it BEFORE any request goes out. A path-only
  # href resolves onto the configured origin (which is safe by construction).
  defp pin_href(href) when is_binary(href) do
    with {:ok, base} <- base_url() do
      h = URI.parse(href)
      b = URI.parse(base)

      cond do
        h.scheme == nil and h.host in [nil, ""] and is_binary(h.path) and
            String.starts_with?(h.path, "/") ->
          {:ok, origin(base) <> href}

        same_origin?(h, b) ->
          {:ok, href}

        true ->
          {:error, "refusing a CardDAV href that is not on the configured server: #{href}"}
      end
    end
  end

  defp pin_href(_), do: {:error, "CardDAV href must be a string"}

  defp same_origin?(h, b) do
    h.scheme in ["http", "https"] and is_binary(h.host) and h.host != "" and
      h.scheme == b.scheme and h.host == b.host and
      (h.port || default_port(h.scheme)) == (b.port || default_port(b.scheme))
  end

  # ── discovery ─────────────────────────────────────────────────────────────────

  defp list_addressbooks_complete do
    with {:ok, home} <- addressbook_home(:strict),
         {:ok, xml} <- propfind(home, "1", addressbooks_propfind_body()),
         {:ok, responses} <- Xml.parse_multistatus_strict(xml),
         :ok <- validate_addressbook_listing(home, responses) do
      {:ok, addressbooks_from(home, responses)}
    end
  end

  defp addressbooks_from(home, responses) do
    responses
    |> Enum.filter(&addressbook?/1)
    |> Enum.map(fn r ->
      url = resolve(home, r.href)
      %{"id" => url, "name" => r.displayname || url, "url" => url}
    end)
  end

  defp validate_addressbook_listing(home, responses) do
    home_href = canonical_href(home, home)

    children =
      Enum.reject(responses, fn response ->
        is_binary(response.href) and canonical_href(home, response.href) == home_href
      end)

    if children != [] and
         Enum.all?(children, fn response ->
           is_binary(response.href) and response.href != "" and addressbook?(response)
         end) do
      :ok
    else
      {:error, "carddav: identity review requires a complete addressbook listing"}
    end
  end

  defp addressbook_home(:resilient) do
    with {:ok, base} <- base_url(),
         {:ok, xml} <- propfind(base, "0", home_propfind_body()) do
      case Xml.parse_multistatus(xml) do
        [%{home_href: home} | _] when is_binary(home) ->
          {:ok, resolve(base, home)}

        [%{principal_href: principal} | _] when is_binary(principal) ->
          principal_url = resolve(base, principal)

          case propfind(principal_url, "0", home_propfind_body()) do
            {:ok, xml2} ->
              case Xml.parse_multistatus(xml2) do
                [%{home_href: home} | _] when is_binary(home) -> {:ok, resolve(base, home)}
                _ -> {:ok, base}
              end

            _ ->
              {:ok, base}
          end

        _ ->
          # Fall back to treating the configured base as the addressbook home.
          {:ok, base}
      end
    end
  end

  defp addressbook_home(:strict) do
    with {:ok, base} <- base_url(),
         {:ok, xml} <- propfind(base, "0", home_propfind_body()),
         {:ok, responses} <- Xml.parse_multistatus_strict(xml) do
      strict_addressbook_home(base, responses)
    end
  end

  defp strict_addressbook_home(base, responses) do
    case strict_home_href(responses) do
      {:ok, home} ->
        {:ok, resolve(base, home)}

      :none ->
        case Enum.find_value(responses, & &1.principal_href) do
          principal when is_binary(principal) and principal != "" ->
            principal_url = resolve(base, principal)

            with {:ok, xml} <- propfind(principal_url, "0", home_propfind_body()),
                 {:ok, principal_responses} <- Xml.parse_multistatus_strict(xml),
                 {:ok, home} <- strict_home_href(principal_responses) do
              {:ok, resolve(base, home)}
            else
              {:error, _reason} = error -> error
              _ -> {:error, "carddav: identity review requires complete addressbook discovery"}
            end

          _ ->
            {:error, "carddav: identity review requires complete addressbook discovery"}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp strict_home_href(responses) do
    homes =
      responses
      |> Enum.flat_map(&Map.get(&1, :home_hrefs, []))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    case homes do
      [home] -> {:ok, home}
      [] -> :none
      _ -> {:error, "carddav: identity review does not support multiple addressbook homes"}
    end
  end

  defp addressbook?(r), do: "addressbook" in (r.resourcetype || [])

  # ── request bodies ────────────────────────────────────────────────────────────

  defp home_propfind_body do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <d:prop><d:current-user-principal/><card:addressbook-home-set/></d:prop>
    </d:propfind>
    """
  end

  defp addressbooks_propfind_body do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <d:prop>
        <d:resourcetype/>
        <d:displayname/>
      </d:prop>
    </d:propfind>
    """
  end

  # Cheap Depth-1 member listing (etags only, no card bodies) — the input to
  # the batched addressbook-multiget fetch.
  defp etag_propfind_body do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:">
      <d:prop><d:getetag/></d:prop>
    </d:propfind>
    """
  end

  # RFC 6352 §8.7 addressbook-multiget: exactly the cards named by `hrefs`,
  # one bounded batch. Property filtering omits PHOTO and other unmodeled
  # values from list/search reads. The raw single-card GET used for staged
  # updates remains unfiltered so write fidelity is unchanged.
  defp multiget_report_body(hrefs) do
    href_elements = Enum.map_join(hrefs, "\n", &"  <d:href>#{xml_escape(&1)}</d:href>")

    """
    <?xml version="1.0" encoding="utf-8"?>
    <card:addressbook-multiget xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <d:prop>
        <d:getetag/>
        <card:address-data>
          <card:prop name="VERSION"/>
          <card:prop name="UID"/>
          <card:prop name="FN"/>
          <card:prop name="N"/>
          <card:prop name="EMAIL"/>
          <card:prop name="TEL"/>
          <card:prop name="IMPP"/>
          <card:prop name="SOCIALPROFILE"/>
          <card:prop name="X-SOCIALPROFILE"/>
          <card:prop name="X-ABLABEL"/>
          <card:prop name="ORG"/>
          <card:prop name="NOTE"/>
          <card:prop name="BDAY"/>
        </card:address-data>
      </d:prop>
    #{href_elements}
    </card:addressbook-multiget>
    """
  end

  defp xml_escape(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  # ── HTTP ──────────────────────────────────────────────────────────────────────

  defp propfind(url, depth, body), do: dav_request("PROPFIND", url, depth, body)
  defp report(url, depth, body), do: dav_request("REPORT", url, depth, body)

  defp dav_request(method, url, depth, body) do
    with {:ok, user, pass} <- credentials_or_error() do
      headers = [
        {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")},
        {"content-type", "application/xml; charset=utf-8"},
        {"depth", depth}
      ]

      case carddav_request(method, url, headers, body) do
        {:ok, %Finch.Response{status: s, body: rb}} when s in 200..299 ->
          {:ok, rb}

        {:ok, %Finch.Response{status: s, body: rb}} ->
          {:error, "CardDAV #{method} #{url} -> HTTP #{s}: #{String.slice(rb || "", 0, 300)}"}

        {:error, e} ->
          {:error, "CardDAV #{method} #{url} failed: #{Exception.message(e)}"}
      end
    end
  end

  # ── injectable HTTP ───────────────────────────────────────────────────────────

  defp carddav_request(method, url, headers, body) do
    fun = Application.get_env(:mcp, :carddav_request, &__MODULE__.default_request/4)
    fun.(method, url, headers, body)
  end

  @doc false
  def default_request(method, url, headers, body) do
    Finch.build(method, url, headers, body)
    |> Mcp.Dav.Http.request(max_response_bytes(), receive_timeout: timeout_ms())
  end

  # ── config ────────────────────────────────────────────────────────────────────

  defp base_url do
    case Application.get_env(:mcp, :carddav_base_url) do
      url when is_binary(url) and url != "" -> {:ok, url}
      _ -> {:error, @not_configured}
    end
  end

  defp credentials_or_error do
    user = Application.get_env(:mcp, :carddav_username)
    pass = Application.get_env(:mcp, :carddav_password)
    base = Application.get_env(:mcp, :carddav_base_url)

    if is_binary(base) and base != "" and is_binary(user) and user != "" and is_binary(pass) do
      {:ok, user, pass}
    else
      {:error, @not_configured}
    end
  end

  defp timeout_ms, do: Application.get_env(:mcp, :carddav_timeout_ms) || @default_timeout

  @doc false
  def max_response_bytes do
    case Application.get_env(:mcp, :carddav_max_response_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_response_bytes
    end
  end

  @doc false
  def max_xml_text_bytes do
    case Application.get_env(:mcp, :carddav_xml_max_text_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_xml_text_bytes
    end
  end

  @doc false
  def max_xml_heap_words do
    case Application.get_env(:mcp, :carddav_xml_max_heap_words) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_max_xml_heap_words
    end
  end

  @doc false
  def xml_parse_timeout_ms do
    case Application.get_env(:mcp, :carddav_xml_parse_timeout_ms) do
      value when is_integer(value) and value > 0 -> value
      _ -> @default_xml_parse_timeout_ms
    end
  end

  @doc false
  def dav_task_budget_ms,
    do: timeout_ms() + xml_parse_timeout_ms() + @task_scheduling_margin_ms

  # Cards per addressbook-multiget REPORT (CARDDAV_MULTIGET_BATCH; tests set
  # it low to exercise batching). Bounded so one response stays well under
  # the per-request receive_timeout even for a large or photo-heavy book.
  defp multiget_batch_size do
    case Application.get_env(:mcp, :carddav_multiget_batch) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_multiget_batch
    end
  end

  defp etag_header(headers) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == "etag", do: v end)
  end

  # ── href resolution + shaping helpers ─────────────────────────────────────────

  @doc false
  def resolve(base, href) do
    cond do
      href == nil ->
        base

      String.starts_with?(href, "http://") or String.starts_with?(href, "https://") ->
        pin_to_base(base, href)

      String.starts_with?(href, "/") ->
        origin(base) <> href

      true ->
        String.trim_trailing(base, "/") <> "/" <> href
    end
  end

  # Never dial a foreign host with the CardDAV Basic-auth credentials: a server-
  # supplied absolute href that points off the configured base origin is
  # re-anchored to the base origin (path+query kept) — blocking server-driven
  # SSRF / credential leak and any https->http downgrade.
  defp pin_to_base(base, href) do
    h = URI.parse(href)
    b = URI.parse(base)

    if same_origin?(h, b) do
      href
    else
      query = if h.query, do: "?" <> h.query, else: ""
      origin(base) <> (h.path || "/") <> query
    end
  end

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80
  defp default_port(_), do: nil

  defp origin(url) do
    uri = URI.parse(url)
    port = if uri.port && not default_port?(uri), do: ":#{uri.port}", else: ""
    "#{uri.scheme}://#{uri.host}#{port}"
  end

  defp default_port?(%URI{scheme: "https", port: 443}), do: true
  defp default_port?(%URI{scheme: "http", port: 80}), do: true
  defp default_port?(_), do: false

  defp strip_quotes(nil), do: nil
  defp strip_quotes(s), do: String.trim(s, "\"")

  defp drop_nils(map), do: map |> Enum.reject(fn {_k, v} -> v == nil end) |> Map.new()

  defp drop_empty(map),
    do: map |> Enum.reject(fn {_k, v} -> v == nil or v == [] end) |> Map.new()
end
