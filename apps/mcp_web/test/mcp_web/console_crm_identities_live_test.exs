defmodule McpWeb.Console.CrmIdentitiesLiveTest.FakeChatActivity do
  use Agent

  def start_link(initial), do: Agent.start_link(fn -> initial end, name: __MODULE__)

  def list_identities(%{status: status, limit: limit}) do
    Agent.get(__MODULE__, fn state ->
      if state.list_mode == :error do
        {:error, :storage_unavailable}
      else
        rows =
          state.rows
          |> Enum.filter(&(&1["status"] == status))
          |> Enum.sort_by(& &1["id"], :desc)
          |> Enum.map(&Map.drop(&1, ["suggested_contact", "match_basis", "match_state"]))

        {:ok, %{identities: Enum.take(rows, limit), total: length(rows)}}
      end
    end)
  end

  def load_review(status, limit, opts \\ []) do
    review_mode =
      Agent.get_and_update(__MODULE__, fn state ->
        {state.review_mode,
         state
         |> Map.update!(:review_calls, &(&1 + 1))
         |> Map.update!(:review_opts, &[opts | &1])}
      end)

    case review_mode do
      {:gate, owner} ->
        send(owner, {:identity_review_started, self()})
        receive do: (:release_identity_review -> :ok)

      :error ->
        {:error, :carddav_unavailable}

      :bounded ->
        {:error, "contact_directory_bounded"}

      :incomplete ->
        :ok

      :ready ->
        :ok
    end

    cond do
      review_mode == :error ->
        {:error, :carddav_unavailable}

      review_mode == :bounded ->
        {:error, "contact_directory_bounded"}

      true ->
        Agent.get(__MODULE__, fn state ->
          rows =
            state.rows
            |> Enum.filter(&(&1["status"] == status))
            |> Enum.sort_by(& &1["id"], :desc)

          {rows, incomplete_suggestion_count} =
            if review_mode == :incomplete do
              {Enum.map(rows, &Map.put(&1, "match_state", "incomplete")), length(rows)}
            else
              {rows, Enum.count(rows, fn row -> row["match_state"] == "incomplete" end)}
            end

          {:ok,
           %{
             identities: Enum.take(rows, limit),
             total: length(rows),
             incomplete_suggestion_count: incomplete_suggestion_count
           }}
        end)
    end
  end

  def search_contacts(query) do
    await_mode(Agent.get(__MODULE__, & &1.search_mode), :contact_search)

    Agent.get_and_update(__MODULE__, fn state ->
      query = String.downcase(query)

      contacts =
        Enum.filter(state.contacts, fn contact ->
          [contact["name"], contact["uid"] | contact["phones"] ++ contact["emails"]]
          |> Enum.any?(&String.contains?(String.downcase(&1), query))
        end)

      result = %{
        contacts: contacts,
        source_truncated?: state.search_source_truncated?,
        contact_points_incomplete?: state.search_contact_points_incomplete?
      }

      {{:ok, result}, update_in(state.searches, &[query | &1])}
    end)
  end

  def confirm_identity(id, revision, uid) do
    await_mode(Agent.get(__MODULE__, & &1.confirm_mode), :identity_confirmation)

    Agent.get_and_update(__MODULE__, fn state ->
      with {:ok, row} <- fetch_row(state.rows, id),
           true <- row["status"] == "candidate",
           true <- row["revision"] == revision,
           %{} = contact <- Enum.find(state.contacts, &(&1["uid"] == uid)) do
        updated =
          row
          |> Map.put("status", "confirmed")
          |> Map.put("revision", revision + 1)
          |> Map.put("contact_uid", uid)
          |> Map.put("contact_name", contact["name"])
          |> Map.put("suggested_contact", nil)

        result = %{"id" => id, "status" => "confirmed", "contact_uid" => uid}
        {{:ok, result}, replace_row(state, updated)}
      else
        _ -> {{:error, :stale}, state}
      end
    end)
  end

  def confirm_suggested_identities(pairs) when is_list(pairs) do
    await_mode(Agent.get(__MODULE__, & &1.bulk_confirm_mode), :bulk_identity_confirmation)

    Agent.get_and_update(__MODULE__, fn state ->
      with true <- pairs != [],
           {:ok, rows} <- fetch_candidate_rows(state.rows, pairs),
           {:ok, updates} <- bulk_confirmation_updates(rows, state.contacts) do
        ids = Enum.map(updates, & &1["id"])
        new_state = Enum.reduce(updates, state, &replace_row(&2, &1))
        {{:ok, %{confirmed_ids: ids, count: length(ids)}}, new_state}
      else
        _ -> {{:error, :stale}, state}
      end
    end)
  end

  def ignore_identities(pairs) when is_list(pairs) do
    await_mode(Agent.get(__MODULE__, & &1.bulk_ignore_mode), :bulk_identity_ignore)

    Agent.get_and_update(__MODULE__, fn state ->
      with true <- pairs != [],
           {:ok, rows} <- fetch_candidate_rows(state.rows, pairs) do
        updates =
          Enum.map(rows, fn row ->
            row
            |> Map.put("status", "ignored")
            |> Map.put("revision", row["revision"] + 1)
            |> Map.put("contact_uid", nil)
            |> Map.put("contact_name", nil)
            |> Map.put("suggested_contact", nil)
          end)

        ids = Enum.map(updates, & &1["id"])
        new_state = Enum.reduce(updates, state, &replace_row(&2, &1))
        {{:ok, %{ignored_ids: ids, count: length(ids)}}, new_state}
      else
        _ -> {{:error, :stale}, state}
      end
    end)
  end

  def ignore_identity(id, revision) do
    transition(id, revision, fn row ->
      row
      |> Map.put("status", "ignored")
      |> Map.put("contact_uid", nil)
      |> Map.put("contact_name", nil)
      |> Map.put("suggested_contact", nil)
    end)
  end

  def reconsider_identity(id, revision) do
    transition(id, revision, fn row ->
      row
      |> Map.put("status", "candidate")
      |> Map.put("contact_uid", nil)
      |> Map.put("contact_name", nil)
      |> Map.put("suggested_contact", nil)
      |> Map.put("match_basis", "manual")
    end)
  end

  def row(id), do: Agent.get(__MODULE__, fn state -> elem(fetch_row(state.rows, id), 1) end)

  def bump_revision(id) do
    Agent.update(__MODULE__, fn state ->
      {:ok, row} = fetch_row(state.rows, id)
      replace_row(state, Map.update!(row, "revision", &(&1 + 1)))
    end)
  end

  def replace_rows(rows), do: Agent.update(__MODULE__, &Map.put(&1, :rows, rows))
  def searches, do: Agent.get(__MODULE__, &Enum.reverse(&1.searches))
  def set_review_mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :review_mode, mode))
  def set_list_mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :list_mode, mode))
  def set_search_mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :search_mode, mode))

  def set_search_source_truncated(value) when is_boolean(value),
    do: Agent.update(__MODULE__, &Map.put(&1, :search_source_truncated?, value))

  def set_search_contact_points_incomplete(value) when is_boolean(value),
    do: Agent.update(__MODULE__, &Map.put(&1, :search_contact_points_incomplete?, value))

  def set_confirm_mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :confirm_mode, mode))

  def set_bulk_confirm_mode(mode),
    do: Agent.update(__MODULE__, &Map.put(&1, :bulk_confirm_mode, mode))

  def set_bulk_ignore_mode(mode),
    do: Agent.update(__MODULE__, &Map.put(&1, :bulk_ignore_mode, mode))

  def review_calls, do: Agent.get(__MODULE__, & &1.review_calls)
  def review_opts, do: Agent.get(__MODULE__, &Enum.reverse(&1.review_opts))

  defp transition(id, revision, fun) do
    Agent.get_and_update(__MODULE__, fn state ->
      with {:ok, row} <- fetch_row(state.rows, id),
           true <- row["revision"] == revision do
        updated = row |> fun.() |> Map.put("revision", revision + 1)
        {{:ok, %{"id" => id, "status" => updated["status"]}}, replace_row(state, updated)}
      else
        _ -> {{:error, :stale}, state}
      end
    end)
  end

  defp fetch_row(rows, id) do
    case Enum.find(rows, &(&1["id"] == id)) do
      nil -> :error
      row -> {:ok, row}
    end
  end

  defp fetch_candidate_rows(rows, pairs) do
    selected =
      Enum.map(pairs, fn {id, revision} ->
        with {:ok, row} <- fetch_row(rows, id),
             true <- row["status"] == "candidate" and row["revision"] == revision do
          {:ok, row}
        else
          _ -> :error
        end
      end)

    if Enum.all?(selected, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(selected, &elem(&1, 1))},
      else: :error
  end

  defp bulk_confirmation_updates(rows, contacts) do
    updates =
      Enum.map(rows, fn row ->
        uid = get_in(row, ["suggested_contact", "uid"])

        case Enum.find(contacts, &(&1["uid"] == uid)) do
          nil ->
            :error

          contact ->
            {:ok,
             row
             |> Map.put("status", "confirmed")
             |> Map.put("revision", row["revision"] + 1)
             |> Map.put("contact_uid", uid)
             |> Map.put("contact_name", contact["name"])
             |> Map.put("suggested_contact", nil)}
        end
      end)

    if Enum.all?(updates, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(updates, &elem(&1, 1))},
      else: :error
  end

  defp replace_row(state, updated) do
    Map.update!(state, :rows, fn rows ->
      Enum.map(rows, fn row -> if row["id"] == updated["id"], do: updated, else: row end)
    end)
  end

  defp await_mode({:gate, owner}, event) do
    send(owner, {event, self()})
    receive do: ({:release, ^event} -> :ok)
  end

  defp await_mode(:ready, _event), do: :ok
