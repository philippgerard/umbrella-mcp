defmodule McpWeb.Console.InspectorLive do
  @moduledoc """
  Owner-only, curated inspection of allowlisted records and logical assets.

  Every query is reconstructed from URL state and delegated to the fail-closed
  Inspector catalog. Expanding a row is the explicit boundary that loads its
  detail and lazy payload fields.
  """
  use McpWeb, :live_view

  import McpWeb.Console.Components

  alias Mcp.Inspector
  alias Mcp.Inspector.{Asset, Assets, Collection, Field, Relation, Row}

  @asset_contexts [
    %{name: :documents, title: "Documents", collection: "Originals"},
    %{name: :food, title: "Food", collection: "Photos"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Inspector",
       catalog: catalog_navigation(),
       state: nil,
       page: nil,
       row: nil,
       assets: [],
       selected_asset: nil,
       next_cursor: nil,
       error: nil,
       detail_error: nil,
       verification: %{},
       verification_generation: 0
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case normalize_view(params["view"]) do
      "assets" -> {:noreply, load_assets(socket, params)}
      "records" -> {:noreply, load_records(socket, params)}
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    state = socket.assigns.state

    changes = %{
      q: clean_query(params["q"]),
      filter_field: clean(params["filter_field"], 100),
      filter_op: clean(params["filter_op"], 20),
      filter_value: clean(params["filter_value"], 1_000),
      sort: clean(params["sort"], 100),
      direction: clean(params["direction"], 10),
      cursor: nil,
      selected: nil
    }

    {:noreply, push_patch(socket, to: inspector_path(state, changes))}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply,
     push_patch(socket,
       to:
         inspector_path(socket.assigns.state, %{
           q: nil,
           filter_field: nil,
           filter_op: nil,
           filter_value: nil,
           cursor: nil,
           selected: nil
         })
     )}
  end

  def handle_event("navigate", params, socket) do
    changes = %{
      context: clean(params["context"], 100),
      collection: clean(params["collection"], 100),
      cursor: nil,
      selected: nil,
      q: nil,
      filter_field: nil,
      filter_op: nil,
      filter_value: nil
    }

    {:noreply, push_patch(socket, to: inspector_path(socket.assigns.state, changes))}
  end

  def handle_event("select_row", %{"id" => id}, socket) do
    selected = if socket.assigns.state.selected == id, do: nil, else: clean(id, 2_048)

    {:noreply,
     push_patch(socket, to: inspector_path(socket.assigns.state, %{selected: selected}))}
  end

  def handle_event("select_asset", %{"id" => id}, socket) do
    selected = if socket.assigns.state.selected == id, do: nil, else: clean(id, 256)

    {:noreply,
     push_patch(socket, to: inspector_path(socket.assigns.state, %{selected: selected}))}
  end

  def handle_event("verify_asset", %{"kind" => kind, "id" => id}, socket) do
    case current_asset(socket, kind, id) do
      %Asset{} = asset ->
        fingerprint = asset_fingerprint(asset)

        if Map.get(socket.assigns.verification, asset.id) == :verifying do
          {:noreply, socket}
        else
          generation = socket.assigns.verification_generation

          socket =
            socket
            |> update(:verification, &Map.put(&1, asset.id, :verifying))
            |> start_async({:verify_asset, generation, fingerprint}, fn ->
              verify_asset(asset.kind, asset.record_id)
            end)

          {:noreply, socket}
        end

      nil ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:verify_asset, generation, fingerprint}, {:ok, result}, socket) do
    socket =
      if generation == socket.assigns.verification_generation do
        if verification_current?(socket, fingerprint, result) do
          put_verification(socket, fingerprint, verification_result(result.verification))
        else
          clear_verification(socket, fingerprint)
        end
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_async({:verify_asset, generation, fingerprint}, {:exit, _reason}, socket) do
    socket =
      if generation == socket.assigns.verification_generation do
        if current_asset_fingerprint?(socket, fingerprint) do
          put_verification(socket, fingerprint, :unavailable)
        else
          clear_verification(socket, fingerprint)
        end
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:inspector} path="~/inspector" flash={@flash}>
      <.prompt path="~/inspector" cmd="inspect --read-only" />
      <.cmd_note>
        curated records and logical assets · exact stored values · no SQL, writes, exports, or paths
      </.cmd_note>

      <div class="tc-inspector-top">
        <nav class="tc-inspector-views" aria-label="Inspector view">
          <.link
            patch={
              inspector_path(@state, %{
                view: "records",
                context: "health",
                collection: nil,
                cursor: nil,
                selected: nil
              })
            }
            class={["tc-inspector-view", @state.view == "records" && "active"]}
            aria-current={if(@state.view == "records", do: "page")}
          >
            Records
          </.link>
          <.link
            patch={
              inspector_path(@state, %{
                view: "assets",
                context: "documents",
                collection: nil,
                cursor: nil,
                selected: nil
              })
            }
            class={["tc-inspector-view", @state.view == "assets" && "active"]}
            aria-current={if(@state.view == "assets", do: "page")}
          >
            Assets
          </.link>
        </nav>

        <div class="tc-inspector-access" role="status" aria-live="polite">
          <span class="dot" aria-hidden="true"></span>
          <span>passkey window</span>
          <span
            id="inspector-expiry"
            phx-hook=".InspectorExpiry"
            phx-update="ignore"
            data-until={@inspector_access_until}
          >
            expires at {expiry_time(@inspector_access_until)} UTC
          </span>
        </div>
      </div>

      <%= if @state.view == "records" do %>
        <.records_view
          catalog={@catalog}
          state={@state}
          page={@page}
          row={@row}
          error={@error}
          detail_error={@detail_error}
        />
      <% else %>
        <.assets_view
          state={@state}
          assets={@assets}
          selected_asset={@selected_asset}
          next_cursor={@next_cursor}
          error={@error}
          verification={@verification}
        />
      <% end %>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".InspectorExpiry">
        export default {
          mounted() {
            const render = () => {
              const until = Number(this.el.dataset.until || 0)
              const remaining = Math.max(0, until - Math.floor(Date.now() / 1000))
              const minutes = Math.floor(remaining / 60)
              const seconds = String(remaining % 60).padStart(2, "0")
              this.el.textContent = remaining > 0 ? `expires in ${minutes}:${seconds}` : "expired"
            }
            render()
            this.timer = window.setInterval(render, 1000)
          },
          destroyed() { if (this.timer) window.clearInterval(this.timer) }
        }
      </script>
    </.console_layout>
    """
  end

  attr :catalog, :list, required: true
  attr :state, :map, required: true
  attr :page, :any, required: true
  attr :row, :any, default: nil
  attr :error, :any, default: nil
  attr :detail_error, :any, default: nil

  defp records_view(assigns) do
    ~H"""
    <div class="tc-inspector-mobile">
      <form id="inspector-mobile-record-nav" phx-change="navigate">
        <label class="tc-label" for="inspector-mobile-context">Context</label>
        <select id="inspector-mobile-context" name="context" class="tc-select strong">
          <option
            :for={context <- @catalog}
            value={context.name}
            selected={context.name == @state.context}
          >
            {context.title}
          </option>
        </select>
        <label class="tc-label mt-2" for="inspector-mobile-collection">Collection</label>
        <select id="inspector-mobile-collection" name="collection" class="tc-select strong">
          <option
            :for={collection <- current_catalog_collections(@catalog, @state.context)}
            value={collection.name}
            selected={collection.name == @state.collection_name}
          >
            {collection.title}
          </option>
        </select>
      </form>
    </div>

    <div class="tc-inspector-grid">
      <aside class="tc-inspector-rail" aria-label="Inspector collections">
        <div class="tc-inspector-rail-label">Record catalog</div>
        <%= for context <- @catalog do %>
          <div class="tc-inspector-context">{context.title}</div>
          <.link
            :for={collection <- context.collections}
            patch={
              inspector_path(@state, %{
                context: context.name,
                collection: collection.name,
                cursor: nil,
                selected: nil,
                q: nil,
                filter_field: nil,
                filter_op: nil,
                filter_value: nil
              })
            }
            class={[
              "tc-inspector-collection",
              context.name == @state.context and collection.name == @state.collection_name and
                "active"
            ]}
            aria-current={
              if(context.name == @state.context and collection.name == @state.collection_name,
                do: "page"
              )
            }
          >
            {collection.title}
          </.link>
        <% end %>
      </aside>

      <section id="inspector-records" aria-labelledby="inspector-collection-title" class="min-w-0">
        <div class="flex items-start justify-between gap-3 flex-wrap mb-2">
          <div>
            <h2 id="inspector-collection-title" class="tc-h2 mb-1">{@state.collection.title}</h2>
            <span class="tc-pill tc-pill-idle">{@state.collection.classification}</span>
          </div>
          <span class="faint text-[10.5px]">50-row keyset page · no total</span>
        </div>

        <p class="tc-inspector-warning">{@state.collection.semantic_warning}</p>

        <.record_filters state={@state} />

        <p :if={@error} id="inspector-query-error" class="tc-empty" role="alert">
          {query_error(@error)}
        </p>

        <p
          :if={!@error and not is_nil(@detail_error) and is_nil(@row)}
          id="inspector-detail-error"
          class="tc-empty"
          role="alert"
        >
          {query_error(@detail_error)}
        </p>

        <p
          :if={!@error and is_nil(@detail_error) and @page.rows == []}
          id="inspector-records-empty"
          class="tc-empty"
        >
          ∅ no rows match this cataloged query
        </p>

        <div
          :if={!@error and selected_row_off_page?(@page.rows, @row)}
          id="inspector-selected-record"
          class="tc-card tc-inspector-detail mb-3"
        >
          <p class="faint text-[10.5px] mb-3">
            selected record outside this keyset page · page ordering unchanged
          </p>
          <.record_detail collection={@state.collection} row={@row} state={@state} />
        </div>

        <div :if={!@error and @page.rows != []} class="tc-card mb-3" style="overflow:auto">
          <table class="tc-table tc-reflow" id="inspector-record-table">
            <thead>
              <tr>
                <th :for={field <- preview_fields(@state.collection)} scope="col">{field.label}</th>
              </tr>
            </thead>
            <tbody>
              <%= for record <- @page.rows do %>
                <tr
                  id={row_dom_id(record.id)}
                  class={["clickable", @state.selected == record.id && "tc-row-active"]}
                  role="button"
                  tabindex="0"
                  aria-expanded={to_string(@state.selected == record.id)}
                  aria-controls={row_detail_dom_id(record.id)}
                  phx-click="select_row"
                  phx-value-id={record.id}
                  phx-keydown="select_row"
                  phx-key="Enter"
                >
                  <td
                    :for={field <- preview_fields(@state.collection)}
                    data-label={field.label}
                    class="mono text-[11.5px]"
                  >
                    <.raw_value value={record.values[Atom.to_string(field.name)]} />
                  </td>
                </tr>
                <tr :if={@state.selected == record.id} id={row_detail_dom_id(record.id)}>
                  <td
                    colspan={length(preview_fields(@state.collection))}
                    class="tc-detail-cell"
                    style="padding:0"
                  >
                    <div class="tc-inspector-detail">
                      <p :if={@detail_error} class="tc-empty" role="alert">
                        {query_error(@detail_error)}
                      </p>
                      <.record_detail
                        :if={@row && @row.id == record.id}
                        collection={@state.collection}
                        row={@row}
                        state={@state}
                      />
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>

        <div :if={!@error and @page.next_cursor} class="flex justify-end">
          <.link
            id="inspector-next-page"
            patch={inspector_path(@state, %{cursor: @page.next_cursor, selected: nil})}
            class="tc-btn tc-btn-sm"
          >
            next 50 →
          </.link>
        </div>
      </section>
    </div>
    """
  end

  attr :state, :map, required: true

  defp record_filters(assigns) do
    ~H"""
    <form
      id="inspector-record-filters"
      phx-change="filter"
      class="tc-filterbar flex flex-wrap items-center gap-2 mb-[13px]"
    >
      <div :if={@state.collection.searchable_fields != []} class="tc-field flex-1 min-w-[180px]">
        <span class="sigil">/</span>
        <input
          id="inspector-search"
          name="q"
          value={@state.q}
          maxlength="256"
          placeholder="search approved text fields…"
          autocomplete="off"
          phx-debounce="250"
        />
      </div>
      <input :if={@state.collection.searchable_fields == []} type="hidden" name="q" value="" />
      <select
        name="filter_field"
        class="tc-select strong"
        aria-label="Filter field"
        style="width:auto"
      >
        <option value="">filter field…</option>
        <option
          :for={field <- filterable_fields(@state.collection)}
          value={field.name}
          selected={@state.filter_field == field.name}
        >
          {field.label}
        </option>
      </select>
      <select
        name="filter_op"
        class="tc-select strong"
        aria-label="Filter operator"
        style="width:auto"
      >
        <option
          :for={operator <- filter_operators(@state)}
          value={operator}
          selected={@state.filter_op == operator}
        >
          {operator_label(operator)}
        </option>
      </select>
      <input
        class="tc-input strong"
        style="width:160px"
        name="filter_value"
        value={@state.filter_value}
        placeholder="exact stored value"
        aria-label="Filter value"
        phx-debounce="250"
      />
      <select name="sort" class="tc-select strong" aria-label="Sort field" style="width:auto">
        <option
          :for={field <- sortable_fields(@state.collection)}
          value={field.name}
          selected={@state.sort == field.name}
        >
          sort: {field.label}
        </option>
      </select>
      <select name="direction" class="tc-select strong" aria-label="Sort direction" style="width:auto">
        <option value="desc" selected={@state.direction == :desc}>descending</option>
        <option value="asc" selected={@state.direction == :asc}>ascending</option>
      </select>
      <button type="button" phx-click="clear_filters" class="tc-btn tc-btn-sm">clear</button>
    </form>
    """
  end

  attr :collection, :any, required: true
  attr :row, :any, required: true
  attr :state, :map, required: true

  defp record_detail(assigns) do
    ~H"""
    <div class="flex items-center justify-between gap-2 flex-wrap mb-3">
      <span class="faint text-[10.5px]">exact row · lazy payloads loaded by this expansion</span>
      <.link
        :if={record_asset_path(@collection, @row)}
        patch={record_asset_path(@collection, @row)}
        class="tc-btn tc-btn-sm"
      >
        logical asset →
      </.link>
    </div>

    <div class="tc-inspector-fields">
      <%= for field <- detail_fields(@collection) do %>
        <div class="tc-inspector-field-name">
          {field.label}
          <span :if={field.lazy?} class="tc-pill tc-pill-idle ml-1">lazy</span>
        </div>
        <div class="tc-inspector-field-value">
          <.raw_value value={@row.values[Atom.to_string(field.name)]} block={field.lazy?} />
          <.interpretation value={@row.interpretations[Atom.to_string(field.name)]} />
          <.relation_link
            :for={relation <- relations_for(@collection, field.name)}
            relation={relation}
            value={@row.values[Atom.to_string(field.name)]}
            state={@state}
          />
        </div>
      <% end %>
    </div>
    """
  end

  attr :value, :any, required: true
  attr :block, :boolean, default: false

  defp raw_value(assigns) do
    ~H"""
    <span :if={is_nil(@value)} class="tc-inspector-null">NULL</span>
    <pre :if={!is_nil(@value) and @block} class="tc-pre">{raw_text(@value)}</pre>
    <span :if={!is_nil(@value) and !@block} class="tc-inspector-raw-value">{raw_text(@value)}</span>
    """
  end

  attr :value, :any, default: nil

  defp interpretation(assigns) do
    ~H"""
    <span :if={interpretation_text(@value)} class="tc-inspector-interpretation">
      ↳ {interpretation_text(@value)}
    </span>
    """
  end

  attr :relation, :any, required: true
  attr :value, :any, required: true
  attr :state, :map, required: true

  defp relation_link(assigns) do
    ~H"""
    <.link
      :if={!is_nil(@value)}
      patch={relation_path(@state, @relation, @value)}
      class="tc-inspector-interpretation"
    >
      ↳ related {humanize(@relation.target_context)} / {humanize(@relation.target_collection)}
    </.link>
    """
  end

  attr :state, :map, required: true
  attr :assets, :list, required: true
  attr :selected_asset, :any, default: nil
  attr :next_cursor, :string, default: nil
  attr :error, :any, default: nil
  attr :verification, :map, required: true

  defp assets_view(assigns) do
    assigns = assign(assigns, :asset_contexts, @asset_contexts)

    ~H"""
    <div class="tc-inspector-mobile">
      <form id="inspector-mobile-asset-nav" phx-change="navigate">
        <label class="tc-label" for="inspector-mobile-asset-context">Asset context</label>
        <select id="inspector-mobile-asset-context" name="context" class="tc-select strong">
          <option
            :for={context <- @asset_contexts}
            value={context.name}
            selected={Atom.to_string(context.name) == @state.context}
          >
            {context.title} · {context.collection}
          </option>
        </select>
      </form>
    </div>

    <div class="tc-inspector-grid">
      <aside class="tc-inspector-rail" aria-label="Logical asset collections">
        <div class="tc-inspector-rail-label">Logical assets</div>
        <%= for context <- @asset_contexts do %>
          <div class="tc-inspector-context">{context.title}</div>
          <.link
            patch={inspector_path(@state, %{context: context.name, cursor: nil, selected: nil})}
            class={[
              "tc-inspector-collection",
              Atom.to_string(context.name) == @state.context && "active"
            ]}
            aria-current={if(Atom.to_string(context.name) == @state.context, do: "page")}
          >
            {context.collection}
          </.link>
        <% end %>
      </aside>

      <section id="inspector-assets" aria-labelledby="inspector-assets-title" class="min-w-0">
        <div class="flex items-start justify-between gap-3 flex-wrap mb-3">
          <div>
            <h2 id="inspector-assets-title" class="tc-h2 mb-1">{humanize(@state.context)} assets</h2>
            <span class="faint text-[10.5px]">record-resolved · no paths or bucket keys</span>
          </div>
          <span class="faint text-[10.5px]">50-row keyset page · no storage scan</span>
        </div>

        <p :if={@error} id="inspector-asset-error" class="tc-empty" role="alert">
          {query_error(@error)}
        </p>
        <p :if={!@error and @assets == []} id="inspector-assets-empty" class="tc-empty">
          ∅ no logical assets in this collection
        </p>

        <article
          :if={!@error and selected_asset_off_page?(@assets, @selected_asset)}
          id="inspector-selected-asset"
          class="tc-card tc-inspector-selected-asset mb-3"
        >
          <p class="faint text-[10.5px] mb-2">
            selected asset outside this keyset page · page ordering unchanged
          </p>
          <div class="flex items-start justify-between gap-2">
            <div class="min-w-0">
              <h3 class="tc-inspector-asset-title">{@selected_asset.title}</h3>
              <p class="tc-inspector-asset-meta">
                {@selected_asset.filename} · {raw_text(@selected_asset.byte_size)} bytes · {@selected_asset.storage}
              </p>
            </div>
            <span class={asset_state_class(asset_state(@selected_asset, @verification))}>
              {asset_state(@selected_asset, @verification)}
            </span>
          </div>
          <div class="tc-inspector-asset-actions">
            <button
              type="button"
              phx-click="verify_asset"
              phx-value-kind={@selected_asset.kind}
              phx-value-id={@selected_asset.record_id}
              class="tc-btn tc-btn-sm"
              disabled={asset_state(@selected_asset, @verification) == :verifying}
            >
              {if(asset_state(@selected_asset, @verification) == :verifying,
                do: "verifying…",
                else: "verify integrity"
              )}
            </button>
            <a
              href={asset_content_path(@selected_asset)}
              target={if(@selected_asset.disposition == :inline, do: "_blank")}
              rel={if(@selected_asset.disposition == :inline, do: "noreferrer")}
              class="tc-btn tc-btn-sm"
            >
              {if(@selected_asset.disposition == :inline, do: "open", else: "download")}
            </a>
          </div>
          <div class="mt-3 pt-3" style="border-top:1px solid var(--line-3)">
            <.asset_detail asset={@selected_asset} verification={@verification} />
          </div>
        </article>

        <div
          :if={!@error and @assets != []}
          class="tc-card tc-inspector-asset-list"
        >
          <div
            id="inspector-asset-list-head"
            class="tc-inspector-asset-list-grid tc-inspector-asset-list-head"
            aria-hidden="true"
          >
            <span></span>
            <span>Asset</span>
            <span>Filename</span>
            <span>Bytes</span>
            <span>Storage</span>
            <span>Integrity</span>
          </div>

          <div id="inspector-asset-list" role="list">
            <article
              :for={asset <- @assets}
              id={asset_dom_id(asset)}
              class={["tc-inspector-asset-row", @state.selected == asset.id && "active"]}
              role="listitem"
            >
              <button
                type="button"
                phx-click="select_asset"
                phx-value-id={asset.id}
                class="tc-inspector-asset-list-grid tc-inspector-asset-summary"
                aria-expanded={to_string(@state.selected == asset.id)}
                aria-controls={asset_detail_dom_id(asset)}
              >
                <span class="tc-inspector-asset-caret" aria-hidden="true">
                  {if(@state.selected == asset.id, do: "▾", else: "▸")}
                </span>
                <span class="tc-inspector-asset-title">{asset.title}</span>
                <span class="tc-inspector-asset-filename">{asset.filename}</span>
                <span class="tc-inspector-asset-bytes mono">{raw_text(asset.byte_size)}</span>
                <span class="tc-inspector-asset-storage">{asset.storage}</span>
                <span
                  class={[
                    asset_state_class(asset_state(asset, @verification)),
                    "tc-inspector-asset-state"
                  ]}
                  role="status"
                  aria-live="polite"
                  aria-atomic="true"
                >
                  {asset_state(asset, @verification)}
                </span>
              </button>

              <div
                :if={@state.selected == asset.id}
                id={asset_detail_dom_id(asset)}
                class="tc-inspector-asset-detail"
              >
                <.asset_detail asset={asset} verification={@verification} />

                <div class="tc-inspector-asset-actions">
                  <button
                    type="button"
                    phx-click="verify_asset"
                    phx-value-kind={asset.kind}
                    phx-value-id={asset.record_id}
                    class="tc-btn tc-btn-sm"
                    disabled={asset_state(asset, @verification) == :verifying}
                  >
                    {if(asset_state(asset, @verification) == :verifying,
                      do: "verifying…",
                      else: "verify integrity"
                    )}
                  </button>
                  <a
                    href={asset_content_path(asset)}
                    target={if(asset.disposition == :inline, do: "_blank")}
                    rel={if(asset.disposition == :inline, do: "noreferrer")}
                    class="tc-btn tc-btn-sm"
                  >
                    {if(asset.disposition == :inline, do: "open", else: "download")}
                  </a>
                </div>
              </div>
            </article>
          </div>
        </div>

        <div :if={!@error and @next_cursor} class="flex justify-end mt-3">
          <.link
            id="inspector-assets-next-page"
            patch={inspector_path(@state, %{cursor: @next_cursor, selected: nil})}
            class="tc-btn tc-btn-sm"
          >
            next 50 →
          </.link>
        </div>
      </section>
    </div>
    """
  end

  attr :asset, :any, required: true
  attr :verification, :map, required: true

  defp asset_detail(assigns) do
    ~H"""
    <div class="tc-inspector-fields">
      <div class="tc-inspector-field-name">record id</div>
      <div class="tc-inspector-field-value">
        <span class="tc-inspector-raw-value mono">{@asset.record_id}</span>
      </div>
      <div class="tc-inspector-field-name">content type</div>
      <div class="tc-inspector-field-value">
        <span class="tc-inspector-raw-value mono">{@asset.content_type}</span>
      </div>
      <div class="tc-inspector-field-name">expected sha-256</div>
      <div class="tc-inspector-field-value">
        <span class="tc-inspector-raw-value mono">{@asset.sha256 || "NULL"}</span>
      </div>
      <div :if={@asset.date} class="tc-inspector-field-name">record date</div>
      <div :if={@asset.date} class="tc-inspector-field-value">
        <span class="tc-inspector-raw-value mono">{raw_text(@asset.date)}</span>
      </div>
      <div :if={@asset.detail} class="tc-inspector-field-name">semantics</div>
      <div :if={@asset.detail} class="tc-inspector-field-value">
        <span class="tc-inspector-raw-value">{@asset.detail}</span>
      </div>
      <div class="tc-inspector-field-name">integrity</div>
      <div class="tc-inspector-field-value" role="status" aria-live="polite">
        {asset_state(@asset, @verification)}
      </div>
    </div>
    """
  end

  defp load_records(socket, params) do
    state = record_state(params)

    opts = %{
      q: state.q,
      sort: state.sort,
      direction: state.direction,
      cursor: state.cursor,
      filters: state.filters
    }

    case Inspector.list_rows(state.context, state.collection_name, opts) do
      {:ok, page} ->
        {row, detail_error} = load_row(state)

        assign(socket,
          state: %{state | sort: page.sort, direction: page.direction},
          page: page,
          row: row,
          assets: [],
          selected_asset: nil,
          next_cursor: page.next_cursor,
          error: nil,
          detail_error: detail_error,
          verification: %{},
          verification_generation: socket.assigns.verification_generation + 1
        )

      {:error, reason} ->
        assign(socket,
          state: state,
          page: %{rows: [], next_cursor: nil},
          row: nil,
          assets: [],
          selected_asset: nil,
          next_cursor: nil,
          error: reason,
          detail_error: nil,
          verification: %{},
          verification_generation: socket.assigns.verification_generation + 1
        )
    end
  end

  defp load_row(%{selected: nil}), do: {nil, nil}

  defp load_row(state) do
    case Inspector.get_row(state.context, state.collection_name, state.selected) do
      {:ok, row} -> {row, nil}
      {:error, reason} -> {nil, reason}
    end
  end

  defp load_assets(socket, params) do
    state = asset_state(params)

    case Assets.list(state.context, %{cursor: state.cursor}) do
      {:ok, %{assets: assets, next_cursor: next_cursor}} ->
        selected_asset = selected_asset(state.context, state.selected, assets)

        assign(socket,
          state: state,
          page: nil,
          row: nil,
          assets: assets,
          selected_asset: selected_asset,
          next_cursor: next_cursor,
          error: nil,
          detail_error: nil,
          verification: %{},
          verification_generation: socket.assigns.verification_generation + 1
        )

      {:error, reason} ->
        assign(socket,
          state: state,
          page: nil,
          row: nil,
          assets: [],
          selected_asset: nil,
          next_cursor: nil,
          error: reason,
          detail_error: nil,
          verification: %{},
          verification_generation: socket.assigns.verification_generation + 1
        )
    end
  end

  defp record_state(params) do
    contexts = Inspector.contexts()
    context = pick_context(contexts, params["context"], :health)
    collections = Inspector.collections(context)
    collection = pick_collection(collections, params["collection"])
    filter_field = pick_field(collection, collection.filterable_fields, params["filter_field"])
    filter_op = pick_operator(filter_field, params["filter_op"])
    filter_value = clean(params["filter_value"], 1_000) || ""
    sort = pick_field_name(collection.sortable_fields, params["sort"], collection.default_sort)

    direction =
      case params["direction"] do
        "asc" -> :asc
        "desc" -> :desc
        _ -> collection.default_direction
      end

    filters =
      if filter_field && filter_value != "" do
        %{
          Atom.to_string(filter_field.name) => %{
            "op" => Atom.to_string(filter_op),
            "value" => filter_value
          }
        }
      else
        %{}
      end

    %{
      view: "records",
      context: Atom.to_string(context),
      collection_name: Atom.to_string(collection.name),
      collection: collection,
      q: clean_query(params["q"]) || "",
      filter_field: filter_field && filter_field.name,
      filter_op: filter_op,
      filter_value: filter_value,
      filters: filters,
      sort: sort,
      direction: direction,
      cursor: clean(params["cursor"], 4_096),
      selected: clean(params["selected"], 2_048)
    }
  end

  defp asset_state(params) do
    context = if params["context"] == "food", do: "food", else: "documents"

    %{
      view: "assets",
      context: context,
      collection_name: nil,
      collection: nil,
      q: nil,
      filter_field: nil,
      filter_op: nil,
      filter_value: nil,
      filters: %{},
      sort: nil,
      direction: nil,
      cursor: clean(params["cursor"], 4_096),
      selected: clean(params["selected"], 256)
    }
  end

  defp catalog_navigation do
    Enum.map(Inspector.contexts(), fn context ->
      %{
        name: Atom.to_string(context.name),
        title: context.title,
        collections:
          Enum.map(Inspector.collections(context.name), fn collection ->
            %{name: Atom.to_string(collection.name), title: collection.title}
          end)
      }
    end)
  end

  defp pick_context(contexts, requested, fallback) do
    case Enum.find(contexts, &(Atom.to_string(&1.name) == requested)) do
      nil -> fallback
      context -> context.name
    end
  end

  defp pick_collection(collections, requested) do
    Enum.find(collections, &(Atom.to_string(&1.name) == requested)) || List.first(collections)
  end

  defp pick_field(collection, allowed, requested) do
    Enum.find(collection.fields, fn field ->
      field.name in allowed and Atom.to_string(field.name) == requested
    end)
  end

  defp pick_field_name(allowed, requested, fallback) do
    Enum.find(allowed, &(Atom.to_string(&1) == requested)) || fallback
  end

  defp pick_operator(nil, _requested), do: nil

  defp pick_operator(%Field{filter_ops: operators}, requested) do
    Enum.find(operators, &(Atom.to_string(&1) == requested)) || List.first(operators)
  end

  defp preview_fields(%Collection{} = collection),
    do: fields(collection, collection.preview_fields)

  defp detail_fields(%Collection{} = collection), do: fields(collection, collection.detail_fields)

  defp filterable_fields(%Collection{} = collection),
    do: fields(collection, collection.filterable_fields)

  defp sortable_fields(%Collection{} = collection),
    do: fields(collection, collection.sortable_fields)

  defp fields(collection, names) do
    Enum.map(names, fn name -> Enum.find(collection.fields, &(&1.name == name)) end)
  end

  defp filter_operators(%{filter_field: nil}), do: [:exact]

  defp filter_operators(%{collection: collection, filter_field: field}) do
    case Enum.find(collection.fields, &(&1.name == field)) do
      nil -> [:exact]
      selected -> selected.filter_ops
    end
  end

  defp relations_for(collection, field),
    do: Enum.filter(collection.relations, &(&1.field == field))

  defp relation_path(state, %Relation{} = relation, value) do
    inspector_path(state, %{
      view: "records",
      context: relation.target_context,
      collection: relation.target_collection,
      filter_field: relation.target_field,
      filter_op: :exact,
      filter_value: raw_text(value),
      q: nil,
      cursor: nil,
      selected: nil,
      sort: nil,
      direction: nil
    })
  end

  defp record_asset_path(%Collection{context: :documents, name: :documents}, %Row{} = row) do
    case row.values["id"] do
      id when is_integer(id) ->
        inspector_path(nil, %{view: "assets", context: "documents", selected: "document:#{id}"})

      _ ->
        nil
    end
  end

  defp record_asset_path(%Collection{context: :food, name: :entries}, %Row{} = row) do
    case {row.values["id"], row.values["image_storage"]} do
      {id, storage} when is_integer(id) and storage in ["local", "archived"] ->
        inspector_path(nil, %{view: "assets", context: "food", selected: "food_photo:#{id}"})

      _ ->
        nil
    end
  end

  defp record_asset_path(_collection, _row), do: nil

  defp selected_asset(_context, nil, _assets), do: nil

  defp selected_asset(context, selected, assets) do
    Enum.find(assets, &(&1.id == selected)) || resolve_selected_asset(context, selected)
  end

  defp resolve_selected_asset(context, selected) do
    expected_kind = if context == "documents", do: "document", else: "food_photo"

    case String.split(selected, ":", parts: 2) do
      [^expected_kind, id] ->
        case Assets.get(expected_kind, id) do
          {:ok, asset} -> asset
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp selected_row_off_page?(_rows, nil), do: false
  defp selected_row_off_page?(rows, selected), do: not Enum.any?(rows, &(&1.id == selected.id))

  defp selected_asset_off_page?(_assets, nil), do: false

  defp selected_asset_off_page?(assets, selected),
    do: not Enum.any?(assets, &(&1.id == selected.id))

  defp current_catalog_collections(catalog, context) do
    case Enum.find(catalog, &(&1.name == context)) do
      nil -> []
      found -> found.collections
    end
  end

  defp inspector_path(state, changes) do
    base =
      if state do
        %{
          view: state.view,
          context: state.context,
          collection: state.collection_name,
          q: state.q,
          filter_field: state.filter_field,
          filter_op: state.filter_op,
          filter_value: state.filter_value,
          sort: state.sort,
          direction: state.direction,
          cursor: state.cursor,
          selected: state.selected
        }
      else
        %{}
      end

    params =
      base
      |> Map.merge(changes)
      |> Enum.reduce(%{}, fn
        {_key, nil}, acc -> acc
        {_key, ""}, acc -> acc
        {key, value}, acc -> Map.put(acc, Atom.to_string(key), url_value(value))
      end)

    case URI.encode_query(params) do
      "" -> "/inspector"
      query -> "/inspector?" <> query
    end
  end

  defp normalize_view("assets"), do: "assets"
  defp normalize_view(_), do: "records"

  defp clean(value, max) when is_binary(value) do
    value = String.slice(value, 0, max)
    if value == "", do: nil, else: value
  end

  defp clean(_value, _max), do: nil

  defp clean_query(value) when is_binary(value) do
    value = truncate_utf8(value, 256)
    if value == "", do: nil, else: value
  end

  defp clean_query(_value), do: nil

  defp truncate_utf8(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  defp truncate_utf8(value, max_bytes) do
    value
    |> binary_part(0, max_bytes)
    |> trim_invalid_utf8()
  end

  defp trim_invalid_utf8(value) do
    if String.valid?(value) do
      value
    else
      trim_invalid_utf8(binary_part(value, 0, byte_size(value) - 1))
    end
  end

  defp url_value(value) when is_atom(value), do: Atom.to_string(value)
  defp url_value(value), do: to_string(value)

  defp raw_text(value) when is_binary(value), do: value
  defp raw_text(value) when is_integer(value) or is_float(value), do: to_string(value)
  defp raw_text(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp interpretation_text(nil), do: nil

  defp interpretation_text(interpretation) when is_map(interpretation) do
    label = interpretation[:label] || interpretation["label"] || "interpreted"
    value = interpretation[:value] || interpretation["value"]

    if is_nil(value), do: nil, else: "#{label}: #{value}"
  end

  defp interpretation_text(_), do: nil

  defp operator_label(:contains), do: "contains"
  defp operator_label(:exact), do: "equals"
  defp operator_label(:gte), do: "at least"
  defp operator_label(:lte), do: "at most"

  defp query_error({:schema_drift, detail}),
    do: "schema drift — collection disabled (#{schema_drift_detail(detail)})"

  defp query_error(reason) when reason in [:timeout, :query_timeout],
    do: "query timed out after the configured read-only limit"

  defp query_error(:unknown_collection), do: "collection is not in the Inspector allowlist"
  defp query_error(:invalid_cursor), do: "cursor is invalid for this cataloged query"
  defp query_error(:invalid_filter), do: "filter is not approved for this field"
  defp query_error(:invalid_query), do: "search is limited to 256 UTF-8 bytes"
  defp query_error(:search_not_supported), do: "search is not approved for this collection"
  defp query_error(:not_found), do: "record not found"
  defp query_error(_), do: "read-only source unavailable"

  defp schema_drift_detail(detail) when is_map(detail) do
    case detail[:missing_columns] || detail["missing_columns"] || detail[:missing] ||
           detail["missing"] do
      fields when is_list(fields) -> "missing required fields: #{Enum.join(fields, ", ")}"
      _ -> "required schema does not match"
    end
  end

  defp schema_drift_detail(_), do: "required schema does not match"

  defp verification_state(reason) when reason in [:size_mismatch, :hash_mismatch], do: :mismatch
  defp verification_state(reason) when reason in [:missing, :not_found], do: :missing
  defp verification_state(:unavailable), do: :unavailable
  defp verification_state(_), do: :unavailable

  defp verification_result({:ok, %Asset{state: state}}), do: state
  defp verification_result({:error, reason}), do: verification_state(reason)
  defp verification_result(_), do: :unavailable

  defp verify_asset(kind, record_id) do
    verification = asset_verifier().(kind, record_id)

    current_fingerprint =
      case Assets.get(kind, record_id) do
        {:ok, %Asset{} = asset} -> asset_fingerprint(asset)
        _ -> nil
      end

    %{verification: verification, current_fingerprint: current_fingerprint}
  end

  defp asset_verifier do
    Application.get_env(:mcp_web, :inspector_asset_verifier, &Assets.verify/2)
  end

  defp verification_current?(socket, fingerprint, result) do
    result.current_fingerprint == fingerprint and current_asset_fingerprint?(socket, fingerprint)
  end

  defp current_asset_fingerprint?(socket, fingerprint) do
    Enum.any?(visible_assets(socket), &(asset_fingerprint(&1) == fingerprint))
  end

  defp current_asset(socket, kind, record_id) do
    Enum.find(visible_assets(socket), fn asset ->
      Atom.to_string(asset.kind) == kind and to_string(asset.record_id) == record_id
    end)
  end

  defp visible_assets(socket) do
    [socket.assigns[:selected_asset] | socket.assigns.assets]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
  end

  defp asset_fingerprint(%Asset{} = asset), do: {asset.id, asset.byte_size, asset.sha256}

  defp put_verification(socket, {asset_id, _byte_size, _sha256}, state) do
    update(socket, :verification, &Map.put(&1, asset_id, state))
  end

  defp clear_verification(socket, {asset_id, _byte_size, _sha256}) do
    update(socket, :verification, &Map.delete(&1, asset_id))
  end

  defp asset_state(asset, verification), do: Map.get(verification, asset.id, asset.state)
  defp asset_state_class(:verifying), do: "tc-pill tc-pill-idle"
  defp asset_state_class(:verified), do: "tc-pill tc-pill-ok"
  defp asset_state_class(:present), do: "tc-pill tc-pill-ok"
  defp asset_state_class(:unverified), do: "tc-pill tc-pill-idle"
  defp asset_state_class(:missing), do: "tc-pill tc-pill-err"
  defp asset_state_class(:mismatch), do: "tc-pill tc-pill-err"
  defp asset_state_class(_), do: "tc-pill tc-pill-off"

  defp asset_content_path(asset),
    do: "/inspector/assets/#{asset.kind}/#{asset.record_id}/content"

  defp row_dom_id(id), do: "inspector-row-" <> short_hash(id)
  defp row_detail_dom_id(id), do: "inspector-row-detail-" <> short_hash(id)
  defp asset_dom_id(asset), do: "inspector-asset-" <> short_hash(asset.id)
  defp asset_detail_dom_id(asset), do: "inspector-asset-detail-" <> short_hash(asset.id)

  defp short_hash(value) do
    :crypto.hash(:sha256, to_string(value))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 12)
  end

  defp expiry_time(until) when is_integer(until) do
    until |> DateTime.from_unix!() |> Calendar.strftime("%H:%M:%S")
  end

  defp expiry_time(_), do: "—"

  defp humanize(value) do
    value |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end
end
