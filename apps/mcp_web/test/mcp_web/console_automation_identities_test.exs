defmodule McpWeb.Console.AutomationIdentitiesTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pids =
      for repo <- [Mcp.Repos.Auth, Mcp.Repos.Approvals] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)

    conn = build_conn() |> Plug.Test.init_test_session(%{console_authed: true})
    {:ok, conn: conn}
  end

  test "service tokens are offered as grantable identities", %{conn: conn} do
    {:ok, _} = Mcp.Auth.ServiceTokens.create("lethe", ["cron:read"])

    {:ok, view, html} = live(conn, "/automation")

    assert has_element?(view, ~s(option[value="service:lethe"]))
    assert html =~ "lethe · service token"
    # the tasks page is reachable from any page's sidebar
    assert html =~ ~s(href="/tasks")
  end

  test "revoked service tokens are not offered", %{conn: conn} do
    {:ok, %{id: id}} = Mcp.Auth.ServiceTokens.create("old-bot", ["cron:read"])
    :ok = Mcp.Auth.ServiceTokens.revoke(id)

    {:ok, view, _html} = live(conn, "/automation")

    refute has_element?(view, ~s(option[value="service:old-bot"]))
  end

  test "several tokens under one name collapse to one identity", %{conn: conn} do
    {:ok, _} = Mcp.Auth.ServiceTokens.create("lethe", ["cron:read"])
    {:ok, _} = Mcp.Auth.ServiceTokens.create("lethe", ["cron:write"])

    {:ok, _view, html} = live(conn, "/automation")

    assert length(String.split(html, ~s(value="service:lethe"))) == 2
  end

  test "Todo sync is absent from delegated grant options", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/automation")

    refute has_element?(view, "#automation-tool-todo-sync")
  end

  test "Contacts explains its UID target and never shows trading controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/automation")
    profile = "#automation-profile-contacts"

    assert has_element?(view, "#{profile} #automation-tool-contacts-update-contact")
    assert has_element?(view, "#{profile} #automation-tool-contacts-delete-contact")

    assert has_element?(
             view,
             "#{profile} #automation-contacts-allowlist[placeholder='e.g. contact-uid-1, contact-uid-2']"
           )

    assert has_element?(
             view,
             "#{profile} label[for='automation-contacts-allowlist']",
             "vCard UID"
           )

    assert has_element?(view, "#{profile} #automation-contacts-target-help", "full href")

    assert has_element?(
             view,
             "#{profile} #automation-contacts-target-help",
             "not an address-book"
           )

    assert has_element?(view, "#{profile} #automation-contacts-target-help", "case-sensitive")

    refute has_element?(view, "#{profile} #automation-contacts-per-action-cap")
    refute has_element?(view, "#{profile} #automation-contacts-daily-notional-cap")

    fragment = view |> element(profile) |> render()
    refute fragment =~ "AAPL"
    refute fragment =~ "TSLA"
  end

  test "Alpaca separates notional tools from targetless cancel", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/automation")

    assert has_element?(
             view,
             "#automation-profile-alpaca #automation-tool-alpaca-place-stock-order"
           )

    assert has_element?(view, "#automation-profile-alpaca #automation-tool-alpaca-close-position")
    assert has_element?(view, "#automation-profile-alpaca #automation-alpaca-per-action-cap")

    assert has_element?(
             view,
             "#automation-profile-alpaca #automation-alpaca-allowlist[placeholder='e.g. AAPL, MSFT']"
           )

    assert has_element?(view, "#automation-profile-alpaca-2 #automation-tool-alpaca-cancel-order")
    refute has_element?(view, "#automation-profile-alpaca-2 #automation-alpaca-2-per-action-cap")
    refute has_element?(view, "#automation-profile-alpaca-2 #automation-alpaca-2-allowlist")
    assert has_element?(view, "#automation-profile-alpaca-2 #automation-alpaca-2-daily-count-cap")
  end

  test "blank calendar limits stage an explicitly optional unbounded grant", %{conn: conn} do
    insert_client("client-calendar", "Calendar agent")
    {:ok, view, _html} = live(conn, "/automation")

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-calendar",
      "tools" => %{"cal" => ["cal.update_event"]},
      "caps" => %{
        "cal" => %{
          "daily_count_cap" => "",
          "expires_in_days" => ""
        }
      }
    })

    [row] = Mcp.Approvals.list_pending()
    payload = row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload()

    assert [%{"tool" => "cal.update_event", "constraints" => %{}, "expires_at" => nil}] =
             payload["grants"]
  end

  test "Contacts stages only its supported optional constraints", %{conn: conn} do
    insert_client("client-contacts", "Contacts agent")
    {:ok, view, _html} = live(conn, "/automation")

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-contacts",
      "tools" => %{
        "contacts" => ["contacts.update_contact", "contacts.delete_contact"]
      },
      "caps" => %{
        "contacts" => %{
          "allowlist" => "Contact-UID-1, Contact-UID-2",
          "daily_count_cap" => "3",
          "expires_in_days" => ""
        }
      }
    })

    [row] = Mcp.Approvals.list_pending()

    grants =
      row.id |> Mcp.Approvals.get() |> Mcp.Approvals.resolved_payload() |> Map.fetch!("grants")

    assert Enum.map(grants, & &1["tool"]) == [
             "contacts.update_contact",
             "contacts.delete_contact"
           ]

    assert Enum.all?(grants, fn grant ->
             grant["constraints"] == %{
               "allowlist" => ["Contact-UID-1", "Contact-UID-2"],
               "daily_count_cap" => 3
             } and is_nil(grant["expires_at"])
           end)
  end

  test "a submitted Todo sync grant is rejected before staging", %{conn: conn} do
    insert_client("client-tampered", "Tampered agent")
    {:ok, view, _html} = live(conn, "/automation")

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-tampered",
      "tools" => %{"todo" => ["todo.sync"]}
    })

    assert has_element?(
             view,
             ".tc-flash-error",
             "The submitted Automation tool selection is invalid."
           )

    assert Mcp.Approvals.list_pending() == []
  end

  test "incompatible and expired grants are visible but not labeled active", %{conn: conn} do
    now = Mcp.Approvals.Policy.now()

    Enum.each(
      [
        %{
          id: Ecto.UUID.generate(),
          connection_id: "legacy-todo-client",
          tool: "todo.sync",
          constraints_json: Jason.encode!(%{"daily_count_cap" => 5}),
          expires_at: nil
        },
        %{
          id: Ecto.UUID.generate(),
          connection_id: "expired-calendar-client",
          tool: "cal.update_event",
          constraints_json: nil,
          expires_at: now - 1
        }
      ],
      fn attrs ->
        Mcp.Repos.Approvals.insert!(
          struct!(
            Mcp.Approvals.AutoPolicy,
            Map.merge(attrs, %{
              enabled: true,
              created_at: now,
              created_by: "console:owner",
              revoked: false
            })
          )
        )
      end
    )

    {:ok, view, _html} = live(conn, "/automation")

    assert has_element?(view, "h2", "delegated_policies")
    assert render(view) =~ "0 active · 2 needs attention"
    assert has_element?(view, ".tc-note", "do not authorize automatic execution")
    assert has_element?(view, "div", "delegation unavailable for this tool")
    assert has_element?(view, "div", "expired — does not authorize")
  end

  test "tampered monetary Contacts limits are rejected before staging", %{conn: conn} do
    insert_client("client-contact-tamper", "Contact tamper")
    {:ok, view, _html} = live(conn, "/automation")

    render_submit(element(view, "#grant-policy"), %{
      "connection_id" => "client-contact-tamper",
      "tools" => %{"contacts" => ["contacts.delete_contact"]},
      "caps" => %{"contacts" => %{"daily_notional_cap" => "1000"}}
    })

    assert has_element?(
             view,
             ".tc-flash-error",
             "daily_notional_cap does not apply to contacts.delete_contact"
           )

    assert Mcp.Approvals.list_pending() == []
  end

  defp insert_client(client_id, client_name) do
    Mcp.Repos.Auth.insert!(%Mcp.Auth.Client{
      client_id: client_id,
      client_name: client_name,
      redirect_uris: "https://example.com/cb",
      client_id_issued_at: System.system_time(:second)
    })
  end
end
