defmodule McpWeb.Console.CrmLiveTest.FakeWorkspace do
  use Agent

  @alice_uid "carddav-alice-sensitive-uid"
  @bob_uid "carddav-bob-sensitive-uid"
  @nameless_uid "carddav-nameless-sensitive-uid"

  def start_link(initial), do: Agent.start_link(fn -> initial end, name: __MODULE__)

  def list_contacts(%{limit: limit}) do
    Agent.get_and_update(__MODULE__, fn state ->
      contacts = Enum.take(state.local_contacts, limit)

      result = %{
        contacts: contacts,
        total: length(state.local_contacts),
        truncated: length(state.local_contacts) > length(contacts)
      }

      {{:ok, result}, update_in(state.list_calls, &[{:local, limit} | &1])}
    end)
  end

  def list_directory(opts) when is_map(opts) do
    query = opts |> Map.get(:q, Map.get(opts, "q", "")) |> to_string() |> String.downcase()
    offset = Map.get(opts, :offset, Map.get(opts, "offset", 0))
    limit = Map.get(opts, :limit, Map.get(opts, "limit", 100))
    source = Map.get(opts, :source, Map.get(opts, "source", :all))
    source = if is_binary(source), do: String.to_existing_atom(source), else: source
    fresh = Map.get(opts, :fresh, Map.get(opts, "fresh", false))
    mode = Agent.get(__MODULE__, & &1.directory_mode)

    case mode do
      {:gate, owner} ->
        send(owner, {:crm_directory_started, self()})
        receive do: (:release_crm_directory -> :ok)
        directory_result(query, offset, limit, source, fresh)

      :error ->
        {:error, "workspace_unavailable"}

      _ ->
        directory_result(query, offset, limit, source, fresh)
    end
  end

  defp directory_result(query, offset, limit, source, fresh) do
    Agent.get_and_update(__MODULE__, fn state ->
      {contacts_source, carddav, error, bounded_truncated} =
        case {state.directory_mode, source} do
          {_mode, :crm} ->
            {state.local_contacts, :not_requested, nil, false}

          {:unavailable, :carddav} ->
            {[], :unavailable, "contact_directory_unavailable", true}

          {:unavailable, :all} ->
            {state.local_contacts, :unavailable, "contact_directory_unavailable", true}

          {:empty, _source} ->
            {[], :available, nil, false}

          {:truncated, _source} ->
            {directory_source_contacts(state, source), :available, nil, true}

          _ ->
            {directory_source_contacts(state, source), :available, nil, false}
        end

      matching = Enum.filter(contacts_source, &directory_match?(&1, query))
      page = matching |> Enum.slice(offset, limit) |> Enum.map(&directory_summary/1)
      total_lower_bound = length(matching)

      result = %{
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

      call = %{q: query, offset: offset, limit: limit, source: source}
      call = if fresh, do: Map.put(call, :fresh, true), else: call
      {{:ok, result}, update_in(state.list_calls, &[{:directory, call} | &1])}
    end)
  end

  defp directory_source_contacts(state, :carddav), do: state.directory_contacts

  defp directory_source_contacts(state, :all) do
    remote_uids = MapSet.new(state.directory_contacts, & &1["contact_uid"])

    state.directory_contacts ++
      Enum.reject(state.local_contacts, &MapSet.member?(remote_uids, &1["contact_uid"]))
  end

  def get_contact(uid, opts) do
    mode = Agent.get(__MODULE__, & &1.profile_mode)

    case mode do
      {gate, owner} when gate in [:gate, :gate_error] ->
        send(owner, {:crm_profile_started, self(), uid})
        receive do: (:release_crm_profile -> :ok)

      _ ->
        :ok
    end

    Agent.get_and_update(__MODULE__, fn state ->
      result =
        case mode do
          {:gate_error, _owner} ->
            {:error, "workspace_unavailable"}

          :workspace_unavailable ->
            {:error, "workspace_unavailable"}

          _ ->
            case Map.fetch(state.profiles, uid) do
              {:ok, profile} -> {:ok, profile}
              :error -> {:error, "contact_not_found"}
            end
        end

      {result, update_in(state.detail_calls, &[{uid, opts} | &1])}
    end)
  end

  def contact_points(uid) do
    mode = Agent.get(__MODULE__, & &1.contact_points_mode)

    case mode do
      {gate, owner} when gate in [:gate, :gate_error] ->
        send(owner, {:crm_contact_points_started, self()})
        receive do: (:release_crm_contact_points -> :ok)

      _ ->
        :ok
    end

    Agent.get_and_update(__MODULE__, fn state ->
      result =
        case mode do
          {:gate_error, _owner} ->
            {:error, "contact_directory_unavailable"}

          :unavailable ->
            {:error, "contact_directory_unavailable"}

          :missing ->
            {:error, "contact_not_found"}

          :bounded ->
            {:error, "contact_directory_bounded"}

          :incomplete ->
            case Enum.find(state.directory_contacts, &(&1["contact_uid"] == uid)) do
              nil ->
                {:error, "contact_not_found"}

              contact ->
                {:ok,
                 contact
                 |> Map.delete("carddav_fields_loaded")
                 |> Map.merge(%{
                   "emails" => [],
                   "emails_count" => 0,
                   "emails_truncated" => false,
                   "emails_incomplete" => true,
                   "contact_points_truncated" => false,
                   "contact_points_incomplete" => true
                 })}
            end

          _ ->
            case Enum.find(state.directory_contacts, &(&1["contact_uid"] == uid)) do
              nil -> {:error, "contact_not_found"}
              contact -> {:ok, Map.delete(contact, "carddav_fields_loaded")}
            end
        end

      {result, update_in(state.contact_point_calls, &[uid | &1])}
    end)
  end

  def stats do
    %{
      "tracked_contacts" => 1,
      "overdue_keep_in_touch" => 1,
      "identity_candidates" => 3,
      "identity_candidates_available" => true
    }
  end

  def kinds, do: ~w(met call video email message event gift other)

  def add_note(params) do
    Agent.get_and_update(__MODULE__, fn state ->
      uid = params[:contact_uid]

      case Map.fetch(state.profiles, uid) do
        {:ok, profile} ->
          note = %{
            "id" => state.next_note_id,
            "contact_uid" => uid,
            "body" => params[:body],
            "pinned" => params[:pinned],
            "created_at" => "2026-08-11T20:00:00Z",
            "updated_at" => "2026-08-11T20:00:00Z"
          }

          profile =
            profile
            |> Map.update!("notes", &[note | &1])
            |> Map.update!("note_count", &(&1 + 1))

          new_state =
            state
            |> put_in([:profiles, uid], profile)
            |> Map.update!(:writes, &[{:add_note, params} | &1])
            |> Map.update!(:next_note_id, &(&1 + 1))

          {{:ok, note}, new_state}

        :error ->
          {{:error, "contact_not_found"}, state}
      end
    end)
  end

  def log_interaction(_params), do: {:error, "not_implemented_in_fake"}
  def tag_contact(_params), do: {:error, "not_implemented_in_fake"}
  def set_cadence(_params), do: {:error, "not_implemented_in_fake"}
  def clear_cadence(_uid), do: {:error, "not_implemented_in_fake"}

  def set_directory_mode(mode),
    do: Agent.update(__MODULE__, &Map.put(&1, :directory_mode, mode))

  def set_contact_points_mode(mode),
    do: Agent.update(__MODULE__, &Map.put(&1, :contact_points_mode, mode))

  def set_local_contacts(contacts) when is_list(contacts),
    do: Agent.update(__MODULE__, &Map.put(&1, :local_contacts, contacts))

  def set_profile_mode(mode),
    do: Agent.update(__MODULE__, &Map.put(&1, :profile_mode, mode))

  def replace_directory_contacts(contacts),
    do: Agent.update(__MODULE__, &Map.put(&1, :directory_contacts, contacts))

  def replace_profile(uid, profile),
    do: Agent.update(__MODULE__, &put_in(&1, [:profiles, uid], profile))

  def writes, do: Agent.get(__MODULE__, &Enum.reverse(&1.writes))
  def list_calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.list_calls))
  def detail_calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.detail_calls))
  def contact_point_calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.contact_point_calls))

  defp directory_match?(_contact, ""), do: true

  defp directory_match?(contact, query) do
    [
      contact["name"],
      contact["org"],
      contact["emails"],
      contact["phones"],
      contact["tags"]
    ]
    |> flatten_strings()
    |> Enum.any?(&String.contains?(String.downcase(&1), query))
  end

  defp flatten_strings(values) when is_list(values), do: Enum.flat_map(values, &flatten_strings/1)
  defp flatten_strings(value) when is_binary(value), do: [value]
  defp flatten_strings(_value), do: []

  defp directory_summary(contact) do
    contact
    |> Map.drop(
      ~w(emails emails_count emails_truncated emails_incomplete phones phones_count phones_truncated phones_incomplete impps impps_count impps_truncated impps_incomplete social_profiles social_profiles_count social_profiles_truncated social_profiles_incomplete contact_points_truncated contact_points_incomplete)
    )
    |> Map.put("carddav_fields_loaded", false)
  end

  def initial_state do
    local = %{
      "contact_uid" => @alice_uid,
      "name" => "Alice Example",
      "interaction_count" => 1,
      "last_contacted_on" => "2026-08-10",
      "note_count" => 1,
      "chat_activity_day_count" => 1,
      "tags" => ["friend"],
      "tag_count" => 1,
      "tags_truncated" => false,
      "cadence" => %{"interval_days" => 30, "snoozed_until" => nil},
      "tracked" => true,
      "carddav_fields_loaded" => false,
      "emails" => [],
      "emails_count" => nil,
      "emails_truncated" => nil,
      "phones" => [],
      "phones_count" => nil,
      "phones_truncated" => nil,
      "impps" => [],
      "impps_count" => nil,
      "impps_truncated" => nil,
      "social_profiles" => [],
      "social_profiles_count" => nil,
      "social_profiles_truncated" => nil,
      "contact_points_truncated" => nil
    }

    alice =
      Map.merge(local, %{
        "org" => "Example Cooperative",
        "birthday" => "1990-03-14",
        "emails" => ["alice@example.test"],
        "emails_count" => 21,
        "emails_truncated" => true,
        "phones" => ["+12025550100"],
        "phones_count" => 1,
        "phones_truncated" => false,
        "impps" => [%{"service" => "Signal", "username" => "alice.signal"}],
        "impps_count" => 1,
        "impps_truncated" => false,
        "social_profiles" => [%{"service" => "Mastodon", "uri" => "@alice@social.example"}],
        "social_profiles_count" => 1,
        "social_profiles_truncated" => false,
        "addressbook" => "Personal",
        "carddav_fields_loaded" => true,
        "contact_points_truncated" => true,
        "tag_count" => 2,
        "tags_truncated" => true
      })

    bob = %{
      "contact_uid" => @bob_uid,
      "name" => "Bob Remote",
      "org" => nil,
      "birthday" => nil,
      "emails" => ["bob@example.test"],
      "emails_count" => 1,
      "emails_truncated" => false,
      "phones" => [],
      "phones_count" => 0,
      "phones_truncated" => false,
      "impps" => [],
      "impps_count" => 0,
      "impps_truncated" => false,
      "social_profiles" => [],
      "social_profiles_count" => 0,
      "social_profiles_truncated" => false,
      "addressbook" => "Personal",
      "interaction_count" => 0,
      "last_contacted_on" => nil,
      "note_count" => 0,
      "chat_activity_day_count" => 0,
      "tags" => [],
      "tag_count" => 0,
      "tags_truncated" => false,
      "cadence" => nil,
      "tracked" => false,
      "carddav_fields_loaded" => true,
      "contact_points_truncated" => false
    }

    nameless = %{
      "contact_uid" => @nameless_uid,
      "name" => nil,
      "org" => nil,
      "birthday" => nil,
      "emails" => [],
      "emails_count" => 0,
      "emails_truncated" => false,
      "phones" => [],
      "phones_count" => 0,
      "phones_truncated" => false,
      "impps" => [],
      "impps_count" => 0,
      "impps_truncated" => false,
      "social_profiles" => [],
      "social_profiles_count" => 0,
      "social_profiles_truncated" => false,
      "addressbook" => "Personal",
      "interaction_count" => 0,
      "last_contacted_on" => nil,
      "note_count" => 0,
      "chat_activity_day_count" => 0,
      "tags" => [],
      "tag_count" => 0,
      "tags_truncated" => false,
      "cadence" => nil,
      "tracked" => false,
      "carddav_fields_loaded" => true,
      "contact_points_truncated" => false
    }

    profile = %{
      "contact_uid" => @alice_uid,
      "name" => "Alice Example",
      "tags" => ["friend"],
      "tag_count" => 2,
      "tags_truncated" => true,
      "cadence" => %{"interval_days" => 30, "snoozed_until" => nil},
      "last_contacted_on" => "2026-08-10",
      "interaction_count" => 1,
      "interactions" => [
        %{
          "id" => 10,
          "contact_uid" => @alice_uid,
          "kind" => "call",
          "summary" => "Caught up about hiking",
          "occurred_on" => "2026-08-10"
        }
      ],
      "interactions_truncated" => false,
      "note_count" => 1,
      "notes" => [
        %{
          "id" => 20,
          "contact_uid" => @alice_uid,
          "body" => "Prefers quiet cafes",
          "pinned" => true,
          "created_at" => "2026-08-09T12:00:00Z",
          "updated_at" => "2026-08-09T12:00:00Z"
        }
      ],
      "notes_truncated" => false,
      "chat_activity_day_count" => 1,
      "chat_activity" => [
        %{
          "network" => "signal",
          "local_date" => "2026-08-10",
          "inbound_count" => 2,
          "outbound_count" => 1
        }
      ],
      "chat_activity_truncated" => false
    }

    %{
      local_contacts: [local],
      directory_contacts: [alice, bob, nameless],
      profiles: %{@alice_uid => profile},
      directory_mode: :available,
      contact_points_mode: :available,
      profile_mode: :available,
      list_calls: [],
      detail_calls: [],
      contact_point_calls: [],
      writes: [],
      next_note_id: 21
    }
  end
