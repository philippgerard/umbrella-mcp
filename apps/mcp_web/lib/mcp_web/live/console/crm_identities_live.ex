defmodule McpWeb.Console.CrmIdentitiesLive do
  @moduledoc """
  Owner review for external chat identities proposed against CardDAV contacts.

  Linking changes the local CRM identity binding. The owner may separately add
  the reviewed messaging contact point to CardDAV through a fresh approval.
  """

  use McpWeb, :live_view

  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]
  import McpWeb.Console.Components

  alias Mcp.Crm.ChatActivity
  alias McpWeb.Console.{ApprovalComponents, InlineApproval}
  alias Phoenix.LiveView.JS

  @statuses ~w(candidate confirmed ignored)
  @page_limit 100
  @search_limit 20
  @max_enrichment_batch 25
  @max_search_bytes 200
  @default_search_timeout_ms 12_000
  @inline_approval_tools ~w(
    console.add_contact_messaging_endpoint
    console.add_contact_messaging_endpoints
  )

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())

    {:ok,
     socket
     |> assign(
       page_title: "Contact identities",
       owner: Mcp.Auth.Config.owner_username(),
       statuses: @statuses,
       max_search_bytes: @max_search_bytes,
       status: "candidate",
       total: 0,
       visible_count: 0,
       identity_rows: [],
       identities_by_id: %{},
       load_error: nil,
       review_generation: 0,
       review_loading?: false,
       review_issue: nil,
       review_task_name: nil,
       busy_identity_id: nil,
       confirmation_operation: nil,
       bulk_busy?: false,
       bulk_action: nil,
       bulk_operation: nil,
       selected_identity_ids: MapSet.new(),
       suggestions_stale?: false,
       picker_identity_id: nil,
       contact_search_form: to_form(%{"query" => ""}, as: :contact_search),
       contact_searching?: false,
       contact_search_complete?: false,
       contact_search_ref: nil,
       contact_search_task_name: nil,
       contact_search_timer_ref: nil,
       contact_search_source_truncated?: false,
       contact_search_contact_points_incomplete?: false,
       contact_results: [],
       contact_search_error: nil
     )
     |> stream_configure(:identities, dom_id: &identity_dom_id/1)
     |> stream(:identities, [])
     |> InlineApproval.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, load(socket, normalize_status(params["status"]))}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    if is_nil(socket.assigns.busy_identity_id) and not socket.assigns.review_loading?,
      do: {:noreply, load(socket, socket.assigns.status, fresh: true)},
      else: {:noreply, socket}
  end

  def handle_event("toggle_identity_selection", %{"id" => id}, socket) do
    case {identity_row(socket, id), mutations_available?(socket)} do
      {%{"status" => "candidate"} = identity, true} ->
        key = identity_key(identity["id"])
        selected = socket.assigns.selected_identity_ids

        selected =
          if MapSet.member?(selected, key),
            do: MapSet.delete(selected, key),
            else: MapSet.put(selected, key)

        {:noreply,
         socket
         |> assign(selected_identity_ids: selected)
         |> stream_insert(:identities, identity)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_identity_selection", _params, socket), do: {:noreply, socket}

  def handle_event("select_all_shown", _params, socket) do
    if socket.assigns.status == "candidate" and mutations_available?(socket) do
      visible = selectable_identity_keys(socket.assigns.identity_rows, :all, socket.assigns)

      selected =
        if visible != [] and
             Enum.all?(visible, &MapSet.member?(socket.assigns.selected_identity_ids, &1)),
           do: MapSet.difference(socket.assigns.selected_identity_ids, MapSet.new(visible)),
           else: MapSet.union(socket.assigns.selected_identity_ids, MapSet.new(visible))

      {:noreply, socket |> assign(selected_identity_ids: selected) |> restream_identities()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_exact_suggestions", _params, socket) do
    select_identity_scope(socket, :exact)
  end

  def handle_event("select_addable_suggestions", _params, socket) do
    select_identity_scope(socket, :addable)
  end

  def handle_event("clear_identity_selection", _params, socket) do
    {:noreply,
     socket
     |> assign(selected_identity_ids: MapSet.new())
     |> restream_identities()}
  end

  def handle_event("bulk_link_only", _params, socket) do
    start_bulk_confirmation(socket, :local_only)
  end

  def handle_event("bulk_link_and_enrich", _params, socket) do
    start_bulk_confirmation(socket, :enrich)
  end

  def handle_event("bulk_ignore", _params, socket) do
    case selected_candidate_rows(socket, :all) do
      {:ok, rows} ->
        pairs = Enum.map(rows, &{&1["id"], &1["revision"]})
        ids = Enum.map(rows, & &1["id"])
        token = make_ref()
        origin_status = socket.assigns.status
        task_name = {:bulk_ignore_identities, token, origin_status, ids}

        {:noreply,
         socket
         |> reset_picker()
         |> cancel_review_task()
         |> begin_bulk_operation(token, origin_status, task_name, :ignore)
         |> restream_identities()
         |> start_async(task_name, fn ->
           chat_activity().ignore_identities(pairs)
         end)}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("open_contact_picker", %{"id" => id}, socket) do
    case {identity_row(socket, id), socket.assigns.busy_identity_id} do
      {%{"status" => "candidate"} = identity, nil} ->
        query = preferred_search_query(identity)

        {:noreply,
         socket
         |> reset_picker()
         |> assign(
           picker_identity_id: identity_key(identity["id"]),
           contact_search_form: to_form(%{"query" => query}, as: :contact_search),
           contact_searching?: false,
           contact_search_complete?: false,
           contact_results: [],
           contact_search_error: nil
         )}

      _ ->
        {:noreply, put_flash(socket, :error, "That identity is no longer awaiting review.")}
    end
  end

  def handle_event("open_contact_picker", _params, socket) do
    {:noreply, put_flash(socket, :error, "That identity is no longer awaiting review.")}
  end

  def handle_event("close_contact_picker", _params, socket) do
    if is_nil(socket.assigns.busy_identity_id),
      do: {:noreply, reset_picker(socket)},
      else: {:noreply, socket}
  end

  def handle_event(
        "search_contacts",
        %{"contact_search" => %{"query" => query}},
        socket
      )
      when is_binary(query) do
    query = String.trim(query)

    cond do
      socket.assigns.contact_searching? ->
        {:noreply, socket}

      not is_nil(socket.assigns.busy_identity_id) ->
        {:noreply, socket}

      is_nil(picker_identity(socket)) ->
        {:noreply, put_flash(socket, :error, "Choose an identity before searching contacts.")}

      query == "" or byte_size(query) > @max_search_bytes or not String.valid?(query) ->
        {:noreply,
         assign(socket,
           contact_search_form: to_form(%{"query" => query}, as: :contact_search),
           contact_search_complete?: false,
           contact_search_source_truncated?: false,
           contact_search_contact_points_incomplete?: false,
           contact_results: [],
           contact_search_error: "Enter a valid contact name or address."
         )}

      true ->
        picker_id = socket.assigns.picker_identity_id
        search_ref = make_ref()
        task_name = {:search_contacts, picker_id, search_ref}

        timer_ref =
          Process.send_after(
            self(),
            {:contact_search_timeout, picker_id, search_ref},
            contact_search_timeout_ms()
          )

        {:noreply,
         socket
         |> assign(
           contact_search_form: to_form(%{"query" => query}, as: :contact_search),
           contact_searching?: true,
           contact_search_complete?: false,
           contact_search_ref: search_ref,
           contact_search_task_name: task_name,
           contact_search_timer_ref: timer_ref,
           contact_search_source_truncated?: false,
           contact_search_contact_points_incomplete?: false,
           contact_results: [],
           contact_search_error: nil
         )
         |> start_async(task_name, fn ->
           chat_activity().search_contacts(query)
         end)}
    end
  end

  def handle_event("search_contacts", _params, socket) do
    {:noreply,
     assign(socket,
       contact_search_complete?: false,
       contact_search_source_truncated?: false,
       contact_search_contact_points_incomplete?: false,
       contact_results: [],
       contact_search_error: "Enter a valid contact name or address."
     )}
  end

  def handle_event("confirm_suggested", %{"id" => id}, socket) do
    with false <- socket.assigns.suggestions_stale?,
         %{"status" => "candidate"} = identity <- identity_row(socket, id),
         uid when is_binary(uid) and uid != "" <- suggested_contact_uid(identity) do
      start_confirmation(socket, identity, uid, :local_only)
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "That suggested contact is no longer available. Refresh and review again."
         )}
    end
  end

  def handle_event("confirm_suggested", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       "That suggested contact is no longer available. Refresh and review again."
     )}
  end

  def handle_event("confirm_search_result", %{"index" => index}, socket) do
    with %{"status" => "candidate"} = identity <- picker_identity(socket),
         {:ok, index} <- parse_index(index),
         {:ok, contact} <- Enum.fetch(socket.assigns.contact_results, index),
         uid when is_binary(uid) and uid != "" <- contact["uid"] do
      start_confirmation(socket, identity, uid, :local_only)
    else
      _ ->
        {:noreply,
         assign(socket,
           contact_search_error: "That contact result is no longer available. Search again."
         )}
    end
  end

  def handle_event("confirm_search_result", _params, socket) do
    {:noreply,
     assign(socket,
       contact_search_error: "That contact result is no longer available. Search again."
     )}
  end

  def handle_event("confirm_and_enrich_suggested", %{"id" => id}, socket) do
    with false <- socket.assigns.suggestions_stale?,
         %{"status" => "candidate"} = identity <- identity_row(socket, id),
         true <- enrichable_identity?(identity),
         uid when is_binary(uid) and uid != "" <- suggested_contact_uid(identity) do
      start_confirmation(socket, identity, uid, :enrich)
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "That identity cannot be linked and added to CardDAV from its current metadata."
         )}
    end
  end

  def handle_event("confirm_and_enrich_suggested", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       "That identity cannot be linked and added to CardDAV from its current metadata."
     )}
  end

  def handle_event("confirm_and_enrich_search_result", %{"index" => index}, socket) do
    with %{"status" => "candidate"} = identity <- picker_identity(socket),
         true <- enrichable_identity?(identity),
         {:ok, index} <- parse_index(index),
         {:ok, contact} <- Enum.fetch(socket.assigns.contact_results, index),
         uid when is_binary(uid) and uid != "" <- contact["uid"] do
      start_confirmation(socket, identity, uid, :enrich)
    else
      _ ->
        {:noreply,
         assign(socket,
           contact_search_error:
             "That contact result or messaging contact point is no longer available. Search again."
         )}
    end
  end

  def handle_event("confirm_and_enrich_search_result", _params, socket) do
    {:noreply,
     assign(socket,
       contact_search_error:
         "That contact result or messaging contact point is no longer available. Search again."
     )}
  end

  def handle_event("enrich_confirmed_identity", %{"id" => id}, socket) do
    with %{"status" => "confirmed"} = identity <- identity_row(socket, id),
         true <- enrichable_identity?(identity),
         nil <- socket.assigns.busy_identity_id do
      {:noreply, start_contact_enrichment(socket, identity["id"], false)}
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, "That confirmed identity cannot be added to CardDAV.")}
    end
  end

  def handle_event("enrich_confirmed_identity", _params, socket),
    do:
      {:noreply, put_flash(socket, :error, "That confirmed identity cannot be added to CardDAV.")}

  def handle_event("close_inline_approval", _params, socket),
    do: {:noreply, InlineApproval.close(socket)}

  def handle_event("discard_inline_approval", %{"id" => id}, socket) do
    case InlineApproval.discard(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply,
         put_flash(
           socket,
           :info,
           "CardDAV addition discarded. The local CRM link remains confirmed."
         )}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "That CardDAV addition is no longer pending.")}
    end
  end

  def handle_event("inline_approval_begin", %{"id" => id}, socket) do
    case InlineApproval.begin(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, :review_required, socket} ->
        {:noreply, socket}

      {:error, :expired, socket} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "That CardDAV approval expired. The local CRM link remains confirmed; review the addition again."
         )}

      {:error, reason, socket} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "CardDAV approval could not start — #{InlineApproval.reason_text(reason)}. The local CRM link remains confirmed."
         )}
    end
  end

  def handle_event("inline_approval_complete", params, socket) do
    case InlineApproval.complete(socket, params, @inline_approval_tools) do
      {:ok, socket, approval, outcome} ->
        {level, message} =
          ApprovalComponents.success_notice(approval.tool, approval.payload, outcome)

        {:noreply,
         socket
         |> mark_suggestions_stale()
         |> put_flash(level, message)}

      {:retry, socket} ->
        {:noreply, socket}

      {:resolved_elsewhere, socket, status} ->
        summary = approval_resolution_summary(params["request_id"], status)

        {:noreply,
         socket
         |> maybe_mark_suggestions_stale(summary)
         |> put_flash(inline_resolution_level(summary), inline_resolution_message(summary))}

      {:terminal_error, socket, :drift} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The CardDAV contact or messaging identity changed before approval. Nothing was added; the local CRM link remains confirmed."
         )}

      {:terminal_error, socket, :carddav_update_failed} ->
        {:noreply,
         socket
         |> mark_suggestions_stale()
         |> put_flash(
           :error,
           "The CardDAV update outcome could not be confirmed. Check the contact before trying again; the local CRM link remains confirmed."
         )}

      {:terminal_error, socket, :carddav_batch_possibly_partial} ->
        {:noreply,
         socket
         |> mark_suggestions_stale()
         |> put_flash(
           :error,
           "Some Contacts additions may have completed before the batch stopped. Check the selected contacts, then refresh suggestions before linking more identities; the local CRM links remain confirmed."
         )}

      {:terminal_error, socket, :carddav_batch_outcome_uncertain} ->
        {:noreply,
         socket
         |> mark_suggestions_stale()
         |> put_flash(
           :error,
           "The Contacts batch outcome could not be confirmed. Check the selected contacts, then refresh suggestions before linking more identities; the local CRM links remain confirmed."
         )}

      {:terminal_error, socket, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "CardDAV addition did not report success — #{InlineApproval.reason_text(reason)}. Check the contact before trying again; the local CRM link remains confirmed."
         )}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @inline_approval_tools)}
  end

  def handle_event("ignore_identity", %{"id" => id}, socket) do
    socket = reset_picker(socket)

    with %{"status" => "candidate"} = identity <- identity_row(socket, id),
         nil <- socket.assigns.busy_identity_id,
         {:ok, _result} <-
           chat_activity().ignore_identity(identity["id"], identity["revision"]) do
      {:noreply,
       socket
       |> reset_picker()
       |> cancel_review_task()
       |> remove_identity_rows([identity["id"]])
       |> put_flash(:info, "Contact identity ignored. Future replays will keep that decision.")}
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not ignore that identity. Refresh and review its current state."
         )}
    end
  end

  def handle_event("ignore_identity", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       "Could not ignore that identity. Refresh and review its current state."
     )}
  end

  def handle_event("reconsider_identity", %{"id" => id}, socket) do
    socket = reset_picker(socket)

    with %{"status" => status} = identity <- identity_row(socket, id),
         true <- status in ~w(confirmed ignored),
         nil <- socket.assigns.busy_identity_id,
         {:ok, _result} <-
           chat_activity().reconsider_identity(identity["id"], identity["revision"]) do
      {:noreply,
       socket
       |> reset_picker()
       |> remove_identity_rows([identity["id"]])
       |> put_flash(:info, "Contact identity returned to review.")}
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not reconsider that identity. Refresh and review its current state."
         )}
    end
  end

  def handle_event("reconsider_identity", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       "Could not reconsider that identity. Refresh and review its current state."
     )}
  end

  @impl true
  def handle_info({:inline_approval_ready, id}, socket),
    do: {:noreply, InlineApproval.ready(socket, id)}

  def handle_info({:inline_approval_timeout, id, nonce}, socket),
    do: {:noreply, InlineApproval.timeout(socket, id, nonce, @inline_approval_tools)}

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, socket}

  def handle_info({:resolved, summary}, socket) do
    summary = approval_resolution_summary(summary)
    active_id = socket.assigns.inline_approval && socket.assigns.inline_approval.id
    socket = InlineApproval.resolved(socket, summary)

    socket =
      if contact_approval_resolution?(summary),
        do: maybe_mark_suggestions_stale(socket, summary),
        else: socket

    socket =
      if active_id && active_id == summary[:id] && contact_approval_resolution?(summary),
        do:
          put_flash(socket, inline_resolution_level(summary), inline_resolution_message(summary)),
        else: socket

    {:noreply, socket}
  end

  def handle_info({:contact_search_timeout, picker_id, search_ref}, socket) do
    if socket.assigns.picker_identity_id == picker_id and
         socket.assigns.contact_search_ref == search_ref do
      {:noreply,
       socket
       |> cancel_contact_search_task()
       |> assign(
         contact_searching?: false,
         contact_search_complete?: false,
         contact_search_ref: nil,
         contact_search_timer_ref: nil,
         contact_search_source_truncated?: false,
         contact_search_contact_points_incomplete?: false,
         contact_results: [],
         contact_search_error:
           "Contact search is taking longer than expected. Try again in a moment."
       )}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async(
        {:search_contacts, picker_id, search_ref},
        {:ok,
         {:ok,
          %{
            contacts: contacts,
            source_truncated?: source_truncated?,
            contact_points_incomplete?: contact_points_incomplete?
          }}},
        socket
      )
      when is_list(contacts) and is_boolean(source_truncated?) and
             is_boolean(contact_points_incomplete?) do
    if socket.assigns.picker_identity_id == picker_id and
         socket.assigns.contact_search_ref == search_ref do
      {:noreply,
       socket
       |> cancel_contact_search_timer()
       |> assign(
         contact_searching?: false,
         contact_search_complete?: true,
         contact_search_ref: nil,
         contact_search_task_name: nil,
         contact_search_timer_ref: nil,
         contact_search_source_truncated?: source_truncated?,
         contact_search_contact_points_incomplete?: contact_points_incomplete?,
         contact_results: Enum.take(contacts, @search_limit),
         contact_search_error: nil
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:search_contacts, picker_id, search_ref},
        {:ok, {:ok, contacts}},
        socket
      )
      when is_list(contacts) do
    handle_async(
      {:search_contacts, picker_id, search_ref},
      {:ok,
       {:ok,
        %{
          contacts: contacts,
          source_truncated?: false,
          contact_points_incomplete?: false
        }}},
      socket
    )
  end

  def handle_async(
        {:search_contacts, picker_id, search_ref},
        {:ok, {:error, _reason}},
        socket
      ) do
    {:noreply, finish_search_error(socket, picker_id, search_ref)}
  end

  def handle_async({:search_contacts, picker_id, search_ref}, {:ok, _result}, socket) do
    {:noreply, finish_search_error(socket, picker_id, search_ref)}
  end

  def handle_async({:search_contacts, picker_id, search_ref}, {:exit, _reason}, socket) do
    {:noreply, finish_search_error(socket, picker_id, search_ref)}
  end

  def handle_async(
        {:confirm_identity, token, origin_status, identity_key, mode, identity_id},
        {:ok, {:ok, _result}},
        socket
      )
      when mode in [:local_only, :enrich] do
    case take_confirmation_operation(socket, token, origin_status, identity_key) do
      {:current, socket} ->
        socket = reset_picker(socket)

        case mode do
          :local_only ->
            {:noreply,
             socket
             |> remove_identity_rows([identity_id])
             |> put_flash(:info, "Contact identity linked locally. CardDAV was not changed.")}

          :enrich ->
            {:noreply,
             socket
             |> remove_identity_rows([identity_id])
             |> start_contact_enrichment(identity_id, true)}
        end

      {:other_status, socket} ->
        message =
          if mode == :enrich,
            do:
              "Contact identity linked locally. Open Confirmed identities to add it to Contacts.",
            else: "Contact identity linked locally. CardDAV was not changed."

        {:noreply, put_flash(socket, :info, message)}

      :stale ->
        {:noreply, socket}
    end
  end

  def handle_async(
        {:confirm_identity, token, origin_status, identity_key, _mode, _identity_id},
        {:ok, {:error, _reason}},
        socket
      ) do
    finish_confirmation_failure(socket, token, origin_status, identity_key)
  end

  def handle_async(
        {:confirm_identity, token, origin_status, identity_key, _mode, _identity_id},
        {:ok, _result},
        socket
      ) do
    finish_confirmation_failure(socket, token, origin_status, identity_key)
  end

  def handle_async(
        {:confirm_identity, token, origin_status, identity_key, _mode, _identity_id},
        {:exit, _reason},
        socket
      ) do
    finish_confirmation_failure(socket, token, origin_status, identity_key)
  end

  def handle_async(
        {:bulk_confirm_identities, token, origin_status, :local_only, ids},
        {:ok, {:ok, _result}},
        socket
      ) do
    count = length(ids)

    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      socket
      |> remove_identity_rows(ids)
      |> finish_bulk_action()
      |> put_flash(
        :info,
        "#{count} #{pluralize(count, "identity", "identities")} linked locally. CardDAV was not changed."
      )
    end)
  end

  def handle_async(
        {:bulk_confirm_identities, token, origin_status, :enrich, ids},
        {:ok, {:ok, _result}},
        socket
      ) do
    count = length(ids)
    task_name = {:prepare_contact_enrichment_batch, token, origin_status, ids}

    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      socket
      |> remove_identity_rows(ids)
      |> continue_bulk_operation(task_name, :prepare_enrichment)
      |> put_flash(
        :info,
        "#{count} #{pluralize(count, "identity", "identities")} linked locally. Checking the selected Contacts entries; nothing has been added to Contacts yet."
      )
      |> start_async(task_name, fn ->
        contact_enrichment().prepare_batch(ids)
      end)
    end)
  end

  def handle_async(
        {:bulk_confirm_identities, token, origin_status, _mode, _ids},
        {:ok, _result},
        socket
      ) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_bulk_error(
        socket,
        "No identities were linked. Refresh and review their current state."
      )
    end)
  end

  def handle_async(
        {:bulk_confirm_identities, token, origin_status, _mode, _ids},
        {:exit, _reason},
        socket
      ) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_bulk_error(
        socket,
        "No identities were linked. Refresh and review their current state."
      )
    end)
  end

  def handle_async(
        {:bulk_ignore_identities, token, origin_status, ids},
        {:ok, {:ok, _result}},
        socket
      ) do
    count = length(ids)

    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      socket
      |> remove_identity_rows(ids)
      |> finish_bulk_action()
      |> put_flash(
        :info,
        "#{count} #{pluralize(count, "identity", "identities")} ignored. Future bridge replays will keep that decision."
      )
    end)
  end

  def handle_async(
        {:bulk_ignore_identities, token, origin_status, _ids},
        {:ok, _result},
        socket
      ) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_bulk_error(
        socket,
        "No identities were ignored. Refresh and review their current state."
      )
    end)
  end

  def handle_async(
        {:bulk_ignore_identities, token, origin_status, _ids},
        {:exit, _reason},
        socket
      ) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_bulk_error(
        socket,
        "No identities were ignored. Refresh and review their current state."
      )
    end)
  end

  def handle_async(
        {:prepare_contact_enrichment_batch, token, origin_status, ids},
        {:ok, {:ok, :already_present}},
        socket
      ) do
    count = length(ids)

    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      socket
      |> finish_bulk_action()
      |> put_flash(
        :info,
        "#{count} #{pluralize(count, "identity", "identities")} linked locally. Their messaging contact points were already present in Contacts."
      )
    end)
  end

  def handle_async(
        {:prepare_contact_enrichment_batch, token, origin_status, ids},
        {:ok, {:ok, effect}},
        socket
      )
      when is_map(effect) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_batch_enrichment(socket, ids, effect)
    end)
  end

  def handle_async(
        {:prepare_contact_enrichment_batch, token, origin_status, _ids},
        {:ok, _result},
        socket
      ) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_bulk_error(
        socket,
        "The identities were linked locally, but the Contacts additions could not be prepared. Nothing was added to Contacts."
      )
    end)
  end

  def handle_async(
        {:prepare_contact_enrichment_batch, token, origin_status, _ids},
        {:exit, _reason},
        socket
      ) do
    finish_or_reconcile_bulk(socket, token, origin_status, fn socket ->
      finish_bulk_error(
        socket,
        "The identities were linked locally, but the Contacts additions could not be prepared. Nothing was added to Contacts."
      )
    end)
  end

  def handle_async(
        {:prepare_contact_enrichment, identity_key, identity_id, linked?},
        {:ok, result},
        socket
      ) do
    if socket.assigns.busy_identity_id == identity_key do
      socket = assign(socket, busy_identity_id: nil)
      {:noreply, finish_contact_enrichment(socket, identity_id, linked?, result)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:prepare_contact_enrichment, identity_key, _identity_id, linked?},
        {:exit, _reason},
        socket
      ) do
    if socket.assigns.busy_identity_id == identity_key do
      {:noreply,
       socket
       |> assign(busy_identity_id: nil)
       |> put_flash(:error, contact_enrichment_error(linked?))}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:load_identity_review, generation},
        {:ok,
         {:ok,
          %{
            identities: identities,
            total: total,
            incomplete_suggestion_count: incomplete_suggestion_count
          }}},
        socket
      )
      when is_list(identities) and is_integer(total) and total >= 0 and
             is_integer(incomplete_suggestion_count) and incomplete_suggestion_count >= 0 do
    if current_review?(socket, generation) do
      identities = Enum.take(identities, @page_limit)
      review_issue = if incomplete_suggestion_count > 0, do: :incomplete, else: nil

      {:noreply,
       socket
       |> assign(
         total: total,
         visible_count: length(identities),
         identity_rows: identities,
         identities_by_id: Map.new(identities, &{identity_key(&1["id"]), &1}),
         review_loading?: false,
         review_issue: review_issue,
         review_task_name: nil
       )
       |> stream(:identities, identities, reset: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:load_identity_review, generation},
        {:ok, {:error, "contact_directory_bounded"}},
        socket
      ) do
    {:noreply, finish_review_issue(socket, generation, :bounded)}
  end

  def handle_async(
        {:load_identity_review, generation},
        {:ok, {:error, _reason}},
        socket
      ) do
    {:noreply, finish_review_issue(socket, generation, :unavailable)}
  end

  def handle_async({:load_identity_review, generation}, {:ok, _result}, socket) do
    {:noreply, finish_review_issue(socket, generation, :unavailable)}
  end

  def handle_async({:load_identity_review, generation}, {:exit, _reason}, socket) do
    {:noreply, finish_review_issue(socket, generation, :unavailable)}
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:picker_identity, picker_identity(assigns))
      |> assign(:selection, selection_summary(assigns))
      |> assign(:max_enrichment_batch, @max_enrichment_batch)

    ~H"""
    <.console_layout active={:crm} path="~/crm/identities" flash={@flash}>
      <.prompt path="~/crm/identities" cmd="crm identities --review" />

      <div class="mb-4 flex items-center justify-between flex-wrap gap-3">
        <nav id="crm-subnav" class="flex flex-wrap gap-2" aria-label="CRM">
          <.link
            id="crm-subnav-contacts"
            navigate="/crm"
            class="tc-btn tc-btn-sm tc-btn-ghost"
          >
            Contacts
          </.link>
          <.link
            id="crm-subnav-identities"
            navigate="/crm/identities"
            class="tc-btn tc-btn-sm tc-btn-primary"
            aria-current="page"
          >
            Identity matching
          </.link>
        </nav>
        <button
          id="contact-identities-refresh"
          type="button"
          class="tc-btn tc-btn-ghost tc-btn-sm"
          phx-click="refresh"
          disabled={not is_nil(@busy_identity_id) or @bulk_busy? or @review_loading?}
        >
          {if @review_issue == :unavailable, do: "↻ retry suggestions", else: "↻ refresh"}
        </button>
      </div>

      <.cmd_note>
        names are context only · exact suggestions use a phone number, email address, or service
        username · nothing changes until you act · identity matching never requests message content
      </.cmd_note>

      <nav
        id="contact-identity-status-filter"
        class="flex flex-wrap gap-2 mb-5"
        aria-label="Contact identity status"
      >
        <.link
          :for={status <- @statuses}
          id={"contact-identity-filter-#{status}"}
          patch={status_path(status)}
          class={[
            "tc-btn tc-btn-sm",
            if(@status == status, do: "tc-btn-primary", else: "tc-btn-ghost")
          ]}
          aria-current={if(@status == status, do: "page")}
        >
          {status_label(status)}
        </.link>
      </nav>

      <section id="contact-identity-review" aria-labelledby="contact-identity-review-title">
        <.section_title>
          <span id="contact-identity-review-title">{status_label(@status)} identities</span>
          <span class="dim">// {@total}</span>
        </.section_title>

        <p
          :if={@load_error}
          id="contact-identity-load-error"
          class="tc-scope-review-error mb-4"
          role="alert"
        >
          {@load_error}
        </p>

        <p
          :if={is_nil(@load_error) and (@review_loading? or @review_issue)}
          id="contact-identity-suggestion-status"
          class={[
            "tc-crm-notice mb-4",
            @review_issue && "tc-crm-notice-warning",
            @review_loading? && "tc-crm-notice-loading"
          ]}
          role="status"
          aria-live="polite"
          aria-atomic="true"
        >
          <span :if={@review_loading?} class="tc-crm-notice-dot" aria-hidden="true"></span>
          {suggestion_status_copy(@review_loading?, @review_issue)}
        </p>

        <p
          :if={is_nil(@load_error) and @visible_count == 0}
          id="contact-identity-empty"
          class="tc-empty mb-5"
        >
          ∅ {empty_state(@status)}
        </p>

        <p
          :if={@total > @visible_count}
          id="contact-identity-truncated"
          class="tc-note mb-4"
          role="status"
        >
          Showing the newest {@visible_count} of {@total} identities. Bulk actions affect only the
          rows shown; review them to reveal older ones.
        </p>

        <div
          :if={@status == "candidate" and @visible_count > 0}
          id="contact-identity-bulk-controls"
          class="tc-card tc-card-pad mb-4"
          aria-label="Bulk identity actions"
        >
          <div class="flex items-center justify-between flex-wrap gap-3">
            <div class="flex items-center flex-wrap gap-2">
              <button
                id="contact-identity-select-exact"
                type="button"
                class="tc-btn tc-btn-sm tc-btn-ghost"
                phx-click="select_exact_suggestions"
                disabled={@selection.controls_disabled? or @selection.exact_visible_count == 0}
              >
                select exact ({@selection.exact_visible_count})
              </button>
              <button
                id="contact-identity-select-addable"
                type="button"
                class="tc-btn tc-btn-sm tc-btn-ghost"
                phx-click="select_addable_suggestions"
                disabled={@selection.controls_disabled? or @selection.addable_visible_count == 0}
              >
                select addable ({min(@selection.addable_visible_count, @max_enrichment_batch)})
              </button>
              <button
                id="contact-identity-clear-selection"
                type="button"
                class="tc-btn-link"
                phx-click="clear_identity_selection"
                disabled={@selection.controls_disabled? or @selection.selected_count == 0}
              >
                clear
              </button>
            </div>

            <p
              id="contact-identity-selection-status"
              class="tc-note"
              style="margin:0"
              role="status"
              aria-live="polite"
              aria-atomic="true"
              tabindex="-1"
            >
              {@selection.selected_count} selected · {@selection.exact_selected_count} exact · {@selection.addable_selected_count} addable
            </p>
          </div>

          <div class="flex items-center flex-wrap gap-2 mt-3">
            <button
              id="contact-identity-bulk-link-only"
              type="button"
              class="tc-btn tc-btn-sm tc-btn-ghost"
              phx-click="bulk_link_only"
              phx-disable-with="linking…"
              disabled={@selection.controls_disabled? or not @selection.all_selected_exact?}
            >
              link only ({@selection.selected_count})
            </button>
            <button
              id="contact-identity-bulk-enrich"
              type="button"
              class="tc-btn tc-btn-sm tc-btn-primary"
              phx-click="bulk_link_and_enrich"
              phx-disable-with="linking…"
              disabled={@selection.controls_disabled? or not @selection.all_selected_addable?}
            >
              link + add to Contacts ({@selection.selected_count})…
            </button>
            <button
              id="contact-identity-bulk-ignore"
              type="button"
              class="tc-btn-link tc-btn-link-danger"
              phx-click="bulk_ignore"
              phx-disable-with="ignoring…"
              data-confirm={
                "Ignore #{@selection.selected_count} selected identities? Their stored activity and matching hints will be cleared. Future bridge replays will keep them ignored."
              }
              disabled={@selection.controls_disabled? or @selection.selected_count == 0}
            >
              ignore ({@selection.selected_count})…
            </button>
          </div>

          <p
            :if={
              @selection.selected_count > 0 and not @selection.all_selected_addable? and
                not @selection.controls_disabled?
            }
            id="contact-identity-selection-help"
            class="tc-note mt-3"
            style="margin-bottom:0"
          >
            {selection_help(@selection, @max_enrichment_batch)}
          </p>
        </div>

        <.contact_picker
          :if={@picker_identity}
          identity={@picker_identity}
          form={@contact_search_form}
          searching?={@contact_searching?}
          search_complete?={@contact_search_complete?}
          source_truncated?={@contact_search_source_truncated?}
          contact_points_incomplete?={@contact_search_contact_points_incomplete?}
          results={@contact_results}
          error={@contact_search_error}
          busy?={not is_nil(@busy_identity_id)}
          max_search_bytes={@max_search_bytes}
        />

        <div :if={@visible_count > 0} class="tc-card tc-identity-table-card mb-7">
          <table id="contact-identity-table" class="tc-table tc-reflow">
            <caption class="sr-only">
              {status_label(@status)} chat identities and CardDAV contact suggestions
            </caption>
            <thead>
              <tr>
                <th scope="col" style="width:48px">
                  <input
                    :if={@status == "candidate"}
                    id="contact-identity-select-all-shown"
                    type="checkbox"
                    class="tc-check"
                    phx-hook=".IdentitySelectAll"
                    phx-click="select_all_shown"
                    checked={@selection.all_shown_selected?}
                    aria-checked={if(@selection.partially_selected?, do: "mixed", else: nil)}
                    aria-label={"Select all #{@visible_count} identities shown"}
                    disabled={@selection.controls_disabled?}
                  />
                </th>
                <th scope="col">IDENTITY</th>
                <th scope="col">PROFILE HINTS</th>
                <th scope="col">
                  {if @status == "candidate", do: "EXACT-MATCH SUGGESTION", else: "LINKED CONTACT"}
                </th>
                <th scope="col">ACTIVITY</th>
                <th scope="col">REVIEW</th>
              </tr>
            </thead>
            <tbody id="contact-identity-candidate-list" phx-update="stream">
              <.identity_table_row
                :for={{dom_id, identity} <- @streams.identities}
                id={dom_id}
                identity={identity}
                selected?={MapSet.member?(@selected_identity_ids, identity_key(identity["id"]))}
                busy?={not is_nil(@busy_identity_id) or @bulk_busy?}
                review_loading?={@review_loading?}
                review_issue={card_review_issue(identity, @review_issue)}
                suggestions_stale?={@suggestions_stale?}
              />
            </tbody>
          </table>
        </div>
      </section>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".IdentitySelectAll">
        export default {
          mounted() { this.syncIndeterminate() },
          updated() { this.syncIndeterminate() },
          syncIndeterminate() {
            this.el.indeterminate = this.el.getAttribute("aria-checked") === "mixed"
          }
        }
      </script>

      <.inline_approval_dialog
        :if={@inline_approval}
        approval={@inline_approval}
        ready?={@inline_approval_ready?}
        busy?={@inline_approval_busy?}
        error={@inline_approval_error}
        return_focus={@inline_approval_return_focus}
        fallback_focus={@inline_approval_fallback_focus}
        review_request_id={"inline-#{@inline_approval.id}"}
      />
    </.console_layout>
    """
  end

  attr :id, :string, required: true
  attr :identity, :map, required: true
  attr :selected?, :boolean, default: false
  attr :busy?, :boolean, default: false
  attr :review_loading?, :boolean, default: false
  attr :review_issue, :atom, default: nil
  attr :suggestions_stale?, :boolean, default: false

  defp identity_table_row(assigns) do
    assigns =
      assigns
      |> assign(:dom_key, identity_dom_key(assigns.identity["id"]))
      |> assign(:suggested_uid, suggested_contact_uid(assigns.identity))
      |> assign(:suggested_name, suggested_contact_name(assigns.identity))

    ~H"""
    <tr
      id={@id}
      class={@selected? && "tc-row-active"}
      aria-labelledby={"contact-identity-title-#{@dom_key}"}
      data-status={@identity["status"]}
      data-match-basis={match_basis_data(@identity["match_basis"])}
      data-match-state={match_state(@identity, @review_loading?, @review_issue)}
    >
      <td data-label="" style="width:48px">
        <input
          :if={@identity["status"] == "candidate"}
          id={"contact-identity-select-#{@dom_key}"}
          type="checkbox"
          class="tc-check"
          phx-click="toggle_identity_selection"
          phx-value-id={@identity["id"]}
          checked={@selected?}
          aria-label={"Select #{safe(identity_title(@identity))}"}
          aria-describedby={"contact-identity-match-#{@dom_key}"}
          disabled={@busy?}
        />
      </td>
      <td data-label="identity">
        <div id={"contact-identity-title-#{@dom_key}"} class="font-bold text-[12.5px]">
          <bdi dir="auto">{safe(identity_title(@identity))}</bdi>
        </div>
        <div class="flex items-center flex-wrap gap-2 mt-1">
          <span class="mono text-[10.5px] faint">
            {safe(network_label(@identity["network"]))}
          </span>
          <span class={["tc-pill", status_pill(@identity["status"])]}>
            {@identity["status"]}
          </span>
        </div>
      </td>
      <td data-label="profile hints">
        <div class="flex flex-col gap-1 text-[11px] mono" style="overflow-wrap:anywhere">
          <span :if={present?(@identity["phone_e164"])}>
            <span class="faint">phone</span>
            <bdi dir="ltr">{safe(@identity["phone_e164"])}</bdi>
          </span>
          <span :if={present?(@identity["email"])}>
            <span class="faint">email</span>
            <bdi dir="auto">{safe(@identity["email"])}</bdi>
          </span>
          <span :if={present?(@identity["username"])}>
            <span class="faint">username</span>
            <bdi dir="auto">{safe(@identity["username"])}</bdi>
          </span>
          <span :if={not identity_has_profile_hint?(@identity)} class="faint">—</span>
        </div>
      </td>
      <td id={"contact-identity-match-#{@dom_key}"} data-label="exact-match suggestion">
        <%= if @identity["status"] == "confirmed" and present?(@suggested_uid) do %>
          <div class="font-bold text-[12px]" style="overflow-wrap:anywhere">
            <bdi dir="auto">{safe(@suggested_name || "CardDAV contact")}</bdi>
          </div>
          <span class="tc-pill tc-pill-ok mt-2">linked</span>
        <% else %>
          <%= if @identity["status"] == "candidate" and present?(@suggested_uid) do %>
            <div class="font-bold text-[12px]" style="overflow-wrap:anywhere">
              <bdi dir="auto">{safe(@suggested_name || "CardDAV contact")}</bdi>
            </div>
            <div class="flex items-center flex-wrap gap-1 mt-2">
              <span
                :for={basis <- match_basis_labels(@identity["match_basis"], @identity["network"])}
                class="tc-pill tc-pill-ok"
              >
                {basis}
              </span>
              <span :if={@suggestions_stale?} class="tc-pill tc-pill-idle">
                refresh needed
              </span>
            </div>
          <% else %>
            <span class="tc-note" style="margin:0">
              {table_match_copy(@identity, @review_loading?, @review_issue)}
            </span>
          <% end %>
        <% end %>
      </td>
      <td data-label="activity">
        <div class="mono text-[11px]">{activity_line(@identity)}</div>
        <div class="faint text-[10.5px] mt-1">
          {format_count(@identity["activity_day_count"])} active days
        </div>
      </td>
      <td data-label="review">
        <div class="flex flex-wrap gap-2">
          <button
            :if={
              @identity["status"] == "candidate" and present?(@suggested_uid) and
                not @suggestions_stale?
            }
            id={"contact-identity-confirm-#{@dom_key}"}
            type="button"
            class="tc-btn-link"
            phx-click="confirm_suggested"
            phx-value-id={@identity["id"]}
            phx-disable-with="linking…"
            disabled={@busy?}
          >
            link only
          </button>
          <button
            :if={
              @identity["status"] == "candidate" and present?(@suggested_uid) and
                enrichable_identity?(@identity) and not @suggestions_stale?
            }
            id={"contact-identity-confirm-enrich-#{@dom_key}"}
            type="button"
            class="tc-btn-link"
            phx-click="confirm_and_enrich_suggested"
            phx-value-id={@identity["id"]}
            phx-disable-with="linking…"
            disabled={@busy?}
          >
            link + add
          </button>
          <button
            :if={@identity["status"] == "candidate"}
            id={"contact-identity-choose-#{@dom_key}"}
            type="button"
            class="tc-btn-link"
            phx-click="open_contact_picker"
            phx-value-id={@identity["id"]}
            disabled={@busy?}
          >
            {if present?(@suggested_uid), do: "choose another…", else: "choose contact…"}
          </button>
          <button
            :if={@identity["status"] == "candidate"}
            id={"contact-identity-ignore-#{@dom_key}"}
            type="button"
            class="tc-btn-link tc-btn-link-danger"
            phx-click="ignore_identity"
            phx-value-id={@identity["id"]}
            data-confirm="Ignore this identity and clear its stored activity and matching hints? Future bridge replays will keep it ignored."
            disabled={@busy?}
          >
            ignore
          </button>
          <button
            :if={@identity["status"] in ~w(confirmed ignored)}
            id={"contact-identity-reconsider-#{@dom_key}"}
            type="button"
            class="tc-btn-link"
            phx-click="reconsider_identity"
            phx-value-id={@identity["id"]}
            disabled={@busy?}
          >
            reconsider
          </button>
          <button
            :if={@identity["status"] == "confirmed" and enrichable_identity?(@identity)}
            id={"contact-identity-enrich-#{@dom_key}"}
            type="button"
            class="tc-btn-link"
            phx-click="enrich_confirmed_identity"
            phx-value-id={@identity["id"]}
            phx-disable-with="checking CardDAV…"
            disabled={@busy?}
          >
            add to Contacts…
          </button>
        </div>
      </td>
    </tr>
    """
  end

  attr :identity, :map, required: true
  attr :form, :any, required: true
  attr :searching?, :boolean, required: true
  attr :search_complete?, :boolean, required: true
  attr :source_truncated?, :boolean, required: true
  attr :contact_points_incomplete?, :boolean, required: true
  attr :results, :list, required: true
  attr :error, :string, default: nil
  attr :busy?, :boolean, required: true
  attr :max_search_bytes, :integer, required: true

  defp contact_picker(assigns) do
    ~H"""
    <section
      id="contact-identity-picker"
      class="tc-card tc-card-pad mb-5"
      aria-labelledby="contact-identity-picker-title"
    >
      <div class="flex items-start justify-between gap-4">
        <div>
          <div class="tc-row-head">MANUAL MATCH</div>
          <h3 id="contact-identity-picker-title" class="text-[14px] font-bold mt-1">
            choose a CardDAV contact for <bdi dir="auto">{safe(identity_title(@identity))}</bdi>
          </h3>
        </div>
        <button
          id="contact-identity-picker-close"
          type="button"
          class="tc-btn-link"
          phx-click={close_picker_and_focus(@identity["id"])}
          disabled={@busy?}
          aria-label={if @searching?, do: "Cancel contact search", else: "Close contact picker"}
        >
          {if @searching?, do: "cancel", else: "close"}
        </button>
      </div>

      <.form
        for={@form}
        id="contact-identity-search-form"
        phx-submit="search_contacts"
        class="tc-filterbar flex flex-wrap items-end gap-2 mt-4"
      >
        <div class="tc-field" style="flex:1 1 18rem">
          <label for="contact-identity-search-query" class="sr-only">Search CardDAV contacts</label>
          <.input
            field={@form[:query]}
            id="contact-identity-search-query"
            type="search"
            class="tc-input"
            placeholder="name, phone, email, or messaging address"
            autocomplete="off"
            maxlength={@max_search_bytes}
            phx-mounted={JS.focus()}
          />
        </div>
        <button
          id="contact-identity-search-submit"
          type="submit"
          class="tc-btn tc-btn-sm tc-btn-primary"
          disabled={@searching? or @busy?}
        >
          {if @searching?, do: "searching…", else: "search"}
        </button>
      </.form>

      <p
        :if={@error}
        id="contact-identity-search-error"
        class="tc-scope-review-error mt-3"
        role="alert"
      >
        {@error}
      </p>

      <p
        :if={@search_complete? and @results == [] and is_nil(@error)}
        id="contact-identity-search-empty"
        class="tc-note mt-3"
        role="status"
      >
        <%= cond do %>
          <% @source_truncated? and @contact_points_incomplete? -> %>
            No matching contacts within the current safety bound. Additional contacts may exist,
            and some contact points were omitted by safety limits.
          <% @source_truncated? -> %>
            No matching contacts within the current safety bound. Additional contacts may exist.
          <% @contact_points_incomplete? -> %>
            No matching contacts in the searchable contact-point set. Some contact points were
            omitted by safety limits, so additional matches may exist.
          <% true -> %>
            No matching CardDAV contacts. Try another name or address.
        <% end %>
      </p>

      <p
        :if={
          @search_complete? and (@source_truncated? or @contact_points_incomplete?) and
            @results != [] and is_nil(@error)
        }
        id="contact-identity-search-bounded"
        class="tc-note mt-3"
        role="status"
      >
        <%= cond do %>
          <% @source_truncated? and @contact_points_incomplete? -> %>
            Showing matches within the current safety bound. Additional contacts may exist, and
            some contact points were omitted by safety limits.
          <% @source_truncated? -> %>
            Showing matches within the current safety bound. Additional contacts may exist.
          <% @contact_points_incomplete? -> %>
            Showing available matches. Some contact points were omitted by safety limits, so
            additional matches may exist.
        <% end %>
      </p>

      <div
        :if={@results != []}
        id="contact-identity-search-results"
        class="tc-settings-home-candidates mt-4"
        role="list"
        aria-label="Matching CardDAV contacts"
      >
        <div
          :for={{contact, index} <- Enum.with_index(@results)}
          id={"contact-identity-search-result-#{index}"}
          class="tc-settings-home-candidate"
          role="listitem"
        >
          <div class="tc-settings-home-candidate-copy">
            <div class="text-[12.5px] font-bold">
              <bdi dir="auto">{safe(contact["name"] || "Unnamed contact")}</bdi>
            </div>
            <div class="text-[10.5px] faint mono">
              <bdi dir="auto">{contact_detail(contact)}</bdi>
            </div>
          </div>
          <div class="flex flex-wrap gap-2 tc-settings-home-candidate-action">
            <button
              id={"contact-identity-search-link-#{index}"}
              type="button"
              class="tc-btn tc-btn-sm tc-btn-ghost"
              phx-click="confirm_search_result"
              phx-value-index={index}
              phx-disable-with="linking…"
              disabled={@busy?}
              aria-label={"Link identity only to #{safe(contact["name"] || "unnamed contact")}"}
            >
              link only
            </button>
            <button
              :if={enrichable_identity?(@identity)}
              id={"contact-identity-search-enrich-#{index}"}
              type="button"
              class="tc-btn tc-btn-sm tc-btn-primary"
              phx-click="confirm_and_enrich_search_result"
              phx-value-index={index}
              phx-disable-with="linking…"
              disabled={@busy?}
              aria-label={
                "Link identity to #{safe(contact["name"] || "unnamed contact")} and review a CardDAV addition"
              }
            >
              link + add to Contacts
            </button>
          </div>
        </div>
      </div>
    </section>
    """
  end

  defp load(socket, status, opts \\ []) do
    socket = socket |> cancel_review_task() |> reset_picker()
    generation = socket.assigns.review_generation + 1

    case safe_list_identities(status) do
      {:ok, %{identities: identities, total: total}}
      when is_list(identities) and is_integer(total) and total >= 0 ->
        identities = Enum.take(identities, @page_limit)
        review? = status == "candidate" and identities != []

        socket
        |> assign(
          status: status,
          total: total,
          visible_count: length(identities),
          identity_rows: identities,
          identities_by_id: Map.new(identities, &{identity_key(&1["id"]), &1}),
          load_error: nil,
          review_generation: generation,
          review_loading?: review?,
          review_issue: nil,
          review_task_name: nil,
          selected_identity_ids: MapSet.new(),
          suggestions_stale?: false
        )
        |> stream(:identities, identities, reset: true)
        |> maybe_start_review(review?, generation, opts)

      _ ->
        socket
        |> assign(
          status: status,
          total: 0,
          visible_count: 0,
          identity_rows: [],
          identities_by_id: %{},
          load_error: "Contact identity review is unavailable.",
          review_generation: generation,
          review_loading?: false,
          review_issue: nil,
          review_task_name: nil,
          selected_identity_ids: MapSet.new(),
          suggestions_stale?: false
        )
        |> stream(:identities, [], reset: true)
    end
  end

  defp safe_list_identities(status) do
    chat_activity().list_identities(%{status: status, limit: @page_limit})
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp maybe_start_review(socket, true, generation, opts) do
    if connected?(socket) do
      task_name = {:load_identity_review, generation}

      socket
      |> assign(review_task_name: task_name)
      |> start_async(task_name, fn ->
        chat_activity().load_review("candidate", @page_limit, opts)
      end)
    else
      socket
    end
  end

  defp maybe_start_review(socket, false, _generation, _opts), do: socket

  defp select_identity_scope(socket, scope) when scope in [:exact, :addable] do
    if socket.assigns.status == "candidate" and mutations_available?(socket) do
      selected =
        socket.assigns.identity_rows
        |> selectable_identity_keys(scope, socket.assigns)
        |> maybe_limit_selection(scope)
        |> MapSet.new()

      {:noreply,
       socket
       |> assign(selected_identity_ids: selected)
       |> restream_identities()}
    else
      {:noreply, socket}
    end
  end

  defp selection_summary(assigns) do
    selected_rows =
      Enum.filter(assigns.identity_rows, fn identity ->
        identity["status"] == "candidate" and
          MapSet.member?(assigns.selected_identity_ids, identity_key(identity["id"]))
      end)

    visible_keys = selectable_identity_keys(assigns.identity_rows, :all, assigns)
    exact_visible = Enum.filter(assigns.identity_rows, &current_exact_suggestion?(&1, assigns))
    addable_visible = Enum.filter(exact_visible, &enrichable_identity?/1)
    exact_selected = Enum.filter(selected_rows, &current_exact_suggestion?(&1, assigns))

    addable_selected =
      Enum.filter(exact_selected, &enrichable_identity?/1)

    selected_count = length(selected_rows)

    visible_selected_count =
      Enum.count(visible_keys, &MapSet.member?(assigns.selected_identity_ids, &1))

    %{
      selected_count: selected_count,
      exact_selected_count: length(exact_selected),
      addable_selected_count: length(addable_selected),
      exact_visible_count: length(exact_visible),
      addable_visible_count: length(addable_visible),
      all_selected_exact?: selected_count > 0 and length(exact_selected) == selected_count,
      all_selected_addable?:
        selected_count > 0 and selected_count <= @max_enrichment_batch and
          length(addable_selected) == selected_count,
      all_shown_selected?: visible_keys != [] and visible_selected_count == length(visible_keys),
      partially_selected?:
        visible_selected_count > 0 and visible_selected_count < length(visible_keys),
      controls_disabled?: not is_nil(assigns.busy_identity_id) or assigns.bulk_busy?
    }
  end

  defp selection_help(selection, max_enrichment_batch) do
    cond do
      not selection.all_selected_exact? ->
        "Some selected identities need a current exact suggestion. Select exact suggestions to link them in bulk; names are never match evidence."

      selection.selected_count > max_enrichment_batch ->
        "Contacts additions are limited to #{max_enrichment_batch} identities per approval. Use select addable to choose the next bounded batch; link only remains available for the full selection."

      not selection.all_selected_addable? ->
        "Some selected identities have no supported messaging contact point to add. Use select addable for a Contacts batch; link only remains available for all exact suggestions."

      true ->
        ""
    end
  end

  defp selectable_identity_keys(rows, scope, assigns) do
    rows
    |> Enum.filter(&(&1["status"] == "candidate"))
    |> Enum.filter(fn identity ->
      case scope do
        :all ->
          true

        :exact ->
          current_exact_suggestion?(identity, assigns)

        :addable ->
          current_exact_suggestion?(identity, assigns) and enrichable_identity?(identity)
      end
    end)
    |> Enum.map(&identity_key(&1["id"]))
  end

  defp selected_candidate_rows(socket, scope) when scope in [:all, :exact, :addable] do
    rows =
      Enum.filter(socket.assigns.identity_rows, fn identity ->
        identity["status"] == "candidate" and
          MapSet.member?(socket.assigns.selected_identity_ids, identity_key(identity["id"]))
      end)

    cond do
      socket.assigns.status != "candidate" or not mutations_available?(socket) ->
        {:error, "Another identity action is already in progress."}

      rows == [] ->
        {:error, "Select at least one identity first."}

      scope == :exact and not Enum.all?(rows, &current_exact_suggestion?(&1, socket.assigns)) ->
        {:error, "Select only current exact-match suggestions to link them in bulk."}

      scope == :addable and
          length(rows) > @max_enrichment_batch ->
        {:error,
         "Select at most #{@max_enrichment_batch} identities for one Contacts addition batch."}

      scope == :addable and
          not Enum.all?(rows, fn identity ->
            current_exact_suggestion?(identity, socket.assigns) and enrichable_identity?(identity)
          end) ->
        {:error, "Select only exact-match suggestions with a supported Contacts addition."}

      true ->
        {:ok, rows}
    end
  end

  defp start_bulk_confirmation(socket, mode) when mode in [:local_only, :enrich] do
    scope = if mode == :enrich, do: :addable, else: :exact

    case selected_candidate_rows(socket, scope) do
      {:ok, rows} ->
        pairs = Enum.map(rows, &{&1["id"], &1["revision"]})
        ids = Enum.map(rows, & &1["id"])
        token = make_ref()
        origin_status = socket.assigns.status
        task_name = {:bulk_confirm_identities, token, origin_status, mode, ids}

        {:noreply,
         socket
         |> reset_picker()
         |> cancel_review_task()
         |> begin_bulk_operation(token, origin_status, task_name, mode)
         |> restream_identities()
         |> start_async(task_name, fn ->
           chat_activity().confirm_suggested_identities(pairs)
         end)}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp mutations_available?(socket) do
    is_nil(socket.assigns.busy_identity_id) and not socket.assigns.bulk_busy?
  end

  defp current_exact_suggestion?(identity, assigns) do
    identity["status"] == "candidate" and not assigns.suggestions_stale? and
      not assigns.review_loading? and present?(suggested_contact_uid(identity)) and
      match_state(identity, false, card_review_issue(identity, assigns.review_issue)) == "unique"
  end

  defp remove_identity_rows(socket, ids) do
    keys = ids |> Enum.map(&identity_key/1) |> MapSet.new()

    {removed, remaining} =
      Enum.split_with(socket.assigns.identity_rows, fn identity ->
        MapSet.member?(keys, identity_key(identity["id"]))
      end)

    selected = MapSet.difference(socket.assigns.selected_identity_ids, keys)

    socket =
      assign(socket,
        identity_rows: remaining,
        identities_by_id: Map.new(remaining, &{identity_key(&1["id"]), &1}),
        visible_count: length(remaining),
        total: max(socket.assigns.total - length(removed), 0),
        selected_identity_ids: selected
      )

    Enum.reduce(removed, socket, &stream_delete(&2, :identities, &1))
  end

  defp finish_bulk_action(socket) do
    socket
    |> assign(
      bulk_busy?: false,
      bulk_action: nil,
      bulk_operation: nil,
      selected_identity_ids: MapSet.new()
    )
    |> restream_identities()
  end

  defp finish_bulk_error(socket, message) do
    socket
    |> finish_bulk_action()
    |> put_flash(:error, message)
  end

  defp begin_bulk_operation(socket, token, origin_status, task_name, action) do
    assign(socket,
      bulk_busy?: true,
      bulk_action: action,
      bulk_operation: %{
        token: token,
        origin_status: origin_status,
        task_name: task_name
      }
    )
  end

  defp continue_bulk_operation(socket, task_name, action) do
    operation = Map.put(socket.assigns.bulk_operation, :task_name, task_name)
    assign(socket, bulk_action: action, bulk_operation: operation)
  end

  defp finish_or_reconcile_bulk(socket, token, origin_status, finish) do
    case socket.assigns.bulk_operation do
      %{token: ^token, origin_status: ^origin_status} ->
        if socket.assigns.status == origin_status do
          {:noreply, finish.(socket)}
        else
          {:noreply, socket |> finish_bulk_action() |> load(socket.assigns.status)}
        end

      _stale_operation ->
        {:noreply, socket}
    end
  end

  defp finish_batch_enrichment(socket, ids, effect) do
    count = length(ids)

    case stage_contact_enrichment_batch(socket, effect) do
      {:ok, socket, disposition} ->
        message =
          case disposition do
            :staged ->
              "#{count} #{pluralize(count, "identity", "identities")} linked locally. Review the Contacts additions; nothing has been added to Contacts yet."

            :existing ->
              "#{count} #{pluralize(count, "identity", "identities")} linked locally. The existing Contacts additions are open for review; nothing has been added yet."
          end

        socket
        |> finish_bulk_action()
        |> put_flash(:info, message)

      {:error, socket} ->
        finish_bulk_error(
          socket,
          "The identities were linked locally, but the Contacts additions could not be staged. Nothing was added to Contacts."
        )
    end
  end

  defp stage_contact_enrichment_batch(socket, effect) do
    {:ok, socket, _row, disposition} =
      InlineApproval.stage(
        socket,
        "console.add_contact_messaging_endpoints",
        effect,
        @inline_approval_tools,
        open?: true,
        return_focus: nil,
        fallback_focus: "#contact-identity-filter-candidate"
      )

    {:ok, socket, disposition}
  rescue
    _ -> {:error, socket}
  catch
    _, _ -> {:error, socket}
  end

  defp mark_suggestions_stale(socket) do
    if socket.assigns.status == "candidate" and socket.assigns.identity_rows != [] do
      socket
      |> assign(
        suggestions_stale?: true,
        review_loading?: false,
        review_issue: :stale,
        selected_identity_ids: MapSet.new()
      )
      |> restream_identities()
    else
      socket
    end
  end

  defp maybe_mark_suggestions_stale(socket, summary) do
    if approval_resolution_requires_refresh?(summary),
      do: mark_suggestions_stale(socket),
      else: socket
  end

  defp contact_approval_resolution?(%{tool: tool}) when tool in @inline_approval_tools, do: true
  defp contact_approval_resolution?(_summary), do: false

  defp approval_resolution_summary(request_id, fallback_status) do
    approval_resolution_summary(%{id: request_id, status: fallback_status, execution_ok: nil})
  end

  defp approval_resolution_summary(%{tool: tool} = summary)
       when tool not in @inline_approval_tools,
       do: summary

  defp approval_resolution_summary(%{id: request_id} = fallback) do
    case Mcp.Approvals.get(request_id) do
      %{tool: tool} = row when tool in @inline_approval_tools ->
        fallback
        |> Map.put(:tool, tool)
        |> Map.put(:execution_error, approval_execution_error(row.outcome_json))

      _row ->
        fallback
    end
  end

  defp approval_resolution_summary(summary), do: summary

  defp approval_execution_error(nil), do: nil

  defp approval_execution_error(outcome_json) do
    case Jason.decode(outcome_json) do
      {:ok, %{"ok" => false, "error" => error}} when is_binary(error) -> error
      _ -> nil
    end
  end

  defp approval_resolution_requires_refresh?(%{
         tool: tool,
         status: status,
         execution_ok: true
       })
       when tool in @inline_approval_tools and status in ["executed", :executed],
       do: true

  defp approval_resolution_requires_refresh?(%{
         tool: tool,
         status: status,
         execution_ok: nil
       })
       when tool in @inline_approval_tools and status in ["executed", :executed],
       do: true

  defp approval_resolution_requires_refresh?(%{
         tool: tool,
         status: status,
         execution_ok: false,
         execution_error: error
       })
       when tool in @inline_approval_tools and status in ["executed", :executed],
       do: carddav_outcome_may_have_changed?(error)

  defp approval_resolution_requires_refresh?(_summary), do: false

  defp carddav_outcome_may_have_changed?(error) when is_binary(error) do
    error in [
      ":carddav_batch_possibly_partial",
      ":carddav_batch_outcome_uncertain",
      ":carddav_update_failed"
    ]
  end

  defp carddav_outcome_may_have_changed?(_error), do: false

  defp pluralize(1, singular, _plural), do: singular
  defp pluralize(_count, _singular, plural), do: plural

  defp maybe_limit_selection(keys, :addable), do: Enum.take(keys, @max_enrichment_batch)
  defp maybe_limit_selection(keys, _scope), do: keys

  defp start_confirmation(socket, identity, uid, mode) when mode in [:local_only, :enrich] do
    key = identity_key(identity["id"])

    if is_nil(socket.assigns.busy_identity_id) do
      token = make_ref()
      origin_status = socket.assigns.status
      task_name = {:confirm_identity, token, origin_status, key, mode, identity["id"]}

      {:noreply,
       socket
       |> reset_picker()
       |> cancel_review_task()
       |> assign(
         busy_identity_id: key,
         confirmation_operation: %{
           token: token,
           origin_status: origin_status,
           identity_key: key,
           task_name: task_name
         },
         contact_search_error: nil
       )
       |> restream_identities()
       |> start_async(task_name, fn ->
         chat_activity().confirm_identity(identity["id"], identity["revision"], uid)
       end)}
    else
      {:noreply, socket}
    end
  end

  defp start_contact_enrichment(socket, identity_id, linked?) do
    key = identity_key(identity_id)

    socket
    |> assign(busy_identity_id: key)
    |> restream_identities()
    |> put_flash(
      :info,
      if(linked?,
        do:
          "Contact identity linked locally. Checking the selected CardDAV contact; nothing has been added to Contacts yet.",
        else: "Checking the selected CardDAV contact; nothing has been added yet."
      )
    )
    |> start_async({:prepare_contact_enrichment, key, identity_id, linked?}, fn ->
      contact_enrichment().prepare(identity_id)
    end)
  end

  defp finish_contact_enrichment(socket, _identity_id, linked?, {:ok, :already_present}) do
    socket
    |> put_flash(
      :info,
      if(linked?,
        do:
          "Contact identity linked locally. Its messaging contact point was already present in CardDAV.",
        else: "That messaging contact point is already present in CardDAV."
      )
    )
  end

  defp finish_contact_enrichment(socket, identity_id, linked?, {:ok, effect})
       when is_map(effect) do
    case stage_contact_enrichment(socket, effect, identity_id, linked?) do
      {:ok, socket, disposition} ->
        message =
          case {linked?, disposition} do
            {true, :staged} ->
              "Contact identity linked locally. Review the CardDAV addition; nothing has been added to Contacts yet."

            {true, :existing} ->
              "Contact identity linked locally. The existing CardDAV addition is open for review; nothing has been added yet."

            {false, :staged} ->
              "CardDAV addition staged for review. Nothing has been added yet."

            {false, :existing} ->
              "The existing CardDAV addition is open for review. Nothing has changed."
          end

        put_flash(socket, :info, message)

      {:error, socket} ->
        socket
        |> put_flash(:error, contact_enrichment_error(linked?))
    end
  end

  defp finish_contact_enrichment(socket, _identity_id, linked?, _result) do
    socket
    |> put_flash(:error, contact_enrichment_error(linked?))
  end

  defp stage_contact_enrichment(socket, effect, identity_id, linked?) do
    return_focus =
      if linked?,
        do: nil,
        else: "#contact-identity-enrich-#{identity_dom_key(identity_id)}"

    {:ok, socket, _row, disposition} =
      InlineApproval.stage(
        socket,
        "console.add_contact_messaging_endpoint",
        effect,
        @inline_approval_tools,
        open?: true,
        return_focus: return_focus,
        fallback_focus: "#contact-identity-filter-candidate"
      )

    {:ok, socket, disposition}
  rescue
    _ -> {:error, socket}
  catch
    _, _ -> {:error, socket}
  end

  defp contact_enrichment_error(true) do
    "Contact identity linked locally, but the CardDAV addition could not be prepared. Nothing was added to Contacts."
  end

  defp contact_enrichment_error(false) do
    "The CardDAV addition could not be prepared. Nothing was added to Contacts."
  end

  defp finish_search_error(socket, picker_id, search_ref) do
    if socket.assigns.picker_identity_id == picker_id and
         socket.assigns.contact_search_ref == search_ref do
      socket
      |> cancel_contact_search_timer()
      |> assign(
        contact_searching?: false,
        contact_search_complete?: false,
        contact_search_ref: nil,
        contact_search_task_name: nil,
        contact_search_timer_ref: nil,
        contact_search_source_truncated?: false,
        contact_search_contact_points_incomplete?: false,
        contact_results: [],
        contact_search_error: "CardDAV contact search is unavailable."
      )
    else
      socket
    end
  end

  defp finish_confirmation_failure(socket, token, origin_status, identity_key) do
    case take_confirmation_operation(socket, token, origin_status, identity_key) do
      {:current, socket} ->
        {:noreply,
         socket
         |> restream_identities()
         |> put_flash(
           :error,
           "Could not link that identity. Its revision or CardDAV contact may have changed; refresh and review again."
         )}

      {:other_status, socket} ->
        {:noreply, socket}

      :stale ->
        {:noreply, socket}
    end
  end

  defp take_confirmation_operation(socket, token, origin_status, identity_key) do
    case socket.assigns.confirmation_operation do
      %{token: ^token, origin_status: ^origin_status, identity_key: ^identity_key} ->
        socket =
          socket
          |> cancel_review_task()
          |> assign(busy_identity_id: nil, confirmation_operation: nil)

        if socket.assigns.status == origin_status,
          do: {:current, socket},
          else: {:other_status, load(socket, socket.assigns.status)}

      _stale_operation ->
        :stale
    end
  end

  defp close_picker_and_focus(identity_id) do
    JS.push("close_contact_picker")
    |> JS.focus(to: "#contact-identity-choose-#{identity_dom_key(identity_id)}")
  end

  defp finish_review_issue(socket, generation, issue)
       when issue in [:unavailable, :bounded] do
    if current_review?(socket, generation) do
      identities = socket.assigns.identity_rows

      socket
      |> assign(
        review_loading?: false,
        review_task_name: nil,
        review_issue: issue
      )
      |> stream(:identities, identities, reset: true)
    else
      socket
    end
  end

  defp current_review?(socket, generation) do
    socket.assigns.status == "candidate" and socket.assigns.review_generation == generation
  end

  defp reset_picker(socket) do
    socket
    |> cancel_contact_search_task()
    |> assign(
      picker_identity_id: nil,
      contact_search_form: to_form(%{"query" => ""}, as: :contact_search),
      contact_searching?: false,
      contact_search_complete?: false,
      contact_search_ref: nil,
      contact_search_task_name: nil,
      contact_search_timer_ref: nil,
      contact_search_source_truncated?: false,
      contact_search_contact_points_incomplete?: false,
      contact_results: [],
      contact_search_error: nil
    )
  end

  defp cancel_review_task(%{assigns: %{review_task_name: task_name}} = socket)
       when not is_nil(task_name) do
    socket
    |> cancel_async(task_name)
    |> assign(
      review_task_name: nil,
      review_generation: socket.assigns.review_generation + 1,
      review_loading?: false
    )
  end

  defp cancel_review_task(socket), do: socket

  defp cancel_contact_search_task(%{assigns: %{contact_search_task_name: task_name}} = socket)
       when not is_nil(task_name) do
    socket
    |> cancel_async(task_name)
    |> cancel_contact_search_timer()
    |> assign(contact_search_task_name: nil, contact_search_timer_ref: nil)
  end

  defp cancel_contact_search_task(socket), do: socket

  defp cancel_contact_search_timer(%{assigns: %{contact_search_timer_ref: timer_ref}} = socket)
       when is_reference(timer_ref) do
    Process.cancel_timer(timer_ref)
    socket
  end

  defp cancel_contact_search_timer(socket), do: socket

  defp restream_identities(socket) do
    stream(socket, :identities, socket.assigns.identity_rows, reset: true)
  end

  defp picker_identity(%Phoenix.LiveView.Socket{} = socket) do
    picker_identity(socket.assigns)
  end

  defp picker_identity(assigns) when is_map(assigns),
    do: Map.get(assigns.identities_by_id, assigns.picker_identity_id)

  defp identity_row(socket, id),
    do: Map.get(socket.assigns.identities_by_id, identity_key(id))

  defp identity_dom_id(identity),
    do: "contact-identity-candidate-#{identity_dom_key(identity["id"])}"

  defp identity_dom_key(id) do
    id
    |> identity_key()
    |> String.replace(~r/[^A-Za-z0-9_-]/u, "-")
  end

  defp identity_key(id) when is_binary(id), do: id
  defp identity_key(id) when is_integer(id), do: Integer.to_string(id)
  defp identity_key(id), do: to_string(id)

  defp normalize_status(status) when status in @statuses, do: status
  defp normalize_status(_status), do: "candidate"

  defp status_path("candidate"), do: "/crm/identities"
  defp status_path(status), do: "/crm/identities?status=#{status}"

  defp status_label("candidate"), do: "candidate"
  defp status_label("confirmed"), do: "confirmed"
  defp status_label("ignored"), do: "ignored"

  defp status_pill("confirmed"), do: "tc-pill-ok"
  defp status_pill("candidate"), do: "tc-pill-idle"
  defp status_pill(_status), do: "tc-pill-off"

  defp empty_state("candidate"), do: "no contact identities need review"
  defp empty_state("confirmed"), do: "no contact identities are confirmed"
  defp empty_state("ignored"), do: "no contact identities are ignored"

  defp suggestion_status_copy(true, _issue),
    do: "Checking CardDAV for conservative exact-match suggestions…"

  defp suggestion_status_copy(false, :unavailable),
    do: "Automatic suggestions couldn't be loaded. Retry or choose a contact manually."

  defp suggestion_status_copy(false, :bounded),
    do:
      "Automatic suggestions were skipped because the CardDAV directory exceeded its safety bound. Manual contact search remains available."

  defp suggestion_status_copy(false, :incomplete),
    do:
      "Some automatic suggestions were skipped because contact-point evidence was incomplete. Manual contact search remains available."

  defp suggestion_status_copy(false, :stale),
    do:
      "Contacts changed after this review. Refresh suggestions before linking more identities; the current identity rows remain available."

  defp suggestion_status_copy(false, _issue), do: ""

  defp card_review_issue(%{"status" => "candidate"}, issue)
       when issue in [:unavailable, :bounded],
       do: issue

  defp card_review_issue(%{"match_state" => "incomplete"}, _issue), do: :incomplete
  defp card_review_issue(_identity, _issue), do: nil

  defp missing_contact_copy("candidate", true, _issue),
    do: "Checking for a unique exact contact match."

  defp missing_contact_copy("candidate", _loading?, issue)
       when issue in [:unavailable, :bounded, :incomplete],
       do: "Not checked. Choose a contact manually or ignore."

  defp missing_contact_copy("candidate", loading?, issue) do
    case match_state(%{}, loading?, issue) do
      "ambiguous" ->
        "Exact evidence matches more than one contact. Choose one manually or ignore."

      _ ->
        "No unique exact suggestion. Choose one manually or ignore this identity."
    end
  end

  defp missing_contact_copy("ignored", _loading?, _issue),
    do: "This identity remains ignored across bridge replays."

  defp missing_contact_copy(_status, _loading?, _issue),
    do: "No linked CardDAV contact."

  defp table_match_copy(%{"status" => "candidate"} = identity, loading?, issue) do
    case match_state(identity, loading?, issue) do
      "checking" ->
        "Checking for a unique exact suggestion."

      "ambiguous" ->
        "ambiguous — exact evidence matches more than one contact"

      state when state in ["not-checked", "incomplete"] ->
        "not checked — choose a contact manually"

      "none" ->
        "No unique exact suggestion."

      _state ->
        missing_contact_copy("candidate", loading?, issue)
    end
  end

  defp table_match_copy(identity, loading?, issue),
    do: missing_contact_copy(identity["status"], loading?, issue)

  defp identity_title(identity) do
    identity["display_name"] || identity["username"] || identity["phone_e164"] ||
      identity["email"] || "Unnamed external identity"
  end

  defp network_label(network) when is_binary(network) and network != "" do
    case String.downcase(network) do
      "whatsapp" -> "WhatsApp"
      "signal" -> "Signal"
      "telegram" -> "Telegram"
      _other -> String.capitalize(network)
    end
  end

  defp network_label(_network), do: "Unknown network"

  defp preferred_search_query(identity) do
    identity["phone_e164"] || identity["email"] || identity["username"] ||
      identity["display_name"] || ""
  end

  defp contact_search_timeout_ms do
    case Application.get_env(
           :mcp_web,
           :crm_contact_search_timeout_ms,
           @default_search_timeout_ms
         ) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @default_search_timeout_ms
    end
  end

  defp suggested_contact(identity) do
    case identity["suggested_contact"] do
      contact when is_map(contact) -> contact
      _ -> %{}
    end
  end

  defp suggested_contact_uid(%{"status" => "ignored"}), do: nil
  defp suggested_contact_uid(%{"match_state" => "incomplete"}), do: nil

  defp suggested_contact_uid(identity) do
    suggested_contact(identity)["uid"] || identity["contact_uid"]
  end

  defp suggested_contact_name(identity) do
    suggested_contact(identity)["name"] || identity["contact"] || identity["contact_name"]
  end

  defp activity_line(identity) do
    case {identity["first_activity_on"], identity["last_activity_on"]} do
      {nil, nil} -> "—"
      {first, last} when first == last -> safe(first)
      {first, last} -> "#{safe(first || "—")} – #{safe(last || "—")}"
    end
  end

  defp format_count(count) when is_integer(count), do: Integer.to_string(count)
  defp format_count(_count), do: "—"

  defp match_basis_labels(values, network) when is_list(values) do
    labels =
      values
      |> Enum.filter(&is_binary/1)
      |> Enum.take(3)
      |> Enum.map(&match_basis_label(&1, network))
      |> Enum.uniq()

    if labels == [], do: ["exact match"], else: labels
  end

  defp match_basis_labels(value, network) when is_binary(value),
    do: [match_basis_label(value, network)]

  defp match_basis_labels(_value, _network), do: ["exact match"]

  defp match_basis_label(value, network) do
    case String.replace(value, "_", " ") do
      "phone" -> "phone exact"
      "exact phone" -> "phone exact"
      "email" -> "email exact"
      "exact email" -> "email exact"
      "messaging username" -> "#{network_label(network)} username exact"
      "username" -> "#{network_label(network)} username exact"
      _other -> "exact match"
    end
  end

  defp match_basis_data(values) when is_list(values) do
    values
    |> Enum.filter(&is_binary/1)
    |> Enum.take(3)
    |> Enum.map_join("+", &safe/1)
  end

  defp match_basis_data(value) when is_binary(value), do: safe(value)
  defp match_basis_data(_value), do: "none"

  defp match_state(%{"status" => status}, _loading?, _issue)
       when status in ~w(confirmed ignored),
       do: "not_applicable"

  defp match_state(_identity, true, _issue), do: "checking"

  defp match_state(%{"match_state" => "incomplete"}, _loading?, _issue), do: "incomplete"

  defp match_state(_identity, _loading?, issue)
       when issue in [:unavailable, :bounded],
       do: "not-checked"

  defp match_state(%{"match_state" => state}, _loading?, _issue)
       when state in ~w(unique ambiguous none),
       do: state

  defp match_state(identity, _loading?, _issue) do
    if present?(suggested_contact_uid(identity)), do: "unique", else: "none"
  end

  defp identity_has_profile_hint?(identity) do
    Enum.any?(~w(phone_e164 email username), &present?(identity[&1]))
  end

  defp contact_detail(contact) do
    identifiers =
      [contact["phones"], contact["emails"], contact["impps"], contact["social_profiles"]]
      |> Enum.flat_map(&identifier_values/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(3)

    Enum.map_join(identifiers, " · ", &safe/1)
  end

  defp identifier_values(values) when is_list(values),
    do: Enum.flat_map(values, &identifier_values/1)

  defp identifier_values(value) when is_binary(value), do: [value]

  defp identifier_values(value) when is_map(value) do
    [value["value"] || value["uri"] || value["username"] || value["number"] || value["address"]]
    |> Enum.reject(&is_nil/1)
  end

  defp identifier_values(_value), do: []

  defp parse_index(index) when is_integer(index) and index >= 0 and index < @search_limit,
    do: {:ok, index}

  defp parse_index(index) when is_binary(index) and byte_size(index) <= 2 do
    case Integer.parse(index) do
      {parsed, ""} when parsed >= 0 and parsed < @search_limit -> {:ok, parsed}
      _ -> :error
    end
  end

  defp parse_index(_index), do: :error

  defp enrichable_identity?(identity) when is_map(identity) do
    case identity["network"] |> to_string() |> String.downcase() do
      "whatsapp" ->
        present?(identity["phone_e164"])

      network when network in ~w(signal telegram) ->
        present?(identity["username"]) or present?(identity["phone_e164"])

      _other ->
        false
    end
  end

  defp enrichable_identity?(_identity), do: false

  defp inline_resolution_message(%{status: status, execution_ok: true})
       when status in ["executed", :executed] do
    "CardDAV addition completed in another Console tab. The local CRM link remains confirmed."
  end

  defp inline_resolution_message(%{status: status, execution_ok: false})
       when status in ["executed", :executed] do
    "CardDAV addition did not report success in another Console tab, and its final remote state is not confirmed here. Check the contact before trying again; the local CRM link remains confirmed."
  end

  defp inline_resolution_message(%{status: status, execution_ok: nil})
       when status in ["executed", :executed] do
    "CardDAV addition is no longer pending, but its outcome is not confirmed here. Check Approvals before trying again; the local CRM link remains confirmed."
  end

  defp inline_resolution_message(%{status: status}) when status in ["denied", :denied] do
    "CardDAV addition was discarded in another Console tab. The local CRM link remains confirmed."
  end

  defp inline_resolution_message(_summary) do
    "CardDAV addition is no longer pending. The local CRM link remains confirmed."
  end

  defp inline_resolution_level(%{status: status, execution_ok: true})
       when status in ["executed", :executed],
       do: :info

  defp inline_resolution_level(%{status: status}) when status in ["denied", :denied],
    do: :info

  defp inline_resolution_level(_summary), do: :error

  defp present?(value), do: is_binary(value) and value != ""

  defp chat_activity do
    Application.get_env(:mcp_web, :crm_chat_activity_module, ChatActivity)
  end

  defp contact_enrichment do
    Application.get_env(
      :mcp_web,
      :crm_contact_enrichment_module,
      Mcp.Crm.ContactEnrichment
    )
  end

  defp safe(value), do: ApprovalComponents.safe_display_text(value)
end
