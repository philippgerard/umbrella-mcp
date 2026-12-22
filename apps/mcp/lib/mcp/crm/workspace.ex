defmodule Mcp.Crm.Workspace do
  @moduledoc """
  Bounded, read-only projections for the private CRM Console.

  Relationship data is read from the local CRM store. CardDAV is contacted
  only by the explicit directory and contact-point functions; provider errors
  are collapsed to stable unavailable codes and never make a partial remote
  result look complete.
  """

  alias Mcp.Crm
  alias Mcp.Crm.ChatActivity
  alias Mcp.Crm.DirectorySnapshot
  alias Mcp.Repos.Crm, as: Repo

  @default_list_limit 50
  @max_list_limit 100
  @default_detail_limit 20
  @max_detail_limit 50
  @directory_source_limit 5_000
  @max_directory_query_length 256
  @max_contact_points 20
  @max_tags_per_contact 50
  @max_identity_text 512
  @max_interaction_summary 2_000
  @max_note_body 8_000

  @doc """
  Return a bounded page of locally tracked contacts.

  Supported options are `q`, `tag`, and `limit`. Page metadata is exact for the
  local CRM store.
  """
  @spec list_contacts(map()) ::
          {:ok, %{contacts: [map()], total: non_neg_integer(), truncated: boolean()}}
          | {:error, String.t()}
  def list_contacts(opts \\ %{})

  def list_contacts(opts) when is_map(opts) do
    limit = limit(option(opts, :limit), @default_list_limit, @max_list_limit)

    with {:ok, q} <- normalized_bounded_query(option(opts, :q)),
         {:ok, tag} <- normalized_tag(option(opts, :tag)) do
      {contacts, total, projection_incomplete?} = local_contacts(q, tag, limit, 0)

      if projection_incomplete? do
        {:error, "workspace_unavailable"}
      else
        {:ok, %{contacts: contacts, total: total, truncated: total > length(contacts)}}
      end
    else
      {:error, "invalid_query"} = error -> error
      {:error, "invalid_tag"} = error -> error
      _ -> {:error, "workspace_unavailable"}
    end
  rescue
    _ -> {:error, "workspace_unavailable"}
  end

  def list_contacts(_opts), do: {:error, "workspace_unavailable"}

  @doc """
  Return one locally tracked contact with bounded relationship history.

  `interaction_limit`, `note_limit`, and `chat_limit` default to 20 and are
  capped at 50. Exact totals and explicit truncation flags accompany each
  bounded list.
  """
  @spec get_contact(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def get_contact(uid, opts \\ %{})

  def get_contact(uid, opts) when is_map(opts) do
    interaction_limit =
      limit(option(opts, :interaction_limit), @default_detail_limit, @max_detail_limit)

    note_limit = limit(option(opts, :note_limit), @default_detail_limit, @max_detail_limit)
    chat_limit = limit(option(opts, :chat_limit), @default_detail_limit, @max_detail_limit)

    with {:ok, uid} <- normalized_uid(uid),
         %{"name" => stored_name} <- Crm.known_contact(uid),
         {:ok, interactions} <-
           Crm.list_interactions(%{contact_uid: uid, limit: interaction_limit}),
         {:ok, chat_page} <-
           ChatActivity.list_activity_page(%{contact_uid: uid, limit: chat_limit}) do
      interaction_count = scalar_count("crm_interactions", "contact_uid", uid)
      note_count = scalar_count("crm_notes", "contact_uid", uid)
      chat_activity_day_count = confirmed_chat_day_count(uid)
      notes = bounded_notes(uid, note_limit)
      chat_activity = Enum.map(chat_page.activity, &project_chat_activity/1)
      tags = tag_projection(uid)

      {:ok,
       %{
         "contact_uid" => uid,
         "name" => projected_local_name(stored_name, uid),
         "tags" => tags.tags,
         "tag_count" => tags.count,
         "tags_truncated" => tags.truncated,
         "cadence" => cadence(uid),
         "last_contacted_on" => last_contacted(uid),
         "interaction_count" => interaction_count,
         "interactions" => Enum.map(interactions, &bounded_interaction/1),
         "interactions_truncated" => interaction_count > length(interactions),
         "note_count" => note_count,
         "notes" => notes,
         "notes_truncated" => note_count > length(notes),
         "chat_activity_day_count" => chat_activity_day_count,
         "chat_activity" => chat_activity,
         "chat_activity_truncated" =>
           chat_page.truncated or chat_activity_day_count > length(chat_activity)
       }}
    else
      nil -> {:error, "contact_not_found"}
      {:error, "contact_not_found"} = error -> error
      _ -> {:error, "workspace_unavailable"}
    end
  rescue
    _ -> {:error, "workspace_unavailable"}
  end

  def get_contact(_uid, _opts), do: {:error, "contact_not_found"}

  @doc """
  Return a bounded directory page with explicit CRM/CardDAV source selection.

  Requested sources are read to the explicit 5,000-row workspace bound before
  merging, searching, sorting, and applying `offset` and `limit`. `source`
  selects all merged rows, locally tracked CRM rows, or CardDAV rows before
  pagination. A CRM-only read does not contact CardDAV. `total` is present only
  when the selected source is complete; otherwise `total_lower_bound` and
  `bounded_truncated` make the incomplete count explicit. When CardDAV is
  unavailable, the same page contract covers the bounded local fallback and
  the remote incompleteness is marked separately.
  """
  @spec list_directory(map()) ::
          {:ok,
           %{
             contacts: [map()],
             total: non_neg_integer() | nil,
             total_lower_bound: non_neg_integer(),
             offset: non_neg_integer(),
             limit: pos_integer(),
             truncated: boolean(),
             bounded_truncated: boolean(),
             source: :all | :crm | :carddav,
             carddav: :available | :unavailable | :not_requested,
             error: nil | String.t()
           }}
          | {:error, String.t()}
  def list_directory(opts \\ %{})

  def list_directory(opts) when is_map(opts) do
    limit = limit(option(opts, :limit), @default_list_limit, @max_list_limit)
    offset = offset(option(opts, :offset))
    force_directory_refresh? = option(opts, :fresh) == true

    with {:ok, q} <- normalized_bounded_query(option(opts, :q)),
         {:ok, offset} <- offset,
         {:ok, source} <- normalized_directory_source(directory_source_option(opts)) do
      {local_contacts, local_total, local_projection_incomplete?} =
        local_contacts(nil, nil, @directory_source_limit + 1, 0)

      local_bounded_truncated =
        local_total > @directory_source_limit or local_projection_incomplete?

      local_contacts = Enum.take(local_contacts, @directory_source_limit)

      case source do
        :crm ->
          {:ok,
           local_directory(
             local_contacts,
             local_bounded_truncated,
             q,
             offset,
             limit
           )}

        source when source in [:all, :carddav] ->
          case complete_contacts(%{
                 limit: @directory_source_limit + 1,
                 force: force_directory_refresh?
               }) do
            {:ok, remote_contacts, _source_truncated?} ->
              {:ok,
               available_directory(
                 remote_contacts,
                 local_contacts,
                 local_bounded_truncated,
                 q,
                 offset,
                 limit,
                 source
               )}

            {:error, "contact_directory_unavailable"} ->
              {:ok,
               unavailable_directory(
                 local_contacts,
                 local_bounded_truncated,
                 q,
                 offset,
                 limit,
                 source
               )}
          end
      end
    end
  end

  def list_directory(_opts), do: {:error, "workspace_unavailable"}

  @doc """
  Fetch one contact from a complete CardDAV snapshot and expose only the
  allowlisted identity and contact-point fields.
  """
  @spec contact_points(String.t()) :: {:ok, map()} | {:error, String.t()}
  def contact_points(uid) do
    with {:ok, uid} <- normalized_uid(uid),
         {:ok, contacts, source_truncated?} <- complete_contacts(%{}) do
      case Enum.find(contacts, &(normalized_contact_uid(&1) == uid)) do
        nil when source_truncated? -> {:error, "contact_directory_bounded"}
        nil -> {:error, "contact_not_found"}
        contact -> project_contact_result(contact)
      end
    else
      {:error, "contact_not_found"} = error -> error
      {:error, "contact_directory_unavailable"} = error -> error
      _ -> {:error, "contact_directory_unavailable"}
    end
  end

  @doc "Return cheap local CRM counts and a fail-closed identity-review count."
  @spec stats() :: map()
  def stats do
    %{rows: [[tracked_contacts]]} = Repo.query!("SELECT COUNT(*) FROM crm_contacts")
    overdue_keep_in_touch = overdue_count(local_today())

    base = %{
      "tracked_contacts" => tracked_contacts,
      "overdue_keep_in_touch" => overdue_keep_in_touch,
      "overdue_keep_in_touch_truncated" => false
    }

    case ChatActivity.candidate_count_result() do
      {:ok, count} when is_integer(count) and count >= 0 ->
        Map.merge(base, %{
          "identity_candidates" => count,
          "identity_candidates_available" => true
        })

      _ ->
        Map.merge(base, %{
          "identity_candidates" => nil,
          "identity_candidates_available" => false
        })
    end
  rescue
    _ ->
      %{
        "tracked_contacts" => nil,
        "overdue_keep_in_touch" => nil,
        "overdue_keep_in_touch_truncated" => true,
        "identity_candidates" => nil,
        "identity_candidates_available" => false
      }
  end

  defp available_directory(
         remote_contacts,
         local_contacts,
         local_bounded_truncated,
         q,
         offset,
         limit,
         source
       ) do
    remote_bounded_truncated = length(remote_contacts) > @directory_source_limit
    remote_contacts = Enum.take(remote_contacts, @directory_source_limit)
    local_by_uid = Map.new(local_contacts, &{&1["contact_uid"], &1})

    remote_search_matches = directory_remote_match_uids(remote_contacts, q)
    local_tag_matches = directory_local_tag_match_uids(q)
    additional_matches = MapSet.union(remote_search_matches, local_tag_matches)

    remote_search_incomplete =
      not is_nil(q) and
        Enum.any?(remote_contacts, fn contact ->
          remote_contact_search_incomplete?(contact) and
            case normalized_contact_uid(contact) do
              nil -> true
              uid -> not MapSet.member?(additional_matches, uid)
            end
        end)

    projected_contacts = Enum.map(remote_contacts, &project_directory_contact/1)
    remote_projection_incomplete = Enum.any?(projected_contacts, &is_nil/1)

    projected_remote =
      projected_contacts
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1["contact_uid"])

    remote_uids = MapSet.new(projected_remote, & &1["contact_uid"])

    remote_rows =
      Enum.map(projected_remote, fn contact ->
        merge_relationship(
          contact,
          local_by_uid[contact["contact_uid"]],
          not local_bounded_truncated
        )
      end)

    local_rows =
      local_contacts
      |> Enum.reject(&MapSet.member?(remote_uids, &1["contact_uid"]))
      |> Enum.map(&local_directory_row/1)

    {selected, bounded_truncated} =
      case source do
        :all ->
          combined = Enum.sort_by(remote_rows ++ local_rows, &directory_sort_key/1)
          merged_bounded_truncated = length(combined) > @directory_source_limit

          {Enum.take(combined, @directory_source_limit),
           remote_bounded_truncated or remote_projection_incomplete or
             remote_search_incomplete or local_bounded_truncated or merged_bounded_truncated}

        :carddav ->
          {Enum.sort_by(remote_rows, &directory_sort_key/1),
           remote_bounded_truncated or remote_projection_incomplete or
             remote_search_incomplete or (not is_nil(q) and local_bounded_truncated)}
      end

    directory_page(
      selected,
      q,
      additional_matches,
      offset,
      limit,
      bounded_truncated,
      :available,
      nil,
      source
    )
  end

  defp local_directory(local_contacts, bounded_truncated, q, offset, limit) do
    local_contacts
    |> Enum.map(&local_directory_row/1)
    |> directory_page(
      q,
      directory_local_tag_match_uids(q),
      offset,
      limit,
      bounded_truncated,
      :not_requested,
      nil,
      :crm
    )
  end

  defp unavailable_directory(local_contacts, _bounded_truncated, q, offset, limit, source) do
    {contacts, bounded_truncated} =
      case source do
        :all -> {Enum.map(local_contacts, &local_directory_row/1), true}
        :carddav -> {[], true}
      end

    additional_matches =
      if source == :all, do: directory_local_tag_match_uids(q), else: MapSet.new()

    directory_page(
      contacts,
      q,
      additional_matches,
      offset,
      limit,
      bounded_truncated,
      :unavailable,
      "contact_directory_unavailable",
      source
    )
  end

  defp directory_page(
         contacts,
         q,
         additional_matches,
         offset,
         limit,
         bounded_truncated,
         carddav,
         error,
         source
       ) do
    matching =
      Enum.filter(contacts, fn contact ->
        directory_match?(contact, q) or MapSet.member?(additional_matches, contact["contact_uid"])
      end)

    total_lower_bound = length(matching)
    page = Enum.slice(matching, offset, limit)

    %{
      contacts: page,
      total: if(bounded_truncated, do: nil, else: total_lower_bound),
      total_lower_bound: total_lower_bound,
      offset: offset,
      limit: limit,
      truncated: offset + length(page) < total_lower_bound,
      bounded_truncated: bounded_truncated,
      source: source,
      carddav: carddav,
      error: error
    }
  end

  defp merge_relationship(contact, nil, local_complete?) do
    contact
    |> Map.merge(if(local_complete?, do: empty_relationship(), else: unknown_relationship()))
    |> Map.put("tracked", if(local_complete?, do: false, else: nil))
    |> Map.put("carddav_fields_loaded", false)
  end

  defp merge_relationship(contact, local, _local_complete?) do
    empty_relationship()
    |> Map.merge(local)
    |> Map.merge(contact)
    |> Map.put("tracked", true)
    |> Map.put("carddav_fields_loaded", false)
  end

  defp local_directory_row(local) do
    empty_directory_identity()
    |> Map.merge(empty_relationship())
    |> Map.merge(local)
    |> Map.put("tracked", true)
    |> Map.put("carddav_fields_loaded", false)
  end

  defp empty_relationship do
    %{
      "interaction_count" => 0,
      "last_contacted_on" => nil,
      "note_count" => 0,
      "chat_activity_day_count" => 0,
      "tags" => [],
      "tag_count" => 0,
      "tags_truncated" => false,
      "cadence" => nil
    }
  end

  defp unknown_relationship do
    %{
      "interaction_count" => nil,
      "last_contacted_on" => nil,
      "note_count" => nil,
      "chat_activity_day_count" => nil,
      "tags" => nil,
      "tag_count" => nil,
      "tags_truncated" => nil,
      "cadence" => nil
    }
  end

  defp empty_directory_identity do
    %{
      "given_name" => nil,
      "family_name" => nil,
      "org" => nil,
      "birthday" => nil,
      "addressbook" => nil
    }
  end

  defp empty_contact_points do
    %{
      "given_name" => nil,
      "family_name" => nil,
      "org" => nil,
      "birthday" => nil,
      "emails" => [],
      "emails_count" => 0,
      "emails_truncated" => false,
      "emails_incomplete" => false,
      "phones" => [],
      "phones_count" => 0,
      "phones_truncated" => false,
      "phones_incomplete" => false,
      "impps" => [],
      "impps_count" => 0,
      "impps_truncated" => false,
      "impps_incomplete" => false,
      "social_profiles" => [],
      "social_profiles_count" => 0,
      "social_profiles_truncated" => false,
      "social_profiles_incomplete" => false,
      "addressbook" => nil,
      "contact_points_truncated" => false,
      "contact_points_incomplete" => false
    }
  end

  defp project_directory_contact(contact) when is_map(contact) do
    with {:ok, uid} <- normalized_uid(field(contact, "uid")) do
      %{
        "contact_uid" => uid,
        "name" => projected_contact_name(field(contact, "name"), uid),
        "given_name" => bounded_identity_text(field(contact, "given_name")),
        "family_name" => bounded_identity_text(field(contact, "family_name")),
        "org" => bounded_identity_text(field(contact, "org")),
        "birthday" => bounded_identity_text(field(contact, "birthday")),
        "addressbook" => bounded_identity_text(field(contact, "addressbook"))
      }
    else
      _ -> nil
    end
  end

  defp project_directory_contact(_contact), do: nil

  defp project_contact(contact) when is_map(contact) do
    with {:ok, uid} <- normalized_uid(field(contact, "uid")) do
      {emails, emails_count, emails_truncated} =
        bounded_string_list(field(contact, "emails"))

      {phones, phones_count, phones_truncated} =
        bounded_string_list(field(contact, "phones"))

      {impps, impps_count, impps_truncated} =
        bounded_endpoints(field(contact, "impps"))

      {social_profiles, social_profiles_count, social_profiles_truncated} =
        bounded_endpoints(field(contact, "social_profiles"))

      emails_incomplete = field(contact, "emails_incomplete") == true
      phones_incomplete = field(contact, "phones_incomplete") == true
      impps_incomplete = field(contact, "impps_incomplete") == true
      social_profiles_incomplete = field(contact, "social_profiles_incomplete") == true

      empty_contact_points()
      |> Map.merge(%{
        "contact_uid" => uid,
        "name" => projected_contact_name(field(contact, "name"), uid),
        "given_name" => bounded_identity_text(field(contact, "given_name")),
        "family_name" => bounded_identity_text(field(contact, "family_name")),
        "org" => bounded_identity_text(field(contact, "org")),
        "birthday" => bounded_identity_text(field(contact, "birthday")),
        "emails" => emails,
        "emails_count" => emails_count,
        "emails_truncated" => emails_truncated,
        "emails_incomplete" => emails_incomplete,
        "phones" => phones,
        "phones_count" => phones_count,
        "phones_truncated" => phones_truncated,
        "phones_incomplete" => phones_incomplete,
        "impps" => impps,
        "impps_count" => impps_count,
        "impps_truncated" => impps_truncated,
        "impps_incomplete" => impps_incomplete,
        "social_profiles" => social_profiles,
        "social_profiles_count" => social_profiles_count,
        "social_profiles_truncated" => social_profiles_truncated,
        "social_profiles_incomplete" => social_profiles_incomplete,
        "addressbook" => bounded_identity_text(field(contact, "addressbook")),
        "contact_points_truncated" =>
          emails_truncated or phones_truncated or impps_truncated or
            social_profiles_truncated,
        "contact_points_incomplete" =>
          emails_incomplete or phones_incomplete or impps_incomplete or
            social_profiles_incomplete
      })
    else
      _ -> nil
    end
  end

  defp project_contact(_contact), do: nil

  defp project_contact_result(contact) do
    case project_contact(contact) do
      %{} = projected -> {:ok, projected}
      _ -> {:error, "contact_directory_unavailable"}
    end
  end

  defp bounded_string_list(values) when is_list(values) do
    values =
      values
      |> Enum.map(&bounded_identity_text/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    {Enum.take(values, @max_contact_points), length(values), length(values) > @max_contact_points}
  end

  defp bounded_string_list(_values), do: {[], 0, false}

  defp bounded_endpoints(values) when is_list(values) do
    values =
      values
      |> Enum.flat_map(fn
        endpoint when is_map(endpoint) ->
          projected =
            ["service", "username", "uri"]
            |> Enum.reduce(%{}, fn key, acc ->
              case bounded_identity_text(field(endpoint, key)) do
                nil -> acc
                value -> Map.put(acc, key, value)
              end
            end)

          if map_size(projected) == 0, do: [], else: [projected]

        _ ->
          []
      end)
      |> Enum.uniq()

    {Enum.take(values, @max_contact_points), length(values), length(values) > @max_contact_points}
  end

  defp bounded_endpoints(_values), do: {[], 0, false}

  defp bounded_identity_text(value) when is_binary(value) do
    if String.valid?(value) do
      value
      |> String.replace(~r/[\p{Cc}\p{Cf}]/u, "�")
      |> String.trim()
      |> case do
        "" -> nil
        text -> String.slice(text, 0, @max_identity_text)
      end
    else
      nil
    end
  end

  defp bounded_identity_text(_value), do: nil

  defp projected_contact_name(value, uid) do
    case bounded_identity_text(value) do
      ^uid -> nil
      name -> name
    end
  end

  defp projected_local_name(value, uid) when is_binary(value) do
    if String.valid?(value) do
      name = String.trim(value)

      cond do
        name == "" -> nil
        name == uid -> nil
        Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) -> nil
        true -> String.slice(name, 0, @max_identity_text)
      end
    else
      nil
    end
  end

  defp projected_local_name(_value, _uid), do: nil

  defp bounded_interaction(interaction) do
    {summary, truncated} = bounded_text(interaction["summary"], @max_interaction_summary)

    %{
      "id" => interaction["id"],
      "kind" => interaction["kind"],
      "summary" => summary,
      "occurred_on" => interaction["occurred_on"],
      "summary_truncated" => truncated
    }
  end

  defp project_chat_activity(activity) do
    %{
      "network" => activity["network"],
      "local_date" => activity["local_date"],
      "inbound_count" => activity["inbound_count"],
      "outbound_count" => activity["outbound_count"]
    }
  end

  defp bounded_notes(uid, limit) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, body, pinned, created_at, updated_at
        FROM crm_notes
        WHERE contact_uid = ?
        ORDER BY pinned DESC, updated_at DESC, id DESC
        LIMIT ?
        """,
        [uid, limit]
      )

    Enum.map(rows, fn [id, body, pinned, created_at, updated_at] ->
      {body, truncated} = bounded_text(body, @max_note_body)

      %{
        "id" => id,
        "body" => body,
        "body_truncated" => truncated,
        "pinned" => pinned == 1,
        "created_at" => created_at,
        "updated_at" => updated_at
      }
    end)
  end

  defp bounded_text(value, max) when is_binary(value) do
    truncated = String.length(value) > max
    {String.slice(value, 0, max), truncated}
  end

  defp bounded_text(_value, _max), do: {nil, false}

  defp cadence(uid) do
    case Repo.query!(
           "SELECT interval_days, snoozed_until FROM crm_cadences WHERE contact_uid = ?",
           [uid]
         ) do
      %{rows: [[interval, snoozed_until]]} ->
        %{"interval_days" => interval, "snoozed_until" => snoozed_until}

      _ ->
        nil
    end
  end

  defp last_contacted(uid) do
    %{rows: [[last_contacted_on]]} =
      Repo.query!(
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
      )

    last_contacted_on
  end

  defp scalar_count("crm_interactions", "contact_uid", value),
    do: count_query("SELECT COUNT(*) FROM crm_interactions WHERE contact_uid = ?", value)

  defp scalar_count("crm_notes", "contact_uid", value),
    do: count_query("SELECT COUNT(*) FROM crm_notes WHERE contact_uid = ?", value)

  defp count_query(sql, value) do
    %{rows: [[count]]} = Repo.query!(sql, [value])
    count
  end

  defp confirmed_chat_day_count(uid) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT COUNT(*)
        FROM crm_chat_activity_days a
        JOIN crm_external_identities e ON e.id = a.identity_id
        WHERE e.status = 'confirmed' AND e.contact_uid = ? AND a.deleted = 0
        """,
        [uid]
      )

    count
  end

  defp local_contacts(q, tag, limit, offset) do
    filters = local_where_sql(q, tag)
    filter_args = local_filter_args(q, tag)

    %{rows: [[total]]} =
      Repo.query!(local_contact_count_sql(q, tag), filter_args)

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
               ),
               (SELECT COUNT(*) FROM crm_tags t WHERE t.contact_uid = c.uid),
               cad.interval_days, cad.snoozed_until
        FROM crm_contacts c
        LEFT JOIN crm_cadences cad ON cad.contact_uid = c.uid
        #{filters}
        ORDER BY c.display_name COLLATE NOCASE ASC, c.uid ASC
        LIMIT ? OFFSET ?
        """,
        filter_args ++ [limit, offset]
      )

    tags_by_uid = bounded_tags_for_contacts(q, tag, limit, offset)

    contacts =
      Enum.flat_map(rows, fn [
                               uid,
                               name,
                               interaction_count,
                               last_contacted_on,
                               note_count,
                               chat_activity_day_count,
                               tag_count,
                               interval_days,
                               snoozed_until
                             ] ->
        case projected_local_uid(uid) do
          {:ok, uid} ->
            tags = Map.get(tags_by_uid, uid, [])

            [
              %{
                "contact_uid" => uid,
                "name" => projected_local_name(name, uid),
                "interaction_count" => interaction_count,
                "last_contacted_on" => last_contacted_on,
                "note_count" => note_count,
                "chat_activity_day_count" => chat_activity_day_count,
                "tags" => tags,
                "tag_count" => tag_count,
                "tags_truncated" => tag_count > length(tags),
                "cadence" => cadence_projection(interval_days, snoozed_until)
              }
            ]

          :error ->
            []
        end
      end)

    {contacts, total, length(contacts) != length(rows)}
  end

  defp bounded_tags_for_contacts(q, tag, limit, offset) do
    filters = local_where_sql(q, tag)
    filter_args = local_filter_args(q, tag)

    %{rows: rows} =
      Repo.query!(
        """
        WITH selected_contacts AS (
          SELECT c.uid
          FROM crm_contacts c
          #{filters}
          ORDER BY c.display_name COLLATE NOCASE ASC, c.uid ASC
          LIMIT ? OFFSET ?
        ), ranked_tags AS (
          SELECT t.contact_uid, t.tag,
                 ROW_NUMBER() OVER (PARTITION BY t.contact_uid ORDER BY t.tag ASC) AS position
          FROM crm_tags t
          JOIN selected_contacts selected ON selected.uid = t.contact_uid
        )
        SELECT contact_uid, tag
        FROM ranked_tags
        WHERE position <= ?
        ORDER BY contact_uid ASC, tag ASC
        """,
        filter_args ++ [limit, offset, @max_tags_per_contact]
      )

    Enum.reduce(rows, %{}, fn [uid, tag], acc ->
      Map.update(acc, uid, [tag], &(&1 ++ [tag]))
    end)
  end

  defp tag_projection(uid) do
    %{rows: [[count]]} =
      Repo.query!("SELECT COUNT(*) FROM crm_tags WHERE contact_uid = ?", [uid])

    %{rows: rows} =
      Repo.query!(
        "SELECT tag FROM crm_tags WHERE contact_uid = ? ORDER BY tag ASC LIMIT ?",
        [uid, @max_tags_per_contact]
      )

    tags = Enum.map(rows, fn [tag] -> tag end)
    %{tags: tags, count: count, truncated: count > length(tags)}
  end

  defp cadence_projection(nil, _snoozed_until), do: nil

  defp cadence_projection(interval_days, snoozed_until) do
    %{"interval_days" => interval_days, "snoozed_until" => snoozed_until}
  end

  defp overdue_count(as_of) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        WITH cadence_state AS (
          SELECT cad.interval_days, cad.snoozed_until,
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
                 ) AS last_contacted_on
          FROM crm_cadences cad
          JOIN crm_contacts c ON c.uid = cad.contact_uid
        )
        SELECT COUNT(*)
        FROM cadence_state
        WHERE (
          snoozed_until IS NULL OR date(snoozed_until) IS NULL OR date(snoozed_until) <= date(?)
        ) AND (
          last_contacted_on IS NULL OR
          date(last_contacted_on, '+' || interval_days || ' days') <= date(?)
        )
        """,
        [Date.to_iso8601(as_of), Date.to_iso8601(as_of)]
      )

    count
  end

  defp local_today do
    timezone = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    case DateTime.now(timezone) do
      {:ok, datetime} -> DateTime.to_date(datetime)
      _ -> Date.utc_today()
    end
  end

  defp complete_contacts(opts) do
    with {:ok, contacts, source_truncated?} <-
           DirectorySnapshot.fetch(force: option(opts, :force) == true) do
      case option(opts, :limit) do
        limit when is_integer(limit) and limit > 0 ->
          {:ok, Enum.take(contacts, limit), source_truncated? or length(contacts) > limit}

        _ ->
          {:ok, contacts, source_truncated?}
      end
    end
  end

  defp local_contact_count_sql(q, tag) do
    "SELECT COUNT(*) FROM crm_contacts c #{local_where_sql(q, tag)}"
  end

  defp local_where_sql(q, tag) do
    filters =
      [
        q && "instr(lower(c.display_name), lower(?)) > 0",
        tag && "EXISTS (SELECT 1 FROM crm_tags t WHERE t.contact_uid = c.uid AND t.tag = ?)"
      ]
      |> Enum.reject(&is_nil/1)

    case filters do
      [] -> ""
      _ -> "WHERE " <> Enum.join(filters, " AND ")
    end
  end

  defp local_filter_args(q, tag), do: Enum.reject([q, tag], &is_nil/1)

  defp normalized_bounded_query(nil), do: {:ok, nil}

  defp normalized_bounded_query(value) when is_binary(value) do
    if String.valid?(value) do
      case String.trim(value) do
        "" ->
          {:ok, nil}

        query ->
          if String.length(query) <= @max_directory_query_length do
            {:ok, String.downcase(query)}
          else
            {:error, "invalid_query"}
          end
      end
    else
      {:error, "invalid_query"}
    end
  end

  defp normalized_bounded_query(_value), do: {:error, "invalid_query"}

  defp normalized_directory_source(nil), do: {:ok, :all}
  defp normalized_directory_source(:all), do: {:ok, :all}
  defp normalized_directory_source(:crm), do: {:ok, :crm}
  defp normalized_directory_source(:carddav), do: {:ok, :carddav}
  defp normalized_directory_source("all"), do: {:ok, :all}
  defp normalized_directory_source("crm"), do: {:ok, :crm}
  defp normalized_directory_source("carddav"), do: {:ok, :carddav}
  defp normalized_directory_source(_value), do: {:error, "invalid_source"}

  defp normalized_tag(nil), do: {:ok, nil}

  defp normalized_tag(value) when is_binary(value) do
    tag = value |> String.trim() |> String.downcase()

    cond do
      tag == "" -> {:ok, nil}
      String.length(tag) > 50 -> {:error, "invalid_tag"}
      String.contains?(tag, ",") -> {:error, "invalid_tag"}
      true -> {:ok, tag}
    end
  end

  defp normalized_tag(_value), do: {:error, "invalid_tag"}

  defp normalized_uid(value) when is_binary(value) do
    if String.valid?(value) do
      uid = String.trim(value)

      cond do
        uid == "" -> {:error, "contact_not_found"}
        String.length(uid) > @max_identity_text -> {:error, "contact_not_found"}
        Regex.match?(~r/[\p{Cc}\p{Cf}]/u, uid) -> {:error, "contact_not_found"}
        true -> {:ok, uid}
      end
    else
      {:error, "contact_not_found"}
    end
  end

  defp normalized_uid(_value), do: {:error, "contact_not_found"}

  defp projected_local_uid(value) do
    case normalized_uid(value) do
      {:ok, ^value} -> {:ok, value}
      _ -> :error
    end
  end

  defp normalized_contact_uid(contact) when is_map(contact) do
    case normalized_uid(field(contact, "uid")) do
      {:ok, uid} -> uid
      _ -> nil
    end
  end

  defp normalized_contact_uid(_contact), do: nil

  defp directory_match?(_contact, nil), do: true

  defp directory_match?(contact, query) do
    values =
      [
        contact["name"],
        contact["given_name"],
        contact["family_name"],
        contact["org"],
        contact["birthday"],
        contact["addressbook"]
      ] ++ (contact["tags"] || [])

    Enum.any?(values, &searchable_match?(&1, query))
  end

  defp directory_remote_match_uids(_contacts, nil), do: MapSet.new()

  defp directory_remote_match_uids(contacts, query) do
    contacts
    |> Enum.reduce(MapSet.new(), fn contact, matches ->
      if raw_directory_match?(contact, query) do
        case normalized_contact_uid(contact) do
          nil -> matches
          uid -> MapSet.put(matches, uid)
        end
      else
        matches
      end
    end)
  end

  defp raw_directory_match?(contact, query) when is_map(contact) do
    scalar_values =
      ~w(name given_name family_name org birthday addressbook)
      |> Enum.map(&field(contact, &1))

    list_values =
      ~w(emails phones)
      |> Enum.flat_map(fn key ->
        case field(contact, key) do
          values when is_list(values) -> values
          _ -> []
        end
      end)

    endpoint_values =
      ~w(impps social_profiles)
      |> Enum.flat_map(fn key ->
        case field(contact, key) do
          endpoints when is_list(endpoints) ->
            Enum.flat_map(endpoints, fn
              endpoint when is_map(endpoint) ->
                Enum.map(~w(service username uri), &field(endpoint, &1))

              _ ->
                []
            end)

          _ ->
            []
        end
      end)

    Enum.any?(scalar_values ++ list_values ++ endpoint_values, &searchable_match?(&1, query))
  end

  defp raw_directory_match?(_contact, _query), do: false

  defp remote_contact_search_incomplete?(contact) when is_map(contact) do
    Enum.any?(
      ~w(emails phones impps social_profiles),
      &(field(contact, "#{&1}_incomplete") == true)
    )
  end

  defp remote_contact_search_incomplete?(_contact), do: false

  defp directory_local_tag_match_uids(nil), do: MapSet.new()

  defp directory_local_tag_match_uids(query) do
    %{rows: rows} =
      Repo.query!(
        """
        WITH selected_contacts AS (
          SELECT uid
          FROM crm_contacts
          ORDER BY display_name COLLATE NOCASE ASC, uid ASC
          LIMIT ?
        )
        SELECT DISTINCT t.contact_uid
        FROM crm_tags t
        JOIN selected_contacts selected ON selected.uid = t.contact_uid
        WHERE instr(lower(t.tag), lower(?)) > 0
        """,
        [@directory_source_limit, query]
      )

    MapSet.new(rows, fn [uid] -> uid end)
  end

  defp searchable_match?(value, query) when is_binary(value) do
    String.valid?(value) and String.contains?(String.downcase(value), query)
  end

  defp searchable_match?(_value, _query), do: false

  defp directory_sort_key(contact) do
    case contact["name"] do
      name when is_binary(name) -> {0, String.downcase(name), contact["contact_uid"]}
      _ -> {1, "", contact["contact_uid"]}
    end
  end

  defp field(map, key) do
    Map.get(map, key) ||
      Enum.find_value(map, fn
        {map_key, value} when is_atom(map_key) ->
          if Atom.to_string(map_key) == key, do: value

        _ ->
          nil
      end)
  end

  defp directory_source_option(opts) do
    cond do
      Map.has_key?(opts, :source) -> Map.get(opts, :source)
      Map.has_key?(opts, "source") -> Map.get(opts, "source")
      true -> nil
    end
  end

  defp option(opts, key), do: Map.get(opts, key) || Map.get(opts, Atom.to_string(key))

  defp offset(nil), do: {:ok, 0}
  defp offset(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp offset(value) when is_binary(value) do
    case Integer.parse(value) do
      {offset, ""} when offset >= 0 -> {:ok, offset}
      _ -> {:error, "invalid_offset"}
    end
  end

  defp offset(_value), do: {:error, "invalid_offset"}

  defp limit(value, _default, max) when is_integer(value) and value > 0, do: min(value, max)

  defp limit(value, default, max) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} when limit > 0 -> min(limit, max)
      _ -> default
    end
  end

  defp limit(_value, default, _max), do: default
end
