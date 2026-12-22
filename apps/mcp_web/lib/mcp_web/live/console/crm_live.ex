defmodule McpWeb.Console.CrmLive do
  @moduledoc """
  Owner-only CRM workspace over CardDAV contact identity and local relationship data.

  CardDAV stays authoritative for contact points. Interactions, notes, tags,
  cadence, and confirmed metadata-only chat activity remain local CRM state.
  """

  use McpWeb, :live_view

  import McpWeb.Console.Components

  alias Mcp.Crm
  alias Mcp.Crm.Workspace
  alias McpWeb.Console.ApprovalComponents
  alias Phoenix.LiveView.JS

  @contact_limit 100
  @interaction_limit 20
  @note_limit 20
  @chat_limit 20
  @max_filter_bytes 200
  @editor_names %{
    "interaction" => :interaction,
    "note" => :note,
    "tag" => :tag,
    "cadence" => :cadence
  }

  @impl true
  def mount(_params, _session, socket) do
    contact_key_salt = :crypto.strong_rand_bytes(32)
    local_page = safe_list_contacts()
    contacts = decorate_contacts(local_page.contacts, contact_key_salt)

    socket =
      socket
      |> assign(
        page_title: "CRM",
        stats: safe_stats(),
        directory_rows: contacts,
        contact_key_salt: contact_key_salt,
        contacts_by_key: Map.new(contacts, &{&1["_key"], &1}),
        visible_contact_count: length(contacts),
        directory_total: local_page.total,
        directory_total_lower_bound: local_page.total || length(contacts),
        directory_offset: 0,
        directory_limit: @contact_limit,
        directory_bounded_truncated?: false,
        directory_loading?: false,
        directory_task: nil,
        directory_request_kind: :idle,
        directory_error: local_page.error,
        directory_source: :not_requested,
        directory_truncated?: local_page.truncated,
        directory_generation: 0,
        max_filter_bytes: @max_filter_bytes,
        filter_form: to_form(%{"query" => "", "source" => "crm"}, as: :contact_filter),
        filter_query: "",
        directory_source_filter: :crm,
        filter_error: nil,
        selected_contact_key: nil,
        selected_contact: nil,
        selected_profile: nil,
        selected_profile_state: :idle,
        selected_profile_generation: 0,
        selected_profile_task: nil,
        active_editor: nil,
        contact_points_state: :idle,
        contact_points_generation: 0,
        contact_points_task: nil,
        interaction_kinds: crm().kinds(),
        interaction_form: interaction_form(),
        interaction_error: nil,
        note_form: note_form(),
        note_error: nil,
        tag_form: tag_form(),
        tag_error: nil,
        cadence_form: cadence_form(nil),
        cadence_error: nil
      )
      |> stream_configure(:contacts, dom_id: &"crm-contact-#{&1["_key"]}")
      |> stream_configure(:contact_points, dom_id: &"crm-contact-point-#{&1["_id"]}")
      |> stream_configure(:notes, dom_id: &"crm-note-#{&1["id"]}")
      |> stream_configure(:interactions, dom_id: &"crm-interaction-#{&1["id"]}")
      |> stream_configure(:chat_activity, dom_id: &"crm-chat-day-#{&1["_id"]}")
      |> stream(:contacts, contacts)
      |> stream(:contact_points, [])
      |> stream(:notes, [])
      |> stream(:interactions, [])
      |> stream(:chat_activity, [])

    {:ok, maybe_load_directory(socket)}
  end

  @impl true
  def handle_event("filter_contacts", %{"contact_filter" => params}, socket)
      when is_map(params) do
    query = Map.get(params, "query", "")
    source = Map.get(params, "source", Atom.to_string(socket.assigns.directory_source_filter))

    with true <- is_binary(query),
         {:ok, source} <- directory_source(source) do
      query = String.trim(query)

      cond do
        byte_size(query) > @max_filter_bytes or not String.valid?(query) ->
          {:noreply,
           assign(socket,
             filter_form: to_form(%{"query" => query}, as: :contact_filter),
             filter_error: "Enter a shorter valid search."
           )}

        true ->
          {:noreply,
           socket
           |> assign(
             filter_form:
               to_form(%{"query" => query, "source" => Atom.to_string(source)},
                 as: :contact_filter
               ),
             filter_query: query,
             directory_source_filter: source,
             filter_error: nil,
             directory_offset: 0
           )
           |> prepare_directory_request()
           |> start_directory_load(:replace)}
      end
    else
      _ ->
        {:noreply,
         assign(socket,
           filter_error: "Choose All, In CRM, or In CardDAV."
         )}
    end
  end

  def handle_event("filter_contacts", _params, socket), do: {:noreply, socket}

  def handle_event("filter_source", %{"source" => source}, socket) do
    case directory_source(source) do
      {:ok, source} when source != socket.assigns.directory_source_filter ->
        {:noreply,
         socket
         |> assign(
           filter_form:
             to_form(
               %{
                 "query" => socket.assigns.filter_query,
                 "source" => Atom.to_string(source)
               },
               as: :contact_filter
             ),
           directory_source_filter: source,
           filter_error: nil,
           directory_offset: 0
         )
         |> prepare_directory_request()
         |> start_directory_load(:replace)}

      {:ok, _same_source} ->
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, assign(socket, filter_error: "Choose All, In CRM, or In CardDAV.")}
    end
  end

  def handle_event("filter_source", _params, socket), do: {:noreply, socket}

  def handle_event("refresh_directory", _params, socket) do
    if socket.assigns.directory_loading? do
      {:noreply, socket}
    else
      {:noreply, start_directory_load(socket, :refresh)}
    end
  end

  def handle_event("previous_contacts", _params, socket) do
    if socket.assigns.directory_loading? or socket.assigns.directory_offset == 0 do
      {:noreply, socket}
    else
      offset = max(0, socket.assigns.directory_offset - socket.assigns.directory_limit)

      {:noreply,
       socket
       |> assign(directory_offset: offset)
       |> prepare_directory_request()
       |> start_directory_load(:replace)}
    end
  end

  def handle_event("next_contacts", _params, socket) do
    if socket.assigns.directory_loading? or not socket.assigns.directory_truncated? do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(
         directory_offset: socket.assigns.directory_offset + socket.assigns.directory_limit
       )
       |> prepare_directory_request()
       |> start_directory_load(:replace)}
    end
  end

  def handle_event("select_contact", %{"key" => key}, socket) when is_binary(key) do
    case Map.get(socket.assigns.contacts_by_key, key) do
      nil ->
        {:noreply, put_flash(socket, :error, "That contact is no longer available.")}

      contact ->
        {:noreply, socket |> reset_editor_state() |> select_contact(contact)}
    end
  end

  def handle_event("select_contact", _params, socket), do: {:noreply, socket}

  def handle_event("close_contact", _params, socket) do
    {:noreply, socket |> reset_editor_state() |> clear_selected_contact()}
  end

  def handle_event("show_editor", %{"editor" => editor}, socket) do
    with {:ok, active_editor} <- Map.fetch(@editor_names, editor),
         {:ok, _contact} <- selected_contact(socket) do
      if socket.assigns.active_editor == active_editor do
        {:noreply, reset_editor_state(socket)}
      else
        {:noreply,
         socket
         |> reset_editor_state()
         |> assign(active_editor: active_editor)}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("show_editor", _params, socket), do: {:noreply, socket}

  def handle_event("close_editor", _params, socket) do
    {:noreply, reset_editor_state(socket)}
  end

  def handle_event("retry_contact_points", _params, socket) do
    case socket.assigns.selected_contact do
      %{} = contact -> {:noreply, start_contact_points(socket, contact)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("save_interaction", %{"interaction" => params}, socket)
      when is_map(params) do
    with {:ok, contact} <- selected_contact(socket),
         {:ok, result} <-
           safe_crm_call(fn ->
             crm().log_interaction(%{
               contact_uid: contact["contact_uid"],
               contact_name: write_contact_name(contact),
               kind: params["kind"],
               summary: params["summary"],
               occurred_on: blank_to_nil(params["occurred_on"])
             })
           end) do
      _ = result

      {:noreply,
       socket
       |> assign(
         active_editor: nil,
         interaction_form: interaction_form(),
         interaction_error: nil
       )
       |> refresh_selected()
       |> put_flash(:info, "Interaction recorded locally.")}
    else
      _ ->
        {:noreply,
         assign(socket,
           active_editor: :interaction,
           interaction_form: to_form(params, as: :interaction),
           interaction_error: "Could not record the interaction. Check the fields and try again."
         )}
    end
  end

  def handle_event("save_interaction", _params, socket), do: {:noreply, socket}

  def handle_event("save_note", %{"note" => params}, socket) when is_map(params) do
    with {:ok, contact} <- selected_contact(socket),
         {:ok, result} <-
           safe_crm_call(fn ->
             crm().add_note(%{
               contact_uid: contact["contact_uid"],
               contact_name: write_contact_name(contact),
               body: params["body"],
               pinned: checked?(params["pinned"])
             })
           end) do
      _ = result

      {:noreply,
       socket
       |> assign(active_editor: nil, note_form: note_form(), note_error: nil)
       |> refresh_selected()
       |> put_flash(:info, "Note added locally.")}
    else
      _ ->
        {:noreply,
         assign(socket,
           active_editor: :note,
           note_form: to_form(params, as: :note),
           note_error: "Could not add the note. Check the fields and try again."
         )}
    end
  end

  def handle_event("save_note", _params, socket), do: {:noreply, socket}

  def handle_event("save_tag", %{"tag" => params}, socket) when is_map(params) do
    with {:ok, contact} <- selected_contact(socket),
         {:ok, result} <-
           safe_crm_call(fn ->
             crm().tag_contact(%{
               contact_uid: contact["contact_uid"],
               contact_name: write_contact_name(contact),
               tag: params["value"]
             })
           end) do
      _ = result

      {:noreply,
       socket
       |> assign(active_editor: nil, tag_form: tag_form(), tag_error: nil)
       |> refresh_selected()
       |> put_flash(:info, "Tag added locally.")}
    else
      _ ->
        {:noreply,
         assign(socket,
           active_editor: :tag,
           tag_form: to_form(params, as: :tag),
           tag_error: "Could not add that tag."
         )}
    end
  end

  def handle_event("save_tag", _params, socket), do: {:noreply, socket}

  def handle_event("save_cadence", %{"cadence" => params}, socket) when is_map(params) do
    with {:ok, contact} <- selected_contact(socket),
         {:ok, interval} <- parse_positive_integer(params["interval_days"]),
         {:ok, result} <-
           safe_crm_call(fn ->
             crm().set_cadence(%{
               contact_uid: contact["contact_uid"],
               contact_name: write_contact_name(contact),
               interval_days: interval,
               snoozed_until: blank_to_nil(params["snoozed_until"])
             })
           end) do
      _ = result

      {:noreply,
       socket
       |> assign(active_editor: nil, cadence_error: nil)
       |> refresh_selected()
       |> put_flash(:info, "Keep-in-touch cadence updated locally.")}
    else
      _ ->
        {:noreply,
         assign(socket,
           active_editor: :cadence,
           cadence_form: to_form(params, as: :cadence),
           cadence_error: "Could not update the cadence. Use a valid day interval and date."
         )}
    end
  end

  def handle_event("save_cadence", _params, socket), do: {:noreply, socket}

  def handle_event("clear_cadence", _params, socket) do
    with {:ok, contact} <- selected_contact(socket),
         {:ok, result} <-
           safe_crm_call(fn -> crm().clear_cadence(contact["contact_uid"]) end) do
      _ = result

      {:noreply,
       socket
       |> assign(active_editor: nil, cadence_error: nil)
       |> refresh_selected()
       |> put_flash(:info, "Keep-in-touch cadence cleared.")}
    else
      _ ->
        {:noreply,
         assign(socket,
           active_editor: :cadence,
           cadence_error: "Could not clear the cadence."
         )}
    end
  end

  @impl true
  def handle_async(
        {:load_crm_directory, generation} = task_name,
        {:ok, {:ok, result}},
        socket
      )
      when is_map(result) do
    if generation == socket.assigns.directory_generation and
         socket.assigns.directory_task == task_name do
      contacts =
        decorate_contacts(Map.get(result, :contacts, []), socket.assigns.contact_key_salt)

      {:noreply,
       socket
       |> clear_directory_task(task_name)
       |> assign(
         directory_rows: contacts,
         contacts_by_key: Map.new(contacts, &{&1["_key"], &1}),
         directory_total: Map.get(result, :total),
         directory_total_lower_bound: Map.get(result, :total_lower_bound, length(contacts)),
         directory_offset: Map.get(result, :offset, socket.assigns.directory_offset),
         directory_limit: Map.get(result, :limit, socket.assigns.directory_limit),
         directory_bounded_truncated?: Map.get(result, :bounded_truncated, false),
         directory_loading?: false,
         directory_request_kind: :idle,
         directory_error: Map.get(result, :error),
         directory_source: Map.get(result, :carddav, :unavailable),
         directory_source_filter:
           Map.get(result, :source, socket.assigns.directory_source_filter),
         directory_truncated?: Map.get(result, :truncated, false)
       )
       |> reconcile_selected_contact()
       |> restream_contacts()}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:load_crm_directory, generation} = task_name, _result, socket) do
    if generation == socket.assigns.directory_generation and
         socket.assigns.directory_task == task_name do
      request_kind = socket.assigns.directory_request_kind
      socket = socket |> clear_directory_task(task_name) |> assign(directory_loading?: false)

      if request_kind in [:initial, :refresh] and
           socket.assigns.directory_rows != [] do
        local_only? = socket.assigns.directory_source_filter == :crm

        socket =
          assign(socket,
            directory_error:
              if(local_only?, do: "workspace_unavailable", else: "directory_refresh_failed"),
            directory_request_kind: :idle,
            directory_source:
              cond do
                local_only? -> :local_unavailable
                request_kind == :refresh -> :stale
                true -> :unavailable
              end
          )

        {:noreply,
         if(request_kind == :refresh and not local_only?,
           do: mark_contact_points_unavailable(socket),
           else: socket
         )}
      else
        {:noreply,
         assign(socket,
           directory_error: "workspace_unavailable",
           directory_source: :local_unavailable,
           directory_request_kind: :idle
         )}
      end
    else
      {:noreply, clear_directory_task(socket, task_name)}
    end
  end

  def handle_async(
        {:load_contact_profile, key, generation} = task_name,
        {:ok, {:ok, profile}},
        socket
      )
      when is_map(profile) do
    if current_profile_task?(socket, key, generation, task_name) do
      contact = merge_profile(socket.assigns.selected_contact, profile)
      rows = replace_directory_contact(socket.assigns.directory_rows, contact)

      {:noreply,
       socket
       |> clear_profile_task(task_name)
       |> assign(
         directory_rows: rows,
         contacts_by_key: Map.new(rows, &{&1["_key"], &1}),
         selected_contact: contact,
         selected_profile: profile,
         selected_profile_state: :available,
         cadence_form: cadence_form(profile)
       )
       |> stream_profile(profile)
       |> restream_contacts()}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:load_contact_profile, key, generation} = task_name,
        {:ok, :not_tracked},
        socket
      ) do
    if current_profile_task?(socket, key, generation, task_name) do
      contact = Map.put(socket.assigns.selected_contact, "tracked", false)
      rows = replace_directory_contact(socket.assigns.directory_rows, contact)

      {:noreply,
       socket
       |> clear_profile_task(task_name)
       |> assign(
         directory_rows: rows,
         contacts_by_key: Map.new(rows, &{&1["_key"], &1}),
         selected_contact: contact,
         selected_profile: nil,
         selected_profile_state: :not_tracked,
         cadence_form: cadence_form(nil)
       )
       |> stream_profile(nil)
       |> restream_contacts()}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:load_contact_profile, key, generation} = task_name, _result, socket) do
    if current_profile_task?(socket, key, generation, task_name) do
      {:noreply,
       socket
       |> clear_profile_task(task_name)
       |> assign(
         selected_profile: nil,
         selected_profile_state: :unavailable,
         active_editor: nil,
         cadence_form: cadence_form(nil)
       )
       |> stream_profile(nil)}
    else
      {:noreply, clear_profile_task(socket, task_name)}
    end
  end

  def handle_async(
        {:load_contact_points, key, generation} = task_name,
        {:ok, {:ok, points}},
        socket
      )
      when is_map(points) do
    if socket.assigns.selected_contact_key == key and
         socket.assigns.contact_points_generation == generation and
         socket.assigns.contact_points_task == task_name do
      contact =
        socket.assigns.selected_contact
        |> Map.merge(points)
        |> Map.put("carddav_fields_loaded", true)

      {:noreply,
       socket
       |> clear_contact_points_task(task_name)
       |> assign(selected_contact: contact, contact_points_state: :available)
       |> stream(
         :contact_points,
         contact_point_rows(contact, socket.assigns.contact_key_salt),
         reset: true
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:load_contact_points, key, generation} = task_name,
        {:ok, {:error, "contact_not_found"}},
        socket
      ) do
    if socket.assigns.selected_contact_key == key and
         socket.assigns.contact_points_generation == generation and
         socket.assigns.contact_points_task == task_name do
      {:noreply,
       socket
       |> clear_contact_points_task(task_name)
       |> assign(contact_points_state: :missing)
       |> stream(:contact_points, [], reset: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:load_contact_points, key, generation} = task_name,
        {:ok, {:error, "contact_directory_bounded"}},
        socket
      ) do
    if socket.assigns.selected_contact_key == key and
         socket.assigns.contact_points_generation == generation and
         socket.assigns.contact_points_task == task_name do
      {:noreply,
       socket
       |> clear_contact_points_task(task_name)
       |> assign(contact_points_state: :bounded)
       |> stream(:contact_points, [], reset: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:load_contact_points, key, generation} = task_name, _result, socket) do
    if socket.assigns.selected_contact_key == key and
         socket.assigns.contact_points_generation == generation and
         socket.assigns.contact_points_task == task_name do
      {:noreply,
       socket
       |> clear_contact_points_task(task_name)
       |> assign(contact_points_state: :unavailable)
       |> stream(:contact_points, [], reset: true)}
    else
      {:noreply, clear_contact_points_task(socket, task_name)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:crm} path="~/crm" flash={@flash}>
      <.prompt path="~/crm" cmd="crm contacts --workspace" />

      <.cmd_note>
        CardDAV owns contact identity and contact points · CRM stores local relationship data ·
        confirmed chat activity is metadata only · no message content is available here
      </.cmd_note>

      <nav id="crm-subnav" class="flex flex-wrap gap-2 mb-5" aria-label="CRM">
        <.link
          id="crm-subnav-contacts"
          navigate="/crm"
          class="tc-btn tc-btn-sm tc-btn-primary"
          aria-current="page"
        >
          Contacts
        </.link>
        <.link
          id="crm-subnav-identities"
          navigate="/crm/identities"
          class="tc-btn tc-btn-sm tc-btn-ghost"
        >
          Identity matching
          <span :if={identity_candidates(@stats) > 0} class="tc-pill tc-pill-idle">
            {identity_candidates(@stats)}
          </span>
        </.link>
      </nav>

      <div class="tc-statgrid grid grid-cols-1 sm:grid-cols-3 mb-6">
        <.stat
          label="TRACKED CONTACTS"
          value={format_stat(@stats["tracked_contacts"])}
          sub="with local CRM state"
        />
        <.stat
          label="KEEP IN TOUCH"
          value={overdue_stat(@stats)}
          sub="currently due"
          tone={if(positive?(@stats["overdue_keep_in_touch"]), do: "amber")}
        />
        <.stat
          label="IDENTITY REVIEW"
          value={candidate_stat(@stats)}
          sub="external identities awaiting a decision"
          tone={if(identity_candidates(@stats) > 0, do: "amber")}
        />
      </div>

      <div class="tc-crm-workspace">
        <section class="tc-card tc-crm-index" aria-labelledby="crm-contact-index-title">
          <div class="tc-crm-panel-head">
            <div>
              <div class="tc-row-head">CONTACT DIRECTORY</div>
              <h2 id="crm-contact-index-title" class="tc-crm-panel-title">Contacts</h2>
              <p
                id="crm-directory-status"
                class="tc-note"
                role="status"
                aria-live="polite"
                aria-atomic="true"
              >
                {directory_copy(
                  @directory_source_filter,
                  @directory_source,
                  @directory_loading?,
                  @directory_bounded_truncated?,
                  @directory_total,
                  @directory_total_lower_bound
                )}
              </p>
            </div>
            <button
              id="crm-directory-refresh"
              type="button"
              class="tc-btn tc-btn-sm tc-btn-ghost"
              phx-click="refresh_directory"
              disabled={@directory_loading?}
            >
              {if @directory_loading?, do: "loading…", else: "refresh"}
            </button>
          </div>

          <.form
            for={@filter_form}
            id="crm-contact-filter-form"
            phx-submit="filter_contacts"
            class="tc-filterbar tc-crm-filter"
          >
            <fieldset
              id="crm-source-filter"
              class="tc-crm-source-filter"
              aria-label="Contact source"
            >
              <legend class="sr-only">Contact source</legend>
              <label :for={{label, value} <- directory_source_options()}>
                <input
                  type="radio"
                  name="contact_filter[source]"
                  value={value}
                  checked={directory_source_selected?(@directory_source_filter, value)}
                  phx-click="filter_source"
                  phx-value-source={value}
                />
                <span>{label}</span>
              </label>
            </fieldset>
            <div class="tc-crm-search-row">
              <div class="tc-field">
                <span class="sigil">/</span>
                <.input
                  field={@filter_form[:query]}
                  id="crm-contact-filter"
                  type="search"
                  placeholder="name, email, phone, tag"
                  aria-label="Filter contacts"
                  autocomplete="off"
                  maxlength={@max_filter_bytes}
                />
              </div>
              <button
                id="crm-contact-filter-submit"
                type="submit"
                class="tc-btn tc-btn-sm tc-btn-ghost"
              >
                search
              </button>
            </div>
          </.form>

          <div
            :if={
              @filter_error || @directory_loading? ||
                @directory_error in [
                  "contact_directory_unavailable",
                  "workspace_unavailable",
                  "directory_refresh_failed"
                ]
            }
            id="crm-directory-notices"
            class="tc-crm-notices"
          >
            <p
              :if={@filter_error}
              id="crm-contact-filter-error"
              class="tc-crm-notice tc-crm-notice-error"
              role="alert"
            >
              {@filter_error}
            </p>
            <p
              :if={@directory_loading?}
              id="crm-directory-loading"
              class="tc-crm-notice tc-crm-notice-loading"
            >
              <span class="tc-crm-notice-dot" aria-hidden="true"></span>
              {directory_loading_copy(@directory_source_filter)}
            </p>
            <p
              :if={@directory_error == "contact_directory_unavailable"}
              id="crm-directory-error"
              class="tc-crm-notice tc-crm-notice-warning"
            >
              {directory_unavailable_copy(@directory_source_filter)}
            </p>
            <p
              :if={@directory_error == "workspace_unavailable"}
              id="crm-workspace-error"
              class="tc-crm-notice tc-crm-notice-error"
              role="alert"
            >
              Local CRM storage is unavailable. Contact totals and relationship entries cannot be shown.
            </p>
            <p
              :if={@directory_error == "directory_refresh_failed"}
              id="crm-directory-refresh-error"
              class="tc-crm-notice tc-crm-notice-error"
              role="alert"
            >
              Directory refresh failed. Showing the previous results.
            </p>
          </div>
          <p
            :if={
              !@directory_loading? and @visible_contact_count == 0 and
                @directory_error != "contact_directory_unavailable"
            }
            id="crm-contact-empty"
            class="tc-empty"
          >
            ∅ {directory_empty_copy(
              @filter_query,
              @directory_bounded_truncated?,
              @directory_source,
              @directory_source_filter
            )}
          </p>

          <div
            id="crm-contact-list"
            class="tc-crm-contact-list"
            phx-update="stream"
            role="list"
            aria-label="CRM contacts"
          >
            <div
              :for={{dom_id, contact} <- @streams.contacts}
              id={dom_id}
              role="listitem"
            >
              <button
                id={"#{dom_id}-select"}
                type="button"
                class={[
                  "tc-crm-contact-row",
                  @selected_contact_key == contact["_key"] && "is-active"
                ]}
                phx-click="select_contact"
                phx-value-key={contact["_key"]}
                aria-current={if(@selected_contact_key == contact["_key"], do: "true")}
              >
                <span class="tc-crm-contact-copy">
                  <strong><bdi dir="auto">{safe(contact["name"] || "Unnamed contact")}</bdi></strong>
                  <span><bdi dir="auto">{safe(contact_summary(contact))}</bdi></span>
                </span>
                <span class={[
                  "tc-pill",
                  tracking_tone(contact)
                ]}>
                  {tracking_label(contact)}
                </span>
              </button>
            </div>
          </div>

          <div
            :if={
              !@directory_loading? and
                not (@directory_error == "contact_directory_unavailable" and
                       @visible_contact_count == 0)
            }
            id="crm-directory-pagination"
            class="tc-crm-pagination"
          >
            <p id="crm-directory-page" class="tc-note">
              {directory_page_copy(
                @directory_offset,
                @visible_contact_count,
                @directory_total,
                @directory_total_lower_bound,
                @directory_bounded_truncated?
              )}
            </p>
            <div class="flex items-center gap-2">
              <button
                id="crm-directory-prev"
                type="button"
                class="tc-btn tc-btn-sm tc-btn-ghost"
                phx-click="previous_contacts"
                disabled={@directory_offset == 0}
              >
                previous
              </button>
              <button
                id="crm-directory-next"
                type="button"
                class="tc-btn tc-btn-sm tc-btn-ghost"
                phx-click="next_contacts"
                disabled={not @directory_truncated?}
              >
                next
              </button>
            </div>
          </div>
        </section>

        <section class="tc-card tc-crm-detail" aria-labelledby="crm-contact-detail-title">
          <div
            :if={is_nil(@selected_contact)}
            id="crm-contact-detail-empty"
            class="tc-crm-detail-empty"
          >
            <span class="tc-row-head">CONTACT DETAIL</span>
            <h2 id="crm-contact-detail-title" class="tc-crm-panel-title">Choose a contact</h2>
            <p class="tc-note">
              Contact points come from CardDAV. Relationship notes, interactions, tags, cadence,
              and confirmed chat-day aggregates come from the local CRM.
            </p>
          </div>

          <div :if={@selected_contact} id="crm-contact-detail-content">
            <div class="tc-crm-panel-head tc-crm-detail-head">
              <div class="min-w-0">
                <div class="tc-row-head">CONTACT DETAIL</div>
                <h2 id="crm-contact-detail-title" class="tc-crm-panel-title">
                  <bdi dir="auto">{safe(@selected_contact["name"] || "Unnamed contact")}</bdi>
                </h2>
                <p class="tc-note">
                  {detail_subtitle(@selected_contact, @contact_points_state)}
                </p>
              </div>
              <button
                id="crm-contact-close"
                type="button"
                class="tc-btn-link"
                phx-click={close_contact_and_focus(@selected_contact_key)}
              >
                close
              </button>
            </div>

            <div class="tc-crm-detail-body">
              <.contact_identity contact={@selected_contact} />

              <section
                id="crm-contact-points-section"
                class="tc-crm-section"
                aria-labelledby="crm-contact-points-title"
              >
                <div class="tc-crm-section-head">
                  <h3 id="crm-contact-points-title">Contact points</h3>
                  <button
                    :if={@contact_points_state == :unavailable}
                    id="crm-contact-points-retry"
                    type="button"
                    class="tc-btn-link"
                    phx-click="retry_contact_points"
                  >
                    retry CardDAV
                  </button>
                </div>
                <p
                  id="crm-contact-points-status"
                  class="sr-only"
                  role="status"
                  aria-live="polite"
                  aria-atomic="true"
                >
                  {contact_points_status(@contact_points_state)}
                </p>
                <p :if={@contact_points_state == :loading} class="tc-note">
                  Loading current CardDAV contact points…
                </p>
                <p :if={@contact_points_state == :unavailable} class="tc-note">
                  Current CardDAV contact points are unavailable. Local CRM data remains usable.
                </p>
                <p :if={@contact_points_state == :missing} class="tc-note">
                  No current CardDAV card was found. Local CRM data remains usable.
                </p>
                <p :if={@contact_points_state == :bounded} class="tc-note">
                  This card is outside the current directory safety bound. Contact-point
                  availability is unknown; no absence is inferred.
                </p>
                <p
                  :if={
                    @contact_points_state == :available and
                      contact_point_count(@selected_contact) == 0 and
                      @selected_contact["contact_points_incomplete"] != true
                  }
                  class="tc-empty"
                >
                  ∅ no email, phone, or messaging contact points on this card
                </p>
                <div
                  :if={@selected_contact["contact_points_truncated"] == true}
                  id="crm-contact-points-truncated"
                  class="tc-note"
                >
                  <p>Showing a bounded selection of contact points:</p>
                  <ul>
                    <li :for={entry <- contact_point_truncations(@selected_contact)}>
                      {entry.label}: showing {entry.shown} of {entry.total}
                    </li>
                  </ul>
                </div>
                <div
                  :if={@selected_contact["contact_points_incomplete"] == true}
                  id="crm-contact-points-incomplete"
                  class="tc-note"
                >
                  <p>
                    Some source values were omitted by the safety projection. Their source totals
                    are unavailable:
                  </p>
                  <ul>
                    <li :for={entry <- contact_point_incomplete_categories(@selected_contact)}>
                      {entry.label}: {entry.shown} displayable values
                    </li>
                  </ul>
                </div>
                <dl
                  id="crm-contact-points"
                  class="tc-crm-contact-points"
                  phx-update="stream"
                >
                  <div :for={{dom_id, point} <- @streams.contact_points} id={dom_id}>
                    <dt><bdi dir="auto">{safe(point["label"])}</bdi></dt>
                    <dd><bdi dir="auto">{safe(point["value"])}</bdi></dd>
                  </div>
                </dl>
              </section>

              <p
                :if={@selected_profile_state == :loading}
                id="crm-contact-profile-loading"
                class="tc-note"
                role="status"
                aria-live="polite"
              >
                Loading local CRM relationship data…
              </p>

              <p
                :if={@selected_profile_state == :unavailable}
                id="crm-contact-profile-error"
                class="tc-scope-review-error"
                role="alert"
              >
                Local CRM relationship data is unavailable. Contact points are still shown, but
                local entries cannot be viewed or changed right now.
              </p>

              <div
                :if={@selected_profile_state in [:available, :not_tracked]}
                id="crm-local-profile"
                class="tc-crm-local-profile"
              >
                <.relationship_summary profile={@selected_profile} />

                <section
                  id="crm-local-actions"
                  class="tc-crm-actions"
                  aria-labelledby="crm-local-actions-title"
                >
                  <div class="tc-crm-actions-head">
                    <div>
                      <h3 id="crm-local-actions-title">Update local CRM</h3>
                      <p>Changes stay in the local CRM and never write CardDAV.</p>
                    </div>
                    <div
                      id="crm-local-action-buttons"
                      class="tc-crm-action-buttons"
                      role="group"
                      aria-label="Local CRM actions"
                    >
                      <button
                        id="crm-action-interaction"
                        type="button"
                        class={[
                          "tc-btn tc-btn-sm",
                          if(@active_editor == :interaction,
                            do: "tc-btn-primary",
                            else: "tc-btn-ghost"
                          )
                        ]}
                        phx-click="show_editor"
                        phx-value-editor="interaction"
                        aria-expanded={if(@active_editor == :interaction, do: "true", else: "false")}
                        aria-controls="crm-active-editor"
                      >
                        Log interaction
                      </button>
                      <button
                        id="crm-action-note"
                        type="button"
                        class={[
                          "tc-btn tc-btn-sm",
                          if(@active_editor == :note,
                            do: "tc-btn-primary",
                            else: "tc-btn-ghost"
                          )
                        ]}
                        phx-click="show_editor"
                        phx-value-editor="note"
                        aria-expanded={if(@active_editor == :note, do: "true", else: "false")}
                        aria-controls="crm-active-editor"
                      >
                        Add note
                      </button>
                      <button
                        id="crm-action-tag"
                        type="button"
                        class={[
                          "tc-btn tc-btn-sm",
                          if(@active_editor == :tag,
                            do: "tc-btn-primary",
                            else: "tc-btn-ghost"
                          )
                        ]}
                        phx-click="show_editor"
                        phx-value-editor="tag"
                        aria-expanded={if(@active_editor == :tag, do: "true", else: "false")}
                        aria-controls="crm-active-editor"
                      >
                        Add tag
                      </button>
                      <button
                        id="crm-action-cadence"
                        type="button"
                        class={[
                          "tc-btn tc-btn-sm",
                          if(@active_editor == :cadence,
                            do: "tc-btn-primary",
                            else: "tc-btn-ghost"
                          )
                        ]}
                        phx-click="show_editor"
                        phx-value-editor="cadence"
                        aria-expanded={if(@active_editor == :cadence, do: "true", else: "false")}
                        aria-controls="crm-active-editor"
                      >
                        Set cadence
                      </button>
                    </div>
                  </div>

                  <div
                    :if={@active_editor}
                    id="crm-active-editor"
                    role="region"
                    aria-label="Local CRM editor"
                  >
                    <.interaction_editor
                      :if={@active_editor == :interaction}
                      form={@interaction_form}
                      kinds={@interaction_kinds}
                      error={@interaction_error}
                    />
                    <.note_editor
                      :if={@active_editor == :note}
                      form={@note_form}
                      error={@note_error}
                    />
                    <.tag_editor
                      :if={@active_editor == :tag}
                      form={@tag_form}
                      error={@tag_error}
                    />
                    <.cadence_editor
                      :if={@active_editor == :cadence}
                      form={@cadence_form}
                      profile={@selected_profile}
                      error={@cadence_error}
                    />
                  </div>
                </section>

                <.crm_entries
                  profile={@selected_profile}
                  streams={@streams}
                />
              </div>
            </div>
          </div>
        </section>
      </div>
    </.console_layout>
    """
  end

  attr :contact, :map, required: true

  defp contact_identity(assigns) do
    ~H"""
    <dl id="crm-contact-identity" class="tc-crm-identity-grid">
      <div :if={present?(@contact["org"])}>
        <dt>organization</dt>
        <dd><bdi dir="auto">{safe(@contact["org"])}</bdi></dd>
      </div>
      <div :if={present?(@contact["birthday"])}>
        <dt>birthday</dt>
        <dd>{safe(@contact["birthday"])}</dd>
      </div>
      <div :if={present?(@contact["addressbook"])}>
        <dt>address book</dt>
        <dd><bdi dir="auto">{safe(@contact["addressbook"])}</bdi></dd>
      </div>
      <div>
        <dt>relationship state</dt>
        <dd>{relationship_state_label(@contact)}</dd>
      </div>
    </dl>
    """
  end

  attr :profile, :map, default: nil

  defp relationship_summary(assigns) do
    ~H"""
    <section
      id="crm-relationship-summary"
      class="tc-crm-section"
      aria-labelledby="crm-relationship-title"
    >
      <h3 id="crm-relationship-title">Relationship state</h3>
      <dl class="tc-crm-summary-grid">
        <div>
          <dt>last contact</dt>
          <dd>{profile_value(@profile, "last_contacted_on", "never")}</dd>
        </div>
        <div>
          <dt>cadence</dt>
          <dd>{cadence_label(@profile)}</dd>
        </div>
        <div>
          <dt>interactions</dt>
          <dd>{profile_count(@profile, "interaction_count")}</dd>
        </div>
        <div>
          <dt>notes</dt>
          <dd>{profile_count(@profile, "note_count")}</dd>
        </div>
        <div>
          <dt>confirmed chat days</dt>
          <dd>{profile_count(@profile, "chat_activity_day_count")}</dd>
        </div>
        <div>
          <dt>tags</dt>
          <dd>{tags_label(@profile)}</dd>
        </div>
      </dl>
      <p
        :if={profile_truncated?(@profile, "tags_truncated")}
        id="crm-contact-tags-truncated"
        class="tc-note"
      >
        {tag_truncation_copy(@profile)}
      </p>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :kinds, :list, required: true
  attr :error, :string, default: nil

  defp interaction_editor(assigns) do
    ~H"""
    <section
      id="crm-interaction-editor"
      class="tc-crm-editor"
      aria-labelledby="crm-interaction-editor-title"
    >
      <h3 id="crm-interaction-editor-title">Record interaction</h3>
      <.form for={@form} id="crm-interaction-form" phx-submit="save_interaction">
        <label class="tc-label" for="crm-interaction-kind">kind</label>
        <.input
          field={@form[:kind]}
          id="crm-interaction-kind"
          type="select"
          options={Enum.map(@kinds, &{&1, &1})}
          class="tc-select"
        />
        <label class="tc-label mt-3" for="crm-interaction-date">date</label>
        <.input field={@form[:occurred_on]} id="crm-interaction-date" type="date" class="tc-input" />
        <label class="tc-label mt-3" for="crm-interaction-summary">summary</label>
        <.input
          field={@form[:summary]}
          id="crm-interaction-summary"
          type="textarea"
          rows="3"
          maxlength="2000"
          class="tc-input"
        />
        <div class="tc-crm-editor-actions">
          <button id="crm-interaction-save" class="tc-btn tc-btn-sm tc-btn-primary" type="submit">
            record locally
          </button>
          <button
            id="crm-interaction-cancel"
            class="tc-btn-link"
            type="button"
            phx-click={close_editor_and_focus("#crm-action-interaction")}
          >
            cancel
          </button>
        </div>
        <p :if={@error} id="crm-interaction-error" class="tc-scope-review-error" role="alert">
          {@error}
        </p>
      </.form>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :error, :string, default: nil

  defp note_editor(assigns) do
    ~H"""
    <section id="crm-note-editor" class="tc-crm-editor" aria-labelledby="crm-note-editor-title">
      <h3 id="crm-note-editor-title">Add note</h3>
      <.form for={@form} id="crm-note-form" phx-submit="save_note">
        <label class="tc-label" for="crm-note-body">note</label>
        <.input
          field={@form[:body]}
          id="crm-note-body"
          type="textarea"
          rows="5"
          maxlength="8000"
          class="tc-input"
        />
        <.input
          field={@form[:pinned]}
          id="crm-note-pinned"
          type="checkbox"
          label="pinned"
          class="tc-check"
        />
        <div class="tc-crm-editor-actions">
          <button id="crm-note-save" class="tc-btn tc-btn-sm tc-btn-primary" type="submit">
            add locally
          </button>
          <button
            id="crm-note-cancel"
            class="tc-btn-link"
            type="button"
            phx-click={close_editor_and_focus("#crm-action-note")}
          >
            cancel
          </button>
        </div>
        <p :if={@error} id="crm-note-error" class="tc-scope-review-error" role="alert">
          {@error}
        </p>
      </.form>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :error, :string, default: nil

  defp tag_editor(assigns) do
    ~H"""
    <section id="crm-tag-editor" class="tc-crm-editor" aria-labelledby="crm-tag-editor-title">
      <h3 id="crm-tag-editor-title">Tags</h3>
      <.form for={@form} id="crm-tag-form" phx-submit="save_tag">
        <label class="tc-label" for="crm-tag-value">new tag</label>
        <.input field={@form[:value]} id="crm-tag-value" type="text" class="tc-input" />
        <div class="tc-crm-editor-actions">
          <button id="crm-tag-save" class="tc-btn tc-btn-sm tc-btn-primary" type="submit">
            add tag
          </button>
          <button
            id="crm-tag-cancel"
            class="tc-btn-link"
            type="button"
            phx-click={close_editor_and_focus("#crm-action-tag")}
          >
            cancel
          </button>
        </div>
        <p :if={@error} id="crm-tag-error" class="tc-scope-review-error" role="alert">
          {@error}
        </p>
      </.form>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :profile, :map, default: nil
  attr :error, :string, default: nil

  defp cadence_editor(assigns) do
    ~H"""
    <section
      id="crm-cadence-editor"
      class="tc-crm-editor"
      aria-labelledby="crm-cadence-editor-title"
    >
      <h3 id="crm-cadence-editor-title">Keep in touch</h3>
      <.form for={@form} id="crm-cadence-form" phx-submit="save_cadence">
        <label class="tc-label" for="crm-cadence-days">every N days</label>
        <.input
          field={@form[:interval_days]}
          id="crm-cadence-days"
          type="number"
          min="1"
          max="3650"
          class="tc-input"
        />
        <label class="tc-label mt-3" for="crm-cadence-snoozed">snoozed until</label>
        <.input
          field={@form[:snoozed_until]}
          id="crm-cadence-snoozed"
          type="date"
          class="tc-input"
        />
        <div class="tc-crm-editor-actions">
          <button id="crm-cadence-save" class="tc-btn tc-btn-sm tc-btn-ghost" type="submit">
            save cadence
          </button>
          <button
            id="crm-cadence-cancel"
            class="tc-btn-link"
            type="button"
            phx-click={close_editor_and_focus("#crm-action-cadence")}
          >
            cancel
          </button>
          <button
            :if={cadence_present?(@profile)}
            id="crm-cadence-clear"
            class="tc-btn-link tc-btn-link-danger"
            type="button"
            phx-click="clear_cadence"
            data-confirm="Clear this local keep-in-touch cadence?"
          >
            clear
          </button>
        </div>
        <p :if={@error} id="crm-cadence-error" class="tc-scope-review-error" role="alert">
          {@error}
        </p>
      </.form>
    </section>
    """
  end

  defp close_editor_and_focus(selector) do
    JS.push("close_editor")
    |> JS.focus(to: selector)
  end

  defp close_contact_and_focus(key) when is_binary(key) do
    JS.push("close_contact")
    |> JS.focus(to: "#crm-contact-#{key}-select")
  end

  defp close_contact_and_focus(_key), do: JS.push("close_contact")

  attr :profile, :map, default: nil
  attr :streams, :map, required: true

  defp crm_entries(assigns) do
    ~H"""
    <div id="crm-history" class="tc-crm-entry-grid tc-crm-history">
      <section id="crm-notes-section" class="tc-crm-section" aria-labelledby="crm-notes-title">
        <h3 id="crm-notes-title">Notes</h3>
        <p :if={profile_count_int(@profile, "note_count") == 0} class="tc-empty">
          ∅ no local notes
        </p>
        <p :if={profile_truncated?(@profile, "notes_truncated")} class="tc-note">
          Showing the newest bounded notes.
        </p>
        <div id="crm-note-list" class="tc-crm-entry-list" phx-update="stream" role="list">
          <article :for={{dom_id, note} <- @streams.notes} id={dom_id} role="listitem">
            <div class="tc-crm-entry-head flex items-center justify-between gap-3">
              <span class="tc-row-head">{if note["pinned"], do: "PINNED NOTE", else: "NOTE"}</span>
              <time>{safe(note["updated_at"] || note["created_at"] || "")}</time>
            </div>
            <p><bdi dir="auto">{safe(note["body"])}</bdi></p>
            <p :if={note["body_truncated"] == true} class="tc-note">
              Shortened for display.
            </p>
          </article>
        </div>
      </section>

      <section
        id="crm-interactions-section"
        class="tc-crm-section"
        aria-labelledby="crm-interactions-title"
      >
        <h3 id="crm-interactions-title">Interactions</h3>
        <p :if={profile_count_int(@profile, "interaction_count") == 0} class="tc-empty">
          ∅ no local interactions
        </p>
        <p :if={profile_truncated?(@profile, "interactions_truncated")} class="tc-note">
          Showing the newest bounded interactions.
        </p>
        <div id="crm-interaction-list" class="tc-crm-entry-list" phx-update="stream" role="list">
          <article :for={{dom_id, entry} <- @streams.interactions} id={dom_id} role="listitem">
            <div class="tc-crm-entry-head flex items-center justify-between gap-3">
              <span class="tc-row-head">{safe(entry["kind"] || "interaction")}</span>
              <time>{safe(entry["occurred_on"] || "")}</time>
            </div>
            <p><bdi dir="auto">{safe(entry["summary"])}</bdi></p>
            <p :if={entry["summary_truncated"] == true} class="tc-note">
              Shortened for display.
            </p>
          </article>
        </div>
      </section>

      <section
        id="crm-chat-section"
        class="tc-crm-section tc-crm-chat"
        aria-labelledby="crm-chat-title"
      >
        <div class="tc-crm-section-head">
          <h3 id="crm-chat-title">Confirmed chat activity</h3>
          <span :if={profile_count_int(@profile, "chat_activity_day_count") > 0} class="tc-pill">
            {profile_count(@profile, "chat_activity_day_count")} days
          </span>
        </div>
        <p :if={profile_count_int(@profile, "chat_activity_day_count") == 0} class="tc-empty">
          ∅ no confirmed chat-day metadata
        </p>
        <details
          :if={profile_count_int(@profile, "chat_activity_day_count") > 0}
          id="crm-chat-disclosure"
          class="tc-crm-disclosure"
        >
          <summary id="crm-chat-disclosure-summary">
            <span>Show activity days</span>
            <span class="tc-note">{chat_activity_scope_copy(@profile)}</span>
          </summary>
          <div id="crm-chat-disclosure-body" class="tc-crm-disclosure-body">
            <p :if={profile_truncated?(@profile, "chat_activity_truncated")} class="tc-crm-notice">
              {chat_activity_scope_copy(@profile)}. Older confirmed days remain stored but are not loaded here.
            </p>
            <div id="crm-chat-list" class="tc-crm-entry-list" phx-update="stream" role="list">
              <article :for={{dom_id, day} <- @streams.chat_activity} id={dom_id} role="listitem">
                <div class="tc-crm-entry-head flex items-center justify-between gap-3">
                  <span class="tc-row-head">{safe(day["network"] || "chat")}</span>
                  <time>{safe(day["local_date"] || "")}</time>
                </div>
                <p>
                  {format_stat(day["inbound_count"])} inbound · {format_stat(day["outbound_count"])} outbound
                </p>
              </article>
            </div>
          </div>
        </details>
      </section>
    </div>
    """
  end

  defp maybe_load_directory(
         %{assigns: %{directory_error: nil, directory_source_filter: :crm}} = socket
       ),
       do: socket

  defp maybe_load_directory(socket) do
    if connected?(socket), do: start_directory_load(socket, :initial), else: socket
  end

  defp start_directory_load(socket, request_kind) do
    generation = socket.assigns.directory_generation + 1
    task_name = {:load_crm_directory, generation}

    directory_opts = %{
      limit: socket.assigns.directory_limit,
      offset: socket.assigns.directory_offset,
      q: socket.assigns.filter_query,
      source: socket.assigns.directory_source_filter,
      fresh: request_kind == :refresh
    }

    socket
    |> cancel_directory_task()
    |> assign(
      directory_loading?: true,
      directory_error: nil,
      directory_generation: generation,
      directory_task: task_name,
      directory_request_kind: request_kind
    )
    |> start_async(task_name, fn ->
      workspace().list_directory(directory_opts)
    end)
  end

  defp prepare_directory_request(socket) do
    socket
    |> clear_selected_contact()
    |> assign(
      directory_rows: [],
      contacts_by_key: %{},
      visible_contact_count: 0,
      directory_truncated?: false,
      directory_source: :loading
    )
    |> stream(:contacts, [], reset: true)
  end

  defp cancel_directory_task(%{assigns: %{directory_task: nil}} = socket), do: socket

  defp cancel_directory_task(%{assigns: %{directory_task: task_name}} = socket) do
    socket
    |> cancel_async(task_name)
    |> assign(directory_task: nil)
  end

  defp clear_directory_task(socket, task_name) do
    if socket.assigns.directory_task == task_name,
      do: assign(socket, directory_task: nil),
      else: socket
  end

  defp select_contact(socket, contact) do
    socket
    |> cancel_profile_task()
    |> set_selected_contact(contact, nil, :loading, :loading)
    |> start_profile(contact)
    |> start_contact_points(contact)
  end

  defp clear_selected_contact(socket) do
    socket
    |> cancel_profile_task()
    |> cancel_contact_points_task()
    |> assign(
      selected_contact_key: nil,
      selected_contact: nil,
      selected_profile: nil,
      selected_profile_state: :idle,
      active_editor: nil,
      contact_points_state: :idle,
      interaction_form: interaction_form(),
      interaction_error: nil,
      note_form: note_form(),
      note_error: nil,
      tag_form: tag_form(),
      tag_error: nil,
      cadence_form: cadence_form(nil),
      cadence_error: nil
    )
    |> stream(:contact_points, [], reset: true)
    |> stream(:notes, [], reset: true)
    |> stream(:interactions, [], reset: true)
    |> stream(:chat_activity, [], reset: true)
    |> restream_contacts()
  end

  defp start_profile(socket, contact) do
    generation = socket.assigns.selected_profile_generation + 1
    key = contact["_key"]
    uid = contact["contact_uid"]
    task_name = {:load_contact_profile, key, generation}

    socket
    |> cancel_profile_task()
    |> assign(
      selected_profile: nil,
      selected_profile_state: :loading,
      selected_profile_generation: generation,
      selected_profile_task: task_name,
      cadence_form: cadence_form(nil)
    )
    |> stream_profile(nil)
    |> start_async(task_name, fn -> safe_get_contact(uid) end)
  end

  defp start_contact_points(socket, contact) do
    generation = socket.assigns.contact_points_generation + 1
    key = contact["_key"]
    uid = contact["contact_uid"]
    task_name = {:load_contact_points, key, generation}

    socket
    |> cancel_contact_points_task()
    |> assign(
      contact_points_state: :loading,
      contact_points_generation: generation,
      contact_points_task: task_name
    )
    |> start_async(task_name, fn ->
      workspace().contact_points(uid)
    end)
  end

  defp refresh_selected(socket) do
    case socket.assigns.selected_contact do
      %{"contact_uid" => uid} = contact ->
        case safe_get_contact(uid) do
          {:ok, profile} ->
            contact = merge_profile(contact, profile)

            rows =
              Enum.map(socket.assigns.directory_rows, fn row ->
                if row["_key"] == contact["_key"],
                  do: directory_summary_row(contact),
                  else: row
              end)

            socket
            |> assign(
              stats: safe_stats(),
              directory_rows: rows,
              contacts_by_key: Map.new(rows, &{&1["_key"], &1}),
              selected_contact: contact,
              selected_profile: profile,
              selected_profile_state: :available,
              cadence_form: cadence_form(profile)
            )
            |> stream_profile(profile)
            |> restream_contacts()

          _ ->
            socket
            |> assign(
              stats: safe_stats(),
              selected_profile: nil,
              selected_profile_state: :unavailable,
              active_editor: nil,
              cadence_form: cadence_form(nil)
            )
            |> stream_profile(nil)
        end

      _ ->
        socket
    end
  end

  defp reconcile_selected_contact(socket) do
    case socket.assigns.selected_contact_key do
      nil ->
        socket

      key ->
        case Map.get(socket.assigns.contacts_by_key, key) do
          nil ->
            clear_selected_contact(socket)

          contact ->
            contact = merge_profile(contact, socket.assigns.selected_profile)

            rows =
              Enum.map(socket.assigns.directory_rows, fn row ->
                if row["_key"] == key, do: directory_summary_row(contact), else: row
              end)

            socket =
              assign(socket,
                directory_rows: rows,
                contacts_by_key: Map.new(rows, &{&1["_key"], &1})
              )

            case socket.assigns.directory_source do
              :available ->
                socket
                |> set_selected_contact(
                  contact,
                  socket.assigns.selected_profile,
                  socket.assigns.selected_profile_state,
                  :loading
                )
                |> start_contact_points(contact)

              :not_requested ->
                preserved_points =
                  Map.take(
                    socket.assigns.selected_contact,
                    ["carddav_fields_loaded" | contact_point_projection_keys()]
                  )

                contact = Map.merge(contact, preserved_points)

                socket
                |> assign(
                  selected_contact: contact,
                  cadence_form: cadence_form(socket.assigns.selected_profile)
                )
                |> restream_contacts()

              _unavailable ->
                contact = Map.drop(contact, contact_point_projection_keys())

                socket
                |> cancel_contact_points_task()
                |> assign(
                  selected_contact: contact,
                  contact_points_state: :unavailable,
                  cadence_form: cadence_form(socket.assigns.selected_profile)
                )
                |> stream(:contact_points, [], reset: true)
                |> restream_contacts()
            end
        end
    end
  end

  defp directory_summary_row(contact),
    do: Map.drop(contact, contact_point_projection_keys())

  defp replace_directory_contact(rows, contact) do
    Enum.map(rows, fn row ->
      if row["_key"] == contact["_key"], do: directory_summary_row(contact), else: row
    end)
  end

  defp mark_contact_points_unavailable(%{assigns: %{selected_contact: contact}} = socket)
       when is_map(contact) do
    contact =
      contact
      |> Map.drop(contact_point_projection_keys())
      |> Map.put("carddav_fields_loaded", false)

    socket
    |> cancel_contact_points_task()
    |> assign(selected_contact: contact, contact_points_state: :unavailable)
    |> stream(:contact_points, [], reset: true)
  end

  defp mark_contact_points_unavailable(socket), do: socket

  defp contact_point_projection_keys do
    ~w(emails emails_count emails_truncated emails_incomplete phones phones_count phones_truncated phones_incomplete impps impps_count impps_truncated impps_incomplete social_profiles social_profiles_count social_profiles_truncated social_profiles_incomplete contact_points_truncated contact_points_incomplete)
  end

  defp set_selected_contact(socket, contact, profile, profile_state, contact_points_state) do
    socket
    |> cancel_contact_points_task()
    |> assign(
      selected_contact_key: contact["_key"],
      selected_contact: contact,
      selected_profile: profile,
      selected_profile_state: profile_state,
      contact_points_state: contact_points_state,
      cadence_form: cadence_form(profile)
    )
    |> stream(
      :contact_points,
      contact_point_rows(contact, socket.assigns.contact_key_salt),
      reset: true
    )
    |> stream_profile(profile)
    |> restream_contacts()
  end

  defp current_profile_task?(socket, key, generation, task_name) do
    socket.assigns.selected_contact_key == key and
      socket.assigns.selected_profile_generation == generation and
      socket.assigns.selected_profile_task == task_name
  end

  defp cancel_profile_task(%{assigns: %{selected_profile_task: nil}} = socket), do: socket

  defp cancel_profile_task(%{assigns: %{selected_profile_task: task_name}} = socket) do
    socket
    |> cancel_async(task_name)
    |> assign(selected_profile_task: nil)
  end

  defp clear_profile_task(socket, task_name) do
    if socket.assigns.selected_profile_task == task_name,
      do: assign(socket, selected_profile_task: nil),
      else: socket
  end

  defp cancel_contact_points_task(%{assigns: %{contact_points_task: nil}} = socket), do: socket

  defp cancel_contact_points_task(%{assigns: %{contact_points_task: task_name}} = socket) do
    socket
    |> cancel_async(task_name)
    |> assign(contact_points_task: nil)
  end

  defp clear_contact_points_task(socket, task_name) do
    if socket.assigns.contact_points_task == task_name,
      do: assign(socket, contact_points_task: nil),
      else: socket
  end

  defp stream_profile(socket, profile) do
    socket
    |> stream(:notes, profile_list(profile, "notes"), reset: true)
    |> stream(:interactions, profile_list(profile, "interactions"), reset: true)
    |> stream(
      :chat_activity,
      decorate_chat_activity(
        profile_list(profile, "chat_activity"),
        socket.assigns.contact_key_salt
      ),
      reset: true
    )
  end

  defp restream_contacts(socket) do
    contacts = socket.assigns.directory_rows

    socket
    |> assign(visible_contact_count: length(contacts))
    |> stream(:contacts, contacts, reset: true)
  end

  defp decorate_contacts(contacts, salt) when is_list(contacts) and is_binary(salt) do
    contacts
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn contact ->
      uid = contact["contact_uid"] || contact["uid"]

      contact
      |> Map.put("contact_uid", uid)
      |> Map.put_new("tracked", contact["contact_uid"] != nil)
      |> Map.put("_key", opaque_key(salt, uid))
    end)
    |> Enum.reject(&is_nil(&1["contact_uid"]))
  end

  defp decorate_contacts(_contacts, _salt), do: []

  defp decorate_chat_activity(rows, salt) do
    Enum.with_index(rows)
    |> Enum.map(fn {row, index} ->
      Map.put(row, "_id", opaque_key(salt, [:chat_activity, index]))
    end)
  end

  defp contact_point_rows(contact, salt) when is_map(contact) and is_binary(salt) do
    contact
    |> contact_points()
    |> Enum.with_index()
    |> Enum.map(fn {point, index} ->
      Map.put(point, "_id", opaque_key(salt, [:contact_point, index]))
    end)
  end

  defp contact_point_rows(_contact, _salt), do: []

  defp contact_points(contact) when is_map(contact) do
    []
    |> add_contact_points("email", contact["emails"])
    |> add_contact_points("phone", contact["phones"])
    |> add_endpoint_points("messaging", contact["impps"])
    |> add_endpoint_points("social", contact["social_profiles"])
  end

  defp contact_points(_contact), do: []

  defp add_contact_points(acc, label, values) when is_list(values) do
    acc ++
      (values
       |> Enum.filter(&is_binary/1)
       |> Enum.map(&%{"label" => label, "value" => &1}))
  end

  defp add_contact_points(acc, _label, _values), do: acc

  defp add_endpoint_points(acc, fallback_label, values) when is_list(values) do
    acc ++
      (values
       |> Enum.filter(&is_map/1)
       |> Enum.flat_map(fn endpoint ->
         value = endpoint["username"] || endpoint["uri"]
         label = endpoint["service"] || fallback_label
         if present?(value), do: [%{"label" => label, "value" => value}], else: []
       end))
  end

  defp add_endpoint_points(acc, _label, _values), do: acc

  defp merge_profile(contact, nil), do: contact

  defp merge_profile(contact, profile) when is_map(profile) do
    contact
    |> Map.merge(
      Map.take(profile, [
        "last_contacted_on",
        "interaction_count",
        "note_count",
        "chat_activity_day_count",
        "tags",
        "tag_count",
        "tags_truncated",
        "cadence"
      ])
    )
    |> Map.put("tracked", true)
  end

  defp profile_list(profile, key) when is_map(profile) do
    case profile[key] do
      values when is_list(values) -> values
      _ -> []
    end
  end

  defp profile_list(_profile, _key), do: []

  defp safe_list_contacts do
    case workspace().list_contacts(%{limit: @contact_limit}) do
      {:ok, %{contacts: contacts, total: total, truncated: truncated}}
      when is_list(contacts) and is_integer(total) and is_boolean(truncated) ->
        %{contacts: contacts, total: total, truncated: truncated, error: nil}

      _ ->
        %{contacts: [], total: nil, truncated: false, error: "workspace_unavailable"}
    end
  rescue
    _ -> %{contacts: [], total: nil, truncated: false, error: "workspace_unavailable"}
  end

  defp safe_get_contact(uid) do
    case workspace().get_contact(uid, %{
           interaction_limit: @interaction_limit,
           note_limit: @note_limit,
           chat_limit: @chat_limit
         }) do
      {:ok, profile} when is_map(profile) -> {:ok, profile}
      {:error, "contact_not_found"} -> :not_tracked
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp safe_stats do
    case workspace().stats() do
      stats when is_map(stats) -> stats
      _ -> empty_stats()
    end
  rescue
    _ -> empty_stats()
  end

  defp empty_stats do
    %{
      "tracked_contacts" => nil,
      "overdue_keep_in_touch" => nil,
      "overdue_keep_in_touch_truncated" => true,
      "identity_candidates" => nil,
      "identity_candidates_available" => false
    }
  end

  defp interaction_form do
    to_form(%{"kind" => "message", "summary" => "", "occurred_on" => ""}, as: :interaction)
  end

  defp note_form, do: to_form(%{"body" => "", "pinned" => false}, as: :note)
  defp tag_form, do: to_form(%{"value" => ""}, as: :tag)

  defp cadence_form(profile) do
    cadence = if is_map(profile), do: profile["cadence"] || %{}, else: %{}

    to_form(
      %{
        "interval_days" => cadence["interval_days"] || "",
        "snoozed_until" => cadence["snoozed_until"] || ""
      },
      as: :cadence
    )
  end

  defp reset_editor_state(socket) do
    assign(socket,
      active_editor: nil,
      interaction_form: interaction_form(),
      interaction_error: nil,
      note_form: note_form(),
      note_error: nil,
      tag_form: tag_form(),
      tag_error: nil,
      cadence_form: cadence_form(socket.assigns.selected_profile),
      cadence_error: nil
    )
  end

  defp selected_contact(%{
         assigns: %{selected_contact: %{} = contact, selected_profile_state: state}
       })
       when state in [:available, :not_tracked],
       do: {:ok, contact}

  defp selected_contact(_socket), do: {:error, :no_contact}

  defp write_contact_name(%{"name" => name}) when is_binary(name) and name != "", do: name
  defp write_contact_name(_contact), do: "Unnamed contact"

  defp workspace, do: Application.get_env(:mcp_web, :crm_workspace_module, Workspace)
  defp crm, do: Application.get_env(:mcp_web, :crm_module, Crm)

  defp safe_crm_call(fun) do
    case fun.() do
      {:ok, result} -> {:ok, result}
      _ -> {:error, :operation_failed}
    end
  rescue
    _ -> {:error, :operation_failed}
  catch
    _, _ -> {:error, :operation_failed}
  end

  defp parse_positive_integer(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_positive_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> {:ok, parsed}
      _ -> {:error, :invalid_integer}
    end
  end

  defp parse_positive_integer(_value), do: {:error, :invalid_integer}

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp checked?(value), do: value in [true, "true", "on", "1", 1]

  defp candidate_stat(%{"identity_candidates_available" => true} = stats),
    do: format_stat(stats["identity_candidates"])

  defp candidate_stat(_stats), do: "—"

  defp overdue_stat(%{
         "overdue_keep_in_touch" => count,
         "overdue_keep_in_touch_truncated" => true
       })
       when is_integer(count),
       do: "#{count}+"

  defp overdue_stat(stats) when is_map(stats), do: format_stat(stats["overdue_keep_in_touch"])
  defp overdue_stat(_stats), do: "—"

  defp identity_candidates(%{"identity_candidates" => count}) when is_integer(count), do: count
  defp identity_candidates(_stats), do: 0

  defp format_stat(value) when is_integer(value), do: Integer.to_string(value)
  defp format_stat(_value), do: "—"

  defp positive?(value), do: is_integer(value) and value > 0

  defp directory_source_options,
    do: [{"All", "all"}, {"In CRM", "crm"}, {"In CardDAV", "carddav"}]

  defp directory_source_selected?(source, value) when is_atom(source) and is_binary(value),
    do: Atom.to_string(source) == value

  defp directory_source_selected?(_source, _value), do: false

  defp directory_source(:all), do: {:ok, :all}
  defp directory_source(:crm), do: {:ok, :crm}
  defp directory_source(:carddav), do: {:ok, :carddav}
  defp directory_source("all"), do: {:ok, :all}
  defp directory_source("crm"), do: {:ok, :crm}
  defp directory_source("carddav"), do: {:ok, :carddav}
  defp directory_source(_value), do: {:error, :invalid_source}

  defp directory_loading_copy(:crm), do: "Loading local CRM contacts…"
  defp directory_loading_copy(:carddav), do: "Loading current CardDAV contacts…"
  defp directory_loading_copy(_source), do: "Loading CardDAV and local CRM contacts…"

  defp directory_unavailable_copy(:carddav),
    do: "CardDAV is unavailable. CardDAV contacts cannot be shown right now."

  defp directory_unavailable_copy(_source),
    do: "CardDAV is unavailable. Showing bounded local CRM contacts instead."

  defp directory_copy(:crm, :not_requested, false, true, _total, lower_bound),
    do:
      "local CRM · at least #{format_stat(lower_bound)} tracked contacts within the safety bound"

  defp directory_copy(:crm, :not_requested, false, false, total, _lower_bound),
    do: "local CRM · #{format_stat(total)} tracked contacts"

  defp directory_copy(:carddav, :available, false, true, _total, lower_bound),
    do: "CardDAV · at least #{format_stat(lower_bound)} contacts within the safety bound"

  defp directory_copy(:carddav, :available, false, false, total, _lower_bound),
    do: "CardDAV · #{format_stat(total)} contacts"

  defp directory_copy(:carddav, :unavailable, false, _bounded, _total, _lower_bound),
    do: "CardDAV contacts unavailable"

  defp directory_copy(_filter, :local, true, _bounded, _total, _lower_bound),
    do: "local CRM summaries · checking the current CardDAV directory"

  defp directory_copy(filter, :loading, true, _bounded, _total, _lower_bound),
    do: directory_loading_copy(filter)

  defp directory_copy(:crm, _source, true, _bounded, _total, _lower_bound),
    do: "showing current local CRM results · refreshing local storage"

  defp directory_copy(_filter, _source, true, _bounded, _total, _lower_bound),
    do: "showing current results · refreshing the CardDAV directory"

  defp directory_copy(:all, :available, false, true, _total, lower_bound),
    do:
      "CardDAV + local CRM · at least #{format_stat(lower_bound)} contacts within the safety bound"

  defp directory_copy(:all, :available, false, false, total, _lower_bound),
    do: "CardDAV identity + local CRM relationship state · #{format_stat(total)} contacts"

  defp directory_copy(_filter, :local_unavailable, false, _bounded, _total, _lower_bound),
    do: "local CRM storage unavailable"

  defp directory_copy(:all, :unavailable, false, bounded, total, lower_bound) do
    count = if bounded, do: "at least #{format_stat(lower_bound)}", else: format_stat(total)
    "bounded local CRM fallback · #{count} contacts · CardDAV unavailable"
  end

  defp directory_copy(_filter, :stale, false, _bounded, _total, _lower_bound),
    do: "previous CardDAV + local CRM results · refresh failed"

  defp directory_copy(_filter, :local, false, _bounded, total, _lower_bound),
    do: "local CRM summaries · #{format_stat(total)} contacts · CardDAV loads after connection"

  defp directory_copy(_filter, _source, false, _bounded, _total, _lower_bound),
    do: "CRM directory status unavailable"

  defp directory_page_copy(offset, count, total, lower_bound, bounded)
       when is_integer(offset) and is_integer(count) do
    cond do
      count == 0 and offset == 0 and total == 0 ->
        "0 contacts"

      count == 0 ->
        "No contacts on this page"

      bounded ->
        "Showing #{offset + 1}–#{offset + count} of at least #{format_stat(lower_bound)} within the safety bound"

      is_integer(total) ->
        "Showing #{offset + 1}–#{offset + count} of #{total}"

      true ->
        "Showing #{offset + 1}–#{offset + count}"
    end
  end

  defp directory_page_copy(_offset, _count, _total, _lower_bound, _bounded),
    do: "Contact count unavailable"

  defp directory_empty_copy(query, bounded, :unavailable, :all) do
    local_copy =
      cond do
        query == "" and bounded -> "no local CRM contacts are shown within the safety bound"
        query == "" -> "no local CRM contacts are available"
        bounded -> "no local CRM contacts match within the safety bound"
        true -> "no local CRM contacts match"
      end

    "#{local_copy}; CardDAV was not searched"
  end

  defp directory_empty_copy(_query, _bounded, :unavailable, :carddav),
    do: "CardDAV contacts are unavailable; no absence is inferred"

  defp directory_empty_copy(_query, _bounded, :local_unavailable, _filter),
    do: "contact availability is unknown because local CRM storage is unavailable"

  defp directory_empty_copy(_query, _bounded, :stale, _filter),
    do: "no contacts in the previous results; the CardDAV refresh failed"

  defp directory_empty_copy(query, bounded, :local, _filter) do
    local_copy =
      cond do
        query == "" and bounded -> "no local CRM contacts are shown within the safety bound"
        query == "" -> "no local CRM contacts are available"
        bounded -> "no local CRM contacts match within the safety bound"
        true -> "no local CRM contacts match"
      end

    "#{local_copy}; CardDAV has not been searched yet"
  end

  defp directory_empty_copy(_query, true, _source, _filter),
    do: "no contacts matched within the safety bound"

  defp directory_empty_copy("", false, _source, :crm), do: "no tracked CRM contacts are available"
  defp directory_empty_copy(_query, false, _source, :crm), do: "no tracked CRM contacts match"
  defp directory_empty_copy("", false, _source, :carddav), do: "no CardDAV contacts are available"
  defp directory_empty_copy(_query, false, _source, :carddav), do: "no CardDAV contacts match"
  defp directory_empty_copy("", false, _source, _filter), do: "no contacts are available"
  defp directory_empty_copy(_query, false, _source, _filter), do: "no contacts match"

  defp chat_activity_scope_copy(profile) do
    total = profile_count_int(profile, "chat_activity_day_count")
    loaded = length(profile_list(profile, "chat_activity"))

    cond do
      loaded < total -> "Showing newest #{loaded} of #{total} days"
      loaded == 1 -> "1 confirmed day loaded"
      true -> "#{loaded} confirmed days loaded"
    end
  end

  defp contact_points_status(:loading), do: "Loading current CardDAV contact points."
  defp contact_points_status(:available), do: "CardDAV contact points loaded."
  defp contact_points_status(:unavailable), do: "CardDAV contact points unavailable."
  defp contact_points_status(:missing), do: "No current CardDAV card was found."

  defp contact_points_status(:bounded),
    do: "Contact-point availability is unknown outside the directory safety bound."

  defp contact_points_status(_state), do: "Contact-point status unavailable."

  defp contact_summary(contact) do
    if is_nil(contact["tracked"]) do
      [contact["org"], "local CRM state outside safety bound"]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")
    else
      parts =
        [
          contact["org"],
          count_label(contact["interaction_count"], "interaction"),
          count_label(contact["note_count"], "note")
        ]
        |> Enum.reject(&is_nil/1)

      if parts == [], do: "no local CRM entries", else: Enum.join(parts, " · ")
    end
  end

  defp tracking_tone(%{"tracked" => true}), do: "tc-pill-ok"
  defp tracking_tone(%{"tracked" => false}), do: "tc-pill-off"
  defp tracking_tone(_contact), do: "tc-pill-idle"

  defp tracking_label(%{"tracked" => true}), do: "tracked"
  defp tracking_label(%{"tracked" => false}), do: "CardDAV"
  defp tracking_label(_contact), do: "unknown"

  defp relationship_state_label(%{"tracked" => true}), do: "tracked locally"
  defp relationship_state_label(%{"tracked" => false}), do: "no local entries yet"
  defp relationship_state_label(_contact), do: "local state outside safety bound"

  defp detail_subtitle(%{"carddav_fields_loaded" => false}, :loading),
    do: "Local CRM relationship state · checking CardDAV"

  defp detail_subtitle(%{"carddav_fields_loaded" => false}, _state),
    do: "Local CRM relationship state"

  defp detail_subtitle(contact, _state) do
    [contact["org"], contact["addressbook"]]
    |> Enum.filter(&present?/1)
    |> case do
      [] -> "CardDAV contact with local CRM relationship state"
      parts -> Enum.map_join(parts, " · ", &safe/1)
    end
  end

  defp count_label(count, noun) when is_integer(count) and count > 0 do
    "#{count} #{noun}#{if count == 1, do: "", else: "s"}"
  end

  defp count_label(_count, _noun), do: nil

  defp profile_value(profile, key, fallback) when is_map(profile) do
    case profile[key] do
      value when is_binary(value) and value != "" -> safe(value)
      _ -> fallback
    end
  end

  defp profile_value(_profile, _key, fallback), do: fallback

  defp profile_count(profile, key), do: Integer.to_string(profile_count_int(profile, key))

  defp profile_count_int(profile, key) when is_map(profile) do
    case profile[key] do
      value when is_integer(value) and value >= 0 -> value
      _ -> 0
    end
  end

  defp profile_count_int(_profile, _key), do: 0

  defp profile_truncated?(profile, key) when is_map(profile), do: profile[key] == true
  defp profile_truncated?(_profile, _key), do: false

  defp cadence_present?(profile) when is_map(profile), do: is_map(profile["cadence"])
  defp cadence_present?(_profile), do: false

  defp cadence_label(profile) when is_map(profile) do
    case profile["cadence"] do
      %{"interval_days" => days} = cadence ->
        suffix =
          case cadence["snoozed_until"] do
            value when is_binary(value) and value != "" -> " · snoozed until #{safe(value)}"
            _ -> ""
          end

        "every #{days} days#{suffix}"

      _ ->
        "not set"
    end
  end

  defp cadence_label(_profile), do: "not set"

  defp tags_label(profile) when is_map(profile) do
    tags = if is_list(profile["tags"]), do: profile["tags"], else: []

    cond do
      tags == [] and profile["tags_truncated"] == true ->
        "additional tags not shown"

      tags == [] ->
        "none"

      true ->
        Enum.map_join(tags, " · ", &safe/1)
    end
  end

  defp tags_label(_profile), do: "none"

  defp tag_truncation_copy(%{"tags" => tags, "tag_count" => count})
       when is_list(tags) and is_integer(count),
       do: "Showing #{length(tags)} of #{count} tags."

  defp tag_truncation_copy(_profile), do: "Additional tags are not shown."

  defp contact_point_count(contact), do: length(contact_points(contact))

  defp contact_point_truncations(contact) when is_map(contact) do
    [
      {"email", "emails"},
      {"phone", "phones"},
      {"messaging", "impps"},
      {"social", "social_profiles"}
    ]
    |> Enum.flat_map(fn {label, key} ->
      values = if is_list(contact[key]), do: contact[key], else: []

      if contact["#{key}_truncated"] == true and is_integer(contact["#{key}_count"]) do
        [%{label: label, shown: length(values), total: contact["#{key}_count"]}]
      else
        []
      end
    end)
  end

  defp contact_point_truncations(_contact), do: []

  defp contact_point_incomplete_categories(contact) when is_map(contact) do
    [
      {"email", "emails"},
      {"phone", "phones"},
      {"messaging", "impps"},
      {"social", "social_profiles"}
    ]
    |> Enum.flat_map(fn {label, key} ->
      if contact["#{key}_incomplete"] == true do
        [%{label: label, shown: length(if(is_list(contact[key]), do: contact[key], else: []))}]
      else
        []
      end
    end)
  end

  defp contact_point_incomplete_categories(_contact), do: []

  defp opaque_key(salt, value) do
    :crypto.mac(:hmac, :sha256, salt, :erlang.term_to_binary(value))
    |> Base.url_encode64(padding: false)
    |> String.slice(0, 18)
  end

  defp present?(value), do: is_binary(value) and value != ""
  defp safe(value), do: ApprovalComponents.safe_display_text(value)
end
