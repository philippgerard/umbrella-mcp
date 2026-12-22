defmodule Mcp.Dav.HttpTest do
  use ExUnit.Case, async: false

  alias Mcp.Dav.Http
  alias Mcp.Dav.ResponseTooLargeError

  setup do
    on_exit(fn ->
      Application.delete_env(:mcp, :caldav_max_response_bytes)
      Application.delete_env(:mcp, :carddav_max_response_bytes)
      Application.delete_env(:mcp, :caldav_timeout_ms)
      Application.delete_env(:mcp, :carddav_timeout_ms)
      Application.delete_env(:mcp, :caldav_xml_max_text_bytes)
      Application.delete_env(:mcp, :caldav_xml_max_heap_words)
      Application.delete_env(:mcp, :caldav_xml_parse_timeout_ms)
      Application.delete_env(:mcp, :carddav_xml_max_text_bytes)
      Application.delete_env(:mcp, :carddav_xml_max_heap_words)
      Application.delete_env(:mcp, :carddav_xml_parse_timeout_ms)
    end)

    :ok
  end

  test "bounded Finch streaming preserves a response at the byte ceiling" do
    with_http_response("abcdefgh", fn url ->
      request = Finch.build(:get, url)

      assert {:ok, %Finch.Response{status: 200, body: "abcdefgh"}} =
               Http.request(request, 8, receive_timeout: 1_000)
    end)
  end

  test "bounded Finch streaming rejects an oversized declared body before retaining it" do
    with_http_response(String.duplicate("x", 1_024), fn url ->
      request = Finch.build(:get, url)

      assert {:error, %ResponseTooLargeError{max_bytes: 8}} =
               Http.request(request, 8, receive_timeout: 1_000)
    end)
  end

  test "bounded Finch streaming rejects chunked bodies that cross the ceiling" do
    body = "abcdefghi"

    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/xml\r\n" <>
        "Transfer-Encoding: chunked\r\n" <>
        "Connection: close\r\n\r\n" <>
        Integer.to_string(byte_size(body), 16) <>
        "\r\n" <> body <> "\r\n0\r\n\r\n"

    with_raw_http_response(response, fn url ->
      request = Finch.build(:get, url)

      assert {:error, %ResponseTooLargeError{max_bytes: 8}} =
               Http.request(request, 8, receive_timeout: 1_000)
    end)
  end

  test "DAV SAX extraction enforces an element and text event budget without building a tree" do
    xml = "<multistatus><response><href>x</href></response></multistatus>"

    assert {:ok, [%{href: "x"}]} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :caldav, max_nodes: 4)

    assert {:error, {:too_many_nodes, 3}} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :caldav, max_nodes: 3)
  end

  test "DAV XML rejects malformed internal parser options without raising" do
    assert {:error, :invalid_input} =
             Mcp.Dav.Xml.parse_multistatus("<multistatus/>", 1_024, :caldav, [1])
  end

  test "DAV SAX complexity counts attributes rather than only elements" do
    xml = ~s(<multistatus a="1" b="2"/>)

    assert {:ok, []} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :carddav, max_nodes: 3)

    assert {:error, {:too_many_nodes, 2}} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :carddav, max_nodes: 2)
  end

  test "DAV SAX complexity counts comments, processing instructions, and text" do
    xml = "<multistatus><?work bounded?><!--comment-->text</multistatus>"

    assert {:ok, []} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :caldav, max_nodes: 4)

    assert {:error, {:too_many_nodes, 3}} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :caldav, max_nodes: 3)
  end

  test "DAV SAX value ceiling covers attributes, comments, processing instructions, and text" do
    oversized_values = [
      ~s(<multistatus note="123456789"/>),
      ~s(<multistatus xmlns:x="123456789"/>),
      "<multistatus><!--123456789--></multistatus>",
      "<multistatus><?work 123456789?></multistatus>",
      "<multistatus>123456789</multistatus>"
    ]

    for xml <- oversized_values do
      assert {:error, {:text_too_large, 8}} =
               Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :caldav, max_text_bytes: 8)
    end
  end

  test "UTF-16 external DOCTYPE input is rejected before xmerl can fetch its system identifier" do
    utf8 =
      ~s(<?xml version="1.0" encoding="UTF-16"?><!DOCTYPE multistatus SYSTEM "file:///private/tmp/dav-xml-must-not-fetch.dtd"><multistatus/>)

    utf16le =
      <<0xFF, 0xFE>> <>
        for <<byte <- utf8>>, into: <<>>, do: <<byte, 0>>

    assert {:error, :unsupported_encoding} =
             Mcp.Dav.Xml.parse_multistatus(utf16le, 4_096, :caldav)
  end

  test "UTF-8 external DTD input is fail-closed while ordinary UTF-8 remains supported" do
    external =
      ~s(<!DOCTYPE multistatus SYSTEM "file:///private/tmp/dav-xml-must-not-fetch.dtd"><multistatus/>)

    assert {:error, :forbidden_declaration} =
             Mcp.Dav.Xml.parse_multistatus(external, 4_096, :carddav)

    normal =
      ~s(<?xml version="1.0" encoding="utf-8"?><multistatus><response><displayname>Übung</displayname></response></multistatus>)

    assert {:ok, [%{displayname: "Übung"}]} =
             Mcp.Dav.Xml.parse_multistatus(normal, 4_096, :carddav)
  end

  test "undeclared entities fail while predefined XML entities still decode" do
    malformed =
      "<multistatus><response><href>&bogus;</href></response></multistatus>"

    assert {:error, {:invalid, error}} =
             Mcp.Dav.Xml.parse_multistatus(malformed, 4_096, :caldav)

    assert error =~ "Entity not declared"

    valid =
      "<multistatus><response><href>/a&amp;b</href></response></multistatus>"

    assert {:ok, [%{href: "/a&b"}]} =
             Mcp.Dav.Xml.parse_multistatus(valid, 4_096, :caldav)
  end

  test "DAV SAX text ceiling accepts the exact boundary and rejects the next byte" do
    exact = "<multistatus><response><href>abcdefgh</href></response></multistatus>"
    over = "<multistatus><response><href>abcdefghi</href></response></multistatus>"

    assert {:ok, [%{href: "abcdefgh"}]} =
             Mcp.Dav.Xml.parse_multistatus(exact, 1_024, :caldav, max_text_bytes: 8)

    assert {:error, {:text_too_large, 8}} =
             Mcp.Dav.Xml.parse_multistatus(over, 1_024, :caldav, max_text_bytes: 8)
  end

  test "DAV SAX text ceiling is cumulative across CDATA and nested markup chunks" do
    split_cdata =
      "<multistatus><response><href><![CDATA[abcde]]><![CDATA[fghij]]></href></response></multistatus>"

    nested =
      "<multistatus><response><displayname>abcde<x>fghij</x></displayname></response></multistatus>"

    for xml <- [split_cdata, nested] do
      assert {:error, {:text_too_large, 8}} =
               Mcp.Dav.Xml.parse_multistatus(xml, 1_024, :carddav, max_text_bytes: 8)
    end
  end

  test "CalDAV and CardDAV wrappers apply their configured XML value ceilings" do
    xml = "<multistatus><response><href>abcdefghi</href></response></multistatus>"

    Application.put_env(:mcp, :caldav_xml_max_text_bytes, 8)
    Application.put_env(:mcp, :carddav_xml_max_text_bytes, 8)

    assert {:error, caldav_error} = Mcp.Caldav.Xml.parse_multistatus_strict(xml)
    assert caldav_error =~ "larger than 8 bytes"

    assert {:error, carddav_error} = Mcp.Contacts.Xml.parse_multistatus_strict(xml)
    assert carddav_error =~ "larger than 8 bytes"
  end

  test "DAV task budgets compose HTTP attempts, parser, and scheduling ceilings" do
    Application.put_env(:mcp, :caldav_timeout_ms, 11)
    Application.put_env(:mcp, :caldav_xml_parse_timeout_ms, 22)
    Application.put_env(:mcp, :carddav_timeout_ms, 33)
    Application.put_env(:mcp, :carddav_xml_parse_timeout_ms, 44)

    assert Mcp.Caldav.dav_task_budget_ms() == 1_066
    assert Mcp.Contacts.dav_task_budget_ms() == 1_077
  end

  test "a parser worker killed by its heap ceiling returns a clean resource error" do
    xml =
      "<multistatus><response><href>" <>
        String.duplicate("x", 100_000) <> "</href></response></multistatus>"

    assert {:error, {:resource_limit, 50_000}} =
             Mcp.Dav.Xml.parse_multistatus(xml, 200_000, :caldav,
               max_text_bytes: 200_000,
               max_heap_words: 50_000
             )
  end

  test "the default parser heap contains a one-megabyte single text-run amplification" do
    xml =
      "<multistatus><response><href>" <>
        String.duplicate("x", 1_000_000) <> "</href></response></multistatus>"

    assert {:error, {:resource_limit, 4_000_000}} =
             Mcp.Dav.Xml.parse_multistatus(xml, 1_100_000, :caldav)
  end

  test "a parser worker that exceeds its time ceiling is killed without blocking its caller" do
    test_process = self()
    gate = make_ref()

    before_scan = fn ->
      send(test_process, {:dav_xml_worker_waiting, self()})

      receive do
        ^gate -> :ok
      end
    end

    task =
      start_supervised!(
        {Task,
         fn ->
           result =
             Mcp.Dav.Xml.parse_multistatus("<multistatus/>", 1_024, :caldav,
               parse_timeout_ms: 25,
               before_scan: before_scan
             )

           send(test_process, {:dav_xml_timeout_result, result})
         end}
      )

    task_monitor = Process.monitor(task)
    assert_receive {:dav_xml_worker_waiting, parser_worker}, 1_000
    parser_monitor = Process.monitor(parser_worker)

    assert_receive {:dav_xml_timeout_result, {:error, {:timeout, 25}}}, 1_000
    assert_receive {:DOWN, ^parser_monitor, :process, ^parser_worker, :killed}, 1_000
    assert_receive {:DOWN, ^task_monitor, :process, ^task, :normal}, 1_000
  end

  test "CalDAV and CardDAV SAX results preserve their exact historical map shapes" do
    caldav_xml = """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>/event.ics</d:href>
        <d:propstat><d:prop>
          <d:getetag>etag</d:getetag>
          <d:displayname>Calendar</d:displayname>
          <d:resourcetype><d:collection/></d:resourcetype>
          <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
          <c:calendar-data>BEGIN:VCALENDAR
    END:VCALENDAR</c:calendar-data>
        </d:prop></d:propstat>
      </d:response>
    </d:multistatus>
    """

    assert {:ok, [caldav]} =
             Mcp.Dav.Xml.parse_multistatus(caldav_xml, byte_size(caldav_xml), :caldav)

    assert caldav.components == ["VEVENT"]

    assert caldav |> Map.keys() |> Enum.sort() ==
             [
               :calendar_data,
               :color,
               :components,
               :displayname,
               :etag,
               :home_href,
               :href,
               :principal_href,
               :resourcetype
             ]

    carddav_xml = """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:carddav">
      <d:response>
        <d:href>/contact.vcf</d:href>
        <d:propstat><d:prop>
          <d:getetag>etag</d:getetag>
          <d:displayname>Contacts</d:displayname>
          <d:resourcetype><d:collection/><c:addressbook/></d:resourcetype>
          <c:address-data>BEGIN:VCARD
    END:VCARD</c:address-data>
        </d:prop></d:propstat>
      </d:response>
    </d:multistatus>
    """

    assert {:ok, [carddav]} =
             Mcp.Dav.Xml.parse_multistatus(carddav_xml, byte_size(carddav_xml), :carddav)

    refute Map.has_key?(carddav, :components)

    assert carddav |> Map.keys() |> Enum.sort() ==
             [
               :address_data,
               :displayname,
               :etag,
               :home_href,
               :home_hrefs,
               :href,
               :principal_href,
               :resourcetype
             ]
  end

  test "DAV special hrefs and component names preserve their historical direct-child semantics" do
    xml = """
    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:x="urn:test">
      <d:response>
        <c:calendar-home-set><x:wrapper><d:href>/indirect-home</d:href></x:wrapper></c:calendar-home-set>
        <d:current-user-principal><x:wrapper><d:href>/indirect-principal</d:href></x:wrapper></d:current-user-principal>
        <c:supported-calendar-component-set><c:comp x:name="VEVENT"/></c:supported-calendar-component-set>
      </d:response>
    </d:multistatus>
    """

    assert {:ok, [response]} =
             Mcp.Dav.Xml.parse_multistatus(xml, byte_size(xml), :caldav)

    assert response.href == "/indirect-home"
    assert response.home_href == nil
    assert response.principal_href == nil
    assert response.components == []
  end

  test "DAV extraction preserves first-match semantics when the first value is empty" do
    xml = """
    <multistatus>
      <response>
        <href/><href>/later</href>
        <displayname/><displayname>Later</displayname>
        <calendar-home-set><href/></calendar-home-set>
        <calendar-home-set><href>/later-home</href></calendar-home-set>
      </response>
      <response><href>A<href>B</href>C</href></response>
    </multistatus>
    """

    assert {:ok, [response, nested]} =
             Mcp.Dav.Xml.parse_multistatus(xml, byte_size(xml), :caldav)

    assert response.href == nil
    assert response.displayname == nil
    assert response.home_href == nil
    assert nested.href == "ABC"
  end

  test "many small DAV records remain parseable within the bounded SAX worker" do
    responses =
      for id <- 1..1_000, into: "" do
        "<response><href>/#{id}</href></response>"
      end

    xml = "<multistatus>" <> responses <> "</multistatus>"

    assert {:ok, parsed} =
             Mcp.Dav.Xml.parse_multistatus(xml, byte_size(xml), :carddav, max_nodes: 4_000)

    assert length(parsed) == 1_000
    assert hd(parsed).href == "/1"
    assert List.last(parsed).href == "/1000"
  end

  test "CalDAV and CardDAV default transports both enforce their configured ceilings" do
    Application.put_env(:mcp, :caldav_max_response_bytes, 8)
    Application.put_env(:mcp, :carddav_max_response_bytes, 8)

    for client <- [Mcp.Caldav, Mcp.Contacts] do
      with_http_response(String.duplicate("x", 64), fn url ->
        assert {:error, %ResponseTooLargeError{max_bytes: 8}} =
                 client.default_request(:get, url, [], nil)
      end)
    end
  end

  defp with_http_response(body, fun) do
    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/xml\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body

    with_raw_http_response(response, fun)
  end

  defp with_raw_http_response(response, fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           :ok = receive_headers(socket, "")

           _ = :gen_tcp.send(socket, response)

           :gen_tcp.close(socket)
         end}
      )

    monitor = Process.monitor(server)

    try do
      fun.("http://127.0.0.1:#{port}/dav")
    after
      :gen_tcp.close(listener)
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}, 2_000
    end
  end

  defp receive_headers(socket, received) do
    if String.contains?(received, "\r\n\r\n") do
      :ok
    else
      case :gen_tcp.recv(socket, 0, 2_000) do
        {:ok, chunk} -> receive_headers(socket, received <> chunk)
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
