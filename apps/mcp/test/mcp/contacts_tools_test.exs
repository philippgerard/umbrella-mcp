defmodule Mcp.ContactsToolsTest do
  @moduledoc """
  The contacts.* tool wrappers via `Mcp.ToolHelpers.call_tool/2`: arg coercion,
  the error envelope for an unconfigured CardDAV, result shaping, and the
  approval-gated write tier (update/delete stage a content-bound effect; the
  executor runs exactly the staged bytes with the staged If-Match ETag) — with
  the `:carddav_request` seam stubbed.
  """
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Approvals
  alias Mcp.Approvals.Executor
  alias Mcp.Contacts.Vcard

  @base "https://dav.example.test/SOGo/dav/user/Contacts/"

  setup do
    on_exit(fn ->
      Application.delete_env(:mcp, :carddav_base_url)
      Application.delete_env(:mcp, :carddav_username)
      Application.delete_env(:mcp, :carddav_password)
      Application.delete_env(:mcp, :carddav_request)
    end)

    :ok
  end

  defp configure do
    Application.put_env(:mcp, :carddav_base_url, @base)
    Application.put_env(:mcp, :carddav_username, "user")
    Application.put_env(:mcp, :carddav_password, "pass")
  end

  defp stub(fun), do: Application.put_env(:mcp, :carddav_request, fun)

  defp start_approvals do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end

  defp stub_happy_path do
    Application.put_env(:mcp, :carddav_request, fn
      "PROPFIND", _u, _h, body ->
        xml =
          cond do
            body =~ "addressbook-home-set" -> home_xml()
            body =~ "displayname" -> addressbooks_xml()
            true -> etags_xml()
          end

        {:ok, %Finch.Response{status: 207, body: xml, headers: []}}

      "REPORT", _u, _h, _b ->
        {:ok, %Finch.Response{status: 207, body: report_xml(), headers: []}}
    end)
  end

  test "every tool returns the error envelope when CardDAV is not configured" do
    assert {:error, msg} = call_tool(Mcp.Tools.ContactsListAddressbooks, %{})
    assert msg =~ "not configured"

    assert {:error, _} = call_tool(Mcp.Tools.ContactsList, %{})
    assert {:error, _} = call_tool(Mcp.Tools.ContactsSearch, %{query: "x"})
    assert {:error, _} = call_tool(Mcp.Tools.ContactsGet, %{uid: "x"})
    assert {:error, _} = call_tool(Mcp.Tools.ContactsBirthdays, %{})
  end

  test "contacts.list_addressbooks returns the addressbooks" do
    configure()
    stub_happy_path()

    assert {:ok, %{"addressbooks" => [book]}} =
             call_tool(Mcp.Tools.ContactsListAddressbooks, %{})

    assert book["name"] == "Personal"
  end

  test "contacts.list returns shaped contacts with a count, honoring the limit" do
    configure()
    stub_happy_path()

    assert {:ok, %{"contacts" => contacts, "count" => 2}} =
             call_tool(Mcp.Tools.ContactsList, %{})

    assert Enum.map(contacts, & &1["name"]) == ["Alice Adams", "Bob Builder"]

    assert {:ok, %{"contacts" => [_], "count" => 1}} =
             call_tool(Mcp.Tools.ContactsList, %{limit: 1})
  end

  test "contacts.search filters and rejects an empty query" do
    configure()
    stub_happy_path()

    assert {:ok, %{"contacts" => [alice], "count" => 1}} =
             call_tool(Mcp.Tools.ContactsSearch, %{query: "ACME"})

    assert alice["uid"] == "alice-1"

    assert {:error, msg} = call_tool(Mcp.Tools.ContactsSearch, %{query: "  "})
    assert msg =~ "must not be empty"
  end

  test "contacts.get requires a uid or href and refuses a foreign href" do
    configure()
    stub_happy_path()

    assert {:error, msg} = call_tool(Mcp.Tools.ContactsGet, %{})
    assert msg =~ "pass a uid or an href"

    assert {:ok, %{"contact" => bob}} = call_tool(Mcp.Tools.ContactsGet, %{uid: "bob-2"})
    assert bob["name"] == "Bob Builder"

    assert {:error, msg} =
             call_tool(Mcp.Tools.ContactsGet, %{href: "https://evil.example/steal.vcf"})

    assert msg =~ "refusing"
  end

  test "contacts.birthdays returns the upcoming window (a birthday today shows up)" do
    configure()
    stub_happy_path()

    assert {:ok, %{"birthdays" => birthdays, "count" => count}} =
             call_tool(Mcp.Tools.ContactsBirthdays, %{days: 366})

    # Bob's BDAY is built from "today" (local tz), so he is always in the window
    # with in_days 0; Alice's sits ~100 days out, so order is deterministic.
    assert count == 2
    assert %{"name" => "Bob Builder", "in_days" => 0} = hd(birthdays)
  end

  # ── approval-gated write tools (update / delete / status) ──────────────────────

  describe "contacts.update_contact tool (staged)" do
    setup do
      start_approvals()
      :ok
    end

    test "stages a pending envelope carrying the EXACT patched bytes + etag" do
      configure()
      href = @base <> "personal/carol.vcf"

      stub(fn :get, ^href, _h, _b ->
        {:ok, %Finch.Response{status: 200, body: raw_vcf(), headers: [{"etag", "\"cur\""}]}}
      end)

      assert {:ok, pending} =
               call_tool(Mcp.Tools.ContactsUpdateContact, %{href: href, name: "Carol Chang"})

      assert pending["status"] == "pending_approval"
      assert is_binary(pending["request_id"]) and pending["request_id"] != ""
      assert pending["poll_with"] == "contacts_check_approval_status"

      assert pending["approval_url"] ==
               "https://console.test/approvals/#{pending["request_id"]}"

      assert pending["message"] =~ pending["approval_url"]

      # the SAME id resolves the staged row (stable across polls)
      payload = Approvals.resolved_payload(Approvals.get(pending["request_id"]))

      # the staged effect is the exact patcher output + the fetched etag,
      # content-bound to the contact identity for the allow/deny dimension
      {:ok, expected} = Vcard.patch(raw_vcf(), %{name: "Carol Chang"})
      assert payload["vcard"] == expected
      assert payload["etag"] == "\"cur\""
      assert payload["href"] == href
      assert payload["uid"] == "carol-3"
      assert payload["name"] == "Carol Chang"

      # the unmodeled X-* line survived into the staged bytes
      assert payload["vcard"] =~ "X-CUSTOM:keep-me"
    end

    test "the executor PUTs exactly the staged bytes with the staged If-Match" do
      configure()
      href = @base <> "personal/carol.vcf"

      stub(fn :get, ^href, _h, _b ->
        {:ok, %Finch.Response{status: 200, body: raw_vcf(), headers: [{"etag", "\"cur\""}]}}
      end)

      {:ok, pending} =
        call_tool(Mcp.Tools.ContactsUpdateContact, %{href: href, note: "New note"})

      payload = Approvals.resolved_payload(Approvals.get(pending["request_id"]))
      staged_vcard = payload["vcard"]

      stub(fn :put, ^href, headers, body ->
        assert body == staged_vcard
        assert {"if-match", "\"cur\""} in headers
        assert Enum.any?(headers, fn {k, v} -> k == "content-type" and v =~ "text/vcard" end)
        {:ok, %Finch.Response{status: 204, body: "", headers: [{"etag", "\"next\""}]}}
      end)

      assert {:ok, %{"updated" => true, "href" => ^href, "etag" => "\"next\""}} =
               Executor.run("contacts.update_contact", payload)
    end

    test "a 412 at execution time (concurrent change) is a hard drift failure" do
      configure()
      href = @base <> "personal/carol.vcf"

      stub(fn :get, ^href, _h, _b ->
        {:ok, %Finch.Response{status: 200, body: raw_vcf(), headers: [{"etag", "\"cur\""}]}}
      end)

      {:ok, pending} =
        call_tool(Mcp.Tools.ContactsUpdateContact, %{href: href, org: "New Org"})

      payload = Approvals.resolved_payload(Approvals.get(pending["request_id"]))

      stub(fn :put, ^href, _h, _b -> {:ok, %Finch.Response{status: 412, body: ""}} end)

      assert {:error, :drift} = Executor.run("contacts.update_contact", payload)
    end

    test "refuses a foreign-origin href BEFORE any dial, at call time" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      for evil <- ["https://attacker.example/collect", "http://169.254.169.254/latest/"] do
        assert {:error, msg} =
                 call_tool(Mcp.Tools.ContactsUpdateContact, %{href: evil, name: "x"})

        assert msg =~ "refusing"
      end
    end

    test "the executor refuses a foreign-origin href BEFORE any dial too" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      assert {:error, msg} =
               Executor.run("contacts.update_contact", %{
                 "href" => "https://attacker.example/x.vcf",
                 "etag" => "\"cur\"",
                 "vcard" => "BEGIN:VCARD\r\nEND:VCARD\r\n"
               })

      assert msg =~ "refusing"
    end

    test "rejects an empty change set without fetching or staging" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("no request without changes") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.ContactsUpdateContact, %{href: @base <> "x.vcf"})

      assert msg =~ "no changes"
    end

    test "fails closed when CardDAV is not configured" do
      assert {:error, msg} =
               call_tool(Mcp.Tools.ContactsUpdateContact, %{
                 href: @base <> "x.vcf",
                 name: "x"
               })

      assert msg =~ "not configured"
    end
  end

  describe "contacts.delete_contact tool (staged)" do
    setup do
      start_approvals()
      :ok
    end

    test "stages with the etag + identity echo, then executes with If-Match" do
      configure()
      href = @base <> "personal/carol.vcf"

      stub(fn :get, ^href, _h, _b ->
        {:ok, %Finch.Response{status: 200, body: raw_vcf(), headers: [{"etag", "\"e9\""}]}}
      end)

      assert {:ok, pending} = call_tool(Mcp.Tools.ContactsDeleteContact, %{href: href})
      assert pending["status"] == "pending_approval"

      payload = Approvals.resolved_payload(Approvals.get(pending["request_id"]))
      assert payload["href"] == href
      assert payload["etag"] == "\"e9\""
      # the approval prompt can echo WHO gets deleted
      assert payload["uid"] == "carol-3"
      assert payload["name"] == "Carol Carter"

      stub(fn :delete, ^href, headers, _b ->
        assert {"if-match", "\"e9\""} in headers
        {:ok, %Finch.Response{status: 204, body: ""}}
      end)

      assert {:ok, %{"deleted" => true, "href" => ^href}} =
               Executor.run("contacts.delete_contact", payload)
    end

    test "a 412 at execution time is a hard drift failure" do
      configure()
      stub(fn :delete, _u, _h, _b -> {:ok, %Finch.Response{status: 412, body: ""}} end)

      assert {:error, :drift} =
               Executor.run("contacts.delete_contact", %{
                 "href" => @base <> "personal/carol.vcf",
                 "etag" => "\"stale\""
               })
    end

    test "refuses a foreign-origin href BEFORE any dial, at call and executor time" do
      configure()
      stub(fn _m, _u, _h, _b -> flunk("must not dial an off-origin href") end)

      assert {:error, msg} =
               call_tool(Mcp.Tools.ContactsDeleteContact, %{
                 href: "https://attacker.example/x.vcf"
               })

      assert msg =~ "refusing"

      assert {:error, msg2} =
               Executor.run("contacts.delete_contact", %{
                 "href" => "https://attacker.example/x.vcf",
                 "etag" => "\"e\""
               })

      assert msg2 =~ "refusing"
    end

    test "fails closed when CardDAV is not configured" do
      assert {:error, msg} =
               call_tool(Mcp.Tools.ContactsDeleteContact, %{href: @base <> "x.vcf"})

      assert msg =~ "not configured"
    end
  end

  describe "contacts.check_approval_status tool" do
    setup do
      start_approvals()
      :ok
    end

    test "reflects the staged row, then errors on a bad id" do
      configure()
      href = @base <> "personal/carol.vcf"
      conn_frame = frame([], "contacts-status")

      stub(fn :get, ^href, _h, _b ->
        {:ok, %Finch.Response{status: 200, body: raw_vcf(), headers: [{"etag", "\"e1\""}]}}
      end)

      {:ok, pending} =
        call_tool(Mcp.Tools.ContactsDeleteContact, %{href: href}, conn_frame)

      assert {:ok, status} =
               call_tool(
                 Mcp.Tools.ContactsCheckApprovalStatus,
                 %{
                   request_id: pending["request_id"]
                 },
                 conn_frame
               )

      assert status["status"] == "pending"
      assert status["tool"] == "contacts.delete_contact"

      assert {:error, msg} =
               call_tool(
                 Mcp.Tools.ContactsCheckApprovalStatus,
                 %{request_id: "no-such-id"},
                 conn_frame
               )

      assert msg =~ "No such request_id"
    end
  end

  describe "contacts.create_contact (direct, ungated)" do
    test "declares no policy: never staged, never in the sensitive set" do
      refute "contacts.create_contact" in Mcp.Registry.sensitive_tools()
      refute Mcp.Tools.ContactsCreateContact.annotations()["destructiveHint"]
    end

    test "requires a display name before any dial; fails closed unconfigured" do
      stub(fn _, _, _, _ -> raise "must not dial without a display name" end)

      assert {:error, msg} = call_tool(Mcp.Tools.ContactsCreateContact, %{emails: ["a@b.c"]})
      assert msg =~ "display name"

      # named but unconfigured -> the clear not-configured error envelope
      assert {:error, msg} = call_tool(Mcp.Tools.ContactsCreateContact, %{name: "New Person"})
      assert msg =~ "not configured"
    end
  end

  # ── fixtures ────────────────────────────────────────────────────────────────────

  defp raw_vcf do
    """
    BEGIN:VCARD
    VERSION:3.0
    UID:carol-3
    FN:Carol Carter
    N:Carter;Carol;;;
    EMAIL:carol@example.org
    TEL:+1 202 555 0103
    X-CUSTOM:keep-me
    NOTE:Original note.
    END:VCARD
    """
  end

  defp local_today do
    DateTime.utc_now()
    |> DateTime.shift_zone!(Application.get_env(:mcp, :local_tz, "Etc/UTC"))
    |> DateTime.to_date()
  end

  defp mmdd(date), do: Calendar.strftime(date, "--%m%d")

  defp home_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <d:response>
        <d:href>/SOGo/dav/user/</d:href>
        <d:propstat>
          <d:prop>
            <card:addressbook-home-set><d:href>/SOGo/dav/user/Contacts/</d:href></card:addressbook-home-set>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp addressbooks_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <d:response>
        <d:href>personal/</d:href>
        <d:propstat>
          <d:prop>
            <d:resourcetype><d:collection/><card:addressbook/></d:resourcetype>
            <d:displayname>Personal</d:displayname>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp etags_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:">
      <d:response>
        <d:href>alice.vcf</d:href>
        <d:propstat>
          <d:prop><d:getetag>"e1"</d:getetag></d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
      <d:response>
        <d:href>bob.vcf</d:href>
        <d:propstat>
          <d:prop><d:getetag>"e2"</d:getetag></d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  defp report_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <d:response>
        <d:href>alice.vcf</d:href>
        <d:propstat>
          <d:prop>
            <d:getetag>"e1"</d:getetag>
            <card:address-data>BEGIN:VCARD
    UID:alice-1
    FN:Alice Adams
    EMAIL:alice@work.example
    ORG:ACME GmbH
    BDAY:#{mmdd(Date.add(local_today(), 100))}
    END:VCARD</card:address-data>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
      <d:response>
        <d:href>bob.vcf</d:href>
        <d:propstat>
          <d:prop>
            <d:getetag>"e2"</d:getetag>
            <card:address-data>BEGIN:VCARD
    UID:bob-2
    FN:Bob Builder
    EMAIL:bob@example.org
    BDAY:#{mmdd(local_today())}
    END:VCARD</card:address-data>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end
end
