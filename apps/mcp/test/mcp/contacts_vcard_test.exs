defmodule Mcp.ContactsVcardTest do
  @moduledoc """
  The tolerant vCard parser (`Mcp.Contacts.Vcard`): line unfolding, multi-value
  properties, group prefixes, value unescaping, the BDAY date forms (including
  the year-less --MMDD), and graceful handling of unknown properties.
  """
  use ExUnit.Case, async: true

  alias Mcp.Contacts.Vcard

  test "parses the core fields of a vCard 3.0 card" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      VERSION:3.0
      UID:alice-1
      FN:Alice Adams
      N:Adams;Alice;;;
      EMAIL;TYPE=work:alice@work.example
      TEL;TYPE=cell:+1 202 555 0100
      ORG:ACME GmbH
      NOTE:Met at the conference.
      BDAY:1980-05-15
      END:VCARD
      """)

    assert c["uid"] == "alice-1"
    assert c["fn"] == "Alice Adams"
    assert c["family_name"] == "Adams"
    assert c["given_name"] == "Alice"
    assert c["emails"] == ["alice@work.example"]
    assert c["phones"] == ["+1 202 555 0100"]
    assert c["org"] == "ACME GmbH"
    assert c["note"] == "Met at the conference."
    assert c["bday"] == "1980-05-15"
  end

  test "escaped semicolons stay inside N and ORG components" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      N:Smith\\;Jones;Alice;;;
      ORG:Acme\\; Inc;R&D
      END:VCARD
      """)

    assert c["family_name"] == "Smith;Jones"
    assert c["given_name"] == "Alice"
    assert c["org"] == "Acme; Inc, R&D"
  end

  test "an escaped backslash before a semicolon still splits N and ORG" do
    # Literal value: Back\\;Alice — the double backslash is an ESCAPED
    # BACKSLASH, so the semicolon after it IS a component delimiter (a regex
    # lookbehind on the byte before ';' gets this wrong).
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      N:Back\\\\;Alice;;;
      ORG:Trailing\\\\;Slash Dept
      END:VCARD
      """)

    assert c["family_name"] == "Back\\"
    assert c["given_name"] == "Alice"
    assert c["org"] == "Trailing\\, Slash Dept"
  end

  test "mixed escaped semicolons and escaped backslashes split correctly" do
    # Literal N value: a\;b\\;c;;; — the \; stays inside the first component,
    # the \\ is a literal backslash and the ';' after it splits.
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      N:a\\;b\\\\;c;;;
      END:VCARD
      """)

    assert c["family_name"] == "a;b\\"
    assert c["given_name"] == "c"
  end

  test "a quoted parameter value containing a colon does not pollute the value" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      EMAIL;LABEL="work:main":a@b.example
      END:VCARD
      """)

    assert c["emails"] == ["a@b.example"]
  end

  test "unfolds folded lines (CRLF + leading space and leading tab)" do
    [c] =
      Vcard.parse(
        "BEGIN:VCARD\r\nFN:Bartholomew\r\n  Featherstonehaugh\r\nNOTE:line one\r\n\tand more\r\nEND:VCARD\r\n"
      )

    assert c["fn"] == "Bartholomew Featherstonehaugh"
    assert c["note"] == "line oneand more"
  end

  test "collects multiple EMAIL and TEL values in order, stripping group prefixes" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      FN:Bob
      EMAIL;TYPE=work:bob@work.example
      item1.EMAIL;TYPE=home:bob@home.example
      item1.X-ABLabel:private
      TEL;VALUE=uri:tel:+12025550101
      TEL:+12025550102
      END:VCARD
      """)

    assert c["emails"] == ["bob@work.example", "bob@home.example"]
    assert c["phones"] == ["+12025550101", "+12025550102"]
  end

  test "unescapes commas, semicolons, backslashes, and newlines in values" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      FN:Carol
      NOTE:Likes cheese\\, dislikes onions.\\nBack\\\\slash\\; done.
      ORG:ACME\\, Inc.;R&D
      END:VCARD
      """)

    assert c["note"] == "Likes cheese, dislikes onions.\nBack\\slash; done."
    assert c["org"] == "ACME, Inc., R&D"
  end

  test "keeps supported social profiles while ignoring other unknown properties" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      VERSION:4.0
      FN:Dora
      PHOTO;ENCODING=b;TYPE=JPEG:AAAA
      X-SOCIALPROFILE;TYPE=twitter:https://twitter.com/dora
      GEO:geo:52.52,13.40
      not-a-property-line
      END:VCARD
      """)

    assert c["fn"] == "Dora"
    assert c["emails"] == []
    assert c["uid"] == nil

    assert c["social_profiles"] == [
             %{"service" => "twitter", "uri" => "https://twitter.com/dora"}
           ]
  end

  test "parses RFC messaging and social-profile service metadata" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      VERSION:4.0
      FN:Alice
      IMPP;SERVICE-TYPE=Telegram;USERNAME=alice:https://t.me/alice
      SOCIALPROFILE;SERVICE-TYPE=Signal;VALUE=TEXT:alice.42
      END:VCARD
      """)

    assert c["impps"] == [
             %{"service" => "Telegram", "username" => "alice", "uri" => "https://t.me/alice"}
           ]

    assert c["social_profiles"] == [
             %{"service" => "Signal", "username" => "alice.42"}
           ]
  end

  test "parses Apple's grouped IMPP and X-SOCIALPROFILE dialect" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      VERSION:3.0
      FN:Alice
      item1.IMPP;X-SERVICE-TYPE=Telegram:x-apple:alice
      item1.X-ABLabel:_$!<Telegram>!$_
      X-SOCIALPROFILE;type=Signal;x-user=alice.42;x-userid=stable-profile:https://signal.me/#eu/alice
      END:VCARD
      """)

    assert c["impps"] == [
             %{"service" => "Telegram", "username" => "alice", "uri" => "x-apple:alice"}
           ]

    assert c["social_profiles"] == [
             %{
               "service" => "Signal",
               "username" => "alice.42",
               "user_id" => "stable-profile",
               "uri" => "https://signal.me/#eu/alice"
             }
           ]
  end

  test "parses multiple cards from one payload and drops stray lines outside cards" do
    cards =
      Vcard.parse("""
      preamble noise
      BEGIN:VCARD
      FN:One
      END:VCARD
      between noise
      BEGIN:VCARD
      FN:Two
      END:VCARD
      """)

    assert Enum.map(cards, & &1["fn"]) == ["One", "Two"]
  end

  test "handles multibyte UTF-8 content" do
    [c] =
      Vcard.parse("""
      BEGIN:VCARD
      FN:Jörg Mustermann
      ORG:Beispiel Käsegroßhandel
      END:VCARD
      """)

    assert c["fn"] == "Jörg Mustermann"
    assert c["org"] == "Beispiel Käsegroßhandel"
  end

  describe "parse_bday/1" do
    test "vCard 3.0 extended form YYYY-MM-DD" do
      assert {:ok, %{year: 1980, month: 5, day: 15}} = Vcard.parse_bday("1980-05-15")
    end

    test "vCard 4.0 basic form YYYYMMDD" do
      assert {:ok, %{year: 1980, month: 5, day: 15}} = Vcard.parse_bday("19800515")
    end

    test "year-less --MMDD and --MM-DD" do
      assert {:ok, %{year: nil, month: 12, day: 31}} = Vcard.parse_bday("--1231")
      assert {:ok, %{year: nil, month: 12, day: 31}} = Vcard.parse_bday("--12-31")
    end

    test "drops a time suffix" do
      assert {:ok, %{year: 1980, month: 5, day: 15}} = Vcard.parse_bday("1980-05-15T00:00:00Z")
    end

    test "rejects garbage, out-of-range parts, and nil" do
      assert :error = Vcard.parse_bday("next tuesday")
      assert :error = Vcard.parse_bday("1980-13-01")
      assert :error = Vcard.parse_bday("--0000")
      assert :error = Vcard.parse_bday("")
      assert :error = Vcard.parse_bday(nil)
    end
  end

  describe "patch/2 (the surgical write path)" do
    # A card carrying data the context does NOT model: PHOTO (folded base64),
    # ADR, CATEGORIES, and an X-* custom property. All of it must survive any
    # patch byte-identical (at the unfolded logical-line level).
    @photo_line "PHOTO;ENCODING=b;TYPE=JPEG:/9j/4AAQSkZJRgABAQEAYABgAAD9k2FrZUl0TG9uZ0VuZFRvRm9sZA=="
    @adr_line "ADR;TYPE=home:;;Musterstr. 1;Berlin;;10115;DE"
    @categories_line "CATEGORIES:friends,conference"
    @x_line "X-CUSTOM-FIELD;X-PARAM=keep:opaque \\; value"

    defp rich_card do
      # PHOTO arrives folded over two physical lines (RFC 6350 §3.2).
      {head, tail} = String.split_at(@photo_line, 40)

      """
      BEGIN:VCARD
      VERSION:3.0
      UID:alice-1
      FN:Alice Adams
      N:Adams;Alice;Marie;Dr.;Jr.
      #{head}
      \s#{tail}
      EMAIL;TYPE=work:alice@work.example
      item1.EMAIL;TYPE=home:alice@home.example
      TEL;TYPE=cell:+1 202 555 0100
      ORG:ACME GmbH
      #{@adr_line}
      #{@categories_line}
      #{@x_line}
      NOTE:Met at the conference.
      BDAY:1980-05-15
      END:VCARD
      """
    end

    test "unmodeled properties (PHOTO/ADR/CATEGORIES/X-*) survive byte-identical" do
      assert {:ok, patched} = Vcard.patch(rich_card(), %{note: "Updated note"})
      lines = Vcard.unfold(patched)

      # every unmodeled logical line is still there, byte-identical
      assert @photo_line in lines
      assert @adr_line in lines
      assert @categories_line in lines
      assert @x_line in lines

      # only the targeted property changed
      assert "NOTE:Updated note" in lines
      refute "NOTE:Met at the conference." in lines

      # and the rest of the card is untouched too
      assert "FN:Alice Adams" in lines
      assert "EMAIL;TYPE=work:alice@work.example" in lines
      assert "BDAY:1980-05-15" in lines
    end

    test "a no-change patch round-trips every logical line byte-identical" do
      assert {:ok, patched} = Vcard.patch(rich_card(), %{})
      assert Vcard.unfold(patched) == Vcard.unfold(rich_card())
    end

    test "providing emails replaces ALL EMAIL lines (params + groups included) in place" do
      assert {:ok, patched} =
               Vcard.patch(rich_card(), %{emails: ["new@example.org", "second@example.org"]})

      lines = Vcard.unfold(patched)

      assert "EMAIL:new@example.org" in lines
      assert "EMAIL:second@example.org" in lines
      refute Enum.any?(lines, &(&1 =~ "alice@work.example"))
      refute Enum.any?(lines, &(&1 =~ "alice@home.example"))

      # the new list sits where the first EMAIL was (before TEL)
      email_idx = Enum.find_index(lines, &(&1 == "EMAIL:new@example.org"))
      tel_idx = Enum.find_index(lines, &String.starts_with?(&1, "TEL"))
      assert email_idx < tel_idx

      # an empty list clears the property entirely
      assert {:ok, cleared} = Vcard.patch(rich_card(), %{phones: []})
      refute Enum.any?(Vcard.unfold(cleared), &String.starts_with?(&1, "TEL"))
    end

    test "values are vCard-escaped on write and round-trip through the parser" do
      assert {:ok, patched} =
               Vcard.patch(rich_card(), %{name: "Semi;Colon, Back\\slash\nNewline"})

      lines = Vcard.unfold(patched)
      assert ~S|FN:Semi\;Colon\, Back\\slash\nNewline| in lines

      [parsed] = Vcard.parse(patched)
      assert parsed["fn"] == "Semi;Colon, Back\\slash\nNewline"
    end

    test "given/family rewrite ONLY their N components; the rest stay verbatim" do
      assert {:ok, patched} = Vcard.patch(rich_card(), %{given_name: "Alexandra"})
      assert "N:Adams;Alexandra;Marie;Dr.;Jr." in Vcard.unfold(patched)

      assert {:ok, patched2} = Vcard.patch(rich_card(), %{family_name: "Meyer-Adams"})
      assert "N:Meyer-Adams;Alice;Marie;Dr.;Jr." in Vcard.unfold(patched2)
    end

    test "N patching splits on the real delimiter after an escaped backslash" do
      # Literal N value: Back\\;Alice;Marie;Dr.;Jr. — the family component is
      # an escaped backslash, and the ';' after it delimits the given name.
      card = "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Back\\\\;Alice;Marie;Dr.;Jr.\r\nEND:VCARD\r\n"

      assert {:ok, patched} = Vcard.patch(card, %{given_name: "Alexandra"})
      assert "N:Back\\\\;Alexandra;Marie;Dr.;Jr." in Vcard.unfold(patched)
    end

    test "a missing property is added before END:VCARD; a missing N is created" do
      bare = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:x\r\nFN:X\r\nEND:VCARD\r\n"

      assert {:ok, patched} =
               Vcard.patch(bare, %{note: "fresh", given_name: "Given", family_name: "Family"})

      lines = Vcard.unfold(patched)
      assert "NOTE:fresh" in lines
      assert "N:Family;Given;;;" in lines
      assert List.last(lines) == "END:VCARD"
    end

    test "an empty string clears a scalar property" do
      assert {:ok, patched} = Vcard.patch(rich_card(), %{note: ""})
      refute Enum.any?(Vcard.unfold(patched), &String.starts_with?(&1, "NOTE"))
    end

    test "re-emits CRLF line endings" do
      assert {:ok, patched} = Vcard.patch(rich_card(), %{org: "New Org"})
      assert String.ends_with?(patched, "\r\n")
      refute patched |> String.replace("\r\n", "") |> String.contains?("\n")
    end

    test "refuses input that is not a vCard" do
      assert {:error, msg} = Vcard.patch("hello world", %{note: "x"})
      assert msg =~ "not a vCard"
    end
  end

  describe "patch/2 output folding (RFC 6350 §3.2)" do
    test "a >75-octet logical line folds — no physical line over 76 octets — and unfolds byte-identical" do
      long_note = String.duplicate("a", 200)
      assert {:ok, patched} = Vcard.patch(rich_card(), %{note: long_note})

      physical = String.split(patched, "\r\n")
      assert Enum.any?(physical, &String.starts_with?(&1, " "))
      assert Enum.all?(physical, &(byte_size(&1) <= 76))
      assert ("NOTE:" <> long_note) in Vcard.unfold(patched)
    end

    test "folding never splits a multi-byte UTF-8 character" do
      # The 6-octet "NOTE:x" prefix misaligns the 75-octet cut against the
      # 2-byte é, so a naive byte cut would land mid-sequence.
      long = "x" <> String.duplicate("é", 100)
      assert {:ok, patched} = Vcard.patch(rich_card(), %{note: long})

      physical = String.split(patched, "\r\n", trim: true)
      assert Enum.all?(physical, &String.valid?/1)
      assert Enum.all?(physical, &(byte_size(&1) <= 76))
      assert ("NOTE:" <> long) in Vcard.unfold(patched)
    end

    test "an untouched long property survives an unrelated patch logically byte-identical" do
      # PHOTO arrives folded at an arbitrary point; the patch re-folds it at
      # 75 octets, but the LOGICAL line comes back byte-identical.
      assert {:ok, patched} = Vcard.patch(rich_card(), %{org: "New Org"})
      assert @photo_line in Vcard.unfold(patched)
      assert patched |> String.split("\r\n") |> Enum.all?(&(byte_size(&1) <= 76))
    end
  end

  describe "add_messaging_identity/2" do
    test "adds one Apple-grouped WhatsApp IMPP without touching existing fields" do
      raw =
        Enum.join(
          [
            "BEGIN:VCARD",
            "VERSION:3.0",
            "UID:alice-1",
            "FN:Alice Adams",
            "item1.EMAIL;TYPE=home:alice@example.test",
            "item1.X-ABLabel:private",
            "PHOTO;ENCODING=b;TYPE=JPEG:opaque-photo-bytes",
            "X-PRIVATE;MODE=keep:opaque value",
            "END:VCARD"
          ],
          "\r\n"
        ) <> "\r\n"

      assert {:ok, result} =
               Vcard.add_messaging_identity(raw, %{
                 "network" => "whatsapp",
                 "phone_e164" => "+12025550100"
               })

      assert result.network == "whatsapp"
      assert result.changed

      assert result.additions == [
               %{
                 "kind" => "social_profile",
                 "service" => "WhatsApp",
                 "value" => "+12025550100"
               }
             ]

      lines = Vcard.unfold(result.vcard)
      assert "item2.IMPP;X-SERVICE-TYPE=WhatsApp:x-apple:+12025550100" in lines
      assert "item2.X-ABLabel:WhatsApp" in lines
      refute Enum.any?(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1)))
      assert "PHOTO;ENCODING=b;TYPE=JPEG:opaque-photo-bytes" in lines
      assert "X-PRIVATE;MODE=keep:opaque value" in lines
      assert List.last(lines) == "END:VCARD"

      [parsed] = Vcard.parse(result.vcard)
      assert parsed["phones"] == []

      assert parsed["impps"] == [
               %{
                 "service" => "WhatsApp",
                 "username" => "+12025550100",
                 "uri" => "x-apple:+12025550100"
               }
             ]
    end

    test "collapses equivalent Signal phone hints to one phone-backed endpoint" do
      raw = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: additions, vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "+12025550100",
                 phone_e164: "+12025550100"
               })

      assert additions == [
               %{
                 "kind" => "social_profile",
                 "service" => "Signal",
                 "value" => "+12025550100"
               }
             ]

      lines = Vcard.unfold(updated)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+12025550100" in lines
      assert "item1.X-ABLabel:Signal" in lines
      refute Enum.any?(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1)))
    end

    test "adds exactly one endpoint for a fresh phone-only Signal identity" do
      raw = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })

      assert addition == %{
               "kind" => "social_profile",
               "service" => "Signal",
               "value" => "+12025550100"
             }

      lines = Vcard.unfold(updated)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+12025550100" in lines
      refute Enum.any?(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1)))

      assert {:ok, %{changed: false, additions: [], vcard: ^updated}} =
               Vcard.add_messaging_identity(updated, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })
    end

    test "a grouped Signal TEL satisfies a phone-backed endpoint without changing public parse" do
      raw =
        "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
          "item4.TEL:+1 202 555 0100\r\nitem4.X-ABLabel:Signal\r\nEND:VCARD\r\n"

      assert [parsed] = Vcard.parse(raw)

      assert Map.keys(parsed) |> Enum.sort() ==
               ~w(bday emails family_name fn given_name impps note org phones social_profiles uid)

      assert parsed["phones"] == ["+1 202 555 0100"]

      assert {:ok, %{changed: false, additions: [], vcard: ^raw}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })
    end

    test "a grouped Signal TEL URI satisfies a phone-backed endpoint" do
      for tel_uri <- [
            "tel:+1%20202%20555%200100",
            "Tel:+1 202 555 0100",
            "TEL:+1\u202F202\u2011555\u202F0100"
          ] do
        raw =
          "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
            "item4.TEL;VALUE=uri:#{tel_uri}\r\nitem4.X-ABLabel:Signal\r\nEND:VCARD\r\n"

        assert {:ok, %{changed: false, additions: [], vcard: ^raw}} =
                 Vcard.add_messaging_identity(raw, %{
                   network: "signal",
                   phone_e164: "+12025550100"
                 })
      end
    end

    test "the same grouped phone for another service does not satisfy Signal" do
      raw =
        "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
          "item4.TEL:+1 202 555 0100\r\nitem4.X-ABLabel:WhatsApp\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })

      assert addition["service"] == "Signal"
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+12025550100" in Vcard.unfold(updated)
    end

    test "a generic TEL prevents no endpoint and remains the only TEL" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      TEL;TYPE=cell:+1 202 555 0100
      END:VCARD
      """

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })

      assert addition["kind"] == "social_profile"
      lines = Vcard.unfold(updated)
      assert Enum.count(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1))) == 1
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+12025550100" in lines
    end

    test "a distinct real username plus phone retains both reviewed values" do
      raw = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: additions, vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42",
                 phone_e164: "+12025550100"
               })

      assert Enum.map(additions, & &1["kind"]) == ["social_profile", "phone"]
      lines = Vcard.unfold(updated)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:alice.42" in lines
      assert "item2.TEL:+12025550100" in lines
      assert "item2.X-ABLabel:Signal" in lines

      assert {:ok, %{changed: false, additions: [], vcard: ^updated}} =
               Vcard.add_messaging_identity(updated, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })
    end

    test "adding a username after a phone endpoint does not repeat the phone as TEL" do
      raw =
        "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
          "item4.IMPP;X-SERVICE-TYPE=Signal:x-apple:+1 202 555 0100\r\n" <>
          "item4.X-ABLabel:Signal\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42",
                 phone_e164: "+12025550100"
               })

      assert addition == %{
               "kind" => "social_profile",
               "service" => "Signal",
               "value" => "alice.42"
             }

      lines = Vcard.unfold(updated)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:alice.42" in lines
      refute Enum.any?(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1)))

      assert {:ok, %{changed: false, additions: [], vcard: ^updated}} =
               Vcard.add_messaging_identity(updated, %{
                 network: "signal",
                 username: "alice.42",
                 phone_e164: "+12025550100"
               })
    end

    test "another service phone endpoint does not suppress a Signal TEL" do
      raw =
        "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
          "item4.IMPP;X-SERVICE-TYPE=WhatsApp:x-apple:+1 202 555 0100\r\n" <>
          "item4.X-ABLabel:WhatsApp\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: additions, vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42",
                 phone_e164: "+12025550100"
               })

      assert Enum.map(additions, &{&1["kind"], &1["service"]}) == [
               {"social_profile", "Signal"},
               {"phone", "Signal"}
             ]

      lines = Vcard.unfold(updated)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:alice.42" in lines
      assert "item2.TEL:+12025550100" in lines
      assert "item2.X-ABLabel:Signal" in lines
    end

    test "another service labelled TEL still prevents repeating the phone" do
      raw =
        "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
          "item4.TEL:+1 202 555 0100\r\nitem4.X-ABLabel:WhatsApp\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42",
                 phone_e164: "+12025550100"
               })

      assert addition == %{
               "kind" => "social_profile",
               "service" => "Signal",
               "value" => "alice.42"
             }

      lines = Vcard.unfold(updated)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:alice.42" in lines
      assert Enum.count(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1))) == 1
    end

    test "a distinct username recognizes an existing mixed-case TEL URI" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      TEL;VALUE=uri:TeL:+1 202 555 0100
      END:VCARD
      """

      assert [parsed] = Vcard.parse(raw)
      assert parsed["phones"] == ["+1 202 555 0100"]

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42",
                 phone_e164: "+12025550100"
               })

      assert addition["kind"] == "social_profile"
      lines = Vcard.unfold(updated)
      assert Enum.count(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1))) == 1
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:alice.42" in lines
    end

    test "fails closed for conflicting full E.164 username and phone hints" do
      raw = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\nEND:VCARD\r\n"

      assert {:error, message} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "+1 202 555 0100",
                 phone_e164: "+12025550101"
               })

      assert message =~ "conflicting E.164"
    end

    test "does not match national or suffix-only phone-shaped usernames" do
      raw = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\nEND:VCARD\r\n"

      for username <- ["02025550100", "2025550100", "5550100", "0012025550100"] do
        assert {:ok, %{changed: true, additions: additions}} =
                 Vcard.add_messaging_identity(raw, %{
                   network: "signal",
                   username: username,
                   phone_e164: "+12025550100"
                 })

        assert Enum.map(additions, & &1["kind"]) == ["social_profile", "phone"]
      end
    end

    test "does not match a different country with the same national suffix" do
      foreign_phone = "+999" <> "2025550100"

      raw =
        "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
          "IMPP;SERVICE-TYPE=Signal:signal:#{foreign_phone}\r\nEND:VCARD\r\n"

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })

      assert addition["value"] == "+12025550100"
      lines = Vcard.unfold(updated)
      assert "IMPP;SERVICE-TYPE=Signal:signal:#{foreign_phone}" in lines
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+12025550100" in lines
    end

    test "does not suffix-match existing national phone endpoints to an E.164 identity" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      IMPP;SERVICE-TYPE=Signal:signal:2025550100
      END:VCARD
      """

      assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })

      assert addition["value"] == "+12025550100"
      lines = Vcard.unfold(updated)
      assert "IMPP;SERVICE-TYPE=Signal:signal:2025550100" in lines
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+12025550100" in lines
    end

    test "does not normalize control whitespace inside an endpoint phone" do
      for endpoint <- ["signal:+1%0A2025550100", "signal:+1%092025550100"] do
        raw =
          "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:alice-1\r\nFN:Alice\r\n" <>
            "IMPP;SERVICE-TYPE=Signal:#{endpoint}\r\nEND:VCARD\r\n"

        assert {:ok, %{changed: true, additions: [addition], vcard: updated}} =
                 Vcard.add_messaging_identity(raw, %{
                   network: "signal",
                   phone_e164: "+12025550100"
                 })

        assert addition["value"] == "+12025550100"
        assert "IMPP;SERVICE-TYPE=Signal:#{endpoint}" in Vcard.unfold(updated)
      end
    end

    test "prefers a Signal username and does not duplicate an equivalent existing phone" do
      raw = """
      BEGIN:VCARD
      VERSION:3.0
      UID:alice-1
      FN:Alice Adams
      TEL;TYPE=CELL:+1 (202) 555-0100
      END:VCARD
      """

      assert {:ok, result} =
               Vcard.add_messaging_identity(raw, %{
                 network: :signal,
                 username: "@Alice.42",
                 phone_e164: "+12025550100"
               })

      assert result.additions == [
               %{
                 "kind" => "social_profile",
                 "service" => "Signal",
                 "value" => "Alice.42"
               }
             ]

      lines = Vcard.unfold(result.vcard)
      assert "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:Alice.42" in lines
      refute Enum.any?(lines, &String.starts_with?(&1, "item2.TEL"))
      assert Enum.count(lines, &match?({"TEL", _, _}, Vcard.parse_property(&1))) == 1
    end

    test "deduplicates service-qualified endpoints and returns a byte-exact no-op" do
      raw =
        "BEGIN:VCARD\nVERSION:3.0\nUID:alice-1\nFN:Alice\n" <>
          "item7.IMPP;X-SERVICE-TYPE=Signal:x-apple:Alice.42\n" <>
          "item7.X-ABLabel:Signal\nTEL:+12025550100\nEND:VCARD\n"

      assert {:ok, result} =
               Vcard.add_messaging_identity(raw, %{
                 "network" => "SIGNAL",
                 "username" => "@alice.42",
                 "phone_e164" => "+12025550100"
               })

      refute result.changed
      assert result.additions == []
      assert result.vcard == raw
    end

    test "uses an Apple group label ahead of a generic IMPP TYPE when deduplicating" do
      raw =
        "BEGIN:VCARD\nVERSION:3.0\nUID:alice-1\nFN:Alice\n" <>
          "item1.IMPP;TYPE=pref:x-apple:Alice.42\n" <>
          "item1.X-ABLabel:Signal\nEND:VCARD\n"

      assert [%{"impps" => [endpoint]}] = Vcard.parse(raw)
      assert endpoint["service"] == "Signal"
      assert endpoint["username"] == "Alice.42"

      assert {:ok, %{changed: false, additions: [], vcard: ^raw}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42"
               })
    end

    test "deduplicates an existing social-profile representation" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      SOCIALPROFILE;SERVICE-TYPE=Telegram;VALUE=TEXT:@alice_name
      END:VCARD
      """

      assert {:ok, %{changed: false, vcard: ^raw}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "telegram",
                 username: "alice_name"
               })
    end

    test "deduplicates a standard service-qualified IMPP URI without a USERNAME parameter" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      IMPP;SERVICE-TYPE=Signal:signal:Alice.42
      END:VCARD
      """

      assert {:ok, %{changed: false, vcard: ^raw}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 username: "alice.42"
               })
    end

    test "deduplicates formatted Signal phones across Apple and standard URI dialects" do
      for endpoint_lines <- [
            [
              "item1.IMPP;X-SERVICE-TYPE=Signal:x-apple:+1 202 555 0100",
              "item1.X-ABLabel:Signal",
              "TEL;TYPE=cell:+1 202 555 0100"
            ],
            [
              "IMPP;SERVICE-TYPE=Signal:signal:+1%20202%20555%200100",
              "TEL;TYPE=cell:+1 202 555 0100"
            ],
            [
              "IMPP;SERVICE-TYPE=Signal:signal:+1\u202F202\u2011555\u202F0100",
              "TEL;TYPE=cell:+1\u202F202\u2011555\u202F0100"
            ]
          ] do
        raw =
          (["BEGIN:VCARD", "VERSION:4.0", "UID:alice-1", "FN:Alice"] ++
             endpoint_lines ++ ["END:VCARD"])
          |> Enum.join("\r\n")
          |> Kernel.<>("\r\n")

        assert {:ok, %{changed: false, additions: [], vcard: ^raw}} =
                 Vcard.add_messaging_identity(raw, %{
                   network: "signal",
                   phone_e164: "+12025550100"
                 })
      end
    end

    test "keeps distinct formatted Signal phone endpoints distinct" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      IMPP;SERVICE-TYPE=Signal:signal:+1 202 555 0101
      TEL;TYPE=cell:+1 202 555 0101
      END:VCARD
      """

      assert {:ok, %{changed: true, additions: additions, vcard: updated}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "signal",
                 phone_e164: "+12025550100"
               })

      assert additions == [
               %{
                 "kind" => "social_profile",
                 "service" => "Signal",
                 "value" => "+12025550100"
               }
             ]

      lines = Vcard.unfold(updated)
      assert "IMPP;SERVICE-TYPE=Signal:signal:+1 202 555 0101" in lines
      assert "TEL;TYPE=cell:+1 202 555 0101" in lines
    end

    test "deduplicates narrowly recognized WhatsApp phone URI forms" do
      for uri <- [
            "https://wa.me/12025550100",
            "whatsapp://send?phone=12025550100",
            "https://api.whatsapp.com/send?phone=12025550100"
          ] do
        raw = """
        BEGIN:VCARD
        VERSION:4.0
        UID:alice-1
        FN:Alice
        IMPP;SERVICE-TYPE=WhatsApp:#{uri}
        TEL:+12025550100
        END:VCARD
        """

        assert {:ok, %{changed: false, additions: [], vcard: ^raw}} =
                 Vcard.add_messaging_identity(raw, %{
                   network: "whatsapp",
                   phone_e164: "+12025550100"
                 })
      end
    end

    test "does not derive WhatsApp phones from unrecognized or invalid URI forms" do
      for uri <- [
            "https://example.test/12025550100",
            "https://wa.me/02025550100",
            "whatsapp://other?phone=12025550100",
            "whatsapp://send?number=12025550100",
            "https://api.whatsapp.com/other?phone=12025550100"
          ] do
        raw = """
        BEGIN:VCARD
        VERSION:4.0
        UID:alice-1
        FN:Alice
        IMPP;SERVICE-TYPE=WhatsApp:#{uri}
        TEL:+12025550100
        END:VCARD
        """

        assert {:ok, %{changed: true, additions: [addition]}} =
                 Vcard.add_messaging_identity(raw, %{
                   network: "whatsapp",
                   phone_e164: "+12025550100"
                 })

        assert addition == %{
                 "kind" => "social_profile",
                 "service" => "WhatsApp",
                 "value" => "+12025550100"
               }
      end
    end

    test "deduplicates the narrow Telegram resolve URI form" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      IMPP;SERVICE-TYPE=Telegram:tg://resolve?domain=Alice_Name
      END:VCARD
      """

      assert {:ok, %{changed: false, additions: [], vcard: ^raw}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "telegram",
                 username: "alice_name"
               })
    end

    test "does not derive Telegram usernames from arbitrary URI queries" do
      raw = """
      BEGIN:VCARD
      VERSION:4.0
      UID:alice-1
      FN:Alice
      IMPP;SERVICE-TYPE=Telegram:https://example.test/resolve?domain=alice_name
      END:VCARD
      """

      assert {:ok, %{changed: true}} =
               Vcard.add_messaging_identity(raw, %{
                 network: "telegram",
                 username: "alice_name"
               })
    end

    test "rejects unsupported, incomplete, unsafe, and non-single-card inputs" do
      card = "BEGIN:VCARD\r\nUID:x\r\nFN:X\r\nEND:VCARD\r\n"

      assert {:error, message} =
               Vcard.add_messaging_identity(card, %{network: "matrix", username: "alice"})

      assert message =~ "unsupported"

      assert {:error, message} =
               Vcard.add_messaging_identity(card, %{network: "whatsapp", username: "alice"})

      assert message =~ "requires an E.164 phone"

      assert {:error, message} =
               Vcard.add_messaging_identity(card, %{
                 network: "signal",
                 phone_e164: "0012025550100"
               })

      assert message =~ "strict E.164"

      assert {:error, message} =
               Vcard.add_messaging_identity(card, %{
                 network: "telegram",
                 username: "alice\nadmin"
               })

      assert message =~ "control"

      assert {:error, message} =
               Vcard.add_messaging_identity(card <> card, %{
                 network: "telegram",
                 username: "alice"
               })

      assert message =~ "exactly one"
    end
  end
end