end

defmodule McpWeb.Console.CrmLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias McpWeb.Console.CrmLiveTest.FakeWorkspace

  @endpoint McpWeb.ConsoleEndpoint
  @raw_uid "carddav-alice-sensitive-uid"
  @raw_bob_uid "carddav-bob-sensitive-uid"
  @raw_nameless_uid "carddav-nameless-sensitive-uid"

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
    previous_workspace = Application.get_env(:mcp_web, :crm_workspace_module)
    previous_crm = Application.get_env(:mcp_web, :crm_module)

    Application.put_env(:mcp_web, :crm_workspace_module, FakeWorkspace)
    Application.put_env(:mcp_web, :crm_module, FakeWorkspace)
    start_supervised!({FakeWorkspace, FakeWorkspace.initial_state()})

    on_exit(fn ->
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
      restore_env(:crm_workspace_module, previous_workspace)
      restore_env(:crm_module, previous_crm)
    end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "route is owner-authenticated and marks CRM contacts as the active workspace", %{
    conn: conn
  } do
    assert {:error, {:redirect, %{to: "/login"}}} =
             build_conn()
             |> Plug.Test.init_test_session(%{})
             |> live("/crm")

    {:ok, view, _html} = live(conn, "/crm")

    assert has_element?(view, ".tc-nav.is-active[aria-current='page']", "crm")
    assert has_element?(view, "#crm-subnav[aria-label='CRM']")
    assert has_element?(view, "#crm-subnav-contacts[aria-current='page']", "Contacts")

    assert has_element?(
             view,
             "#crm-subnav-identities[href='/crm/identities']",
             "Identity matching"
           )

    assert has_element?(view, "#crm-subnav-identities .tc-pill.tc-pill-idle", "3")

    assert has_element?(view, "main", "CardDAV owns contact identity and contact points")
    assert has_element?(view, "main", "no message content is available here")
    refute has_element?(view, "#automation-approval-dialog")
  end

  test "defaults to the bounded local CRM index without starting a directory task", %{conn: conn} do
    FakeWorkspace.set_directory_mode({:gate, self()})

    {:ok, view, _html} = live(conn, "/crm")

    assert has_element?(view, "#crm-source-filter input[value='crm'][checked]")
    refute has_element?(view, "#crm-source-filter input[value='all'][checked]")
    refute has_element?(view, "#crm-directory-refresh[disabled]")
    refute has_element?(view, "#crm-directory-loading")
    assert has_element?(view, "#crm-directory-status[role='status']", "local CRM")
    assert has_element?(view, "#crm-contact-list", "Alice Example")
    refute has_element?(view, "#crm-contact-list", "Bob Remote")
    refute_receive {:crm_directory_started, _directory_task}
    assert {:local, 100} in FakeWorkspace.list_calls()

    refute Enum.any?(FakeWorkspace.list_calls(), &match?({:directory, _opts}, &1))
  end

  test "loads the complete CardDAV merge only after All is selected", %{conn: conn} do
    FakeWorkspace.set_directory_mode({:gate, self()})

    {:ok, view, _html} = live(conn, "/crm")

    view |> element("#crm-source-filter input[value='all']") |> render_click()

    assert_receive {:crm_directory_started, directory_task}
    assert has_element?(view, "#crm-source-filter input[value='all'][checked]")
    assert has_element?(view, "#crm-directory-refresh[disabled]", "loading")

    assert has_element?(
             view,
             "#crm-directory-notices #crm-directory-loading.tc-crm-notice-loading",
             "Loading CardDAV and local CRM contacts"
           )

    send(directory_task, :release_crm_directory)
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-list", "Alice Example")
    assert has_element?(view, "#crm-contact-list", "Bob Remote")
    assert has_element?(view, "#crm-contact-list", "Unnamed contact")
    assert has_element?(view, "#crm-directory-status[role='status']", "3 contacts")

    assert {:directory, %{q: "", offset: 0, limit: 100, source: :all}} in FakeWorkspace.list_calls()
  end

  test "selects the contact shell immediately while profile and contact points load in parallel",
       %{
         conn: conn
       } do
    FakeWorkspace.set_profile_mode({:gate, self()})
    FakeWorkspace.set_contact_points_mode({:gate, self()})

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    assert_receive {:crm_profile_started, profile_task, @raw_uid}
    assert_receive {:crm_contact_points_started, contact_points_task}

    assert has_element?(view, "#crm-contact-detail-content", "Alice Example")

    assert has_element?(
             view,
             "#crm-contact-profile-loading[role='status']",
             "Loading local CRM relationship data"
           )

    assert has_element?(view, "#crm-contact-detail-content", "Loading current CardDAV")
    refute has_element?(view, "#crm-relationship-title")
    refute has_element?(view, "#crm-local-actions")
    refute has_element?(view, "#crm-history")
    refute has_element?(view, "#crm-contact-profile-error")
    assert FakeWorkspace.detail_calls() == []

    send(profile_task, :release_crm_profile)
    send(contact_points_task, :release_crm_contact_points)
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-relationship-title")
    assert has_element?(view, "#crm-local-actions")
    assert has_element?(view, "#crm-note-list", "Prefers quiet cafes")
    assert has_element?(view, "#crm-contact-points", "alice@example.test")
    refute has_element?(view, "#crm-contact-profile-loading")
  end

  test "a replaced profile task cannot overwrite the newer selected contact", %{conn: conn} do
    FakeWorkspace.set_profile_mode({:gate, self()})

    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    assert_receive {:crm_profile_started, alice_profile_task, @raw_uid}
    alice_profile_ref = Process.monitor(alice_profile_task)

    FakeWorkspace.set_profile_mode(:available)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Bob Remote")
    |> render_click()

    _html = render_async(view, 1_000)
    assert_receive {:DOWN, ^alice_profile_ref, :process, ^alice_profile_task, _reason}

    assert has_element?(view, "#crm-contact-detail-title", "Bob Remote")
    assert has_element?(view, "#crm-local-actions")
    assert has_element?(view, "#crm-history", "no local notes")
    refute has_element?(view, "#crm-contact-profile-loading")
    refute has_element?(view, "#crm-contact-detail-content", "Prefers quiet cafes")

    assert [{@raw_bob_uid, _opts}] = FakeWorkspace.detail_calls()
  end

  test "renders CardDAV contact points and bounded local relationship detail without raw UIDs", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    html = render(view)
    refute html =~ @raw_uid
    refute html =~ @raw_nameless_uid

    keys =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#crm-contact-list > [data-phx-stream] > button")
      |> LazyHTML.attribute("phx-value-key")

    assert length(keys) == 3
    assert Enum.all?(keys, &(byte_size(&1) == 18 and &1 not in [@raw_uid, @raw_nameless_uid]))
    refute has_element?(view, "#crm-contact-list button[phx-value-contact_uid]")
    assert has_element?(view, "#crm-contact-list", "Unnamed contact")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-detail-content", "Alice Example")
    assert has_element?(view, "#crm-contact-points", "alice@example.test")
    assert has_element?(view, "#crm-contact-points", "+12025550100")
    assert has_element?(view, "#crm-contact-points", "alice.signal")
    assert has_element?(view, "#crm-contact-points", "@alice@social.example")
    assert has_element?(view, "#crm-contact-detail-content", "Example Cooperative · Personal")

    assert has_element?(
             view,
             "#crm-contact-points-status[role='status']",
             "CardDAV contact points loaded"
           )

    assert has_element?(
             view,
             "#crm-contact-detail-content",
             "bounded selection of contact points"
           )

    assert has_element?(view, "#crm-contact-tags-truncated")
    assert has_element?(view, "#crm-note-list", "Prefers quiet cafes")
    assert has_element?(view, "#crm-interaction-list", "Caught up about hiking")
    assert has_element?(view, "#crm-chat-list", "2 inbound")
    assert has_element?(view, "#crm-chat-list", "1 outbound")
    assert has_element?(view, "#crm-local-actions", "Update local CRM")
    assert has_element?(view, "#crm-contact-identity.tc-crm-identity-grid")
    assert has_element?(view, "#crm-contact-points-section.tc-crm-section")
    assert has_element?(view, "#crm-local-profile.tc-crm-local-profile")
    assert has_element?(view, "#crm-relationship-summary .tc-crm-summary-grid")
    refute has_element?(view, "#crm-relationship-summary .mt-3")
    assert has_element?(view, "#crm-notes-section .tc-crm-entry-head")
    assert has_element?(view, "#crm-interactions-section .tc-crm-entry-head")
    assert has_element?(view, "#crm-chat-section .tc-crm-entry-head")

    for action_id <- ~w(crm-action-interaction crm-action-note crm-action-tag crm-action-cadence) do
      assert has_element?(
               view,
               "##{action_id}[aria-expanded='false'][aria-controls='crm-active-editor']"
             )
    end

    refute has_element?(view, "#crm-active-editor")
    refute has_element?(view, "#crm-interaction-form")
    refute has_element?(view, "#crm-note-form")
    refute has_element?(view, "#crm-tag-form")
    refute has_element?(view, "#crm-cadence-form")

    selected_button_id =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#crm-contact-list button[aria-current='true']")
      |> LazyHTML.attribute("id")
      |> List.first()

    close_click =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#crm-contact-close")
      |> LazyHTML.attribute("phx-click")
      |> List.first()

    assert is_binary(selected_button_id)
    assert close_click =~ "focus"
    assert close_click =~ "##{selected_button_id}"

    refute render(view) =~ @raw_uid
    refute render(view) =~ @raw_nameless_uid
  end

  test "shows only one local editor at a time and cancel closes it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    editors = [
      {"crm-action-interaction", "crm-interaction-form", "crm-interaction-cancel"},
      {"crm-action-note", "crm-note-form", "crm-note-cancel"},
      {"crm-action-tag", "crm-tag-form", "crm-tag-cancel"},
      {"crm-action-cadence", "crm-cadence-form", "crm-cadence-cancel"}
    ]

    for {action_id, form_id, cancel_id} <- editors do
      view |> element("##{action_id}") |> render_click()

      assert has_element?(view, "##{action_id}[aria-expanded='true']")
      assert has_element?(view, "##{form_id}")
      refute has_element?(view, "##{form_id} [name*='contact_uid']")

      cancel_click =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("##{cancel_id}")
        |> LazyHTML.attribute("phx-click")
        |> List.first()

      assert cancel_click =~ "close_editor"
      assert cancel_click =~ "focus"
      assert cancel_click =~ "##{action_id}"

      for {_other_action_id, other_form_id, _other_cancel_id} <- editors,
          other_form_id != form_id do
        refute has_element?(view, "##{other_form_id}")
      end

      view |> element("##{cancel_id}") |> render_click()
      assert has_element?(view, "##{action_id}[aria-expanded='false']")
      refute has_element?(view, "##{form_id}")
      refute has_element?(view, "#crm-active-editor")
    end
  end

  test "an invalid local write keeps its editor open with an inline error", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    view |> element("#crm-action-interaction") |> render_click()

    view
    |> form("#crm-interaction-form", %{
      "interaction" => %{
        "kind" => "message",
        "occurred_on" => "2026-08-12",
        "summary" => "Local attempt"
      }
    })
    |> render_submit()

    assert has_element?(view, "#crm-action-interaction[aria-expanded='true']")
    assert has_element?(view, "#crm-interaction-form")
    assert has_element?(view, "#crm-interaction-error[role='alert']")

    view |> element("#crm-interaction-cancel") |> render_click()
    refute has_element?(view, "#crm-interaction-form")
  end

  test "filters the loaded directory without expanding contact details", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    view
    |> form("#crm-contact-filter-form", %{"contact_filter" => %{"query" => "bob@example"}})
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-list", "Bob Remote")
    refute has_element?(view, "#crm-contact-list", "Alice Example")
    assert has_element?(view, "#crm-contact-detail-empty")
  end

  test "filters by CRM or CardDAV membership before paging and clears hidden detail", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm")

    assert has_element?(view, "#crm-source-filter input[value='crm'][checked]")
    assert has_element?(view, "#crm-directory-status", "local CRM")
    assert has_element?(view, "#crm-contact-list", "Alice Example")
    refute has_element?(view, "#crm-contact-list", "Bob Remote")

    _html = select_directory_source(view, "all")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Bob Remote")
    |> render_click()

    assert has_element?(view, "#crm-contact-detail-content", "Bob Remote")

    view |> element("#crm-source-filter input[value='crm']") |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-source-filter input[value='crm'][checked]")
    assert has_element?(view, "#crm-directory-status", "local CRM")
    assert has_element?(view, "#crm-contact-list", "Alice Example")
    refute has_element?(view, "#crm-contact-list", "Bob Remote")
    assert has_element?(view, "#crm-contact-detail-empty")

    assert {:directory, %{q: "", offset: 0, limit: 100, source: :crm}} in FakeWorkspace.list_calls()

    view |> element("#crm-source-filter input[value='carddav']") |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-source-filter input[value='carddav'][checked]")
    assert has_element?(view, "#crm-directory-status", "CardDAV · 3 contacts")
    assert has_element?(view, "#crm-contact-list", "Alice Example")
    assert has_element?(view, "#crm-contact-list", "Bob Remote")

    assert {:directory, %{q: "", offset: 0, limit: 100, source: :carddav}} in FakeWorkspace.list_calls()
  end

  test "CardDAV-only mode does not turn provider failure into an exact empty result", %{
    conn: conn
  } do
    FakeWorkspace.set_directory_mode(:unavailable)

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> form("#crm-contact-filter-form", %{
      "contact_filter" => %{"query" => "", "source" => "carddav"}
    })
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#crm-directory-error.tc-crm-notice-warning",
             "CardDAV contacts cannot be shown"
           )

    assert has_element?(view, "#crm-directory-status", "CardDAV contacts unavailable")
    refute has_element?(view, "#crm-contact-empty")
    refute has_element?(view, "#crm-directory-pagination")
    refute has_element?(view, "#crm-contact-list > [data-phx-stream]")
  end

  test "confirmed chat activity is bounded and collapsed by default", %{conn: conn} do
    state = FakeWorkspace.initial_state()
    profile = state.profiles[@raw_uid]

    chat_activity =
      for day <- 1..20 do
        %{
          "network" => "signal",
          "local_date" => "2026-07-#{String.pad_leading(to_string(day), 2, "0")}",
          "inbound_count" => day,
          "outbound_count" => day + 1
        }
      end

    FakeWorkspace.replace_profile(
      @raw_uid,
      profile
      |> Map.put("chat_activity_day_count", 25)
      |> Map.put("chat_activity", chat_activity)
      |> Map.put("chat_activity_truncated", true)
    )

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-chat-disclosure:not([open])")
    assert has_element?(view, "#crm-chat-disclosure-summary", "Showing newest 20 of 25 days")

    chat_row_ids =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#crm-chat-list > [data-phx-stream]")
      |> LazyHTML.attribute("id")

    assert length(chat_row_ids) == 20
  end

  test "keeps a bounded local fallback usable when CardDAV is unavailable", %{conn: conn} do
    FakeWorkspace.set_directory_mode(:unavailable)
    FakeWorkspace.set_contact_points_mode(:unavailable)

    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    assert has_element?(view, "#crm-directory-error", "CardDAV is unavailable")
    assert has_element?(view, "#crm-contact-list", "Alice Example")
    refute has_element?(view, "#crm-contact-list", "Bob Remote")
    assert has_element?(view, "#crm-contact-index-title")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-points-retry", "retry CardDAV")
    assert has_element?(view, "#crm-contact-points-status[role='status']")

    refute has_element?(
             view,
             "section[aria-labelledby='crm-contact-points-title'] p.tc-note[role='status']"
           )

    assert has_element?(view, "#crm-contact-detail-content")
    assert has_element?(view, "#crm-local-actions")
    refute has_element?(view, "#crm-note-form")

    assert {:directory, %{q: "", offset: 0, limit: 100, source: :all}} in FakeWorkspace.list_calls()
  end

  test "does not claim a remote miss when CardDAV was unavailable", %{conn: conn} do
    FakeWorkspace.set_directory_mode(:unavailable)

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> form("#crm-contact-filter-form", %{
      "contact_filter" => %{"query" => "missing@example.test", "source" => "all"}
    })
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-directory-error", "Showing bounded local CRM contacts")
    refute has_element?(view, "#crm-contact-empty")
  end

  test "does not claim global contact absence when the unavailable fallback is empty", %{
    conn: conn
  } do
    FakeWorkspace.set_local_contacts([])
    FakeWorkspace.set_directory_mode(:unavailable)

    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    assert has_element?(view, "#crm-directory-error", "Showing bounded local CRM contacts")
    refute has_element?(view, "#crm-contact-empty")
    refute has_element?(view, "#crm-directory-pagination")
  end

  test "distinguishes an empty CardDAV result from an available truncated result", %{conn: conn} do
    FakeWorkspace.set_directory_mode(:empty)

    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    assert has_element?(view, "#crm-contact-empty", "no contacts are available")
    refute has_element?(view, "#crm-directory-error")

    FakeWorkspace.set_directory_mode(:truncated)
    view |> element("#crm-directory-refresh") |> render_click()
    _html = render_async(view, 1_000)

    refute has_element?(view, "#crm-contact-empty")
    refute has_element?(view, "#crm-directory-error")
    assert has_element?(view, "#crm-directory-page")
  end

  test "profile storage failure shows an explicit boundary without editors or invented zeroes", %{
    conn: conn
  } do
    FakeWorkspace.set_profile_mode({:gate_error, self()})

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    assert_receive {:crm_profile_started, profile_task, @raw_uid}

    assert has_element?(
             view,
             "#crm-contact-profile-loading[role='status']",
             "Loading local CRM relationship data"
           )

    refute has_element?(view, "#crm-contact-profile-error")
    refute has_element?(view, "#crm-relationship-title")
    refute has_element?(view, "#crm-local-actions")
    refute has_element?(view, "#crm-history")

    send(profile_task, :release_crm_profile)
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-profile-error", "relationship data is unavailable")
    assert has_element?(view, "#crm-contact-points", "alice@example.test")
    refute has_element?(view, "#crm-relationship-title")
    refute has_element?(view, "#crm-interaction-form")
    refute has_element?(view, "#crm-note-form")
    refute has_element?(view, "#crm-tag-form")
    refute has_element?(view, "#crm-cadence-form")
    refute has_element?(view, "#crm-local-actions")
    refute has_element?(view, "#crm-note-list")
    refute has_element?(view, "#crm-interaction-list")
    refute has_element?(view, "#crm-chat-list")
  end

  test "does not claim CardDAV absence outside the directory safety bound", %{conn: conn} do
    FakeWorkspace.set_contact_points_mode(:bounded)

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(
             view,
             "#crm-contact-detail-content",
             "outside the current directory safety bound"
           )

    assert has_element?(view, "#crm-contact-detail-content", "availability is unknown")
    refute has_element?(view, "#crm-contact-detail-content", "No current CardDAV card was found")
    refute has_element?(view, "#crm-contact-points", "alice@example.test")
  end

  test "labels omitted invalid CardDAV values without inventing an exact source count", %{
    conn: conn
  } do
    FakeWorkspace.set_contact_points_mode(:incomplete)

    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-points-incomplete", "source totals are unavailable")
    assert has_element?(view, "#crm-contact-points-incomplete", "email: 0 displayable values")
    refute has_element?(view, "#crm-contact-points-incomplete", "showing 0 of 0")
    refute has_element?(view, "#crm-contact-points", "alice@example.test")

    refute has_element?(
             view,
             "#crm-contact-detail-content",
             "no email, phone, or messaging"
           )
  end

  test "a stale contact-point failure cannot overwrite a newer successful selection", %{
    conn: conn
  } do
    FakeWorkspace.set_contact_points_mode({:gate_error, self()})

    {:ok, view, _html} = live(conn, "/crm")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    assert_receive {:crm_contact_points_started, contact_points_task}
    assert has_element?(view, "#crm-contact-detail-content", "Loading current CardDAV")

    FakeWorkspace.set_contact_points_mode(:available)

    contact_points_ref = Process.monitor(contact_points_task)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    assert_receive {:DOWN, ^contact_points_ref, :process, ^contact_points_task, _reason}

    assert eventually(fn ->
             has_element?(view, "#crm-contact-points", "alice@example.test")
           end)

    refute has_element?(view, "#crm-contact-points-retry")

    send(contact_points_task, :release_crm_contact_points)
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-points", "alice@example.test")
    refute has_element?(view, "#crm-contact-points-retry")
    refute has_element?(view, "#crm-contact-detail-content", "contact points are unavailable")
  end

  test "a CardDAV refresh failure does not present stale contact points as current", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)
    assert has_element?(view, "#crm-contact-points", "alice@example.test")

    FakeWorkspace.set_directory_mode(:unavailable)
    view |> element("#crm-directory-refresh") |> render_click()
    _html = render_async(view, 1_000)

    assert {:directory, %{q: "", offset: 0, limit: 100, source: :all, fresh: true}} in FakeWorkspace.list_calls()

    assert has_element?(view, "#crm-contact-points-retry", "retry CardDAV")
    assert has_element?(view, "#crm-contact-detail-content", "contact points are unavailable")
    refute has_element?(view, "#crm-contact-points", "alice@example.test")
  end

  test "an async refresh crash marks selected contact points unavailable", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)
    assert has_element?(view, "#crm-contact-points", "alice@example.test")

    FakeWorkspace.set_directory_mode(:error)
    view |> element("#crm-directory-refresh") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-points-retry", "retry CardDAV")
    assert has_element?(view, "#crm-contact-detail-content", "contact points are unavailable")
    refute has_element?(view, "#crm-contact-points", "alice@example.test")
  end

  test "a successful CRM-only refresh preserves independently loaded CardDAV points", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> form("#crm-contact-filter-form", %{
      "contact_filter" => %{"query" => "", "source" => "crm"}
    })
    |> render_submit()

    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)
    assert has_element?(view, "#crm-contact-points", "alice@example.test")
    assert FakeWorkspace.contact_point_calls() == [@raw_uid]

    view |> element("#crm-directory-refresh") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-directory-status", "local CRM")
    assert has_element?(view, "#crm-contact-points", "alice@example.test")

    assert has_element?(
             view,
             "#crm-contact-points-status[role='status']",
             "CardDAV contact points loaded"
           )

    assert FakeWorkspace.contact_point_calls() == [@raw_uid]

    assert {:directory, %{q: "", offset: 0, limit: 100, source: :crm, fresh: true}} in FakeWorkspace.list_calls()
  end

  test "a CRM-only refresh failure preserves selected CardDAV points and names local storage", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)
    assert has_element?(view, "#crm-contact-points", "alice@example.test")

    view
    |> form("#crm-contact-filter-form", %{
      "contact_filter" => %{"query" => "", "source" => "crm"}
    })
    |> render_submit()

    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)
    assert has_element?(view, "#crm-contact-points", "alice@example.test")

    FakeWorkspace.set_directory_mode(:error)
    view |> element("#crm-directory-refresh") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-workspace-error", "Local CRM storage is unavailable")
    assert has_element?(view, "#crm-directory-status", "local CRM storage unavailable")
    assert has_element?(view, "#crm-contact-points", "alice@example.test")
    refute has_element?(view, "#crm-directory-refresh-error")
    refute has_element?(view, "#crm-contact-points-retry")
  end

  test "server-side paging and search find a contact beyond the first page", %{conn: conn} do
    FakeWorkspace.set_local_contacts([])

    contacts =
      for index <- 1..101 do
        if index == 101 do
          directory_contact(index, "Needle Beyond First Page", "needle@example.test")
        else
          directory_contact(index, "Person #{String.pad_leading(to_string(index), 3, "0")}")
        end
      end

    FakeWorkspace.replace_directory_contacts(contacts)

    {:ok, view, _html} = live(conn, "/crm")
    _html = select_directory_source(view, "all")

    refute has_element?(view, "#crm-contact-list", "Needle Beyond First Page")
    assert has_element?(view, "#crm-directory-page", "1–100 of 101")
    assert has_element?(view, "#crm-directory-prev[disabled]")
    refute has_element?(view, "#crm-directory-next[disabled]")

    view |> element("#crm-directory-next") |> render_click()
    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-list", "Needle Beyond First Page")
    assert has_element?(view, "#crm-directory-page", "101–101 of 101")
    refute has_element?(view, "#crm-directory-prev[disabled]")

    assert {:directory, %{q: "", offset: 100, limit: 100, source: :all}} in FakeWorkspace.list_calls()

    view
    |> form("#crm-contact-filter-form", %{
      "contact_filter" => %{"query" => "Needle Beyond First Page"}
    })
    |> render_submit()

    _html = render_async(view, 1_000)

    assert has_element?(view, "#crm-contact-list", "Needle Beyond First Page")
    assert has_element?(view, "#crm-directory-page", "1–1 of 1")
    assert has_element?(view, "#crm-directory-prev[disabled]")
    assert has_element?(view, "#crm-directory-next[disabled]")

    assert {:directory, %{q: "needle beyond first page", offset: 0, limit: 100, source: :all}} in FakeWorkspace.list_calls()
  end

  test "a local note write refreshes the selected detail without staging approval", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/crm")
    _html = render_async(view, 1_000)

    view
    |> element("#crm-contact-list > [data-phx-stream] > button", "Alice Example")
    |> render_click()

    _html = render_async(view, 1_000)

    assert Mcp.Approvals.pending_count() == 0

    view |> element("#crm-action-note") |> render_click()
    assert has_element?(view, "#crm-note-form")

    view
    |> form("#crm-note-form", %{
      "note" => %{"body" => "Follow up about the exhibition", "pinned" => "true"}
    })
    |> render_submit()

    assert has_element?(view, "#crm-note-list", "Follow up about the exhibition")
    assert has_element?(view, ".tc-flash-info", "Note added locally")
    refute has_element?(view, "#crm-note-form")
    assert has_element?(view, "#crm-action-note[aria-expanded='false']")

    assert [
             {:add_note,
              %{
                contact_uid: @raw_uid,
                contact_name: "Alice Example",
                body: "Follow up about the exhibition",
                pinned: true
              }}
           ] = FakeWorkspace.writes()

    assert Mcp.Approvals.pending_count() == 0
    refute render(view) =~ @raw_uid
  end

  test "keyboard shortcuts keep CRM on 9 and LLM in the utility section" do
    app_js = File.read!(Path.expand("../../assets/js/app.js", __DIR__))

    assert app_js =~ ~s("9": "/crm")
    assert app_js =~ ~s("l": "/llm")
    refute app_js =~ ~r/"9"\s*:\s*"\/llm"/
  end

  defp select_directory_source(view, source) do
    view
    |> element("#crm-source-filter input[value='#{source}']")
    |> render_click()

    render_async(view, 1_000)
  end

  defp eventually(fun, attempts \\ 20)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.(), do: true, else: eventually(fun, attempts - 1)
  end

  defp directory_contact(index, name, email \\ nil) do
    %{
      "contact_uid" => "page-contact-#{index}",
      "name" => name,
      "org" => nil,
      "birthday" => nil,
      "emails" => if(email, do: [email], else: []),
      "emails_count" => if(email, do: 1, else: 0),
      "emails_truncated" => false,
      "phones" => [],
      "phones_count" => 0,
      "phones_truncated" => false,
      "impps" => [],
      "impps_count" => 0,
      "impps_truncated" => false,
      "social_profiles" => [],
      "social_profiles_count" => 0,
      "social_profiles_truncated" => false,
      "addressbook" => "Personal",
      "interaction_count" => 0,
      "last_contacted_on" => nil,
      "note_count" => 0,
      "chat_activity_day_count" => 0,
      "tags" => [],
      "tag_count" => 0,
      "tags_truncated" => false,
      "cadence" => nil,
      "tracked" => false,
      "carddav_fields_loaded" => true,
      "contact_points_truncated" => false
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp_web, key)
  defp restore_env(key, value), do: Application.put_env(:mcp_web, key, value)
end
