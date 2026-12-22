defmodule McpWeb.Console.DocumentsLive do
  @moduledoc """
  Documents vault — the Console face of Mcp.Documents (the paperless-ngx
  replacement). Drag-and-drop upload (files stream over the LiveView socket,
  so the 8 MB HTTP parser cap does not apply; the vault ceiling is 50 MB),
  type-foldered inventory, edit-in-place metadata, original download (decrypted
  on the fly), and soft delete. The folder root loads counts only; selecting a
  folder fetches its document rows over the existing LiveView connection.
  Extracted text / status transitions arrive with the OCR pipeline.

  Uploads are drain-as-they-land: `auto_upload: true` starts the transfer on
  drop and `handle_progress/3` ingests each entry the moment it completes, so
  nothing waits on a submit that consumes N files in one blocking pass. Because
  a consumed entry leaves `conf.entries`, `max_entries` only bounds a single
  selection — drop that many, watch them drain, drop more. The expensive half
  needs no cap here: ingest is local (hash, sniff, encrypt, insert) and OCR is
  metered downstream by the Oban `documents` queue (concurrency 2).
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components

  # Per *selection*, not per batch (entries drain as they are ingested). High
  # enough to paste in a scanner's whole output; still a backstop against a
  # mis-drop of a 10k-file directory.
  @max_entries 100

  # Cumulative for the life of the page, not per drop: `conf.entries` is the only
  # honest source for "what is in flight", and it cannot tell us where one drop
  # ends and the next begins. Counting since page load needs no such seam.
  @empty_tally %{stored: 0, duplicate: 0, restored: 0, failed: 0, errors: []}

  # Every ingest AND every pipeline transition broadcasts on documents:updates —
  # roughly five per document by the time OCR and classification have run — and
  # each one would otherwise reload stats + folder summaries and, when present,
  # the open folder or filtered result list. Coalescing bursts into one reload
  # per window took a measured 16-file drop from 48 broadcasts to 4 reloads.
  @reload_debounce_ms 300
  @unfiled_folder_key "unfiled"
  @known_folder_labels %{
    "lab_report" => "Lab reports",
    "invoice" => "Invoices",
    "receipt" => "Receipts",
    "contract" => "Contracts",
    "insurance" => "Insurance documents",
    "tax" => "Tax documents",
    "bank_statement" => "Bank statements",
    "payslip" => "Payslips",
    "letter" => "Letters",
    "medical" => "Medical documents",
    "certificate" => "Certificates",
    "manual" => "Manuals",
    "ticket" => "Tickets",
    "other" => "Other documents"
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, "documents:updates")
    end

    {:ok,
     socket
     |> assign(
       page_title: "Documents",
       q: nil,
       status: nil,
       doctype: nil,
       limit: 50,
       view_mode: :folders,
       folder_count: 0,
       folder_summaries: [],
       folder_index: %{},
       active_folder_key: nil,
       active_folder: nil,
       loaded_docs: [],
       docs_count: 0,
       load_error: nil,
       expanded_id: nil,
       editing_id: nil,
       text_id: nil,
       text: nil,
       tally: @empty_tally,
       reload_pending?: false,
       reload_deferred?: false,
       owner: Mcp.Auth.Config.owner_username()
     )
     |> stream_configure(:folders, dom_id: &folder_dom_id/1)
     |> stream_configure(:docs, dom_id: &doc_dom_id/1)
     |> stream(:folders, [])
     |> stream(:docs, [])
     |> allow_upload(:document,
       accept: ~w(.pdf .png .jpg .jpeg .avif .docx .pptx),
       max_entries: @max_entries,
       max_file_size: Mcp.Documents.max_bytes(),
       auto_upload: true,
       progress: &handle_progress/3
     )
     |> load()}
  end

  defp load(socket) do
    with {:ok, counts} <- Mcp.Documents.doctype_counts() do
      summaries = Enum.map(counts, &folder_summary/1)
      folder_index = Map.new(summaries, &{&1.key, &1})
      active_folder = active_folder(socket.assigns, folder_index)

      socket =
        assign(socket,
          stats: Mcp.Documents.stats(),
          doctypes: summaries |> Enum.map(& &1.doctype) |> Enum.reject(&is_nil/1),
          folder_count: length(summaries),
          folder_summaries: summaries,
          folder_index: folder_index,
          active_folder_key: active_folder && active_folder.key,
          active_folder: active_folder,
          load_error: nil,
          reload_deferred?: false
        )

      socket
      |> load_current_view()
      |> stream_folders()
    else
      {:error, _message} -> load_failed(socket)
    end
  rescue
    _error -> load_failed(socket)
  end

  defp load_current_view(socket) do
    cond do
      filtered?(socket.assigns) ->
        socket
        |> assign(view_mode: :results, active_folder_key: nil, active_folder: nil)
        |> load_documents(%{
          q: socket.assigns.q,
          status: socket.assigns.status,
          doctype: socket.assigns.doctype,
          limit: socket.assigns.limit
        })

      socket.assigns.active_folder ->
        socket
        |> assign(view_mode: :folder)
        |> load_documents(folder_list_opts(socket.assigns.active_folder, socket.assigns.limit))

      true ->
        socket
        |> assign(view_mode: :folders)
        |> clear_documents()
    end
  end

  defp load_documents(socket, opts) do
    case Mcp.Documents.list(opts) do
      {:ok, docs} ->
        socket
        |> assign(loaded_docs: docs, docs_count: length(docs), load_error: nil)
        |> stream(:docs, docs, reset: true)

      {:error, _message} ->
        socket
        |> assign(loaded_docs: [], docs_count: 0, load_error: "Documents are unavailable.")
        |> stream(:docs, [], reset: true)
    end
  end

  defp clear_documents(socket) do
    socket
    |> assign(
      loaded_docs: [],
      docs_count: 0,
      expanded_id: nil,
      editing_id: nil,
      text_id: nil,
      text: nil
    )
    |> stream(:docs, [], reset: true)
  end

  defp load_failed(socket) do
    socket
    |> assign(
      stats: %{"documents" => 0, "by_status" => %{}},
      doctypes: [],
      folder_count: 0,
      folder_summaries: [],
      folder_index: %{},
      active_folder_key: nil,
      active_folder: nil,
      view_mode: :folders,
      loaded_docs: [],
      docs_count: 0,
      expanded_id: nil,
      editing_id: nil,
      text_id: nil,
      text: nil,
      reload_deferred?: false,
      load_error: "Documents are unavailable."
    )
    |> stream(:folders, [], reset: true)
    |> stream(:docs, [], reset: true)
  end

  # ── upload ──────────────────────────────────────────────────────────────────

  # Called per entry per chunk; only a completed entry is consumable. Ingest is
  # cheap and local, so it runs inline — the pipeline it enqueues is what costs,
  # and Oban already meters that.
  #
  # The path is LiveView's OWN upload temp file (the writer hands it over), never
  # a request value — no traversal surface.
  # sobelow_skip ["Traversal.FileModule"]
  defp handle_progress(:document, entry, socket) do
    if entry.done? do
      # ingest/1 returns {:ok, doc} | {:error, msg}; the outer {:ok, _} is
      # consume's own "this entry is spent" contract, not a success claim.
      result =
        consume_uploaded_entry(socket, entry, fn %{path: path} ->
          {:ok,
           Mcp.Documents.ingest(%{
             bytes: File.read!(path),
             filename: entry.client_name,
             content_type: entry.client_type,
             source: "console"
           })}
        end)

      {:noreply, socket |> record_result(entry, result) |> schedule_reload()}
    else
      {:noreply, socket}
    end
  end

  defp record_result(socket, _entry, {:ok, doc}) do
    Mcp.Approvals.console_audit(socket.assigns.owner, "vault_ingest", doc["filename"])

    key =
      cond do
        doc["duplicate"] -> :duplicate
        doc["restored"] -> :restored
        true -> :stored
      end

    update(socket, :tally, &Map.update!(&1, key, fn n -> n + 1 end))
  end

  defp record_result(socket, entry, {:error, msg}) do
    update(socket, :tally, fn tally ->
      tally
      |> Map.update!(:failed, &(&1 + 1))
      # Keep the first few verbatim; a batch that fails wholesale says so in the
      # count rather than in 100 lines of identical text.
      |> Map.update!(:errors, &Enum.take(&1 ++ ["#{entry.client_name}: #{msg}"], 5))
    end)
  end

  # OCR/classify progress lands here live (jobs broadcast on every transition).
  @impl true
  def handle_info(
        {:document_updated, _id},
        %{assigns: %{editing_id: id, reload_deferred?: true}} = socket
      )
      when not is_nil(id),
      do: {:noreply, socket}

  def handle_info({:document_updated, _id}, %{assigns: %{editing_id: id}} = socket)
      when not is_nil(id),
      do: {:noreply, socket |> assign(reload_deferred?: true) |> restream_docs()}

  def handle_info({:document_updated, _id}, socket), do: {:noreply, schedule_reload(socket)}

  def handle_info(
        :reload_now,
        %{assigns: %{editing_id: id, reload_deferred?: true}} = socket
      )
      when not is_nil(id),
      do: {:noreply, assign(socket, reload_pending?: false)}

  def handle_info(:reload_now, %{assigns: %{editing_id: id}} = socket) when not is_nil(id) do
    {:noreply,
     socket
     |> assign(reload_pending?: false, reload_deferred?: true)
     |> restream_docs()}
  end

  def handle_info(:reload_now, socket),
    do: {:noreply, socket |> assign(reload_pending?: false) |> load()}

  defp schedule_reload(%{assigns: %{reload_pending?: true}} = socket), do: socket

  defp schedule_reload(socket) do
    case reload_debounce_ms() do
      # Tests set 0: send/2 lands in the mailbox ahead of the next render call,
      # where send_after/3 would race it.
      0 -> send(self(), :reload_now)
      ms -> Process.send_after(self(), :reload_now, ms)
    end

    assign(socket, reload_pending?: true)
  end

  defp reload_debounce_ms,
    do: Application.get_env(:mcp_web, :documents_reload_debounce_ms, @reload_debounce_ms)

  # ── events ──────────────────────────────────────────────────────────────────

  # Required: phx-change is what makes the client hand its selection to the
  # server at all. The entries land in conf before this runs; nothing to add.
  @impl true
  def handle_event("validate", _params, socket), do: {:noreply, socket}

  # No submit button: auto_upload consumes every entry as it lands. This only
  # keeps an Enter keypress from natively submitting the form and navigating away.
  def handle_event("save", _params, socket), do: {:noreply, socket}

  def handle_event("reload", _params, socket), do: {:noreply, load(socket)}

  def handle_event("reprocess", %{"id" => id, "stage" => stage}, socket) do
    id = String.to_integer(id)

    case Mcp.Documents.reprocess(id, stage) do
      {:ok, _} ->
        Mcp.Approvals.console_audit(socket.assigns.owner, "vault_reprocess", "##{id} #{stage}")

        {:noreply,
         socket
         |> put_flash(:info, "Reprocess queued (#{stage}) — the status updates live.")
         |> load()}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("text", %{"id" => id}, socket) do
    id = String.to_integer(id)

    if socket.assigns.text_id == id do
      {:noreply, socket |> assign(text_id: nil, text: nil) |> restream_docs()}
    else
      {:noreply,
       socket
       |> assign(text_id: id, text: Mcp.Documents.get_pages(id, 1, 20))
       |> restream_docs()}
    end
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :document, ref)}

  # One form drives all three controls; any change resets the page size.
  def handle_event("filter", params, socket) do
    {:noreply,
     socket
     |> assign(
       q: presence(params["q"]),
       status: presence(params["status"]),
       doctype: presence(params["doctype"]),
       limit: 50,
       active_folder_key: nil,
       active_folder: nil,
       expanded_id: nil,
       editing_id: nil,
       text_id: nil,
       text: nil
     )
     |> load()}
  end

  def handle_event("show_more", _params, socket),
    do: {:noreply, socket |> update(:limit, &min(&1 + 50, 200)) |> load()}

  def handle_event("toggle_folder", %{"key" => key}, socket) do
    next_key =
      cond do
        socket.assigns.active_folder_key == key -> nil
        Map.has_key?(socket.assigns.folder_index, key) -> key
        true -> socket.assigns.active_folder_key
      end

    {:noreply,
     socket
     |> assign(
       active_folder_key: next_key,
       active_folder: nil,
       limit: 50,
       expanded_id: nil,
       editing_id: nil,
       text_id: nil,
       text: nil
     )
     |> load()}
  end

  def handle_event("expand", %{"id" => id}, socket) do
    id = String.to_integer(id)

    {:noreply,
     socket
     |> assign(expanded_id: if(socket.assigns.expanded_id == id, do: nil, else: id))
     |> restream_docs()}
  end

  def handle_event("edit", %{"id" => id}, socket),
    do: {:noreply, socket |> assign(editing_id: String.to_integer(id)) |> restream_docs()}

  def handle_event("cancel_edit", _params, socket) do
    socket = assign(socket, editing_id: nil)

    {:noreply,
     if(socket.assigns.reload_deferred?,
       do: load(socket),
       else: restream_docs(socket)
     )}
  end

  def handle_event("save_edit", %{"doc" => params}, socket) do
    id = String.to_integer(params["id"])

    changes = %{
      title: params["title"],
      doctype: params["doctype"],
      correspondent: params["correspondent"],
      doc_date: params["doc_date"],
      language: params["language"],
      summary: params["summary"],
      tags: split_tags(params["tags"])
    }

    case Mcp.Documents.update(id, changes) do
      {:ok, doc} ->
        Mcp.Approvals.console_audit(socket.assigns.owner, "vault_update", doc["filename"])

        {:noreply,
         socket
         |> assign(editing_id: nil)
         |> put_flash(:info, "Document \"#{doc["filename"]}\" updated.")
         |> load()}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    id = String.to_integer(id)

    case Mcp.Documents.soft_delete(id) do
      {:ok, _} ->
        Mcp.Approvals.console_audit(socket.assigns.owner, "vault_delete", "document #{id}")

        {:noreply,
         socket
         |> put_flash(:info, "Document deleted (re-upload the same file to restore it).")
         |> load()}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp tally_empty?(tally), do: tally == @empty_tally

  # The running tally — the replacement for the single end-of-submit flash
  # (100 files must not mean 100 flashes).
  defp tally_summary(tally) do
    [
      tally.stored > 0 && "#{tally.stored} stored",
      tally.duplicate > 0 && "#{tally.duplicate} already in the vault",
      tally.restored > 0 && "#{tally.restored} restored",
      tally.failed > 0 && "#{tally.failed} failed"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp presence(nil), do: nil

  defp presence(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> t
    end
  end

  defp filtered?(assigns), do: not is_nil(assigns.q || assigns.status || assigns.doctype)

  defp active_folder(assigns, folder_index) do
    if filtered?(assigns),
      do: nil,
      else: Map.get(folder_index, assigns.active_folder_key)
  end

  defp folder_summary(%{"doctype" => doctype, "count" => count}) do
    key = folder_key(doctype)

    %{
      key: key,
      dom_key: if(is_nil(doctype), do: @unfiled_folder_key, else: dom_key(doctype)),
      doctype: doctype,
      label: folder_label(doctype),
      count: count,
      active?: false
    }
  end

  defp folder_key(nil), do: @unfiled_folder_key
  defp folder_key(doctype), do: "doctype:" <> Base.url_encode64(doctype, padding: false)

  defp dom_key(doctype), do: Base.url_encode64(doctype, padding: false)
  defp folder_dom_id(folder), do: "document-folder-#{folder.dom_key}"
  defp doc_dom_id(doc), do: "doc-#{doc["id"]}"

  defp folder_label(nil), do: "Unfiled"

  defp folder_label(doctype) do
    Map.get_lazy(@known_folder_labels, doctype, fn ->
      words = String.split(doctype, "_", trim: true)

      words
      |> pluralize_last_word()
      |> Enum.join(" ")
      |> String.capitalize()
    end)
  end

  defp pluralize_last_word([]), do: ["Documents"]

  defp pluralize_last_word(words) do
    {head, [last]} = Enum.split(words, -1)

    plural =
      cond do
        String.ends_with?(last, "s") -> last
        String.ends_with?(last, "y") -> String.trim_trailing(last, "y") <> "ies"
        true -> last <> "s"
      end

    head ++ [plural]
  end

  defp folder_list_opts(%{doctype: nil}, limit), do: %{missing_doctype: true, limit: limit}
  defp folder_list_opts(%{doctype: doctype}, limit), do: %{doctype: doctype, limit: limit}

  defp stream_folders(socket) do
    active_key = socket.assigns.active_folder_key

    folders =
      Enum.map(socket.assigns.folder_summaries, &Map.put(&1, :active?, &1.key == active_key))

    stream(socket, :folders, folders, reset: true)
  end

  defp restream_docs(socket), do: stream(socket, :docs, socket.assigns.loaded_docs, reset: true)

  defp folder_supporting_copy(%{doctype: nil}), do: "awaiting or missing type"
  defp folder_supporting_copy(%{doctype: doctype}), do: doctype

  defp results_title(assigns) do
    cond do
      assigns.q -> "Search results"
      assigns.status -> "Status results"
      assigns.doctype -> "Type results"
      true -> "Results"
    end
  end

  defp folder_document_total(assigns) do
    case assigns.active_folder do
      %{count: count} -> count
      _ -> assigns.docs_count
    end
  end

  defp more_documents?(%{view_mode: :folder} = assigns),
    do: assigns.docs_count < folder_document_total(assigns)

  defp more_documents?(%{view_mode: :results} = assigns),
    do: assigns.docs_count >= assigns.limit

  # The edit form submits tags comma-separated (commas are forbidden IN tags).
  defp split_tags(nil), do: []

  defp split_tags(value) when is_binary(value) do
    value |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  # Both limits are quoted in the UI copy — derive them so the copy cannot drift
  # from the constants it describes. (human_size/1 would render "50.0 MB" here.)
  defp max_entries, do: @max_entries
  defp max_mb, do: div(Mcp.Documents.max_bytes(), 1_048_576)

  defp upload_error_to_string(:too_large), do: "larger than #{max_mb()} MB"
  defp upload_error_to_string(:not_accepted), do: "not an accepted file type"

  defp upload_error_to_string(:too_many_files),
    do: "too many files in one drop (max #{@max_entries}) — drop the rest once these land"

  defp upload_error_to_string(other), do: "upload failed (#{inspect(other)})"

  defp human_size(nil), do: "—"

  defp human_size(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 1)} MB"
      bytes >= 1024 -> "#{div(bytes, 1024)} KB"
      true -> "#{bytes} B"
    end
  end

  # SQLite datetime('now') columns carry "YYYY-MM-DD HH:MM:SS" (UTC); parse hoisted
  # to Console.Components (documents render an absent time as "—").
  defp ts(s), do: rel_time_sqlite(s, "—")

  defp status_pill("ready"), do: "tc-pill-ok"
  defp status_pill("failed"), do: "tc-pill-err"
  defp status_pill(_), do: "tc-pill-idle"

  # ── render ──────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:documents} path="~/documents" flash={@flash}>
      <.prompt path="~/documents" cmd="vault ls" />

      <.cmd_note>
        originals are stored encrypted at rest on a dedicated volume · dedup by content ·
        delete is soft (re-upload restores) · OCR + classification fill title/type once the
        pipeline runs
      </.cmd_note>

      <div class="tc-statgrid grid grid-cols-2 sm:grid-cols-4 mb-6">
        <.stat
          label="DOCUMENTS"
          value={if(@load_error, do: "—", else: to_string(@stats["documents"]))}
          sub="in the vault"
        />
        <.stat
          label="RECEIVED"
          value={if(@load_error, do: "—", else: to_string(@stats["by_status"]["received"] || 0))}
          sub="awaiting pipeline"
        />
        <.stat
          label="READY"
          value={if(@load_error, do: "—", else: to_string(@stats["by_status"]["ready"] || 0))}
          sub="text extracted"
          tone={if(!@load_error and (@stats["by_status"]["ready"] || 0) > 0, do: "green")}
        />
        <.stat
          label="FAILED"
          value={if(@load_error, do: "—", else: to_string(@stats["by_status"]["failed"] || 0))}
          sub="need attention"
          tone={if(!@load_error and (@stats["by_status"]["failed"] || 0) > 0, do: "red")}
        />
      </div>

      <.section_title>› add_documents</.section_title>
      <form
        id="doc-upload"
        phx-submit="save"
        phx-change="validate"
        class="tc-card-strong tc-card-pad text-sm mb-7"
      >
        <p class="muted text-[12px] mb-3">
          # PDF, PNG/JPEG/AVIF scans, DOCX, PPTX · up to {max_mb()} MB each ·
          they store themselves as they land — drop {max_entries()} at a time, as many times as you like
        </p>
        <div
          phx-drop-target={@uploads.document.ref}
          class="mb-3"
          style="border:1.5px dashed var(--line);border-radius:6px;text-align:center"
        >
          <label
            for={@uploads.document.ref}
            class="tc-label"
            style="cursor:pointer;display:block;padding:26px 18px;margin:0"
          >
            drop files here or click to choose
          </label>
          <.live_file_input upload={@uploads.document} class="sr-only" />
        </div>

        <%!-- The running tally replaces the old end-of-submit flash. --%>
        <p
          :if={not tally_empty?(@tally)}
          id="doc-upload-tally"
          class="text-[12px] mb-2"
          role="status"
          aria-live="polite"
        >
          <span class="mono" style="color:var(--green)">✓</span>
          <span>{tally_summary(@tally)}</span>
          <span :if={@uploads.document.entries != []} class="muted">
            · {length(@uploads.document.entries)} still uploading
          </span>
        </p>

        <p
          :for={err <- @tally.errors}
          class="text-[11.5px] mb-1 mono"
          style="color:var(--red)"
          role="alert"
        >
          ! {err}
        </p>

        <div :for={entry <- @uploads.document.entries} class="mb-2 text-[12px] mono">
          <span>{entry.client_name}</span>
          <span class="muted">· {human_size(entry.client_size)} · {entry.progress}%</span>
          <progress
            value={entry.progress}
            max="100"
            style="vertical-align:middle;width:110px;height:6px"
            aria-label={"Upload progress of #{entry.client_name}"}
          >
            {entry.progress}%
          </progress>
          <button
            type="button"
            class="tc-btn-link"
            phx-click="cancel_upload"
            phx-value-ref={entry.ref}
            aria-label={"Cancel upload of #{entry.client_name}"}
          >
            cancel
          </button>
          <p
            :for={err <- upload_errors(@uploads.document, entry)}
            class="text-[11.5px]"
            style="color:var(--red)"
            role="alert"
          >
            ! {entry.client_name}: {upload_error_to_string(err)}
          </p>
        </div>

        <p
          :for={err <- upload_errors(@uploads.document)}
          class="text-[11.5px] mb-2"
          style="color:var(--red)"
          role="alert"
        >
          ! {upload_error_to_string(err)}
        </p>
      </form>

      <.section_title>
        vault
        <span class="dim">
          <%= if @load_error do %>
            // unavailable
          <% else %>
            // {@folder_count} {pluralize(@folder_count, "folder")} · {@stats["documents"]} {pluralize(
              @stats["documents"],
              "document"
            )} total
          <% end %>
        </span>
      </.section_title>

      <form
        id="doc-filter"
        phx-change="filter"
        class="tc-filterbar mb-4 flex flex-wrap items-end gap-[13px]"
      >
        <div style="flex:1;min-width:180px;max-width:360px">
          <label class="tc-label" for="docsearch-q">filter (filename / title)</label>
          <input
            type="text"
            id="docsearch-q"
            name="q"
            value={@q}
            placeholder="lab report…"
            autocomplete="off"
            phx-debounce="250"
            class="tc-input"
          />
        </div>
        <div style="min-width:130px">
          <label class="tc-label" for="docsearch-status">status</label>
          <select id="docsearch-status" name="status" class="tc-select">
            <option value="" selected={is_nil(@status)}>— any —</option>
            <option
              :for={s <- ~w(received processing ready failed)}
              value={s}
              selected={@status == s}
            >
              {s}
            </option>
          </select>
        </div>
        <div style="min-width:150px">
          <label class="tc-label" for="docsearch-doctype">doctype</label>
          <select id="docsearch-doctype" name="doctype" class="tc-select">
            <option value="" selected={is_nil(@doctype)}>— any —</option>
            <option :for={d <- @doctypes} value={d} selected={@doctype == d}>{d}</option>
          </select>
        </div>
      </form>

      <div :if={@load_error} id="document-load-error" class="tc-empty mb-7" role="alert">
        <p>{@load_error}</p>
        <button type="button" class="tc-btn tc-btn-sm mt-3" phx-click="reload">retry</button>
      </div>

      <p
        :if={!@load_error and @view_mode == :folders and @folder_count == 0}
        id="document-results-empty"
        class="tc-empty mb-7"
      >
        ∅ no documents yet — upload one above
      </p>

      <div
        :if={!@load_error and @view_mode in [:folders, :folder] and @folder_count > 0}
        id="document-folders"
        class="tc-document-folders mb-4"
        role="list"
        phx-update="stream"
        aria-label="Document folders by type"
      >
        <section
          :for={{dom_id, folder} <- @streams.folders}
          id={dom_id}
          class={["tc-card tc-document-folder", folder.active? && "active"]}
          role="listitem"
          data-doctype={folder.doctype || ""}
        >
          <button
            id={"document-folder-toggle-#{folder.dom_key}"}
            type="button"
            class="tc-document-folder-toggle"
            phx-click="toggle_folder"
            phx-value-key={folder.key}
            phx-disable-with={
              if(folder.active?, do: "Closing #{folder.label}…", else: "Loading #{folder.label}…")
            }
            aria-expanded={to_string(folder.active?)}
            aria-controls={"document-folder-contents-#{folder.dom_key}"}
          >
            <span class="tc-document-folder-caret" aria-hidden="true">
              {if folder.active?, do: "▾", else: "▸"}
            </span>
            <span class="tc-document-folder-icon" aria-hidden="true"></span>
            <span class="tc-document-folder-identity">
              <span class="tc-document-folder-name">{folder.label}</span>
              <span class="tc-document-folder-type">{folder_supporting_copy(folder)}</span>
            </span>
            <span
              id={"document-folder-count-#{folder.dom_key}"}
              class="tc-document-folder-count"
            >
              {folder.count} {pluralize(folder.count, "document")}
            </span>
          </button>
        </section>
      </div>

      <section
        :if={!@load_error and @view_mode in [:folder, :results]}
        id={
          if(@view_mode == :folder,
            do: "document-folder-contents-#{@active_folder.dom_key}",
            else: "document-filter-results"
          )
        }
        class={["mb-7", @view_mode == :folder && "tc-document-folder-contents"]}
        role="region"
        aria-labelledby={
          if(@view_mode == :folder,
            do: "document-folder-toggle-#{@active_folder.dom_key}",
            else: "document-results-title"
          )
        }
      >
        <div class="tc-document-results-head">
          <div>
            <h3 id="document-results-title" class="tc-document-results-title">
              {if @view_mode == :folder, do: @active_folder.label, else: results_title(assigns)}
            </h3>
            <p class="tc-document-results-meta">
              <%= if @view_mode == :folder do %>
                {folder_supporting_copy(@active_folder)} · {@docs_count} of {folder_document_total(
                  assigns
                )} loaded
              <% else %>
                {@docs_count} {pluralize(@docs_count, "document")} shown
              <% end %>
            </p>
          </div>
          <button
            :if={@view_mode == :folder}
            type="button"
            class="tc-btn-link"
            phx-click="toggle_folder"
            phx-value-key={@active_folder.key}
          >
            close folder
          </button>
        </div>

        <p
          :if={@docs_count == 0}
          id="document-results-empty"
          class="tc-empty"
        >
          ∅ no documents match the current filters
        </p>

        <div
          :if={@docs_count > 0}
          id="document-list"
          class="flex flex-col gap-2"
          role="list"
          phx-update="stream"
          aria-live="polite"
        >
          <article
            :for={{dom_id, d} <- @streams.docs}
            class="tc-card"
            id={dom_id}
            role="listitem"
          >
            <button
              type="button"
              class={[
                "tc-document-row-toggle flex flex-wrap items-center gap-x-[9px] gap-y-1",
                @expanded_id == d["id"] && "active"
              ]}
              phx-click="expand"
              phx-value-id={d["id"]}
              aria-expanded={to_string(@expanded_id == d["id"])}
              aria-controls={"doc-body-#{d["id"]}"}
              aria-label={"#{if @expanded_id == d["id"], do: "Collapse", else: "Expand"} #{d["filename"]}"}
            >
              <span class="mono faint" aria-hidden="true">
                {if @expanded_id == d["id"], do: "▾", else: "▸"}
              </span>
              <span class="text-[14px] font-extrabold green">{d["title"] || d["filename"]}</span>
              <span class={["tc-pill", status_pill(d["status"])]}>
                {d["status"]}{if d["status"] == "processing" and d["stage"], do: " · #{d["stage"]}"}
              </span>
              <span :if={d["doctype"]} class="tc-chip sm tc-chip-read">{d["doctype"]}</span>
              <span class="text-[11.5px] muted">{human_size(d["byte_size"])}</span>
              <span class="text-[11.5px] muted" title={d["inserted_at"]}>
                added {ts(d["inserted_at"])}
              </span>
              <span style="flex:1"></span>
              <span class="text-[11.5px] mono muted">#{d["id"]}</span>
            </button>

            <div
              :if={@expanded_id == d["id"] and @editing_id != d["id"]}
              id={"doc-body-#{d["id"]}"}
              class="tc-card-pad"
              style="padding:14px 20px"
            >
              <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
                <div>
                  <div class="tc-label">file</div>
                  <div class="text-[12.5px] mono" style="overflow-wrap:anywhere">
                    {d["filename"]} · {human_size(d["byte_size"])}
                  </div>
                </div>
                <div>
                  <div class="tc-label">correspondent / date</div>
                  <div class="text-[12.5px]">
                    {d["correspondent"] || "—"} · {d["doc_date"] || "—"}
                  </div>
                </div>
                <div>
                  <div class="tc-label">tags</div>
                  <div class="text-[12.5px]">
                    <span :if={d["tags"] == []} class="faint">none</span>
                    <span :for={t <- d["tags"]} class="tc-chip sm tc-chip-read">{t}</span>
                  </div>
                </div>
              </div>

              <div :if={d["summary"]} class="mb-3">
                <div class="tc-label">summary</div>
                <div class="text-[12px]" style="color:var(--ink-2)">{d["summary"]}</div>
              </div>

              <div
                :if={d["status"] == "failed" and d["last_error"] not in [nil, ""]}
                class="text-[11.5px] mono mb-3"
                style="color:var(--red)"
                role="alert"
              >
                ! {d["stage"]}: {d["last_error"]}
              </div>

              <div class="flex flex-wrap items-center gap-[13px]">
                <a
                  href={"/documents/#{d["id"]}/download"}
                  class="tc-btn-link"
                  download={d["filename"]}
                  aria-label={"Download #{d["filename"]}"}
                >
                  download
                </a>
                <button
                  :if={(d["page_count"] || 0) > 0}
                  class="tc-btn-link"
                  phx-click="text"
                  phx-value-id={d["id"]}
                  aria-expanded={to_string(@text_id == d["id"])}
                  aria-controls={"doc-text-#{d["id"]}"}
                  aria-label={"Extracted text of #{d["filename"]}"}
                >
                  {if @text_id == d["id"], do: "hide text", else: "text"}
                </button>
                <button
                  class="tc-btn-link"
                  phx-click="edit"
                  phx-value-id={d["id"]}
                  aria-label={"Edit metadata of #{d["filename"]}"}
                >
                  edit
                </button>
                <button
                  :if={d["status"] != "processing"}
                  class="tc-btn-link"
                  phx-click="reprocess"
                  phx-value-id={d["id"]}
                  phx-value-stage="ocr"
                  aria-label={"Re-run OCR for #{d["filename"]}"}
                >
                  re-run ocr
                </button>
                <button
                  :if={d["status"] != "processing" and (d["page_count"] || 0) > 0}
                  class="tc-btn-link"
                  phx-click="reprocess"
                  phx-value-id={d["id"]}
                  phx-value-stage="classify"
                  aria-label={"Re-classify #{d["filename"]}"}
                >
                  re-classify
                </button>
                <button
                  class="tc-btn-link tc-btn-link-danger"
                  phx-click="delete"
                  phx-value-id={d["id"]}
                  data-confirm={"Delete \"#{d["filename"]}\"? (soft delete — re-uploading restores it)"}
                  aria-label={"Delete #{d["filename"]}"}
                >
                  delete
                </button>
              </div>

              <div
                :if={@text_id == d["id"] and @text}
                id={"doc-text-#{d["id"]}"}
                class="mt-3"
                style="border-top:1px solid var(--line-3);padding-top:10px"
                role="region"
                aria-label={"Extracted text of #{d["filename"]}"}
              >
                <p class="tc-note">
                  # {@text["total_pages"]} pages extracted{if @text["truncated"],
                    do: " · showing the first #{length(@text["pages"])}"}
                </p>
                <div :for={p <- @text["pages"]} class="mb-2">
                  <div class="tc-label">page {p["page_no"]}</div>
                  <%!-- phx-no-format: pre-wrap renders indentation --%>
                  <div
                    class="text-[12px] mono"
                    style="white-space:pre-wrap;color:var(--ink-2);background:var(--surface-2);border:1px solid var(--line-3);border-radius:5px;padding:8px 10px;max-height:260px;overflow-y:auto"
                    phx-no-format
                  >{p["markdown"]}</div>
                </div>
              </div>
            </div>

            <form
              :if={@editing_id == d["id"]}
              id={"doc-edit-#{d["id"]}"}
              phx-submit="save_edit"
              class="tc-card-pad text-sm"
              style="padding:14px 20px"
            >
              <input type="hidden" name="doc[id]" value={d["id"]} />
              <p :if={@reload_deferred?} class="tc-note mb-3" role="status">
                # a live update arrived · save or cancel to refresh this folder
              </p>
              <div class="grid grid-cols-1 sm:grid-cols-3 gap-[13px] mb-3">
                <div>
                  <label class="tc-label" for={"edit-title-#{d["id"]}"}>title</label>
                  <input
                    type="text"
                    id={"edit-title-#{d["id"]}"}
                    name="doc[title]"
                    value={d["title"]}
                    class="tc-input"
                  />
                </div>
                <div>
                  <label class="tc-label" for={"edit-doctype-#{d["id"]}"}>doctype</label>
                  <input
                    type="text"
                    id={"edit-doctype-#{d["id"]}"}
                    name="doc[doctype]"
                    value={d["doctype"]}
                    placeholder="lab_report, invoice, contract…"
                    class="tc-input"
                  />
                </div>
                <div>
                  <label class="tc-label" for={"edit-correspondent-#{d["id"]}"}>correspondent</label>
                  <input
                    type="text"
                    id={"edit-correspondent-#{d["id"]}"}
                    name="doc[correspondent]"
                    value={d["correspondent"]}
                    class="tc-input"
                  />
                </div>
                <div>
                  <label class="tc-label" for={"edit-date-#{d["id"]}"}>document date</label>
                  <input
                    type="date"
                    id={"edit-date-#{d["id"]}"}
                    name="doc[doc_date]"
                    value={d["doc_date"]}
                    class="tc-input"
                  />
                </div>
                <div>
                  <label class="tc-label" for={"edit-language-#{d["id"]}"}>language</label>
                  <input
                    type="text"
                    id={"edit-language-#{d["id"]}"}
                    name="doc[language]"
                    value={d["language"]}
                    placeholder="de"
                    class="tc-input"
                  />
                </div>
                <div>
                  <label class="tc-label" for={"edit-tags-#{d["id"]}"}>tags (comma-separated)</label>
                  <input
                    type="text"
                    id={"edit-tags-#{d["id"]}"}
                    name="doc[tags]"
                    value={Enum.join(d["tags"], ", ")}
                    class="tc-input"
                  />
                </div>
              </div>
              <label class="tc-label" for={"edit-summary-#{d["id"]}"}>summary</label>
              <textarea
                id={"edit-summary-#{d["id"]}"}
                name="doc[summary]"
                rows="3"
                class="tc-input mb-3"
                style="width:100%"
              >{d["summary"]}</textarea>
              <div class="flex flex-wrap items-center gap-[13px]">
                <button type="submit" class="tc-btn tc-btn-primary">› save</button>
                <button type="button" class="tc-btn-link" phx-click="cancel_edit">cancel</button>
              </div>
            </form>
          </article>
        </div>

        <div :if={more_documents?(assigns)} class="mt-4 flex items-center gap-3">
          <button
            :if={@limit < 200}
            type="button"
            class="tc-btn tc-btn-sm"
            phx-click="show_more"
          >
            show more
          </button>
          <span class="faint text-[11.5px]">
            showing the first {@docs_count} {pluralize(@docs_count, "document")}{if @limit >= 200,
              do: " (the cap) — refine the filter to find the rest"}
          </span>
        </div>
      </section>
    </.console_layout>
    """
  end
end
