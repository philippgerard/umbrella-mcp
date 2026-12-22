defmodule Mcp.Crm do
  @moduledoc """
  Personal-CRM relationship layer over the CardDAV contacts: an interaction
  log, per-contact notes, tags, and keep-in-touch cadences, keyed by the
  CardDAV contact UID. CardDAV stays the system of record for IDENTITY (names,
  emails, birthdays — `Mcp.Contacts`); this context owns only the RELATIONSHIP
  data, in its own SQLite DB (crm.db), so every read and local write works even
  when CardDAV is unreachable. Owner-confirmed, metadata-only direct-chat day
  aggregates live separately from free-text interactions; candidate and
  inbound-only activity never advance keep-in-touch cadence.

  A small shadow table (`crm_contacts`) pins uid → display name at write time,
  so relationship records survive upstream renames and deletions. The
  reconciliation surface for upstream drift is `orphans/0` (tracked uids no
  longer present on the CardDAV server), `relink/3` (move every record from one
  uid to another, e.g. after a contact merge), and `forget/1` (purge a person
  entirely).

  All writes are LOCAL-TIER (like bank categorization / logbook writes): no
  approval gate, because nothing here leaves the box — the CardDAV writes that
  do (contacts.update_contact / delete_contact) keep their own gate.
  """
  alias Mcp.Repos.Crm, as: Repo

  @kinds ~w(met call video email message event gift other)
  @max_interval_days 3650
  @max_contact_identity_text 512
  @max_interaction_summary 2_000
  @max_note_body 8_000

  def kinds, do: @kinds

  # ── interactions ────────────────────────────────────────────────────────────

  @doc """
  Log one interaction with a contact. Requires `contact_name` on the FIRST
  reference of a uid (creates the shadow row); later calls resolve the stored
  name. `occurred_on` defaults to today in LOCAL_TZ.
  """
  @spec log_interaction(map()) :: {:ok, map()} | {:error, String.t()}
  def log_interaction(params) do
    with {:ok, kind} <- validate_kind(trimmed(params[:kind])),
         {:ok, summary} <-
           bounded_required_text(params[:summary], "summary", @max_interaction_summary),
         {:ok, occurred_on} <- occurred_on(params[:occurred_on]),
         {:ok, uid, name} <- resolve_contact(params[:contact_uid], params[:contact_name]) do
      source = trimmed(params[:source]) || "manual"

      %{rows: [[id, created_at]]} =
        Repo.query!(
          """
          INSERT INTO crm_interactions (contact_uid, kind, summary, occurred_on, source)
          VALUES (?, ?, ?, ?, ?) RETURNING id, created_at
          """,
          [uid, kind, summary, occurred_on, source]
        )

      {:ok,
       %{
         "id" => id,
         "contact_uid" => uid,
         "contact" => name,
         "kind" => kind,
         "summary" => summary,
         "occurred_on" => occurred_on,
         "source" => source,
         "created_at" => created_at
       }}
    end
  end

  @doc """
  List interactions, newest first. `opts`: `contact_uid`, `from`/`to`
  (inclusive YYYY-MM-DD bounds on occurred_on), `kind`, `limit`.
  """
  @spec list_interactions(map()) :: {:ok, [map()]} | {:error, String.t()}
  def list_interactions(opts \\ %{}) do
    with {:ok, from} <- optional_date(opts[:from], "from"),
         {:ok, to} <- optional_date(opts[:to], "to"),
         {:ok, kind} <- optional_kind(trimmed(opts[:kind])) do
      filters =
        [
          uid_filter(opts[:contact_uid]),
          from && {"i.occurred_on >= ?", from},
          to && {"i.occurred_on <= ?", to},
          kind && {"i.kind = ?", kind}
        ]
        |> Enum.reject(&is_nil/1)

      where =
        case filters do
          [] -> ""
          fs -> "WHERE " <> Enum.map_join(fs, " AND ", &elem(&1, 0))
        end

      args = Enum.map(filters, &elem(&1, 1)) ++ [clamp(opts[:limit], 50, 500)]

      %{rows: rows} =
        Repo.query!(
          """
          SELECT i.id, i.contact_uid, c.display_name, i.kind, i.summary,
                 i.occurred_on, i.source, i.created_at
          FROM crm_interactions i
          JOIN crm_contacts c ON c.uid = i.contact_uid
          #{where}
          ORDER BY i.occurred_on DESC, i.id DESC
          LIMIT ?
          """,
          args
        )

      {:ok, Enum.map(rows, &interaction_row/1)}
    end
  end

  defp uid_filter(uid) do
    case trimmed(uid) do
      nil -> nil
      u -> {"i.contact_uid = ?", u}
    end
  end

  defp interaction_row([id, uid, name, kind, summary, occurred_on, source, created_at]) do
    %{
      "id" => id,
      "contact_uid" => uid,
      "contact" => name,
      "kind" => kind,
      "summary" => summary,
      "occurred_on" => occurred_on,
      "source" => source,
      "created_at" => created_at
    }
  end

  @spec delete_interaction(integer()) :: {:ok, map()} | {:error, String.t()}
  def delete_interaction(id) when is_integer(id) do
    case Repo.query!("DELETE FROM crm_interactions WHERE id = ? RETURNING id", [id]) do
      %{rows: [[^id]]} -> {:ok, %{"deleted" => true, "id" => id}}
      _ -> {:error, "interaction #{id} not found"}
    end
  end

  def delete_interaction(_), do: {:error, "id must be an integer"}

  @doc "Interactions dated `iso` (YYYY-MM-DD), oldest first. Powers the timeline day view."
  @spec interactions_on(String.t(), integer()) :: [map()]
  def interactions_on(iso, limit \\ 50) when is_binary(iso) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT i.kind, i.summary, c.display_name, i.source
        FROM crm_interactions i
        JOIN crm_contacts c ON c.uid = i.contact_uid
        WHERE i.occurred_on = ?
        ORDER BY i.id ASC
        LIMIT ?
        """,
        [iso, clamp(limit, 50, 200)]
      )

    Enum.map(rows, fn [kind, summary, name, source] ->
      %{"contact" => name, "kind" => kind, "summary" => summary, "source" => source}
    end)
  end

  # ── notes ───────────────────────────────────────────────────────────────────

  @spec add_note(map()) :: {:ok, map()} | {:error, String.t()}
  def add_note(params) do
    with {:ok, body} <- bounded_required_text(params[:body], "body", @max_note_body),
         {:ok, uid, name} <- resolve_contact(params[:contact_uid], params[:contact_name]) do
      pinned = params[:pinned] == true

      %{rows: [[id, created_at, updated_at]]} =
        Repo.query!(
          """
          INSERT INTO crm_notes (contact_uid, body, pinned)
          VALUES (?, ?, ?) RETURNING id, created_at, updated_at
          """,
          [uid, body, bool_to_int(pinned)]
        )

      {:ok,
       %{
         "id" => id,
         "contact_uid" => uid,
         "contact" => name,
         "body" => body,
         "pinned" => pinned,
         "created_at" => created_at,
         "updated_at" => updated_at
       }}
    end
  end

  @spec update_note(integer(), map()) :: {:ok, map()} | {:error, String.t()}
  def update_note(id, changes) when is_integer(id) do
    pinned = changes[:pinned]

    with {:ok, body} <- bounded_optional_text(changes[:body], "body", @max_note_body) do
      sets =
        [
          body && {"body = ?", body},
          if(is_boolean(pinned), do: {"pinned = ?", bool_to_int(pinned)})
        ]
        |> Enum.reject(&is_nil/1)

      if sets == [] do
        {:error, "pass a new body and/or pinned"}
      else
        set_sql = Enum.map_join(sets, ", ", &elem(&1, 0))
        args = Enum.map(sets, &elem(&1, 1)) ++ [id]

        case Repo.query!(
               """
               UPDATE crm_notes SET #{set_sql}, updated_at = datetime('now')
               WHERE id = ? RETURNING id, contact_uid, body, pinned, created_at, updated_at
               """,
               args
             ) do
          %{rows: [row]} -> {:ok, note_row(row)}
          _ -> {:error, "note #{id} not found"}
        end
      end
    end
  end

  def update_note(_, _), do: {:error, "id must be an integer"}

  @spec delete_note(integer()) :: {:ok, map()} | {:error, String.t()}
  def delete_note(id) when is_integer(id) do
    case Repo.query!("DELETE FROM crm_notes WHERE id = ? RETURNING id", [id]) do
      %{rows: [[^id]]} -> {:ok, %{"deleted" => true, "id" => id}}
      _ -> {:error, "note #{id} not found"}
    end
  end

  def delete_note(_), do: {:error, "id must be an integer"}

  @doc "All notes for a contact, pinned first, then most recently updated."
  @spec notes_for(String.t()) :: [map()]
  def notes_for(uid) when is_binary(uid) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, contact_uid, body, pinned, created_at, updated_at
        FROM crm_notes WHERE contact_uid = ?
        ORDER BY pinned DESC, updated_at DESC, id DESC
        """,
        [uid]
      )

    Enum.map(rows, &note_row/1)
  end

  defp note_row([id, uid, body, pinned, created_at, updated_at]) do
    %{
      "id" => id,
      "contact_uid" => uid,
      "body" => body,
      "pinned" => pinned == 1,
      "created_at" => created_at,
      "updated_at" => updated_at
    }
  end

  # ── tags ────────────────────────────────────────────────────────────────────

  @spec tag_contact(map()) :: {:ok, map()} | {:error, String.t()}
  def tag_contact(params) do
    with {:ok, tag} <- normalize_tag(params[:tag]),
         {:ok, uid, name} <- resolve_contact(params[:contact_uid], params[:contact_name]) do
      %{num_rows: n} =
        Repo.query!("INSERT OR IGNORE INTO crm_tags (contact_uid, tag) VALUES (?, ?)", [uid, tag])

      {:ok,
       %{
         "contact_uid" => uid,
         "contact" => name,
         "tag" => tag,
         "added" => n == 1,
         "tags" => tags_for(uid)
       }}
    end
  end

  @spec untag_contact(String.t() | nil, String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def untag_contact(uid, tag) do
    with {:ok, uid} <- require_text(trimmed(uid), "contact_uid"),
         {:ok, tag} <- normalize_tag(tag) do
      case Repo.query!(
             "DELETE FROM crm_tags WHERE contact_uid = ? AND tag = ? RETURNING id",
             [uid, tag]
           ) do
        %{rows: [_ | _]} -> {:ok, %{"contact_uid" => uid, "tag" => tag, "tags" => tags_for(uid)}}
        _ -> {:error, "contact #{uid} has no tag \"#{tag}\""}
      end
    end
  end

  @spec tags_for(String.t()) :: [String.t()]
  def tags_for(uid) when is_binary(uid) do
    %{rows: rows} =
      Repo.query!("SELECT tag FROM crm_tags WHERE contact_uid = ? ORDER BY tag ASC", [uid])

    Enum.map(rows, fn [t] -> t end)
  end

  # Tags are normalized (trim + downcase) so "Family" and "family" are one tag.
  defp normalize_tag(tag) do
    case trimmed(tag) do
      nil ->
        {:error, "tag is required"}

      t ->
        t = String.downcase(t)

        cond do
          String.length(t) > 50 -> {:error, "tag must be at most 50 characters"}
          String.contains?(t, ",") -> {:error, "tag must not contain a comma"}
          true -> {:ok, t}
        end
    end
  end

  # ── cadence (keep-in-touch) ─────────────────────────────────────────────────

  @spec set_cadence(map()) :: {:ok, map()} | {:error, String.t()}
  def set_cadence(params) do
    with {:ok, interval} <- validate_interval(params[:interval_days]),
         {:ok, snoozed} <- optional_date(params[:snoozed_until], "snoozed_until"),
         {:ok, uid, name} <- resolve_contact(params[:contact_uid], params[:contact_name]) do
      Repo.query!(
        """
        INSERT INTO crm_cadences (contact_uid, interval_days, snoozed_until)
        VALUES (?, ?, ?)
        ON CONFLICT(contact_uid) DO UPDATE SET
          interval_days = excluded.interval_days,
          snoozed_until = excluded.snoozed_until,
          updated_at = datetime('now')
        """,
        [uid, interval, snoozed]
      )

      {:ok,
       %{
         "contact_uid" => uid,
         "contact" => name,
         "interval_days" => interval,
         "snoozed_until" => snoozed
       }}
    end
  end

  @spec clear_cadence(String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def clear_cadence(uid) do
    with {:ok, uid} <- require_text(trimmed(uid), "contact_uid") do
      case Repo.query!(
             "DELETE FROM crm_cadences WHERE contact_uid = ? RETURNING contact_uid",
             [uid]
           ) do
        %{rows: [_ | _]} -> {:ok, %{"contact_uid" => uid, "cleared" => true}}
        _ -> {:error, "no cadence set for contact #{uid}"}
      end
    end
  end

  defp cadence_for(uid) do
    case Repo.query!(
           "SELECT interval_days, snoozed_until FROM crm_cadences WHERE contact_uid = ?",
           [uid]
         ) do
      %{rows: [[interval, snoozed]]} -> %{"interval_days" => interval, "snoozed_until" => snoozed}
      _ -> nil
    end
  end

  defp validate_interval(n) when is_integer(n) and n >= 1 and n <= @max_interval_days,
    do: {:ok, n}

  defp validate_interval(_),
    do: {:error, "interval_days must be an integer between 1 and #{@max_interval_days}"}

  @doc """
  Contacts whose keep-in-touch cadence is due: last manual interaction or
  confirmed outbound direct-chat activity older than
  `interval_days` (or never contacted at all), and not snoozed past `as_of`
  (default: today in LOCAL_TZ; injectable for tests). Never-contacted entries
  sort first, then by days overdue, most overdue first.
  """
  @spec overdue(map()) :: {:ok, [map()]}
  def overdue(opts \\ %{}) do
    as_of = opts[:as_of] || local_today()
    limit = clamp(opts[:limit], 50, 200)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT cad.contact_uid, c.display_name, cad.interval_days, cad.snoozed_until,
               (
                 SELECT MAX(day) FROM (
                   SELECT occurred_on AS day
                   FROM crm_interactions i
                   WHERE i.contact_uid = cad.contact_uid
                   UNION ALL
                   SELECT a.local_date AS day
                   FROM crm_chat_activity_days a
                   JOIN crm_external_identities e ON e.id = a.identity_id
                   WHERE e.status = 'confirmed'
                     AND e.contact_uid = cad.contact_uid
                     AND a.deleted = 0
                     AND a.outbound_count > 0
                 )
               )
        FROM crm_cadences cad
        JOIN crm_contacts c ON c.uid = cad.contact_uid
        """,
        []
      )

    entries =
      rows
      |> Enum.flat_map(fn [uid, name, interval, snoozed, last] ->
        overdue_entry(uid, name, interval, snoozed, last, as_of)
      end)
      |> Enum.sort_by(fn e ->
        {if(e["never_contacted"], do: 0, else: 1), -(e["days_overdue"] || 0), e["name"]}
      end)
      |> Enum.take(limit)

    {:ok, entries}
  end

  defp overdue_entry(uid, name, interval, snoozed, last, as_of) do
    snoozed_date = parse_date(snoozed)

    cond do
      snoozed_date && Date.compare(snoozed_date, as_of) == :gt ->
        []

      last == nil ->
        [
          %{
            "contact_uid" => uid,
            "name" => name,
            "interval_days" => interval,
            "never_contacted" => true,
            "last_contacted_on" => nil,
            "days_overdue" => nil
          }
        ]

      true ->
        case parse_date(last) do
          nil ->
            []

          last_date ->
            due_on = Date.add(last_date, interval)
            days = Date.diff(as_of, due_on)

            if days >= 0 do
              [
                %{
                  "contact_uid" => uid,
                  "name" => name,
                  "interval_days" => interval,
                  "never_contacted" => false,
                  "last_contacted_on" => last,
                  "due_since" => Date.to_iso8601(due_on),
                  "days_overdue" => days
                }
              ]
            else
              []
            end
        end
    end
  end

  # ── contacts index / profile ────────────────────────────────────────────────

  @doc """
  The tracked-contacts index. `opts`: `q` (case-insensitive substring on the
  display name), `tag` (exact, normalized), `limit`.
  """
  @spec list_contacts(map()) :: {:ok, [map()]} | {:error, String.t()}
  def list_contacts(opts \\ %{}) do
    q = trimmed(opts[:q])

    with {:ok, tag} <- optional_tag(opts[:tag]) do
      filters =
        [
          q && {"instr(lower(c.display_name), lower(?)) > 0", q},
          tag &&
            {"EXISTS (SELECT 1 FROM crm_tags t WHERE t.contact_uid = c.uid AND t.tag = ?)", tag}
        ]
        |> Enum.reject(&is_nil/1)

      where =
        case filters do
          [] -> ""
          fs -> "WHERE " <> Enum.map_join(fs, " AND ", &elem(&1, 0))
        end

      args = Enum.map(filters, &elem(&1, 1)) ++ [clamp(opts[:limit], 50, 500)]

      %{rows: rows} =
        Repo.query!(
          """
          SELECT c.uid, c.display_name,
                 (SELECT COUNT(*) FROM crm_interactions i WHERE i.contact_uid = c.uid),
                 (
                   SELECT MAX(day) FROM (
                     SELECT occurred_on AS day
                     FROM crm_interactions i
                     WHERE i.contact_uid = c.uid
                     UNION ALL
                     SELECT a.local_date AS day
                     FROM crm_chat_activity_days a
                     JOIN crm_external_identities e ON e.id = a.identity_id
                     WHERE e.status = 'confirmed'
                       AND e.contact_uid = c.uid
                       AND a.deleted = 0
                       AND a.outbound_count > 0
                   )
                 ),
                 (SELECT COUNT(*) FROM crm_notes n WHERE n.contact_uid = c.uid),
                 (
                   SELECT COUNT(*) FROM crm_chat_activity_days a
                   JOIN crm_external_identities e ON e.id = a.identity_id
                   WHERE e.status = 'confirmed' AND e.contact_uid = c.uid AND a.deleted = 0
                 )
          FROM crm_contacts c
          #{where}
          ORDER BY c.display_name COLLATE NOCASE ASC
          LIMIT ?
          """,
          args
        )

      {:ok,
       Enum.map(rows, fn [uid, name, interactions, last, notes, chat_days] ->
         %{
           "contact_uid" => uid,
           "name" => name,
           "interaction_count" => interactions,
           "last_contacted_on" => last,
           "note_count" => notes,
           "chat_activity_day_count" => chat_days,
           "tags" => tags_for(uid),
           "cadence" => cadence_for(uid)
         }
       end)}
    end
  end

  defp optional_tag(nil), do: {:ok, nil}

  defp optional_tag(tag) do
    case trimmed(tag) do
      nil -> {:ok, nil}
      _ -> normalize_tag(tag)
    end
  end

  @doc """
  Everything tracked about one contact: name, tags, cadence, note list, the
  most recent interactions (`interaction_limit`, default 10, max 50), and
  last-contacted. Pass `include_contact_details: true` to also fetch the live
  CardDAV card (remote — slower; degrades to `contact_skipped` when
  unreachable/unconfigured).
  """
  @spec get_profile(String.t() | nil, map()) :: {:ok, map()} | {:error, String.t()}
  def get_profile(uid, opts \\ %{}) do
    with {:ok, uid} <- require_text(trimmed(uid), "contact_uid"),
         {:ok, row} <- fetch_known(uid) do
      {:ok, interactions} =
        list_interactions(%{contact_uid: uid, limit: clamp(opts[:interaction_limit], 10, 50)})

      %{rows: [[interaction_count]]} =
        Repo.query!("SELECT COUNT(*) FROM crm_interactions WHERE contact_uid = ?", [uid])

      {:ok, recent_chat_activity} =
        Mcp.Crm.ChatActivity.list_activity(%{contact_uid: uid, limit: 10})

      %{rows: [[chat_activity_day_count]]} =
        Repo.query!(
          """
          SELECT COUNT(*) FROM crm_chat_activity_days a
          JOIN crm_external_identities e ON e.id = a.identity_id
          WHERE e.status = 'confirmed' AND e.contact_uid = ? AND a.deleted = 0
          """,
          [uid]
        )

      profile = %{
        "contact_uid" => uid,
        "name" => row["name"],
        "tags" => tags_for(uid),
        "cadence" => cadence_for(uid),
        "last_contacted_on" => last_contacted(uid),
        "interaction_count" => interaction_count,
        "interactions" => interactions,
        "chat_activity_day_count" => chat_activity_day_count,
        "chat_activity" => recent_chat_activity,
        "notes" => notes_for(uid)
      }

      if opts[:include_contact_details] == true do
        {:ok, Map.merge(profile, contact_details(uid))}
      else
        {:ok, profile}
      end
    end
  end

  defp last_contacted(uid) do
    case Repo.query!(
           """
           SELECT MAX(day) FROM (
             SELECT occurred_on AS day FROM crm_interactions WHERE contact_uid = ?
             UNION ALL
             SELECT a.local_date AS day
             FROM crm_chat_activity_days a
             JOIN crm_external_identities e ON e.id = a.identity_id
             WHERE e.status = 'confirmed' AND e.contact_uid = ?
               AND a.deleted = 0 AND a.outbound_count > 0
           )
           """,
           [uid, uid]
         ) do
      %{rows: [[last]]} -> last
      _ -> nil
    end
  end

  # Remote CardDAV enrichment is best-effort: an unreachable or unconfigured
  # server degrades to a skipped marker, never an error.
  defp contact_details(uid) do
    case Mcp.Contacts.get(%{uid: uid}) do
      {:ok, contact} -> %{"contact" => contact}
      {:error, reason} -> %{"contact_skipped" => reason}
    end
  rescue
    e -> %{"contact_skipped" => Exception.message(e)}
  end

  # ── search ──────────────────────────────────────────────────────────────────

  @doc "FTS (BM25, stemmed, prefix) across note bodies AND interaction summaries."
  @spec search(String.t() | nil, integer() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def search(query, limit \\ 20) do
    with {:ok, query} <- require_text(trimmed(query), "query") do
      limit = clamp(limit, 20, 100)

      case sanitize_fts(query) do
        nil -> {:ok, []}
        fts -> {:ok, run_search(fts, limit)}
      end
    end
  end

  defp run_search(fts, limit) do
    %{rows: interaction_rows} =
      Repo.query!(
        """
        SELECT i.id, i.contact_uid, c.display_name, i.summary, i.occurred_on,
               bm25(crm_interactions_fts)
        FROM crm_interactions_fts fts
        JOIN crm_interactions i ON i.id = fts.rowid
        JOIN crm_contacts c ON c.uid = i.contact_uid
        WHERE crm_interactions_fts MATCH ?
        ORDER BY bm25(crm_interactions_fts) ASC
        LIMIT ?
        """,
        [fts, limit]
      )

    %{rows: note_rows} =
      Repo.query!(
        """
        SELECT n.id, n.contact_uid, c.display_name, n.body, n.updated_at,
               bm25(crm_notes_fts)
        FROM crm_notes_fts fts
        JOIN crm_notes n ON n.id = fts.rowid
        JOIN crm_contacts c ON c.uid = n.contact_uid
        WHERE crm_notes_fts MATCH ?
        ORDER BY bm25(crm_notes_fts) ASC
        LIMIT ?
        """,
        [fts, limit]
      )

    interactions =
      Enum.map(interaction_rows, fn [id, uid, name, text, date, score] ->
        {score,
         %{
           "type" => "interaction",
           "id" => id,
           "contact_uid" => uid,
           "contact" => name,
           "text" => text,
           "date" => date
         }}
      end)

    notes =
      Enum.map(note_rows, fn [id, uid, name, text, date, score] ->
        {score,
         %{
           "type" => "note",
           "id" => id,
           "contact_uid" => uid,
           "contact" => name,
           "text" => text,
           "date" => date
         }}
      end)

    (interactions ++ notes)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  # Port of the logbook's sanitizeFts5Query: <=16 tokens, strip non-word chars,
  # prefix-match each. Returns nil when nothing usable remains.
  defp sanitize_fts(input) do
    tokens =
      input
      |> String.split(~r/\s+/, trim: true)
      |> Enum.take(16)
      |> Enum.map(&String.replace(&1, ~r/[^\p{L}\p{N}_]/u, ""))
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&(&1 <> "*"))

    case tokens do
      [] -> nil
      ts -> Enum.join(ts, " ")
    end
  end

  # ── reconciliation (upstream drift) ─────────────────────────────────────────

  @doc """
  Tracked contacts whose uid no longer exists on the CardDAV server (deleted or
  merged upstream). Requires CardDAV to be reachable — errors otherwise rather
  than mislabeling everything as orphaned. Resolve each with `relink/3` (the
  records belong to a surviving uid) or `forget/1` (the person is gone).
  """
  @spec orphans() :: {:ok, [map()]} | {:error, String.t()}
  def orphans do
    case live_contacts() do
      {:ok, contacts} ->
        live = MapSet.new(contacts, & &1["uid"])
        {:ok, tracked} = list_contacts(%{limit: 500})
        {:ok, Enum.reject(tracked, &MapSet.member?(live, &1["contact_uid"]))}

      {:error, reason} ->
        {:error, "cannot check against CardDAV: #{reason}"}
    end
  end

  # Seam (same pattern as the HTTP seams): default = the real cross-context
  # read; tests inject a fun returning canned contacts.
  defp live_contacts do
    fun = Application.get_env(:mcp, :crm_live_contacts, fn -> Mcp.Contacts.list_contacts(%{}) end)
    fun.()
  end

  @doc """
  Move every CRM record (interactions, notes, tags, cadence, confirmed external
  identities) from `old_uid` to
  `new_uid` — the fix after a CardDAV merge/re-creation changed a contact's
  uid. Merging into an already-tracked uid keeps the target's cadence and
  de-duplicates tags; `new_name` (or the old shadow name) becomes the target's
  display name.
  """
  @spec relink(String.t() | nil, String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def relink(old_uid, new_uid, new_name \\ nil) do
    with {:ok, old_uid} <- require_text(trimmed(old_uid), "old_uid"),
         {:ok, new_uid} <- require_text(trimmed(new_uid), "new_uid"),
         :ok <- distinct_uids(old_uid, new_uid),
         {:ok, old_row} <- fetch_known(old_uid) do
      name = trimmed(new_name) || old_row["name"]

      {:ok, result} =
        Repo.transaction(fn ->
          upsert_contact(new_uid, name)

          %{rows: moved_interactions} =
            Repo.query!(
              "UPDATE crm_interactions SET contact_uid = ? WHERE contact_uid = ? RETURNING id",
              [new_uid, old_uid]
            )

          %{rows: moved_notes} =
            Repo.query!(
              "UPDATE crm_notes SET contact_uid = ? WHERE contact_uid = ? RETURNING id",
              [new_uid, old_uid]
            )

          # OR IGNORE keeps the target's row on a unique collision (duplicate
          # tag / existing cadence); leftovers under the old uid are dropped.
          Repo.query!("UPDATE OR IGNORE crm_tags SET contact_uid = ? WHERE contact_uid = ?", [
            new_uid,
            old_uid
          ])

          Repo.query!("DELETE FROM crm_tags WHERE contact_uid = ?", [old_uid])

          Repo.query!("UPDATE OR IGNORE crm_cadences SET contact_uid = ? WHERE contact_uid = ?", [
            new_uid,
            old_uid
          ])

          Repo.query!("DELETE FROM crm_cadences WHERE contact_uid = ?", [old_uid])
          external_identities_moved = Mcp.Crm.ChatActivity.relink_contact(old_uid, new_uid)
          Repo.query!("DELETE FROM crm_contacts WHERE uid = ?", [old_uid])

          %{
            "relinked" => true,
            "from" => old_uid,
            "to" => new_uid,
            "name" => name,
            "interactions_moved" => length(moved_interactions),
            "notes_moved" => length(moved_notes),
            "external_identities_moved" => external_identities_moved
          }
        end)

      {:ok, result}
    end
  end

  defp distinct_uids(same, same), do: {:error, "old_uid and new_uid are the same"}
  defp distinct_uids(_, _), do: :ok

  @doc "Purge every CRM record for a contact, suppressing linked external identities against replay. Irreversible."
  @spec forget(String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def forget(uid) do
    with {:ok, uid} <- require_text(trimmed(uid), "contact_uid"),
         {:ok, row} <- fetch_known(uid) do
      {:ok, result} =
        Repo.transaction(fn ->
          %{rows: interactions} =
            Repo.query!("DELETE FROM crm_interactions WHERE contact_uid = ? RETURNING id", [uid])

          %{rows: notes} =
            Repo.query!("DELETE FROM crm_notes WHERE contact_uid = ? RETURNING id", [uid])

          Repo.query!("DELETE FROM crm_tags WHERE contact_uid = ?", [uid])
          Repo.query!("DELETE FROM crm_cadences WHERE contact_uid = ?", [uid])
          external_identities_deleted = Mcp.Crm.ChatActivity.forget_contact(uid)
          Repo.query!("DELETE FROM crm_contacts WHERE uid = ?", [uid])

          %{
            "forgotten" => true,
            "contact_uid" => uid,
            "name" => row["name"],
            "interactions_deleted" => length(interactions),
            "notes_deleted" => length(notes),
            "external_identities_deleted" => external_identities_deleted
          }
        end)

      {:ok, result}
    end
  end

  # ── summaries (mcp.get_context) ─────────────────────────────────────────────

  @doc "Cheap local counts for the conversation bootstrap."
  @spec stats() :: map()
  def stats do
    %{rows: [[tracked]]} = Repo.query!("SELECT COUNT(*) FROM crm_contacts")
    {:ok, over} = overdue(%{limit: 200})
    %{"tracked_contacts" => tracked, "overdue_keep_in_touch" => length(over)}
  end

  # ── shared helpers ──────────────────────────────────────────────────────────

  @doc "The shadow row for a uid (`%{\"uid\", \"name\"}`), or nil when untracked."
  @spec known_contact(String.t()) :: map() | nil
  def known_contact(uid) when is_binary(uid) do
    case Repo.query!("SELECT uid, display_name FROM crm_contacts WHERE uid = ?", [uid]) do
      %{rows: [[u, name]]} -> %{"uid" => u, "name" => name}
      _ -> nil
    end
  end

  defp fetch_known(uid) do
    case known_contact(uid) do
      nil ->
        {:error,
         "no CRM records for contact_uid #{uid} — log an interaction or add a note first " <>
           "(crm_log_interaction / crm_add_note create the record)"}

      row ->
        {:ok, row}
    end
  end

  # Resolve uid → display name: an explicit contact_name creates/renames the
  # shadow row; otherwise the stored name is used; an unknown uid with no name
  # is an error (the agent should pass the name it got from contacts_search).
  defp resolve_contact(uid, name) do
    with {:ok, uid} <- required_contact_identity(uid, "contact_uid"),
         {:ok, name} <- optional_contact_identity(name, "contact_name") do
      cond do
        name != nil ->
          {:ok, uid, upsert_contact(uid, name)}

        row = known_contact(uid) ->
          with {:ok, stored_name} <-
                 required_contact_identity(row["name"], "contact_name") do
            {:ok, uid, stored_name}
          end

        true ->
          {:error,
           "unknown contact_uid #{uid} — pass contact_name on the first reference " <>
             "(find the contact's uid + name with contacts_search)"}
      end
    end
  end

  defp upsert_contact(uid, name) do
    Repo.query!(
      """
      INSERT INTO crm_contacts (uid, display_name) VALUES (?, ?)
      ON CONFLICT(uid) DO UPDATE SET
        display_name = excluded.display_name,
        updated_at = datetime('now')
      WHERE crm_contacts.display_name <> excluded.display_name
      """,
      [uid, name]
    )

    name
  end

  defp validate_kind(nil), do: {:error, "kind is required (one of: #{Enum.join(@kinds, ", ")})"}
  defp validate_kind(kind) when kind in @kinds, do: {:ok, kind}

  defp validate_kind(kind),
    do: {:error, "unknown kind \"#{kind}\" (one of: #{Enum.join(@kinds, ", ")})"}

  defp optional_kind(nil), do: {:ok, nil}
  defp optional_kind(kind), do: validate_kind(kind)

  defp occurred_on(nil), do: {:ok, Date.to_iso8601(local_today())}

  defp occurred_on(value) do
    case optional_date(value, "occurred_on") do
      {:ok, nil} -> {:ok, Date.to_iso8601(local_today())}
      other -> other
    end
  end

  defp optional_date(nil, _field), do: {:ok, nil}

  defp optional_date(value, field) when is_binary(value) do
    case value |> String.trim() |> Date.from_iso8601() do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      _ -> {:error, "#{field} must be a YYYY-MM-DD date"}
    end
  end

  defp optional_date(_, field), do: {:error, "#{field} must be a YYYY-MM-DD date"}

  defp parse_date(nil), do: nil

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp local_today do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")
    DateTime.utc_now() |> DateTime.shift_zone!(tz) |> DateTime.to_date()
  end

  defp require_text(nil, field), do: {:error, "#{field} is required"}
  defp require_text(value, _field), do: {:ok, value}

  defp required_contact_identity(value, field) do
    case optional_contact_identity(value, field) do
      {:ok, nil} -> {:error, "#{field} is required"}
      result -> result
    end
  end

  defp optional_contact_identity(nil, _field), do: {:ok, nil}

  defp optional_contact_identity(value, field) when is_binary(value) do
    if String.valid?(value) do
      if Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) do
        {:error, "#{field} must not contain control characters"}
      else
        case String.trim(value) do
          "" ->
            {:ok, nil}

          text ->
            if String.length(text) > @max_contact_identity_text do
              {:error, "#{field} must be at most #{@max_contact_identity_text} characters"}
            else
              {:ok, text}
            end
        end
      end
    else
      {:error, "#{field} must be valid UTF-8"}
    end
  end

  defp optional_contact_identity(_value, field),
    do: {:error, "#{field} must be valid UTF-8"}

  defp bounded_required_text(value, field, max) do
    case bounded_optional_text(value, field, max) do
      {:ok, nil} -> {:error, "#{field} is required"}
      result -> result
    end
  end

  defp bounded_optional_text(value, field, max) when is_binary(value) do
    if String.valid?(value) do
      case trimmed(value) do
        nil ->
          {:ok, nil}

        text ->
          if String.length(text) <= max do
            {:ok, text}
          else
            {:error, "#{field} must be at most #{max} characters"}
          end
      end
    else
      {:error, "#{field} must be valid UTF-8"}
    end
  end

  defp bounded_optional_text(_value, _field, _max), do: {:ok, nil}

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      t -> t
    end
  end

  defp trimmed(_), do: nil

  defp bool_to_int(true), do: 1
  defp bool_to_int(false), do: 0

  defp clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_, default, _max), do: default
end