end

defmodule McpWeb.Console.CrmIdentitiesLiveTest.FakeContactEnrichment do
  use Agent

  def start_link(initial), do: Agent.start_link(fn -> initial end, name: __MODULE__)

  def prepare(identity_id) do
    Agent.get_and_update(__MODULE__, fn state ->
      {state.result, %{state | calls: [identity_id | state.calls]}}
    end)
  end

  def prepare_batch(identity_ids) do
    Agent.get_and_update(__MODULE__, fn state ->
      {state.batch_result, %{state | batch_calls: [identity_ids | state.batch_calls]}}
    end)
  end

  def set_result(result), do: Agent.update(__MODULE__, &%{&1 | result: result})
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
  def set_batch_result(result), do: Agent.update(__MODULE__, &%{&1 | batch_result: result})
  def batch_calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.batch_calls))
end

defmodule McpWeb.Console.CrmIdentitiesLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias McpWeb.Console.CrmIdentitiesLiveTest.{FakeChatActivity, FakeContactEnrichment}

  @endpoint McpWeb.ConsoleEndpoint

  @repos [
    Mcp.Repos.Auth,
    Mcp.Repos.Approvals,
    Mcp.Repos.Llm,
    Mcp.Repos.Audit,
    Mcp.Repos.Secrets,
    Mcp.Repos.Health,
    Mcp.Repos.Parqet,
    Mcp.Repos.Music,
    Mcp.Repos.Environment,
    Mcp.Repos.SyncDiagnostics,
    Mcp.Repos.Food,
    Mcp.Repos.Email,
    Mcp.Repos.Crm
  ]

  setup do
    owners = Enum.map(@repos, &Ecto.Adapters.SQL.Sandbox.start_owner!(&1, shared: true))
    previous_module = Application.get_env(:mcp_web, :crm_chat_activity_module)
    previous_enrichment_module = Application.get_env(:mcp_web, :crm_contact_enrichment_module)
    previous_contacts = Application.get_env(:mcp, :crm_identity_contacts)
    previous_ingest_token = Application.get_env(:mcp, :beeper_ingest_token)
    Application.put_env(:mcp_web, :crm_chat_activity_module, FakeChatActivity)
    Application.put_env(:mcp_web, :crm_contact_enrichment_module, FakeContactEnrichment)
    Application.put_env(:mcp, :crm_identity_contacts, fn -> {:ok, contacts()} end)
    Application.delete_env(:mcp, :beeper_ingest_token)

    start_supervised!(
      {FakeChatActivity,
       %{
         rows: sample_rows(),
         contacts: contacts(),
         searches: [],
         review_mode: :ready,
         list_mode: :ready,
         review_calls: 0,
         review_opts: [],
         search_mode: :ready,
         search_source_truncated?: false,
         search_contact_points_incomplete?: false,
         confirm_mode: :ready,
         bulk_confirm_mode: :ready,
         bulk_ignore_mode: :ready
       }}
    )

    start_supervised!(
      {FakeContactEnrichment,
       %{
         result: {:error, :not_configured},
         calls: [],
         batch_result: {:error, :not_configured},
         batch_calls: []
       }}
    )

    on_exit(fn ->
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)

      if previous_module do
        Application.put_env(:mcp_web, :crm_chat_activity_module, previous_module)
      else
        Application.delete_env(:mcp_web, :crm_chat_activity_module)
      end

      if previous_enrichment_module do
        Application.put_env(
          :mcp_web,
          :crm_contact_enrichment_module,
          previous_enrichment_module
        )
      else
        Application.delete_env(:mcp_web, :crm_contact_enrichment_module)
      end

      if previous_contacts do
        Application.put_env(:mcp, :crm_identity_contacts, previous_contacts)
      else
        Application.delete_env(:mcp, :crm_identity_contacts)
      end

      if previous_ingest_token do
        Application.put_env(:mcp, :beeper_ingest_token, previous_ingest_token)
      else
        Application.delete_env(:mcp, :beeper_ingest_token)
      end
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "route is Console-authenticated and renders the explicit enrichment boundary", %{
    conn: conn
  } do
    assert {:error, {:redirect, %{to: "/login"}}} =
             build_conn()
             |> Plug.Test.init_test_session(%{})
             |> live("/crm/identities")

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(view, ".tc-nav.is-active[aria-current='page']", "crm")
    assert has_element?(view, "#crm-subnav[aria-label='CRM']")
    assert has_element?(view, "#crm-subnav-contacts[href='/crm']", "Contacts")

    assert has_element?(
             view,
             "#crm-subnav-identities[href='/crm/identities'][aria-current='page']",
             "Identity matching"
           )

    assert has_element?(view, "#contact-identity-review", "candidate identities")

    assert has_element?(view, "#contact-identity-table.tc-table.tc-reflow")
    assert has_element?(view, "#contact-identity-candidate-list[phx-update='stream']")

    assert has_element?(view, "main", "never requests message content")
    assert has_element?(view, "main", "names are context only")
    assert has_element?(view, "main", "nothing changes until you act")
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "the former Data Sources route remains an authenticated legacy alias", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/data-sources/contact-identities?status=confirmed")

    assert has_element?(view, ".tc-nav.is-active[aria-current='page']", "crm")
    assert has_element?(view, "#contact-identity-filter-confirmed[aria-current='page']")

    assert has_element?(
             view,
             "#contact-identity-filter-candidate[href='/crm/identities']"
           )

    assert has_element?(
             view,
             "#contact-identity-filter-ignored[href='/crm/identities?status=ignored']"
           )
  end

  test "Data Sources keeps CRM identity review on the CRM surfaces", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/data-sources")

    assert has_element?(
             view,
             "#data-source-crm-chat-activity-settings[href='/settings']",
             "configure"
           )

    refute has_element?(view, "#contact-identity-attention")
    refute has_element?(view, "#data-source-crm-chat-activity-settings[href='/crm/identities']")

    Application.put_env(:mcp, :beeper_ingest_token, String.duplicate("a", 32))
    render_click(element(view, "#data-sources-refresh"))

    assert has_element?(
             view,
             "#data-source-crm-chat-activity-settings[href='/settings']",
             "edit settings"
           )

    refute has_element?(view, "#contact-identity-attention")
    refute has_element?(view, "#data-source-crm-chat-activity-settings[href='/crm/identities']")
  end

  test "Data Sources shows fenced writer ownership and stages an exact secret-free release", %{
    conn: conn
  } do
    Application.put_env(:mcp, :beeper_ingest_token, String.duplicate("a", 32))
    now = System.system_time(:second)
    owner_hash = "private-installation-hash-canary"
    grant_hash = "private-writer-grant-hash-canary"

    Mcp.Repos.Crm.query!(
      """
      INSERT INTO crm_chat_writer_lease (
        singleton, owner_installation_hash, writer_epoch, grant_hash,
        lease_expires_at, released_at, revision, acquired_at, renewed_at
      ) VALUES (1, ?, 4, ?, ?, NULL, 9, ?, ?)
      """,
      [owner_hash, grant_hash, now + 900, now - 60, now]
    )

    {:ok, view, html} = live(conn, "/data-sources")

    assert has_element?(
             view,
             "#data-source-crm-chat-activity-writer-fencing",
             "enabled · writer epoch 4"
           )

    assert has_element?(
             view,
             "#data-source-crm-chat-activity-current-holder",
             "one compatible Companion holds the lease · identity not exposed"
           )

    assert has_element?(
             view,
             "#data-source-crm-chat-activity-writer-lease",
             "held · expires"
           )

    assert has_element?(
             view,
             "#data-source-crm-chat-activity-release-writer",
             "release writer lease"
           )

    refute html =~ owner_hash
    refute html =~ grant_hash

    view
    |> element("#data-source-crm-chat-activity-release-writer")
    |> render_click()

    assert has_element?(view, "#automation-approval-dialog", "approve this exact change")
    assert has_element?(view, "#automation-approval-dialog", "does not select another Mac")

    staged =
      Enum.find(
        Mcp.Approvals.list_pending(),
        &(&1.tool == "console.release_beeper_writer")
      )

    assert staged
    payload = Mcp.Approvals.resolved_payload(Mcp.Approvals.get(staged.id))
    assert payload["expected_revision"] == 9
    assert payload["reviewed_writer_epoch"] == 4
    assert is_binary(payload["created_by"])
    refute Map.has_key?(payload, "owner_installation_hash")
    refute Map.has_key?(payload, "grant_hash")
    refute Jason.encode!(payload) =~ owner_hash
    refute Jason.encode!(payload) =~ grant_hash

    assert Mcp.Repos.Crm.query!(
             "SELECT released_at, revision FROM crm_chat_writer_lease WHERE singleton = 1"
           ).rows == [[nil, 9]]

    view
    |> element("#automation-approval-cancel")
    |> render_click()

    assert Mcp.Approvals.get(staged.id).status == "denied"

    assert Mcp.Repos.Crm.query!(
             "SELECT released_at, revision FROM crm_chat_writer_lease WHERE singleton = 1"
           ).rows == [[nil, 9]]

    assert has_element?(
             view,
             ".tc-flash-info",
             "The current lease was not changed"
           )
  end

  test "sidebar assigns CRM digit 9 and LLM utility key l", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/data-sources")

    assert has_element?(view, ".tc-nav[href='/crm'] .k", "[9]")
    assert has_element?(view, ".tc-nav[href='/llm'] .k", "[l]")
    refute has_element?(view, ".tc-nav[href='/llm'] .k", "[9]")
  end

  test "candidate cards render allowlisted metadata and escape hostile labels", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-candidate-1[data-status='candidate'][data-match-basis='exact_phone']",
             "Alice Example"
           )

    assert has_element?(view, "#contact-identity-candidate-1", "+12025550100")
    assert has_element?(view, "#contact-identity-candidate-1", "alice_handle")
    refute has_element?(view, "#contact-identity-candidate-1", "beeper-account-a1b2c3d4")
    refute has_element?(view, "#contact-identity-candidate-1", "source account")
    assert has_element?(view, "#contact-identity-confirm-1", "link only")
    assert has_element?(view, "#contact-identity-confirm-enrich-1", "link + add")
    assert has_element?(view, "#contact-identity-choose-1", "choose another")
    assert has_element?(view, "#contact-identity-ignore-1", "ignore")

    html = render(view)
    refute html =~ "raw-peer-secret"
    refute html =~ "message body canary"
    refute html =~ "card-alice"
    refute html =~ "\u202Egpj.exe"
    assert html =~ "\\u{202E}"
    assert html =~ "<bdi"
  end

  test "candidate table supports safe server-held bulk selection and link only", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(view, "#contact-identity-bulk-controls")
    assert has_element?(view, "#contact-identity-select-1[phx-value-id='1']")
    refute has_element?(view, "#contact-identity-select-1[phx-value-uid]")
    refute has_element?(view, "#contact-identity-bulk-link-only[phx-value-uid]")

    view |> element("#contact-identity-select-exact") |> render_click()

    assert has_element?(view, "#contact-identity-select-1[checked]")
    assert has_element?(view, "#contact-identity-selection-status", "1 selected")
    refute has_element?(view, "#contact-identity-select-2[checked]")

    assert has_element?(
             view,
             "#contact-identity-select-all-shown[aria-checked='mixed']"
           )

    refute has_element?(view, "#contact-identity-bulk-link-only[disabled]")

    view |> element("#contact-identity-bulk-link-only") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    refute has_element?(view, "#contact-identity-candidate-1")
    assert has_element?(view, ".tc-flash-info", "linked locally")
    assert FakeChatActivity.review_calls() == 1
  end

  test "bulk ignore accepts selected local ids and removes only those rows", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")

    view |> element("#contact-identity-select-2") |> render_click()
    assert has_element?(view, "#contact-identity-bulk-ignore", "ignore (1)")
    view |> element("#contact-identity-bulk-ignore") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(2)["status"] == "ignored"
    assert has_element?(view, "#contact-identity-candidate-1")
    refute has_element?(view, "#contact-identity-candidate-2")
  end

  test "bulk link completion reloads the current status instead of patching its origin rows", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_bulk_confirm_mode({:gate, self()})

    view |> element("#contact-identity-select-exact") |> render_click()
    view |> element("#contact-identity-bulk-link-only") |> render_click()
    assert_receive {:bulk_identity_confirmation, task_pid}

    view |> element("#contact-identity-filter-confirmed") |> render_click()
    assert has_element?(view, "#contact-identity-filter-confirmed[aria-current='page']")
    assert has_element?(view, "#contact-identities-refresh[disabled]")
    refute has_element?(view, "#contact-identity-candidate-1")

    send(task_pid, {:release, :bulk_identity_confirmation})
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert has_element?(view, "#contact-identity-filter-confirmed[aria-current='page']")
    assert has_element?(view, "#contact-identity-candidate-1", "Alice CardDAV")
    refute has_element?(view, "#contact-identities-refresh[disabled]")
  end

  test "bulk ignore completion reloads the current status instead of mutating another view", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_bulk_ignore_mode({:gate, self()})

    view |> element("#contact-identity-select-2") |> render_click()
    view |> element("#contact-identity-bulk-ignore") |> render_click()
    assert_receive {:bulk_identity_ignore, task_pid}

    view |> element("#contact-identity-filter-ignored") |> render_click()
    assert has_element?(view, "#contact-identity-filter-ignored[aria-current='page']")
    assert has_element?(view, "#contact-identities-refresh[disabled]")
    refute has_element?(view, "#contact-identity-candidate-2")

    send(task_pid, {:release, :bulk_identity_ignore})
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(2)["status"] == "ignored"
    assert has_element?(view, "#contact-identity-filter-ignored[aria-current='page']")
    assert has_element?(view, "#contact-identity-candidate-2", "remains ignored")
    refute has_element?(view, "#contact-identities-refresh[disabled]")
  end

  test "bulk ignore cancels in-flight suggestion hydration before it can restore a row", %{
    conn: conn
  } do
    FakeChatActivity.set_review_mode({:gate, self()})
    {:ok, view, _html} = live(conn, "/crm/identities")
    assert_receive {:identity_review_started, review_pid}
    review_ref = Process.monitor(review_pid)

    view |> element("#contact-identity-select-2") |> render_click()
    view |> element("#contact-identity-bulk-ignore") |> render_click()

    assert_receive {:DOWN, ^review_ref, :process, ^review_pid, _reason}
    _html = render_async(view, 1_000)
    assert FakeChatActivity.row(2)["status"] == "ignored"
    refute has_element?(view, "#contact-identity-candidate-2")
  end

  test "manual confirmation cancels in-flight suggestion hydration before it can restore the row",
       %{conn: conn} do
    FakeChatActivity.set_review_mode({:gate, self()})
    {:ok, view, _html} = live(conn, "/crm/identities")
    assert_receive {:identity_review_started, review_pid}
    review_ref = Process.monitor(review_pid)

    view |> element("#contact-identity-choose-2") |> render_click()

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    assert has_element?(view, "#contact-identity-search-result-0", "Second Contact")
    view |> element("#contact-identity-search-link-0") |> render_click()

    assert_receive {:DOWN, ^review_ref, :process, ^review_pid, _reason}
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(2)["status"] == "confirmed"
    refute has_element?(view, "#contact-identity-candidate-2")
  end

  test "Contacts bulk addition refuses more than 25 identities before local confirmation", %{
    conn: conn
  } do
    rows =
      for id <- 1..26 do
        candidate(id,
          display_name: "Person #{id}",
          phone_e164: "+1202555#{String.pad_leading(Integer.to_string(id), 4, "0")}",
          suggested_contact: %{"uid" => "card-alice", "name" => "Alice CardDAV"},
          match_basis: "phone"
        )
      end

    FakeChatActivity.replace_rows(rows)
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    view |> element("#contact-identity-select-all-shown") |> render_click()

    assert has_element?(view, "#contact-identity-selection-status", "26 selected")
    assert has_element?(view, "#contact-identity-bulk-enrich[disabled]")

    assert has_element?(
             view,
             "#contact-identity-selection-help",
             "limited to 25 identities per approval"
           )

    assert has_element?(view, "#contact-identity-selection-help", "link only remains available")
    render_hook(view, "bulk_link_and_enrich", %{})

    assert Enum.all?(1..26, &(FakeChatActivity.row(&1)["status"] == "candidate"))
    assert FakeContactEnrichment.batch_calls() == []
    assert has_element?(view, ".tc-flash-error", "at most 25 identities")
  end

  test "bulk link and add prepares once without rematching remaining rows", %{conn: conn} do
    effect = %{
      "kind" => "add_contact_messaging_endpoints",
      "identity_count" => 1,
      "contact_count" => 1,
      "identities" => [%{"identity_id" => 1}],
      "contacts" => [%{"contact_name" => "Alice CardDAV", "additions" => []}]
    }

    FakeContactEnrichment.set_batch_result({:ok, effect})
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    view |> element("#contact-identity-select-addable") |> render_click()
    view |> element("#contact-identity-bulk-enrich") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeContactEnrichment.batch_calls() == [[1]]
    assert FakeChatActivity.row(1)["status"] == "confirmed"
    refute has_element?(view, "#contact-identity-candidate-1")
    assert FakeChatActivity.review_calls() == 1

    assert has_element?(
             view,
             "#automation-approval-dialog[data-fallback-focus='#contact-identity-filter-candidate']"
           )

    assert has_element?(
             view,
             "#automation-approval-description",
             "The local CRM links are already confirmed"
           )
  end

  test "suggested confirmation uses the server-held UID and is reversible", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_confirm_mode({:gate, self()})

    view |> element("#contact-identity-confirm-1") |> render_click()
    assert_receive {:identity_confirmation, confirm_task_pid}
    assert has_element?(view, "#contact-identity-choose-1[disabled]")
    assert has_element?(view, "#contact-identity-ignore-2[disabled]")

    send(confirm_task_pid, {:release, :identity_confirmation})
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert FakeChatActivity.row(1)["contact_uid"] == "card-alice"
    refute has_element?(view, "#contact-identity-candidate-1")
    assert has_element?(view, ".tc-flash-info", "CardDAV was not changed")
    assert Mcp.Approvals.pending_count() == 0

    view |> element("#contact-identity-filter-confirmed") |> render_click()
    assert has_element?(view, "#contact-identity-candidate-1", "Alice CardDAV")

    view |> element("#contact-identity-reconsider-1") |> render_click()
    assert FakeChatActivity.row(1)["status"] == "candidate"
    refute has_element?(view, "#contact-identity-candidate-1")
  end

  test "individual link and add completion reloads a newly selected status without opening approval",
       %{conn: conn} do
    FakeContactEnrichment.set_result({:ok, contact_enrichment_effect(1)})
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_confirm_mode({:gate, self()})

    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    assert_receive {:identity_confirmation, confirm_task_pid}

    view |> element("#contact-identity-filter-confirmed") |> render_click()
    assert has_element?(view, "#contact-identity-filter-confirmed[aria-current='page']")
    refute has_element?(view, "#contact-identity-candidate-1")

    send(confirm_task_pid, {:release, :identity_confirmation})
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert has_element?(view, "#contact-identity-filter-confirmed[aria-current='page']")
    assert has_element?(view, "#contact-identity-candidate-1", "Alice CardDAV")
    refute has_element?(view, "#automation-approval-dialog")
    assert FakeContactEnrichment.calls() == []
    assert has_element?(view, ".tc-flash-info", "Open Confirmed identities")
  end

  test "individual confirmation invalidates review hydration after status round trip", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_confirm_mode({:gate, self()})

    view |> element("#contact-identity-confirm-1") |> render_click()
    assert_receive {:identity_confirmation, confirm_task_pid}

    view |> element("#contact-identity-filter-confirmed") |> render_click()
    FakeChatActivity.set_review_mode({:gate, self()})
    view |> element("#contact-identity-filter-candidate") |> render_click()
    assert_receive {:identity_review_started, review_pid}
    review_ref = Process.monitor(review_pid)

    send(confirm_task_pid, {:release, :identity_confirmation})
    assert_receive {:DOWN, ^review_ref, :process, ^review_pid, _reason}
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    refute has_element?(view, "#contact-identity-candidate-1")
  end

  test "link plus Contacts confirms locally before staging a safe CardDAV approval", %{conn: conn} do
    FakeContactEnrichment.set_result({:ok, contact_enrichment_effect(1)})

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert FakeChatActivity.row(1)["contact_uid"] == "card-alice"
    assert FakeContactEnrichment.calls() == [1]
    assert Mcp.Approvals.pending_count() == 1
    assert has_element?(view, "#automation-approval-dialog", "CONTACT APPROVAL")

    assert has_element?(
             view,
             "#automation-approval-dialog[data-fallback-focus='#contact-identity-filter-candidate']"
           )

    assert has_element?(
             view,
             "#automation-approval-description",
             "The local CRM link is already confirmed"
           )

    assert has_element?(view, "#automation-approval-dialog", "Alice CardDAV")
    assert has_element?(view, "#automation-approval-dialog", "WhatsApp · +12025550100")
    assert has_element?(view, ".tc-flash-info", "linked locally")
    assert has_element?(view, ".tc-flash-info", "nothing has been added")

    html = render(view)
    refute html =~ "raw-carddav-uid-canary"
    refute html =~ "private.example.test"
    refute html =~ "private-etag-canary"
    refute html =~ "private-vcard-canary"
    refute html =~ String.duplicate("f", 64)
    refute html =~ "beeper-account-a1b2c3d4"

    view |> element("#automation-approval-cancel") |> render_click()

    assert Mcp.Approvals.pending_count() == 0
    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert has_element?(view, ".tc-flash-info", "local CRM link remains confirmed")
  end

  test "a cross-tab failed execution never reports the CardDAV addition as completed", %{
    conn: conn
  } do
    FakeContactEnrichment.set_result({:ok, contact_enrichment_effect(1)})

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    _html = render_async(view, 1_000)
    [%{id: request_id}] = Mcp.Approvals.list_pending()

    send(
      view.pid,
      {:resolved, %{id: request_id, status: "executed", execution_ok: false}}
    )

    assert has_element?(view, ".tc-flash-error", "did not report success")
    assert has_element?(view, ".tc-flash-error", "final remote state is not confirmed")
    assert has_element?(view, ".tc-flash-error", "Check the contact before trying again")
    refute render(view) =~ "Nothing was added"
    refute render(view) =~ "CardDAV addition completed"
    assert FakeChatActivity.row(1)["status"] == "confirmed"
  end

  test "a cross-tab execution with an unknown outcome never claims success", %{conn: conn} do
    FakeContactEnrichment.set_result({:ok, contact_enrichment_effect(1)})

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    _html = render_async(view, 1_000)
    [%{id: request_id}] = Mcp.Approvals.list_pending()

    send(
      view.pid,
      {:resolved, %{id: request_id, status: "executed", execution_ok: nil}}
    )

    assert has_element?(view, ".tc-flash-error", "outcome is not confirmed here")
    assert has_element?(view, ".tc-flash-error", "Check Approvals")
    refute render(view) =~ "CardDAV addition completed"
    assert FakeChatActivity.row(1)["status"] == "confirmed"
  end

  test "a deferred singular Contacts approval marks remaining suggestions stale after success", %{
    conn: conn
  } do
    FakeContactEnrichment.set_result({:ok, contact_enrichment_effect(1)})
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    _html = render_async(view, 1_000)
    [row] = Mcp.Approvals.list_pending()
    view |> element("#automation-approval-later") |> render_click()
    refute has_element?(view, "#automation-approval-dialog")

    execute_elsewhere(view, row, {:ok, %{"updated" => true}})

    assert has_element?(view, "#contact-identity-suggestion-status", "Contacts changed")
    assert has_element?(view, "#contact-identity-candidate-2[data-match-state='none']")
  end

  test "a deferred plural Contacts approval marks suggestions stale after a partial outcome", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeContactEnrichment.set_batch_result({:ok, plural_contact_enrichment_effect()})

    view |> element("#contact-identity-select-addable") |> render_click()
    view |> element("#contact-identity-bulk-enrich") |> render_click()
    _html = render_async(view, 1_000)
    [row] = Mcp.Approvals.list_pending()
    view |> element("#automation-approval-later") |> render_click()
    refute has_element?(view, "#automation-approval-dialog")

    execute_elsewhere(view, row, {:error, :carddav_batch_possibly_partial})

    assert has_element?(view, "#contact-identity-suggestion-status", "Contacts changed")
  end

  test "an outcome-uncertain plural Contacts resolution stales suggestions without an open modal",
       %{
         conn: conn
       } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    {:ok, row} = stage_plural_approval()

    execute_elsewhere(view, row, {:error, :carddav_batch_outcome_uncertain})

    assert has_element?(view, "#contact-identity-suggestion-status", "Contacts changed")
  end

  test "definite plural Contacts drift or a missing precondition does not stale suggestions", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    for reason <- [:drift, :missing_precondition] do
      {:ok, row} = stage_plural_approval()
      execute_elsewhere(view, row, {:error, reason})

      refute has_element?(view, "#contact-identity-suggestion-status")
      assert has_element?(view, "#contact-identity-confirm-1")
    end
  end

  test "an already-present messaging endpoint needs no approval", %{conn: conn} do
    FakeContactEnrichment.set_result({:ok, :already_present})

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert FakeContactEnrichment.calls() == [1]
    assert Mcp.Approvals.pending_count() == 0
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-info", "already present in CardDAV")
  end

  test "CardDAV preparation failure leaves the completed local link intact", %{conn: conn} do
    FakeContactEnrichment.set_result({:error, :carddav_prepare_failed})

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-confirm-enrich-1") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert FakeChatActivity.row(1)["contact_uid"] == "card-alice"
    assert FakeContactEnrichment.calls() == [1]
    assert Mcp.Approvals.pending_count() == 0
    refute has_element?(view, "#automation-approval-dialog")
    assert has_element?(view, ".tc-flash-error", "linked locally")
    assert has_element?(view, ".tc-flash-error", "Nothing was added to Contacts")
  end

  test "a confirmed identity can stage Contacts enrichment without changing its local link", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-confirm-1") |> render_click()
    _html = render_async(view, 1_000)

    FakeContactEnrichment.set_result({:ok, contact_enrichment_effect(1)})
    view |> element("#contact-identity-filter-confirmed") |> render_click()
    assert has_element?(view, "#contact-identity-enrich-1", "add to Contacts")

    view |> element("#contact-identity-enrich-1") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeContactEnrichment.calls() == [1]
    assert FakeChatActivity.row(1)["status"] == "confirmed"
    assert has_element?(view, "#automation-approval-dialog", "CONTACT APPROVAL")
    assert Mcp.Approvals.pending_count() == 1
  end

  test "manual matching searches asynchronously and submits only a server-side result index", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-choose-2") |> render_click()
    assert has_element?(view, "#contact-identity-picker", "Bob Handle")

    mounted_focus =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#contact-identity-search-query")
      |> LazyHTML.attribute("phx-mounted")
      |> List.first()

    assert mounted_focus =~ "focus"

    close_click =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#contact-identity-picker-close")
      |> LazyHTML.attribute("phx-click")
      |> List.first()

    assert close_click =~ "focus"
    assert close_click =~ "#contact-identity-choose-2"
    FakeChatActivity.set_search_mode({:gate, self()})

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    assert_receive {:contact_search, search_task_pid}
    refute has_element?(view, "#contact-identity-picker-close[disabled]")
    refute has_element?(view, "#contact-identity-choose-1[disabled]")
    refute has_element?(view, "#contact-identity-ignore-1[disabled]")
    assert has_element?(view, "#contact-identity-candidate-1[data-match-state='unique']")
    assert has_element?(view, "#contact-identity-picker-close", "cancel")

    send(search_task_pid, {:release, :contact_search})
    _html = render_async(view, 1_000)

    assert FakeChatActivity.searches() == ["second"]
    assert has_element?(view, "#contact-identity-search-result-0", "Second Contact")
    assert has_element?(view, "#contact-identity-candidate-1[data-match-state='unique']")
    assert has_element?(view, "#contact-identity-search-link-0[phx-value-index='0']")
    assert has_element?(view, "#contact-identity-search-enrich-0[phx-value-index='0']")
    refute has_element?(view, "#contact-identity-search-link-0[phx-value-uid]")
    refute has_element?(view, "#contact-identity-search-enrich-0[phx-value-uid]")
    refute render(view) =~ "card-second"

    render_hook(view, "confirm_search_result", %{"index" => "999", "uid" => "forged-card"})
    assert has_element?(view, "#contact-identity-search-error", "no longer available")
    assert FakeChatActivity.row(2)["status"] == "candidate"

    view |> element("#contact-identity-search-link-0") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(2)["status"] == "confirmed"
    assert FakeChatActivity.row(2)["contact_uid"] == "card-second"
    refute has_element?(view, "#contact-identity-candidate-2")
  end

  test "manual matching prefers a structured identity hint over a display name", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-choose-1") |> render_click()

    assert has_element?(
             view,
             "#contact-identity-search-query[value='+12025550100']"
           )
  end

  test "a running contact search can be cancelled without changing an identity", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_search_mode({:gate, self()})

    view |> element("#contact-identity-choose-2") |> render_click()

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    assert_receive {:contact_search, search_task_pid}
    search_monitor = Process.monitor(search_task_pid)

    view |> element("#contact-identity-picker-close") |> render_click()

    assert_receive {:DOWN, ^search_monitor, :process, ^search_task_pid, _reason}
    refute has_element?(view, "#contact-identity-picker")
    assert FakeChatActivity.row(2)["status"] == "candidate"
  end

  test "a contact search deadline clears the spinner and permits a retry", %{conn: conn} do
    previous_timeout = Application.get_env(:mcp_web, :crm_contact_search_timeout_ms)
    Application.put_env(:mcp_web, :crm_contact_search_timeout_ms, 10)

    on_exit(fn ->
      if is_nil(previous_timeout),
        do: Application.delete_env(:mcp_web, :crm_contact_search_timeout_ms),
        else: Application.put_env(:mcp_web, :crm_contact_search_timeout_ms, previous_timeout)
    end)

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_search_mode({:gate, self()})

    view |> element("#contact-identity-choose-2") |> render_click()

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    assert_receive {:contact_search, search_task_pid}
    search_monitor = Process.monitor(search_task_pid)
    assert_receive {:DOWN, ^search_monitor, :process, ^search_task_pid, _reason}, 1_000
    _html = render(view)

    assert has_element?(view, "#contact-identity-search-error", "taking longer than expected")
    assert has_element?(view, "#contact-identity-search-submit", "search")
    refute has_element?(view, "#contact-identity-search-submit[disabled]")
    assert has_element?(view, "#contact-identity-picker-close", "close")
  end

  test "manual matching reports source-bound results without claiming absence", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_search_source_truncated(true)

    view |> element("#contact-identity-choose-2") |> render_click()

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    _html = render_async(view, 1_000)
    assert has_element?(view, "#contact-identity-search-bounded", "Additional contacts may exist")

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Missing"}})
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-search-empty",
             "within the current safety bound"
           )
  end

  test "manual matching reports incomplete contact points without claiming absence", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)
    FakeChatActivity.set_search_contact_points_incomplete(true)

    view |> element("#contact-identity-choose-2") |> render_click()

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-search-bounded",
             "contact points were omitted by safety limits"
           )

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Missing"}})
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-search-empty",
             "contact points were omitted by safety limits"
           )

    refute has_element?(
             view,
             "#contact-identity-search-empty",
             "No matching CardDAV contacts"
           )
  end

  test "ignore is a visible tombstone and stale confirmation fails closed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    view |> element("#contact-identity-ignore-2") |> render_click()
    assert FakeChatActivity.row(2)["status"] == "ignored"
    refute has_element?(view, "#contact-identity-candidate-2")

    view |> element("#contact-identity-filter-ignored") |> render_click()
    assert has_element?(view, "#contact-identity-candidate-2", "remains ignored")

    view |> element("#contact-identity-reconsider-2") |> render_click()
    assert FakeChatActivity.row(2)["status"] == "candidate"

    view |> element("#contact-identity-filter-candidate") |> render_click()
    _html = render_async(view, 1_000)
    FakeChatActivity.bump_revision(1)
    view |> element("#contact-identity-confirm-1") |> render_click()
    _html = render_async(view, 1_000)

    assert FakeChatActivity.row(1)["status"] == "candidate"
    assert has_element?(view, "#contact-identity-candidate-1")
    assert has_element?(view, ".tc-flash-error", "revision or CardDAV contact may have changed")
    refute render(view) =~ "card-alice is stale"
  end

  test "candidate collection is bounded and reports truncation truthfully", %{conn: conn} do
    rows =
      for id <- 1..101 do
        candidate(id,
          display_name: "Person #{id}",
          suggested_contact: nil,
          match_basis: "none"
        )
      end

    FakeChatActivity.replace_rows(rows)
    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(view, "#contact-identity-truncated", "newest 100 of 101 identities")

    rows =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#contact-identity-candidate-list > tr")

    assert Enum.count(rows) == 100
  end

  test "slow and stale CardDAV review cannot block local rows or overwrite another filter", %{
    conn: conn
  } do
    FakeChatActivity.set_review_mode({:gate, self()})

    {:ok, view, _html} = live(conn, "/crm/identities")

    assert has_element?(view, "#contact-identity-candidate-1", "Alice Example")
    assert has_element?(view, "#contact-identity-suggestion-status", "Checking CardDAV")
    refute has_element?(view, "#contact-identity-confirm-1")
    assert has_element?(view, "#contact-identities-refresh[disabled]")
    assert_receive {:identity_review_started, task_pid}
    task_ref = Process.monitor(task_pid)

    view |> element("#contact-identity-filter-confirmed") |> render_click()
    assert has_element?(view, "#contact-identity-empty", "no contact identities are confirmed")
    assert_receive {:DOWN, ^task_ref, :process, ^task_pid, _reason}

    _html = render_async(view, 1_000)

    assert FakeChatActivity.review_calls() == 1
    assert has_element?(view, "#contact-identity-filter-confirmed[aria-current='page']")
    refute has_element?(view, "#contact-identity-candidate-1")
  end

  test "CardDAV suggestion failure is calm, retryable, and leaves candidates reviewable", %{
    conn: conn
  } do
    FakeChatActivity.set_review_mode(:error)

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(view, "#contact-identity-candidate-1", "Alice Example")
    assert has_element?(view, "#contact-identity-candidate-1[data-match-state='not-checked']")

    assert has_element?(
             view,
             "#contact-identity-suggestion-status.tc-crm-notice-warning[role='status'][aria-live='polite'][aria-atomic='true']",
             "Automatic suggestions couldn't be loaded"
           )

    refute has_element?(view, "#contact-identity-suggestion-status[role='alert']")
    assert has_element?(view, "#contact-identities-refresh", "retry suggestions")
    assert has_element?(view, "#contact-identity-candidate-1", "not checked")
    assert has_element?(view, "#contact-identity-choose-1")
    assert has_element?(view, "#contact-identity-ignore-1")
    refute has_element?(view, "#contact-identity-load-error")

    assert FakeChatActivity.review_calls() == 1
    assert FakeChatActivity.review_opts() == [[]]
    FakeChatActivity.set_review_mode({:gate, self()})
    view |> element("#contact-identities-refresh") |> render_click()

    assert_receive {:identity_review_started, retry_task_pid}
    assert has_element?(view, "#contact-identities-refresh[disabled]", "refresh")
    send(retry_task_pid, :release_identity_review)
    _html = render_async(view, 1_000)

    assert FakeChatActivity.review_calls() == 2
    assert FakeChatActivity.review_opts() == [[], [fresh: true]]
    refute has_element?(view, "#contact-identity-suggestion-status")
    assert has_element?(view, "#contact-identity-confirm-1")
  end

  test "bounded suggestions have distinct manual-search guidance without futile retry", %{
    conn: conn
  } do
    FakeChatActivity.set_review_mode(:bounded)

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-suggestion-status.tc-crm-notice-warning[role='status']",
             "directory exceeded its safety bound"
           )

    assert has_element?(view, "#contact-identities-refresh", "refresh")
    refute has_element?(view, "#contact-identities-refresh", "retry suggestions")
    assert has_element?(view, "#contact-identity-candidate-1", "not checked")
    assert has_element?(view, "#contact-identity-choose-1")
  end

  test "incomplete row evidence skips only automatic suggestions", %{conn: conn} do
    FakeChatActivity.set_review_mode(:incomplete)

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-suggestion-status.tc-crm-notice-warning[role='status']",
             "contact-point evidence was incomplete"
           )

    assert has_element?(view, "#contact-identity-candidate-1[data-match-state='incomplete']")
    assert has_element?(view, "#contact-identity-candidate-1", "not checked")
    refute has_element?(view, "#contact-identity-confirm-1")
    assert has_element?(view, "#contact-identity-choose-1")
  end

  test "local identity storage failure remains an alert", %{conn: conn} do
    FakeChatActivity.set_list_mode(:error)

    {:ok, view, _html} = live(conn, "/crm/identities")

    assert has_element?(view, "#contact-identity-load-error[role='alert']")
    refute has_element?(view, "#contact-identity-suggestion-status")
  end

  test "manual search can complete while suggestion hydration shares the directory load", %{
    conn: conn
  } do
    FakeChatActivity.set_review_mode({:gate, self()})

    {:ok, view, _html} = live(conn, "/crm/identities")
    assert_receive {:identity_review_started, review_task_pid}
    review_task_ref = Process.monitor(review_task_pid)

    view |> element("#contact-identity-choose-2") |> render_click()

    view
    |> form("#contact-identity-search-form", %{"contact_search" => %{"query" => "Second"}})
    |> render_submit()

    refute_receive {:DOWN, ^review_task_ref, :process, ^review_task_pid, _reason}, 0
    assert has_element?(view, "#contact-identity-search-result-0", "Second Contact")

    send(review_task_pid, :release_identity_review)
    assert_receive {:DOWN, ^review_task_ref, :process, ^review_task_pid, _reason}
    _html = render_async(view, 1_000)

    refute has_element?(view, "#contact-identity-suggestion-status.tc-crm-notice-warning")
  end

  test "ambiguous exact identifiers are distinct from no match", %{conn: conn} do
    FakeChatActivity.replace_rows([
      candidate(3,
        display_name: "Shared Number",
        phone_e164: "+12025550100",
        suggested_contact: nil,
        match_basis: nil,
        extra: %{"match_state" => "ambiguous"}
      )
    ])

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-candidate-3[data-match-state='ambiguous']",
             "ambiguous"
           )

    refute has_element?(view, "#contact-identity-confirm-3")
  end

  test "the LiveView integrates with persisted review, live CardDAV matching, and confirmation",
       %{
         conn: conn
       } do
    Application.put_env(:mcp_web, :crm_chat_activity_module, Mcp.Crm.ChatActivity)

    assert {:ok, %{"operation" => "accepted"}} =
             Mcp.Crm.ChatActivity.ingest("console-liveview-test", integration_batch())

    {:ok, view, _html} = live(conn, "/crm/identities")
    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#contact-identity-candidate-list > tr[data-match-basis='phone']",
             "Alice Example"
           )

    assert has_element?(view, "[id^='contact-identity-confirm-']", "link only")

    view |> element("button[phx-click='confirm_suggested']") |> render_click()
    _html = render_async(view, 1_000)

    assert Mcp.Crm.ChatActivity.candidate_count() == {:ok, 0}
    assert has_element?(view, ".tc-flash-info", "CardDAV was not changed")

    view |> element("#contact-identity-filter-confirmed") |> render_click()
    assert has_element?(view, "#contact-identity-candidate-list", "Alice CardDAV")
  end

  defp sample_rows do
    [
      candidate(1,
        display_name: "Alice Example",
        phone_e164: "+12025550100",
        username: "alice_handle",
        suggested_contact: %{"uid" => "card-alice", "name" => "Alice CardDAV"},
        match_basis: "exact_phone",
        extra: %{
          "peer_ref" => "raw-peer-secret",
          "body" => "message body canary"
        }
      ),
      candidate(2,
        display_name: "Bob Handle\u202Egpj.exe",
        username: "bob.42",
        suggested_contact: nil,
        match_basis: "none"
      )
    ]
  end

  defp candidate(id, opts) do
    base = %{
      "id" => id,
      "revision" => 1,
      "status" => "candidate",
      "network" => "telegram",
      "account_ref" => "beeper-account-a1b2c3d4",
      "display_name" => nil,
      "phone_e164" => nil,
      "email" => nil,
      "username" => nil,
      "first_activity_on" => "2026-07-01",
      "last_activity_on" => "2026-08-08",
      "activity_day_count" => 7,
      "contact_uid" => nil,
      "contact_name" => nil,
      "suggested_contact" => nil,
      "match_basis" => "none"
    }

    {extra, opts} = Keyword.pop(opts, :extra, %{})

    opts
    |> Enum.into(base, fn {key, value} -> {Atom.to_string(key), value} end)
    |> Map.merge(extra)
  end

  defp contacts do
    [
      %{
        "uid" => "card-alice",
        "name" => "Alice CardDAV",
        "phones" => ["+12025550100"],
        "emails" => ["alice@example.test"],
        "impps" => [],
        "social_profiles" => []
      },
      %{
        "uid" => "card-second",
        "name" => "Second Contact",
        "phones" => ["+12025550101"],
        "emails" => ["second@example.test"],
        "impps" => [%{"uri" => "https://t.me/second"}],
        "social_profiles" => []
      }
    ]
  end

  defp execute_elsewhere(view, row, result) do
    row.id
    |> Mcp.Approvals.get()
    |> Ecto.Changeset.change(status: "approved")
    |> Mcp.Repos.Approvals.update!()

    assert result == Mcp.Approvals.execute(row.id, fn _payload -> result end)
    resolved = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.summary()
    send(view.pid, {:resolved, resolved})
    _html = render(view)
    :ok
  end

  defp stage_plural_approval do
    Mcp.Approvals.stage(
      "console.add_contact_messaging_endpoints",
      plural_contact_enrichment_effect(),
      connection_id: "console",
      principal: "console:test"
    )
  end

  defp plural_contact_enrichment_effect do
    %{
      "identity_count" => 1,
      "contact_count" => 1,
      "addition_count" => 1,
      "identities" => [
        %{
          "identity_id" => 1,
          "identity_state_sha256" => String.duplicate("a", 64),
          "contact_uid" => "raw-carddav-uid-canary",
          "network" => "telegram"
        }
      ],
      "cards" => [
        %{
          "contact_uid" => "raw-carddav-uid-canary",
          "contact" => "Alice CardDAV",
          "identity_ids" => [1],
          "href" => "https://private.example.test/addressbook/card.vcf",
          "etag" => "private-etag-canary",
          "vcard" => "BEGIN:VCARD\nNOTE:private-vcard-canary\nEND:VCARD",
          "additions" => [
            %{
              "kind" => "social_profile",
              "service" => "Telegram",
              "value" => "alice_handle"
            }
          ]
        }
      ]
    }
  end

  defp contact_enrichment_effect(identity_id) do
    %{
      "identity_id" => identity_id,
      "identity_state_sha256" => String.duplicate("f", 64),
      "contact_uid" => "raw-carddav-uid-canary",
      "href" => "https://private.example.test/addressbook/card.vcf",
      "etag" => "private-etag-canary",
      "vcard" => "BEGIN:VCARD\nNOTE:private-vcard-canary\nEND:VCARD",
      "changed" => true,
      "contact" => "Alice CardDAV",
      "network" => "whatsapp",
      "additions" => [
        %{
          "kind" => "social_profile",
          "service" => "WhatsApp",
          "value" => "+12025550100"
        }
      ]
    }
  end

  defp integration_batch do
    %{
      "schema_version" => 1,
      "source" => "beeper",
      "account_id" => "test-account",
      "batch_id" => "test-batch-1",
      "sequence" => 1,
      "timezone" => "Europe/Berlin",
      "coverage" => %{
        "from_utc" => "2026-08-08T00:00:00Z",
        "to_utc" => "2026-08-08T23:59:59Z",
        "complete" => true
      },
      "identities" => [
        %{
          "network" => "telegram",
          "peer_id" => "peer-alice",
          "display_name" => "Alice Example",
          "phone_e164" => "+12025550100"
        }
      ],
      "activity_days" => [
        %{
          "network" => "telegram",
          "peer_id" => "peer-alice",
          "chat_type" => "direct",
          "local_date" => "2026-08-08",
          "first_at_utc" => "2026-08-08T10:00:00Z",
          "last_at_utc" => "2026-08-08T10:10:00Z",
          "inbound_count" => 2,
          "outbound_count" => 1
        }
      ]
    }
  end
end
