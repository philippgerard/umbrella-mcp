defmodule Mcp.ContactsHttpTest do
  @moduledoc """
  The CardDAV HTTP layer (PROPFIND/REPORT/GET) with the network seam
  (`:carddav_request`) stubbed, so discovery, parsing, search, href pinning,
  the XXE pre-filter, and the birthdays window are exercised without a server.
  """
  use ExUnit.Case, async: false

  alias Mcp.Contacts
  alias Mcp.Contacts.Xml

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

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp configure do
    Application.put_env(:mcp, :carddav_base_url, @base)
    Application.put_env(:mcp, :carddav_username, "user")
    Application.put_env(:mcp, :carddav_password, "pass")
  end

  defp stub(fun), do: Application.put_env(:mcp, :carddav_request, fun)

  defp resp(status, body, headers \\ []),
    do: {:ok, %Finch.Response{status: status, body: body, headers: headers}}

  # The three PROPFINDs are told apart by the props they request: home
  # discovery asks for <addressbook-home-set/>, the addressbook listing for
  # <displayname/>, and the per-book member listing for <getetag/> only.
  defp propfind_resp(body, vcards) do
    cond do
      body =~ "addressbook-home-set" -> resp(207, home_xml())
      body =~ "displayname" -> resp(207, addressbooks_xml())
      true -> resp(207, etags_xml(vcards))
    end
  end

  # An addressbook-multiget REPORT names the member hrefs it wants — serve
  # exactly those, like a real server.
  defp requested(vcards, report_body),
    do: Enum.filter(vcards, fn {slug, _e, _v} -> report_body =~ "#{slug}.vcf" end)

  defp stub_happy_path(vcards \\ default_vcards()) do
    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body, vcards)
      "REPORT", _u, _h, body -> resp(207, report_xml(requested(vcards, body)))
    end)
  end

  # ── tests ───────────────────────────────────────────────────────────────────────

  test "everything returns a clear error when CardDAV is not configured" do
    stub(fn _, _, _, _ -> raise "must not dial the network when unconfigured" end)

    assert {:error, msg} = Contacts.list_addressbooks()
    assert msg =~ "not configured"
    assert {:error, _} = Contacts.list_contacts(%{})
    assert {:error, _} = Contacts.search("alice")
    assert {:error, _} = Contacts.get(%{uid: "x"})
    assert {:error, _} = Contacts.get(%{href: "/x.vcf"})
    assert {:error, _} = Contacts.upcoming_birthdays(30)
    assert {:error, _} = Contacts.create_contact(%{name: "X"})
  end

  test "list_addressbooks discovers the home and lists addressbook collections only" do
    configure()
    stub(fn "PROPFIND", _u, _h, body -> propfind_resp(body, []) end)

    assert {:ok, [book]} = Contacts.list_addressbooks()
    assert book["name"] == "Personal"
    assert book["url"] == "https://dav.example.test/SOGo/dav/user/Contacts/personal/"
    assert book["id"] == book["url"]
  end

  test "an oversized provider response remains a recognizable CardDAV error" do
    configure()

    stub(fn "PROPFIND", _url, _headers, _body ->
      {:error, %Mcp.Dav.ResponseTooLargeError{max_bytes: 8}}
    end)

    assert {:error, error} = Contacts.list_addressbooks()
    assert error =~ "CardDAV PROPFIND"
    assert error =~ "DAV response exceeds the configured 8-byte limit"
  end

  test "list_contacts shapes vCards with href/etag/addressbook, sorted by name" do
    configure()
    stub_happy_path()

    assert {:ok, contacts} = Contacts.list_contacts(%{})
    assert Enum.map(contacts, & &1["name"]) == ["Alice Adams", "Bob Builder", "Carol Jones"]

    alice = Enum.find(contacts, &(&1["uid"] == "alice-1"))
    assert alice["href"] == "https://dav.example.test/SOGo/dav/user/Contacts/personal/alice.vcf"
    assert alice["etag"] == "etag-alice"
    assert alice["addressbook"] == "Personal"
    assert alice["emails"] == ["alice@work.example", "alice@home.example"]
    assert alice["org"] == "ACME GmbH"
    assert alice["birthday"] == "1980-05-15"
  end

  test "list_contacts applies the limit after sorting" do
    configure()
    stub_happy_path()

    assert {:ok, [only]} = Contacts.list_contacts(%{limit: 1})
    assert only["name"] == "Alice Adams"
  end

  test "list_contacts scoped to an unknown addressbook names the available ones" do
    configure()
    stub_happy_path()

    assert {:error, msg} = Contacts.list_contacts(%{addressbook: "Nope"})
    assert msg =~ "addressbook not found: Nope"
    assert msg =~ "Personal"
  end

  test "search matches case-insensitively over name, emails, and org" do
    configure()
    stub_happy_path()

    assert {:ok, [alice]} = Contacts.search("acme")
    assert alice["uid"] == "alice-1"

    assert {:ok, [bob]} = Contacts.search("BOB@EXAMPLE")
    assert bob["uid"] == "bob-2"

    assert {:ok, [carol]} = Contacts.search("carol jo")
    assert carol["uid"] == "carol-3"

    assert {:ok, []} = Contacts.search("does-not-exist")
    assert {:error, msg} = Contacts.search("   ")
    assert msg =~ "must not be empty"
  end

  test "get by uid returns the matching contact" do
    configure()
    stub_happy_path()

    assert {:ok, bob} = Contacts.get(%{uid: "bob-2"})
    assert bob["name"] == "Bob Builder"

    assert {:error, msg} = Contacts.get(%{uid: "ghost"})
    assert msg =~ "no contact with uid"
  end

  test "get by same-origin href GETs the vCard" do
    configure()

    stub(fn :get, url, headers, _b ->
      send(self(), {:get, url, headers})
      resp(200, vcard_alice(), [{"ETag", "\"etag-alice\""}])
    end)

    href = "https://dav.example.test/SOGo/dav/user/Contacts/personal/alice.vcf"
    assert {:ok, contact} = Contacts.get(%{href: href})
    assert contact["name"] == "Alice Adams"
    assert contact["href"] == href
    assert contact["etag"] == "etag-alice"

    assert_received {:get, ^href, headers}
    assert Enum.any?(headers, fn {k, v} -> k == "authorization" and v =~ "Basic " end)
  end

  test "raw single-card GET remains unfiltered so staged writes retain PHOTO data" do
    configure()

    raw =
      String.replace(
        vcard_alice(),
        "END:VCARD",
        "PHOTO;ENCODING=b;TYPE=JPEG:private-inline-photo\nEND:VCARD"
      )

    stub(fn :get, _url, _headers, nil ->
      resp(200, raw, [{"etag", "\"etag-with-photo\""}])
    end)

    href = @base <> "personal/alice.vcf"

    assert {:ok, %{vcard: ^raw, etag: "\"etag-with-photo\""}} = Contacts.fetch_raw(href)
    assert raw =~ "PHOTO;ENCODING=b;TYPE=JPEG:private-inline-photo"
  end

  test "prepare_add_messaging_identity resolves one fresh UID and binds exact raw bytes to the GET ETag" do
    configure()

    raw =
      String.replace(
        vcard_alice(),
        "END:VCARD",
        "PHOTO;ENCODING=b;TYPE=JPEG:private-inline-photo\nEND:VCARD"
      )

    stub(fn
      "PROPFIND", _url, _headers, body ->
        propfind_resp(body, default_vcards())

      "REPORT", _url, _headers, body ->
        resp(207, report_xml(requested(default_vcards(), body)))

      :get, url, _headers, nil ->
        send(self(), {:prepared_get, url})
        resp(200, raw, [{"etag", "\"current-etag\""}])
    end)

    assert {:ok, effect} =
             Contacts.prepare_add_messaging_identity("alice-1", %{
               "network" => "signal",
               "username" => "alice.42",
               "phone_e164" => "+12025550101"
             })

    href = @base <> "personal/alice.vcf"
    assert_received {:prepared_get, ^href}
    assert effect["href"] == href
    assert effect["etag"] == "\"current-etag\""
    assert effect["uid"] == "alice-1"
    assert effect["name"] == "Alice Adams"
    assert effect["network"] == "signal"
    assert effect["changed"]

    assert effect["additions"] == [
             %{
               "kind" => "social_profile",
               "service" => "Signal",
               "value" => "alice.42"
             },
             %{
               "kind" => "phone",
               "service" => "Signal",
               "value" => "+12025550101"
             }
           ]

    lines = Mcp.Contacts.Vcard.unfold(effect["vcard"])
    assert "PHOTO;ENCODING=b;TYPE=JPEG:private-inline-photo" in lines
    assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:alice.42" in lines
    assert "item2.TEL:+12025550101" in lines
  end

  test "prepare_add_messaging_identity_at_href reuses a server-resolved target without scanning the directory" do
    configure()

    href = @base <> "personal/alice.vcf"

    stub(fn
      :get, ^href, _headers, nil ->
        send(self(), {:prepared_get, href})
        resp(200, vcard_alice(), [{"etag", "\"current-etag\""}])

      method, url, _headers, _body ->
        raise "unexpected #{inspect(method)} request to #{url}"
    end)

    assert {:ok, effect} =
             Contacts.prepare_add_messaging_identity_at_href("alice-1", href, %{
               "network" => "signal",
               "username" => "alice.42"
             })

    assert_received {:prepared_get, ^href}
    assert effect["href"] == href
    assert effect["etag"] == "\"current-etag\""
    assert effect["uid"] == "alice-1"
    assert effect["changed"]
  end

  test "prepare_add_messaging_identities_at_href fetches once and folds deduplicated additions" do
    configure()
    href = @base <> "personal/alice.vcf"

    stub(fn
      :get, ^href, _headers, nil ->
        send(self(), {:prepared_batch_get, href})
        resp(200, vcard_alice(), [{"etag", "\"current-etag\""}])

      method, url, _headers, _body ->
        raise "unexpected #{inspect(method)} request to #{url}"
    end)

    identities = [
      %{"network" => "signal", "username" => "alice.42"},
      %{"network" => "signal", "username" => "alice.42"},
      %{"network" => "whatsapp", "phone_e164" => "+12025550101"}
    ]

    assert {:ok, effect} =
             Contacts.prepare_add_messaging_identities_at_href("alice-1", href, identities)

    assert_received {:prepared_batch_get, ^href}
    refute_receive {:prepared_batch_get, ^href}
    assert effect["etag"] == "\"current-etag\""
    assert effect["changed"]
    assert length(effect["additions"]) == 2

    assert Enum.count(effect["additions"], &(&1["service"] == "Signal")) == 1
    assert Enum.count(effect["additions"], &(&1["service"] == "WhatsApp")) == 1
  end

  test "prepare_add_messaging_identity fails closed when the current GET has no ETag" do
    configure()

    stub(fn
      "PROPFIND", _url, _headers, body -> propfind_resp(body, default_vcards())
      "REPORT", _url, _headers, body -> resp(207, report_xml(requested(default_vcards(), body)))
      :get, _url, _headers, nil -> resp(200, vcard_alice(), [])
    end)

    assert {:error, message} =
             Contacts.prepare_add_messaging_identity("alice-1", %{
               network: "whatsapp",
               phone_e164: "+12025550100"
             })

    assert message =~ "no ETag"
    assert message =~ "unbound update"
  end

  test "prepare_add_messaging_identity refuses ambiguous UIDs before a raw GET" do
    configure()
    duplicated = default_vcards() ++ [{"alice-copy", "etag-copy", vcard_alice()}]

    stub(fn
      "PROPFIND", _url, _headers, body -> propfind_resp(body, duplicated)
      "REPORT", _url, _headers, body -> resp(207, report_xml(requested(duplicated, body)))
      :get, _url, _headers, nil -> raise "ambiguous UID must fail before GET"
    end)

    assert {:error, message} =
             Contacts.prepare_add_messaging_identity("alice-1", %{
               network: "whatsapp",
               phone_e164: "+12025550100"
             })

    assert message == "CardDAV contact UID is ambiguous across addressbooks"
    refute message =~ "alice-1"
  end

  test "prepare_add_messaging_identity detects a UID change between listing and raw GET" do
    configure()

    stub(fn
      "PROPFIND", _url, _headers, body -> propfind_resp(body, default_vcards())
      "REPORT", _url, _headers, body -> resp(207, report_xml(requested(default_vcards(), body)))
      :get, _url, _headers, nil -> resp(200, vcard_bob(), [{"etag", "new-owner"}])
    end)

    assert {:error, message} =
             Contacts.prepare_add_messaging_identity("alice-1", %{
               network: "signal",
               username: "alice.42"
             })

    assert message == "CardDAV contact UID changed during preparation"
  end

  test "prepare_add_messaging_identity rejects an unsafe UID without a provider request" do
    configure()
    stub(fn _, _, _, _ -> raise "invalid UID must not dial CardDAV" end)

    assert {:error, "contact UID is invalid"} =
             Contacts.prepare_add_messaging_identity("alice\nadmin", %{
               network: "signal",
               username: "alice.42"
             })
  end

  test "get by path-only href resolves onto the configured origin" do
    configure()

    stub(fn :get, url, _h, _b ->
      send(self(), {:dialed, url})
      resp(200, vcard_alice(), [{"etag", "x"}])
    end)

    assert {:ok, _} = Contacts.get(%{href: "/SOGo/dav/user/Contacts/personal/alice.vcf"})

    assert_received {:dialed,
                     "https://dav.example.test/SOGo/dav/user/Contacts/personal/alice.vcf"}
  end

  test "get refuses a foreign-origin href BEFORE dialing (credential exfiltration guard)" do
    configure()
    stub(fn _, _, _, _ -> raise "must not dial a foreign origin" end)

    for href <- [
          "https://evil.example/steal.vcf",
          "http://dav.example.test/SOGo/dav/user/Contacts/personal/alice.vcf",
          "https://dav.example.test:8443/SOGo/dav/user/Contacts/personal/alice.vcf",
          "ftp://dav.example.test/x.vcf"
        ] do
      assert {:error, msg} = Contacts.get(%{href: href})
      assert msg =~ "refusing", "expected a refusal for #{href}"
    end
  end

  test "get requires a uid or an href" do
    configure()
    assert {:error, msg} = Contacts.get(%{})
    assert msg =~ "pass a uid or an href"
  end

  test "when every addressbook query fails, reads error instead of returning empty" do
    configure()

    # Discovery and the member listing succeed, but the multiget REPORT is
    # rejected. This must surface as an error — a silently empty addressbook
    # would mask the misconfiguration.
    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body, default_vcards())
      "REPORT", _u, _h, _b -> resp(400, "addressbook-multiget refused")
    end)

    assert {:error, msg} = Contacts.list_contacts(%{})
    assert msg =~ "every addressbook query failed"
    assert msg =~ "HTTP 400"

    assert {:error, _} = Contacts.search("alice")
    assert {:error, _} = Contacts.get(%{uid: "alice-1"})
    assert {:error, _} = Contacts.upcoming_birthdays(30)
  end

  test "identity review refuses a partial CardDAV snapshot" do
    configure()
    alice = [hd(default_vcards())]

    stub(fn
      "PROPFIND", url, _headers, body ->
        cond do
          body =~ "addressbook-home-set" -> resp(207, home_xml())
          body =~ "displayname" -> resp(207, two_addressbooks_xml())
          String.contains?(url, "/archive/") -> resp(503, "archive unavailable")
          true -> resp(207, etags_xml(alice))
        end

      "REPORT", _url, _headers, body ->
        resp(207, report_xml(requested(alice, body)))
    end)

    assert {:ok, [%{"uid" => "alice-1"}]} = Contacts.list_contacts(%{})

    assert {:error, message} = Contacts.list_contacts_complete(%{})
    assert message =~ "identity review requires a complete addressbook fetch"
  end

  test "identity review refuses a multiget response that omits a requested card" do
    configure()
    [alice, bob | _rest] = default_vcards()

    stub(fn
      "PROPFIND", _url, _headers, body -> propfind_resp(body, [alice, bob])
      "REPORT", _url, _headers, _body -> resp(207, report_xml([alice]))
    end)

    assert {:error, message} = Contacts.list_contacts_complete(%{})
    assert message =~ "incomplete contact set"
  end

  test "identity review refuses a member child without the requested etag" do
    configure()

    member_listing =
      etags_xml([hd(default_vcards())])
      |> String.replace(
        "</d:multistatus>",
        """
        <d:response>
          <d:href>/SOGo/dav/user/Contacts/personal/bob.vcf</d:href>
          <d:propstat><d:prop></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
        </d:response>
        </d:multistatus>
        """
      )

    stub(fn
      "PROPFIND", _url, _headers, body ->
        cond do
          body =~ "addressbook-home-set" -> resp(207, home_xml())
          body =~ "displayname" -> resp(207, addressbooks_xml())
          true -> resp(207, member_listing)
        end

      "REPORT", _url, _headers, _body ->
        raise "strict member validation must fail before multiget"
    end)

    assert {:error, message} = Contacts.list_contacts_complete(%{})
    assert message =~ "incomplete contact set"
  end

  test "identity review refuses malformed addressbook-home discovery" do
    configure()

    stub(fn "PROPFIND", _url, _headers, _body ->
      resp(207, "<not-a-multistatus/>")
    end)

    assert {:error, message} = Contacts.list_contacts_complete(%{})
    assert message =~ "WebDAV"
  end

  test "identity review refuses multiple advertised addressbook homes" do
    configure()

    multiple_homes =
      home_xml()
      |> String.replace(
        "<card:addressbook-home-set><d:href>/SOGo/dav/user/Contacts/</d:href></card:addressbook-home-set>",
        """
        <card:addressbook-home-set>
          <d:href>/SOGo/dav/user/Contacts/</d:href>
          <d:href>/SOGo/dav/user/OtherContacts/</d:href>
        </card:addressbook-home-set>
        """
      )

    stub(fn "PROPFIND", _url, _headers, body ->
      if body =~ "addressbook-home-set",
        do: resp(207, multiple_homes),
        else: raise("strict discovery must fail before listing a home")
    end)

    assert {:error, message} = Contacts.list_contacts_complete(%{})
    assert message =~ "multiple addressbook homes"
  end

  test "identity review refuses an unclassified addressbook-home child" do
    configure()

    incomplete_listing =
      addressbooks_xml()
      |> String.replace("<card:addressbook/>", "")

    stub(fn "PROPFIND", _url, _headers, body ->
      cond do
        body =~ "addressbook-home-set" -> resp(207, home_xml())
        body =~ "displayname" -> resp(207, incomplete_listing)
        true -> raise "strict book validation must fail before member listing"
      end
    end)

    assert {:error, message} = Contacts.list_contacts_complete(%{})
    assert message =~ "complete addressbook listing"
  end

  test "a large addressbook is fetched in bounded multiget batches (never one monolithic query)" do
    configure()
    Application.put_env(:mcp, :carddav_multiget_batch, 2)
    on_exit(fn -> Application.delete_env(:mcp, :carddav_multiget_batch) end)

    parent = self()

    stub(fn
      "PROPFIND", _u, _h, body ->
        propfind_resp(body, default_vcards())

      "REPORT", _u, _h, body ->
        send(parent, {:report_body, body})
        resp(207, report_xml(requested(default_vcards(), body)))
    end)

    assert {:ok, contacts} = Contacts.list_contacts(%{})
    assert contacts |> Enum.map(& &1["uid"]) |> Enum.sort() == ["alice-1", "bob-2", "carol-3"]

    # 3 members at batch size 2 -> exactly two multigets sized 2 + 1, and
    # never an addressbook-query pulling the whole book in one response.
    bodies = drain_report_bodies()
    assert length(bodies) == 2
    assert Enum.all?(bodies, &(&1 =~ "addressbook-multiget"))
    refute Enum.any?(bodies, &(&1 =~ "addressbook-query"))
    assert bodies |> Enum.map(&count_hrefs/1) |> Enum.sort() == [1, 2]

    for body <- bodies,
        property <-
          ~w(VERSION UID FN N EMAIL TEL IMPP SOCIALPROFILE X-SOCIALPROFILE X-ABLABEL ORG NOTE BDAY) do
      assert body =~ ~s(<card:prop name="#{property}"/>)
    end

    refute Enum.any?(bodies, &(&1 =~ ~s(<card:prop name="PHOTO"/>)))
  end

  test "an addressbook with no member cards lists empty without dialing a REPORT" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body, [])
      "REPORT", _u, _h, _b -> raise "no members -> no multiget"
    end)

    assert {:ok, []} = Contacts.list_contacts(%{})
  end

  test "member hrefs are XML-escaped in the multiget body" do
    configure()
    parent = self()
    vcards = [{"a&b", "etag-amp", vcard_alice()}]

    stub(fn
      "PROPFIND", _u, _h, body ->
        propfind_resp(body, vcards)

      "REPORT", _u, _h, body ->
        send(parent, {:report_body, body})
        resp(207, report_xml([]))
    end)

    assert {:ok, []} = Contacts.list_contacts(%{})
    assert_received {:report_body, body}
    assert body =~ "a&amp;b.vcf"
    refute body =~ "a&b.vcf"
  end

  defp drain_report_bodies(acc \\ []) do
    receive do
      {:report_body, b} -> drain_report_bodies([b | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp count_hrefs(body), do: length(String.split(body, "<d:href>")) - 1

  test "a multistatus carrying a DOCTYPE/entity declaration is refused (XXE)" do
    configure()

    xxe = """
    <?xml version="1.0"?>
    <!DOCTYPE multistatus [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>
    <d:multistatus xmlns:d="DAV:"><d:response><d:href>&xxe;</d:href></d:response></d:multistatus>
    """

    stub(fn "PROPFIND", _u, _h, _b -> resp(207, xxe) end)

    # Home discovery may fall back to the configured base for compatibility,
    # but the final collection listing is strict and must surface the rejection.
    assert {:error, error} = Contacts.list_addressbooks()
    assert error =~ "forbidden DTD or entity"
  end

  test "CardDAV XML rejects oversized and excessively nested documents" do
    normal =
      ~s(<d:multistatus xmlns:d="DAV:"><d:response><d:href>/ok</d:href></d:response></d:multistatus>)

    assert [%{href: "/ok"}] = Xml.parse_multistatus(normal, 1_024)
    assert Xml.parse_multistatus(normal <> String.duplicate(" ", 128), 128) == []

    deeply_nested =
      ~s(<d:multistatus xmlns:d="DAV:">) <>
        String.duplicate("<x>", 129) <>
        String.duplicate("</x>", 129) <>
        "</d:multistatus>"

    assert Xml.parse_multistatus(deeply_nested, 8_192) == []
  end

  test "upcoming_birthdays picks BDAYs in the window, wraps the year end, sorts by next occurrence" do
    configure()
    stub_happy_path(default_vcards() ++ [vcard_dave()])

    # Bob: --1231 (year-less) -> 3 days out. Carol: --0102 -> 5 days out (wraps
    # into next year). Dave: 1990-01-10 -> 13 days out, turns 37. Alice (May 15)
    # is far outside the 30-day window.
    assert {:ok, entries} = Contacts.upcoming_birthdays(30, ~D[2026-12-28])

    assert Enum.map(entries, &{&1["name"], &1["in_days"], &1["next_birthday"]}) == [
             {"Bob Builder", 3, "2026-12-31"},
             {"Carol Jones", 5, "2027-01-02"},
             {"Dave Miller", 13, "2027-01-10"}
           ]

    dave = List.last(entries)
    assert dave["turns"] == 37

    bob = List.first(entries)
    refute Map.has_key?(bob, "turns")
  end

  test "upcoming_birthdays includes today and respects the window edge" do
    configure()
    stub_happy_path()

    # Bob's --1231 birthday IS today.
    assert {:ok, entries} = Contacts.upcoming_birthdays(1, ~D[2026-12-31])
    assert [%{"name" => "Bob Builder", "in_days" => 0}] = entries |> Enum.take(1)

    # A 2-day window from Dec 30 catches Bob (1) but not Carol (3).
    assert {:ok, entries} = Contacts.upcoming_birthdays(2, ~D[2026-12-30])
    assert Enum.map(entries, & &1["name"]) == ["Bob Builder"]
  end

  test "a Feb 29 birthday falls back to Feb 28 in a non-leap year" do
    configure()
    stub_happy_path([vcard_erin()])

    assert {:ok, [erin]} = Contacts.upcoming_birthdays(30, ~D[2027-02-01])
    assert erin["next_birthday"] == "2027-02-28"
    assert erin["in_days"] == 27
  end

  # ── create (direct write, If-None-Match: *) ─────────────────────────────────────

  test "create_contact PUTs a fresh vCard create-only into the single addressbook" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body ->
        propfind_resp(body, [])

      :put, url, headers, body ->
        send(self(), {:put, url, headers, body})
        resp(201, "", [{"etag", "\"fresh-etag\""}])
    end)

    assert {:ok, res} =
             Contacts.create_contact(%{
               name: "Carla Neu",
               emails: ["carla@example.com"],
               org: "ACME"
             })

    assert res["created"] == true
    assert res["name"] == "Carla Neu"
    assert res["etag"] == "\"fresh-etag\""
    uid = res["uid"]
    assert res["href"] == @base <> "personal/" <> uid <> ".vcf"

    assert_receive {:put, url, headers, body}
    assert url == res["href"]
    assert {"if-none-match", "*"} in headers
    assert {"content-type", "text/vcard; charset=utf-8"} in headers
    assert body =~ "BEGIN:VCARD"
    assert body =~ "VERSION:3.0"
    assert body =~ "UID:" <> uid
    assert body =~ "FN:Carla Neu"
    assert body =~ "EMAIL:carla@example.com"
    assert body =~ "ORG:ACME"
  end

  test "create_contact derives FN from given+family and writes the N line" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body ->
        propfind_resp(body, [])

      :put, _url, _h, body ->
        send(self(), {:put_body, body})
        resp(201, "", [])
    end)

    assert {:ok, res} = Contacts.create_contact(%{given_name: "Ada", family_name: "Lovelace"})
    assert res["name"] == "Ada Lovelace"

    assert_receive {:put_body, body}
    assert body =~ "FN:Ada Lovelace"
    assert body =~ "N:Lovelace;Ada"
  end

  test "create_contact requires a display name; ambiguous addressbooks refuse, a selector picks" do
    configure()

    assert {:error, msg} = Contacts.create_contact(%{emails: ["x@y.z"]})
    assert msg =~ "display name"

    two_book_propfind = fn body ->
      cond do
        body =~ "addressbook-home-set" -> resp(207, home_xml())
        body =~ "displayname" -> resp(207, two_books_xml())
        true -> resp(207, etags_xml([]))
      end
    end

    stub(fn "PROPFIND", _u, _h, body -> two_book_propfind.(body) end)

    assert {:error, msg} = Contacts.create_contact(%{name: "X"})
    assert msg =~ "multiple addressbooks"
    assert msg =~ "Personal"
    assert msg =~ "Work"

    stub(fn
      "PROPFIND", _u, _h, body ->
        two_book_propfind.(body)

      :put, url, _h, _body ->
        send(self(), {:put_url, url})
        resp(201, "", [])
    end)

    assert {:ok, res} = Contacts.create_contact(%{name: "X"}, %{addressbook: "Work"})
    assert res["href"] =~ "/work/"
    assert_receive {:put_url, _}
  end

  test "create_contact surfaces a 412 as a uid collision, never an overwrite" do
    configure()

    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body, [])
      :put, _u, _h, _b -> resp(412, "", [])
    end)

    assert {:error, msg} = Contacts.create_contact(%{name: "X"})
    assert msg =~ "already exists"
  end

  # ── fixtures ────────────────────────────────────────────────────────────────────

  defp two_books_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <D:response>
        <D:href>personal/</D:href>
        <D:propstat>
          <D:prop>
            <D:resourcetype><D:collection/><card:addressbook/></D:resourcetype>
            <D:displayname>Personal</D:displayname>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
      <D:response>
        <D:href>work/</D:href>
        <D:propstat>
          <D:prop>
            <D:resourcetype><D:collection/><card:addressbook/></D:resourcetype>
            <D:displayname>Work</D:displayname>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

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
    <D:multistatus xmlns:D="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
      <D:response>
        <D:href>/SOGo/dav/user/Contacts/</D:href>
        <D:propstat>
          <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
      <D:response>
        <D:href>personal/</D:href>
        <D:propstat>
          <D:prop>
            <D:resourcetype><D:collection/><card:addressbook/></D:resourcetype>
            <D:displayname>Personal</D:displayname>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

  defp two_addressbooks_xml do
    String.replace(
      addressbooks_xml(),
      "</D:multistatus>",
      """
        <D:response>
          <D:href>archive/</D:href>
          <D:propstat>
            <D:prop>
              <D:resourcetype><D:collection/><card:addressbook/></D:resourcetype>
              <D:displayname>Archive</D:displayname>
            </D:prop>
            <D:status>HTTP/1.1 200 OK</D:status>
          </D:propstat>
        </D:response>
      </D:multistatus>
      """
    )
  end

  # The Depth-1 member listing: the collection itself first (WITH its own
  # getetag, as some servers stamp one — the member filter must drop it by
  # path), then one response per member card. Hrefs are entity-escaped as a
  # real server would emit them.
  defp etags_xml(vcards) do
    members =
      Enum.map_join(vcards, fn {slug, etag, _vcard} ->
        """
        <d:response>
          <d:href>/SOGo/dav/user/Contacts/personal/#{String.replace(slug, "&", "&amp;")}.vcf</d:href>
          <d:propstat>
            <d:prop><d:getetag>"#{etag}"</d:getetag></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        """
      end)

    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:">
      <d:response>
        <d:href>/SOGo/dav/user/Contacts/personal/</d:href>
        <d:propstat>
          <d:prop><d:getetag>"collection-tag"</d:getetag></d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    #{members}</d:multistatus>
    """
  end

  defp report_xml(vcards) do
    responses =
      vcards
      |> Enum.map(fn {slug, etag, vcard} ->
        """
        <d:response>
          <d:href>/SOGo/dav/user/Contacts/personal/#{slug}.vcf</d:href>
          <d:propstat>
            <d:prop>
              <d:getetag>"#{etag}"</d:getetag>
              <card:address-data>#{vcard}</card:address-data>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        """
      end)
      |> Enum.join()

    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
    #{responses}
    </d:multistatus>
    """
  end

  defp default_vcards do
    [
      {"alice", "etag-alice", vcard_alice()},
      {"bob", "etag-bob", vcard_bob()},
      {"carol", "etag-carol", vcard_carol()}
    ]
  end

  defp vcard_alice do
    """
    BEGIN:VCARD
    VERSION:3.0
    UID:alice-1
    FN:Alice Adams
    N:Adams;Alice;;;
    EMAIL;TYPE=work:alice@work.example
    EMAIL;TYPE=home:alice@home.example
    TEL;TYPE=cell:+1 202 555 0100
    ORG:ACME GmbH
    BDAY:1980-05-15
    END:VCARD
    """
  end

  defp vcard_bob do
    """
    BEGIN:VCARD
    VERSION:4.0
    UID:bob-2
    FN:Bob Builder
    EMAIL:bob@example.org
    BDAY:--1231
    END:VCARD
    """
  end

  defp vcard_carol do
    """
    BEGIN:VCARD
    VERSION:4.0
    UID:carol-3
    FN:Carol Jones
    BDAY:--0102
    END:VCARD
    """
  end

  defp vcard_dave do
    {"dave", "etag-dave",
     """
     BEGIN:VCARD
     VERSION:3.0
     UID:dave-4
     FN:Dave Miller
     BDAY:1990-01-10
     END:VCARD
     """}
  end

  defp vcard_erin do
    {"erin", "etag-erin",
     """
     BEGIN:VCARD
     VERSION:3.0
     UID:erin-5
     FN:Erin Leap
     BDAY:2000-02-29
     END:VCARD
     """}
  end
end
