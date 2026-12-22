defmodule Mcp.ContactsCacheTest do
  @moduledoc """
  The contacts read cache (`Mcp.Contacts.Cache`): a second read within TTL
  skips the expensive vCard REPORTs, flush and successful writes re-dial,
  errors and partial fetches are never cached, and TTL 0 disables the cache.
  The suite-wide default TTL is 0 (config/test.exs) so every other contacts
  test stays cache-free; these tests opt in per-test with a positive TTL and
  restore the previous value on exit.
  """
  use ExUnit.Case, async: false

  alias Mcp.Contacts
  alias Mcp.Contacts.Cache

  @base "https://dav.example.test/SOGo/dav/user/Contacts/"

  setup do
    prev_ttl = Application.get_env(:mcp, :contacts_cache_ttl_ms)
    Cache.flush()

    Application.put_env(:mcp, :carddav_base_url, @base)
    Application.put_env(:mcp, :carddav_username, "user")
    Application.put_env(:mcp, :carddav_password, "pass")

    on_exit(fn ->
      case prev_ttl do
        nil -> Application.delete_env(:mcp, :contacts_cache_ttl_ms)
        v -> Application.put_env(:mcp, :contacts_cache_ttl_ms, v)
      end

      for k <- [:carddav_base_url, :carddav_username, :carddav_password, :carddav_request],
          do: Application.delete_env(:mcp, k)

      Cache.flush()
    end)

    :ok
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp enable_cache(ttl \\ 60_000), do: Application.put_env(:mcp, :contacts_cache_ttl_ms, ttl)
  defp stub(fun), do: Application.put_env(:mcp, :carddav_request, fun)

  defp resp(status, body, headers \\ []),
    do: {:ok, %Finch.Response{status: status, body: body, headers: headers}}

  # The addressbook listing (PROPFIND) is deliberately NEVER cached — only the
  # vCard fetch is. Home discovery, the listing, and the per-book member
  # listing are told apart by the props the request body asks for; a member
  # (getetag) PROPFIND through THIS helper means a cache miss where a hit was
  # expected — fail loudly.
  defp propfind_resp(body, books) do
    cond do
      body =~ "addressbook-home-set" -> resp(207, home_xml())
      body =~ "displayname" -> resp(207, addressbooks_xml(books))
      true -> raise "cache hit expected: must not re-list members within TTL"
    end
  end

  # Answer PROPFINDs and serve per-book vCards, announcing the member listing
  # ({:member_listing, url}) and every multiget REPORT ({:report, url}) to the
  # test process mailbox. These run inside Task.async_stream workers, so the
  # test pid must be captured OUTSIDE the stub closure.
  defp stub_reads(vcards_by_book) do
    parent = self()

    stub(fn
      "PROPFIND", url, _h, body ->
        cond do
          body =~ "addressbook-home-set" ->
            resp(207, home_xml())

          body =~ "displayname" ->
            resp(207, addressbooks_xml(Map.keys(vcards_by_book)))

          true ->
            send(parent, {:member_listing, url})
            resp(207, etags_xml(Map.fetch!(vcards_by_book, book_of(url))))
        end

      "REPORT", url, _h, _b ->
        send(parent, {:report, url})
        resp(207, report_xml(Map.fetch!(vcards_by_book, book_of(url))))
    end)
  end

  defp book_of(url), do: url |> String.trim_trailing("/") |> String.split("/") |> List.last()

  # ── through Mcp.Contacts ────────────────────────────────────────────────────

  test "a second read within TTL skips the vCard fetch entirely" do
    enable_cache()
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})

    assert {:ok, [first]} = Contacts.list_contacts(%{})
    assert first["uid"] == "alice-1"
    assert_received {:member_listing, _}
    assert_received {:report, _}

    # Only the never-cached addressbook listing may dial now; any REPORT
    # (the vCard fetch) within the TTL is a cache miss — fail loudly.
    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body, ["personal"])
      "REPORT", _u, _h, _b -> raise "cache hit expected: must not re-fetch vCards within TTL"
    end)

    assert {:ok, [^first]} = Contacts.list_contacts(%{})

    # search / get-by-uid / birthdays ride the same cached fetch
    assert {:ok, [%{"uid" => "alice-1"}]} = Contacts.search("alice")
    assert {:ok, %{"uid" => "alice-1"}} = Contacts.get(%{uid: "alice-1"})
    assert {:ok, [%{"uid" => "alice-1"}]} = Contacts.upcoming_birthdays(366)
    refute_received {:report, _}
  end

  test "identity review bypasses the ordinary read cache" do
    enable_cache()
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})

    assert {:ok, [%{"uid" => "alice-1"}]} = Contacts.list_contacts(%{})
    assert_received {:report, _}

    stub_reads(%{"personal" => [vcard("bob-2", "Bob Builder")]})

    assert {:ok, [%{"uid" => "bob-2"}]} = Contacts.list_contacts_complete(%{})
    assert_received {:report, _}
  end

  test "flush/0 forces the next read to re-dial" do
    enable_cache()
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})
    assert {:ok, [%{"name" => "Alice Adams"}]} = Contacts.list_contacts(%{})

    Cache.flush()

    stub_reads(%{"personal" => [vcard("bob-2", "Bob Builder")]})
    assert {:ok, [%{"name" => "Bob Builder"}]} = Contacts.list_contacts(%{})
  end

  test "a successful gated write busts the cache (update and delete)" do
    enable_cache()
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})
    assert {:ok, [%{"name" => "Alice Adams"}]} = Contacts.list_contacts(%{})
    assert_received {:report, _}

    # the executor-side write, driven directly with a stubbed 2xx PUT
    stub(fn :put, _u, _h, _b -> resp(204, "", [{"etag", ~s("v2")}]) end)
    href = @base <> "personal/alice.vcf"

    assert {:ok, %{"updated" => true}} =
             Contacts.put_contact(href, "v1", vcard("alice-1", "Alice A. Adams"))

    stub_reads(%{"personal" => [vcard("alice-1", "Alice A. Adams")]})
    assert {:ok, [%{"name" => "Alice A. Adams"}]} = Contacts.list_contacts(%{})
    assert_received {:report, _}

    # a successful DELETE flushes too
    stub(fn :delete, _u, _h, _b -> resp(204, "") end)
    assert {:ok, %{"deleted" => true}} = Contacts.delete_contact(href, "v2")

    # the emptied book re-dials its member listing (no members -> no multiget)
    stub_reads(%{"personal" => []})
    assert {:ok, []} = Contacts.list_contacts(%{})
    assert_received {:member_listing, _}
  end

  test "a FAILED write does not flush the cache" do
    enable_cache()
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})
    assert {:ok, [cached]} = Contacts.list_contacts(%{})

    stub(fn
      "PROPFIND", _u, _h, body -> propfind_resp(body, ["personal"])
      :put, _u, _h, _b -> resp(500, "server exploded")
      "REPORT", _u, _h, _b -> raise "a failed write must not bust the cache"
    end)

    assert {:error, msg} =
             Contacts.put_contact(@base <> "personal/alice.vcf", "v1", vcard("alice-1", "A"))

    assert msg =~ "HTTP 500"
    assert {:ok, [^cached]} = Contacts.list_contacts(%{})
  end

  test "an erroring fetch is never cached — the next read retries and succeeds" do
    enable_cache()

    stub(fn
      "PROPFIND", _u, _h, body ->
        cond do
          body =~ "addressbook-home-set" -> resp(207, home_xml())
          body =~ "displayname" -> resp(207, addressbooks_xml(["personal"]))
          true -> resp(207, etags_xml([vcard("alice-1", "Alice Adams")]))
        end

      "REPORT", _u, _h, _b ->
        resp(400, "addressbook-multiget refused")
    end)

    assert {:error, msg} = Contacts.list_contacts(%{})
    assert msg =~ "every addressbook query failed"

    # the server is fixed: fresh data comes straight through
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})
    assert {:ok, [%{"name" => "Alice Adams"}]} = Contacts.list_contacts(%{})
  end

  test "a PARTIAL fetch (one addressbook failed) is never cached" do
    enable_cache()

    stub(fn
      "PROPFIND", _u, _h, body ->
        cond do
          body =~ "addressbook-home-set" -> resp(207, home_xml())
          body =~ "displayname" -> resp(207, addressbooks_xml(["personal", "work"]))
          true -> resp(207, etags_xml([vcard("seed", "Seed")]))
        end

      "REPORT", url, _h, _b ->
        if book_of(url) == "work",
          do: resp(500, "boom"),
          else: resp(207, report_xml([vcard("alice-1", "Alice Adams")]))
    end)

    # per-book resilience: personal delivered, work degraded to nothing
    assert {:ok, [%{"uid" => "alice-1"}]} = Contacts.list_contacts(%{})

    # the fixed book is picked up immediately — the partial result was a miss
    stub_reads(%{
      "personal" => [vcard("alice-1", "Alice Adams")],
      "work" => [vcard("carol-3", "Carol Jones")]
    })

    assert {:ok, contacts} = Contacts.list_contacts(%{})
    assert contacts |> Enum.map(& &1["uid"]) |> Enum.sort() == ["alice-1", "carol-3"]
  end

  test "TTL 0 disables the cache: two reads, two vCard dials" do
    Application.put_env(:mcp, :contacts_cache_ttl_ms, 0)
    stub_reads(%{"personal" => [vcard("alice-1", "Alice Adams")]})

    assert {:ok, [_]} = Contacts.list_contacts(%{})
    assert_received {:report, _}
    assert {:ok, [_]} = Contacts.list_contacts(%{})
    assert_received {:report, _}
  end

  # ── the cache module itself ─────────────────────────────────────────────────

  test "put/get honor the insert-time stamp against the TTL" do
    enable_cache(60_000)
    assert :miss = Cache.get(["k"])
    assert :ok = Cache.put(["k"], [%{"uid" => "x"}])
    assert {:ok, [%{"uid" => "x"}]} = Cache.get(["k"])

    # backdate the stamp past the TTL: the entry must read as expired
    :ets.insert(
      :mcp_contacts_cache,
      {["k"], System.monotonic_time(:millisecond) - 60_001, [%{"uid" => "x"}]}
    )

    assert :miss = Cache.get(["k"])
  end

  test "TTL 0 or nil disables both get and put" do
    Application.put_env(:mcp, :contacts_cache_ttl_ms, 0)
    assert :ok = Cache.put(["k"], [%{"uid" => "x"}])
    assert :miss = Cache.get(["k"])

    # a pre-existing entry is not served while disabled either
    enable_cache(60_000)
    Cache.put(["k"], [%{"uid" => "x"}])
    Application.put_env(:mcp, :contacts_cache_ttl_ms, nil)
    assert :miss = Cache.get(["k"])
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp vcard(uid, name) do
    """
    BEGIN:VCARD
    VERSION:3.0
    UID:#{uid}
    FN:#{name}
    BDAY:1980-05-15
    END:VCARD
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

  defp addressbooks_xml(books) do
    entries =
      Enum.map_join(books, fn slug ->
        """
        <d:response>
          <d:href>#{slug}/</d:href>
          <d:propstat>
            <d:prop>
              <d:resourcetype><d:collection/><card:addressbook/></d:resourcetype>
              <d:displayname>#{String.capitalize(slug)}</d:displayname>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        """
      end)

    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
    #{entries}
    </d:multistatus>
    """
  end

  # The Depth-1 member listing feeding the multiget: one etag per member,
  # hrefs matching report_xml's c<i>.vcf scheme.
  defp etags_xml(vcards) do
    members =
      vcards
      |> Enum.with_index()
      |> Enum.map_join(fn {_vcard, i} ->
        """
        <d:response>
          <d:href>c#{i}.vcf</d:href>
          <d:propstat>
            <d:prop><d:getetag>"etag-#{i}"</d:getetag></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        """
      end)

    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:">
    #{members}
    </d:multistatus>
    """
  end

  defp report_xml(vcards) do
    responses =
      vcards
      |> Enum.with_index()
      |> Enum.map_join(fn {vcard, i} ->
        """
        <d:response>
          <d:href>c#{i}.vcf</d:href>
          <d:propstat>
            <d:prop>
              <d:getetag>"etag-#{i}"</d:getetag>
              <card:address-data>#{vcard}</card:address-data>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        """
      end)

    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
    #{responses}
    </d:multistatus>
    """
  end
end
