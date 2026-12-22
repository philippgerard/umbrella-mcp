defmodule McpWeb.Console.ApprovalComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias McpWeb.Console.ApprovalComponents

  describe "inline_approval?/2" do
    test "opens every Console automation action regardless of final enabled state" do
      for tool <- [
            "cron.schedule_create",
            "cron.schedule_update",
            "cron.schedule_delete",
            "cron.schedule_run_now",
            "trigger.create",
            "trigger.update",
            "trigger.delete",
            "trigger.fire_now",
            "console.grant_auto_policy",
            "console.set_secret",
            "console.clear_secret",
            "console.reveal_secret",
            "console.reconcile_email_send",
            "console.add_contact_messaging_endpoint",
            "console.add_contact_messaging_endpoints",
            "console.release_beeper_writer"
          ] do
        assert ApprovalComponents.inline_approval?(tool, %{"desired" => %{"enabled" => false}})
      end

      refute ApprovalComponents.inline_approval?("email.send", %{})
    end
  end

  describe "inline_approval_dialog/1" do
    test "states that local CRM links remain confirmed for pending Contacts additions" do
      cases = [
        {"console.add_contact_messaging_endpoint",
         %{
           "contact" => "Example Contact",
           "network" => "signal",
           "additions" => [
             %{"kind" => "impp", "service" => "Signal", "value" => "example_handle"}
           ]
         }, "The local CRM link is already confirmed",
         "The local CRM link will remain confirmed; no CardDAV addition will be made."},
        {"console.add_contact_messaging_endpoints", contact_batch_payload(),
         "The local CRM links are already confirmed",
         "The local CRM links will remain confirmed; no CardDAV additions will be made."}
      ]

      for {tool, payload, description, discard_confirmation} <- cases do
        document =
          render_component(
            &ApprovalComponents.inline_approval_dialog/1,
            approval: %{id: "pending-contact-change", tool: tool, payload: payload},
            ready?: false,
            busy?: false,
            review_request_id: "pending-contact-change-review"
          )
          |> LazyHTML.from_fragment()

        description_text =
          document
          |> LazyHTML.query("#automation-approval-description")
          |> LazyHTML.text()

        discard_copy =
          document
          |> LazyHTML.query("#automation-approval-cancel")
          |> LazyHTML.attribute("data-confirm")
          |> List.first()

        assert description_text =~ description
        assert description_text =~ "Nothing has been added to Contacts yet"
        assert discard_copy =~ discard_confirmation
        refute discard_copy =~ "Nothing has changed yet"
      end
    end

    test "retains pre-change copy for unrelated pending actions" do
      document =
        render_component(
          &ApprovalComponents.inline_approval_dialog/1,
          approval: %{
            id: "pending-task-change",
            tool: "cron.schedule_delete",
            payload: %{"job" => %{"name" => "Example task"}}
          },
          ready?: false,
          busy?: false
        )
        |> LazyHTML.from_fragment()

      assert document
             |> LazyHTML.query("#automation-approval-description")
             |> LazyHTML.text() =~ "Nothing has changed yet"

      assert document
             |> LazyHTML.query("#automation-approval-cancel")
             |> LazyHTML.attribute("data-confirm") ==
               ["Discard this pending change? Nothing has changed yet."]
    end

    test "explains that releasing a Beeper writer does not select another Mac" do
      document =
        render_component(
          &ApprovalComponents.inline_approval_dialog/1,
          approval: %{
            id: "pending-writer-release",
            tool: "console.release_beeper_writer",
            payload: %{
              "expected_revision" => 7,
              "reviewed_writer_epoch" => 3
            }
          },
          ready?: false,
          busy?: false
        )
        |> LazyHTML.from_fragment()

      assert document
             |> LazyHTML.query("#automation-approval-description")
             |> LazyHTML.text() =~ "does not select another Mac"

      assert document
             |> LazyHTML.query("#automation-approval-cancel")
             |> LazyHTML.attribute("data-confirm") ==
               ["Discard this pending writer release? The current lease will remain unchanged."]

      assert document
             |> LazyHTML.query(".tc-row-head")
             |> LazyHTML.text() =~ "DATA SOURCE APPROVAL"
    end
  end

  describe "approval_review/1" do
    test "reviews a revision-bound Beeper writer release without credentials" do
      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "writer-release-review",
          tool: "console.release_beeper_writer",
          payload: %{
            "expected_revision" => 7,
            "reviewed_writer_epoch" => 3
          }
        )
        |> LazyHTML.from_fragment()

      review =
        document
        |> LazyHTML.query("#approval-review-writer-release-review")
        |> LazyHTML.text()

      assert review =~ "Release writer lease"
      assert review =~ "current Beeper upload holder"
      assert review =~ "writer epoch"
      assert review =~ "reviewed writer state"
      assert review =~ "expected_revision"
      assert review =~ "does not choose the next writer"
      refute review =~ "grant_hash"
      refute review =~ "installation ·"
      assert ApprovalComponents.beeper_writer_tool?("console.release_beeper_writer")
      assert ApprovalComponents.reviewable_tool?("console.release_beeper_writer")
    end

    test "leads with a concise authority summary and collapses exact bytes" do
      payload = %{
        "targets" => ["mcp-automation-target:v1:cron:sha256:" <> String.duplicate("a", 64)],
        "job" => %{
          "agent" => "console",
          "name" => "morning brief",
          "action" => "prompt",
          "action_kind" => "prompt",
          "action_fingerprint" => String.duplicate("b", 64),
          "payload" => "A private multi-paragraph prompt",
          "cron_expr" => "0 8 * * *",
          "timezone" => "Europe/Berlin",
          "enabled" => 1
        }
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "request-1",
          tool: "cron.schedule_create",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      refute Enum.empty?(LazyHTML.query(document, "#approval-review-request-1 details"))
      assert Enum.empty?(LazyHTML.query(document, "#approval-review-request-1 details[open]"))
      refute Enum.empty?(LazyHTML.query(document, "#approval-review-request-1 summary"))

      refute Enum.empty?(
               LazyHTML.query(document, "#approval-review-request-1 .tc-approval-exact")
             )

      text =
        document
        |> LazyHTML.query("#approval-review-request-1")
        |> LazyHTML.text()

      summary_text =
        document
        |> LazyHTML.query("#approval-review-request-1 > .grid")
        |> LazyHTML.text()

      assert text =~ "Create task enabled"
      assert text =~ "Standing authority"
      assert text =~ "exact staged details"
      assert summary_text =~ "sha256:bbbbbbbbbbbb…"
      refute summary_text =~ String.duplicate("b", 64)
    end

    test "escapes directional and control characters without changing the stored payload" do
      hostile_name = "morning\u202Egpj.exe\u0007"

      payload = %{
        "job" => %{
          "agent" => "console",
          "name" => hostile_name,
          "action" => "echo",
          "payload" => "line\u2066spoof\u2069",
          "cron_expr" => "0 8 * * *",
          "timezone" => "UTC",
          "enabled" => 1
        }
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "hostile-review",
          tool: "cron.schedule_create",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      text = document |> LazyHTML.query("#approval-review-hostile-review") |> LazyHTML.text()

      assert text =~ "\\u{202E}"
      assert text =~ "\\u{0007}"
      assert text =~ "\\u{2066}"
      assert text =~ "\\u{2069}"
      refute text =~ "\u202E"
      refute text =~ "\u0007"
      refute text =~ "\u2066"
      refute text =~ "\u2069"
      refute Enum.empty?(LazyHTML.query(document, "bdi[dir='auto']"))

      assert payload["job"]["name"] == hostile_name
    end

    test "describes polled condition authority and its cap boundary accurately" do
      payload = %{
        "trigger" => %{
          "name" => "price edge",
          "kind" => "condition",
          "metric" => "price",
          "op" => ">",
          "threshold" => "100",
          "poll_interval_minutes" => 5,
          "action" => "echo",
          "enabled" => true
        }
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "condition-review",
          tool: "trigger.create",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      text = document |> LazyHTML.query("#approval-review-condition-review") |> LazyHTML.text()

      assert text =~ "future matching metric evaluations"
      assert text =~ "count cap does not limit those future evaluations"
      refute text =~ "future matching events"
    end

    test "shows the exact non-secret setting value and revision behind progressive disclosure" do
      payload = %{
        "context" => "environment",
        "key" => "local_tz",
        "label" => "Local timezone",
        "value" => "Europe/Berlin",
        "expected_revision" => String.duplicate("a", 64)
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "setting-review",
          tool: "console.set_secret",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      text = document |> LazyHTML.query("#approval-review-setting-review") |> LazyHTML.text()

      assert text =~ "Change setting Local timezone"
      assert text =~ "environment.local_tz"
      assert text =~ "Europe/Berlin"
      assert text =~ "changes local-day semantics"
      refute Enum.empty?(LazyHTML.query(document, "#approval-review-setting-review details"))

      assert Enum.empty?(
               LazyHTML.query(document, "#approval-review-setting-review details[open]")
             )
    end

    test "reviews token-copy authority without a token or Console session identifier" do
      payload = %{
        "context" => "beeper",
        "key" => "ingest_token",
        "label" => "Bridge ingest token",
        "expected_revision" => String.duplicate("a", 43),
        "created_by" => "console:owner"
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "secret-reveal-review",
          tool: "console.reveal_secret",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      text =
        document
        |> LazyHTML.query("#approval-review-secret-reveal-review")
        |> LazyHTML.text()

      assert text =~ "Authorize one-time copy"
      assert text =~ "Bridge ingest token"
      assert text =~ "originating Settings tab"
      assert text =~ "does not rotate or change the token"
      assert text =~ "expected_revision"
      refute text =~ "created_by"
      assert ApprovalComponents.setting_tool?("console.reveal_secret")
      assert ApprovalComponents.reviewable_tool?("console.reveal_secret")
    end

    test "renders an empty email recipient boundary as unrestricted with authority context" do
      payload = %{
        "context" => "email",
        "key" => "allowed_recipients",
        "label" => "Allowed send recipients",
        "value" => [],
        "expected_revision" => String.duplicate("b", 64)
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "email-recipients-review",
          tool: "console.set_secret",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      text =
        document
        |> LazyHTML.query("#approval-review-email-recipients-review")
        |> LazyHTML.text()

      assert text =~ "Any recipient (unrestricted)"
      assert text =~ "Global send boundary"
      assert text =~ "delegated email policies may auto-execute only within this boundary"
      assert text =~ ~s("value": [])
    end

    test "reviews a manual uncertain-send classification without email body content" do
      payload = %{
        "client_request_id" => "request-email-1",
        "resolution" => "not_delivered",
        "expected" => %{
          "connection_id" => "client-mail",
          "from" => "owner@example.com",
          "to" => ["person@example.com"],
          "cc" => [],
          "recipients" => ["person@example.com"],
          "subject" => "Quarterly report",
          "message_id" => "<request-email-1@example.com>",
          "claimed_at" => 1_753_800_000
        },
        "created_by" => "owner"
      }

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "email-resolution-review",
          tool: "console.reconcile_email_send",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      review =
        document
        |> LazyHTML.query("#approval-review-email-resolution-review")
        |> LazyHTML.text()

      assert review =~ "Record as not delivered"
      assert review =~ "Quarterly report"
      assert review =~ "person@example.com"
      assert review =~ "<request-email-1@example.com>"
      assert review =~ "1753800000 unix seconds"
      assert review =~ "does not send or resend"
      assert review =~ "original request remains non-retryable"
      assert review =~ "uncertain-send snapshot"
      assert review =~ "manual classification"
      refute review =~ "private email body"

      assert ApprovalComponents.reviewable_tool?("console.reconcile_email_send")
    end

    test "reviews only portable CardDAV additions and hides internal card state" do
      payload = %{
        "identity_id" => 42,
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

      document =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "contact-enrichment-review",
          tool: "console.add_contact_messaging_endpoint",
          payload: payload
        )
        |> LazyHTML.from_fragment()

      review =
        document
        |> LazyHTML.query("#approval-review-contact-enrichment-review")
        |> LazyHTML.text()

      assert review =~ "Add messaging contact point"
      assert review =~ "Alice CardDAV"
      assert review =~ "WhatsApp · +12025550100"
      assert review =~ "CardDAV"
      assert review =~ "Existing contact fields are preserved"
      assert review =~ "local CRM link later will not remove"
      refute review =~ "raw-carddav-uid-canary"
      refute review =~ "private.example.test"
      refute review =~ "private-etag-canary"
      refute review =~ "private-vcard-canary"
      refute review =~ String.duplicate("f", 64)
      assert Enum.empty?(LazyHTML.query(document, "details"))
      assert ApprovalComponents.reviewable_tool?("console.add_contact_messaging_endpoint")
    end

    test "reviews a plural CardDAV update without exposing bound identity or card locators" do
      payload = %{
        "identity_count" => 3,
        "contact_count" => 2,
        "addition_count" => 2,
        "identities" => [
          %{
            "identity_id" => 91_234_567,
            "identity_state_sha256" => String.duplicate("f", 64),
            "contact_uid" => "private-contact-uid-one",
            "network" => "whatsapp",
            "confirmation_nonce" => "private-confirmation-nonce-one"
          },
          %{
            "identity_id" => 91_234_568,
            "identity_state_sha256" => String.duplicate("e", 64),
            "contact_uid" => "private-contact-uid-two",
            "network" => "signal"
          },
          %{
            "identity_id" => 91_234_569,
            "identity_state_sha256" => String.duplicate("d", 64),
            "contact_uid" => "private-already-present-uid",
            "network" => "telegram"
          }
        ],
        "cards" => [
          %{
            "contact_uid" => "private-contact-uid-one",
            "contact" => "Alice Example",
            "identity_ids" => [91_234_567],
            "href" => "https://private.example.test/addressbook/alice.vcf",
            "etag" => "private-etag-one",
            "vcard" => "BEGIN:VCARD\nNOTE:private-vcard-one\nEND:VCARD",
            "fingerprint" => "private-card-fingerprint-one",
            "additions" => [
              %{
                "kind" => "social_profile",
                "service" => "WhatsApp",
                "value" => "+12025550100"
              }
            ]
          },
          %{
            "contact_uid" => "private-contact-uid-two",
            "contact" => "Bob Example",
            "identity_ids" => [91_234_568],
            "href" => "https://private.example.test/addressbook/bob.vcf",
            "etag" => "private-etag-two",
            "vcard" => "BEGIN:VCARD\nNOTE:private-vcard-two\nEND:VCARD",
            "nonce" => "private-card-nonce-two",
            "additions" => [
              %{
                "kind" => "social_profile",
                "service" => "Signal",
                "value" => "signal-user"
              }
            ]
          }
        ]
      }

      html =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "contact-batch-review",
          tool: "console.add_contact_messaging_endpoints",
          payload: payload
        )

      document = LazyHTML.from_fragment(html)

      review =
        document
        |> LazyHTML.query("#approval-review-contact-batch-review")
        |> LazyHTML.text()

      assert review =~ "Add messaging contact points"
      assert review =~ "3 CardDAV contacts"
      assert review =~ "2 additions across 2 contacts"
      assert review =~ "3 linked identities · 1 already present"
      assert review =~ "Alice Example"
      assert review =~ "WhatsApp"
      assert review =~ "WhatsApp · +12025550100"
      assert review =~ "Bob Example"
      assert review =~ "Signal"
      assert review =~ "Signal · signal-user"
      assert review =~ "Existing contact fields are preserved"

      assert document |> LazyHTML.query("[data-contact-review-row]") |> Enum.count() == 2

      refute Enum.empty?(
               LazyHTML.query(
                 document,
                 "#approval-review-contact-batch-review-contact-batch-exact"
               )
             )

      assert Enum.empty?(LazyHTML.query(document, "details[open]"))

      refute Enum.empty?(
               LazyHTML.query(
                 document,
                 "#approval-review-contact-batch-review-contact-batch-exact-summary[aria-controls='approval-review-contact-batch-review-contact-batch-exact-content']"
               )
             )

      assert ApprovalComponents.contact_tool?("console.add_contact_messaging_endpoints")
      assert ApprovalComponents.reviewable_tool?("console.add_contact_messaging_endpoints")

      for canary <- [
            "91234567",
            "91234568",
            "91234569",
            "private-contact-uid-one",
            "private-contact-uid-two",
            "private-already-present-uid",
            "private.example.test",
            "private-etag-one",
            "private-etag-two",
            "private-vcard-one",
            "private-vcard-two",
            "private-card-fingerprint-one",
            "private-confirmation-nonce-one",
            "private-card-nonce-two",
            String.duplicate("f", 64),
            String.duplicate("e", 64),
            String.duplicate("d", 64)
          ] do
        refute html =~ canary
      end
    end

    test "keeps the batch summary compact and exposes every bounded addition in exact details" do
      names = Enum.map(1..25, &"Review Contact #{&1}")

      identities =
        names
        |> Enum.with_index(1)
        |> Enum.map(fn {_name, index} ->
          %{
            "identity_id" => 98_000_000 + index,
            "identity_state_sha256" => String.duplicate(Integer.to_string(index), 64),
            "contact_uid" => "private-exact-uid-canary-#{index}",
            "network" => "signal"
          }
        end)

      cards =
        names
        |> Enum.with_index(1)
        |> Enum.map(fn {name, index} ->
          addition_count = if index == 1, do: 6, else: 1

          %{
            "contact_uid" => "private-exact-uid-canary-#{index}",
            "contact" => name,
            "identity_ids" => [98_000_000 + index],
            "href" => "https://private-exact.example.test/#{index}.vcf",
            "etag" => "private-exact-etag-canary-#{index}",
            "vcard" => "private-exact-vcard-canary-#{index}",
            "fingerprint" => "private-exact-fingerprint-canary-#{index}",
            "additions" =>
              Enum.map(1..addition_count, fn addition_index ->
                %{
                  "kind" => "social_profile",
                  "service" => "Signal",
                  "value" => "profile-#{index}-#{addition_index}"
                }
              end)
          }
        end)

      html =
        render_component(
          &ApprovalComponents.approval_review/1,
          request_id: "bounded-contact-batch",
          tool: "console.add_contact_messaging_endpoints",
          payload: %{
            "identity_count" => 25,
            "contact_count" => 25,
            "addition_count" => 30,
            "identities" => identities,
            "cards" => cards
          }
        )

      document = LazyHTML.from_fragment(html)

      compact_review =
        document
        |> LazyHTML.query("#approval-review-bounded-contact-batch-contact-batch")
        |> LazyHTML.text()

      assert document |> LazyHTML.query("[data-contact-review-row]") |> Enum.count() == 8
      assert compact_review =~ "Review Contact 1"
      assert compact_review =~ "Review Contact 8"
      refute compact_review =~ "Review Contact 25"
      assert compact_review =~ "Showing 8 of 25 contact updates."
      assert compact_review =~ "+2 more additions"
      assert compact_review =~ "profile-1-4"
      refute compact_review =~ "profile-1-5"

      exact_details =
        document
        |> LazyHTML.query("#approval-review-bounded-contact-batch-contact-batch-exact")

      exact_review = LazyHTML.text(exact_details)

      assert Enum.count(LazyHTML.query(exact_details, "[data-contact-exact-review-row]")) == 25
      assert exact_review =~ "exact staged details · all 25 changed contacts"
      assert exact_review =~ "Review Contact 25"
      assert exact_review =~ "social_profile · Signal · profile-1-5"
      assert exact_review =~ "social_profile · Signal · profile-1-6"
      assert exact_review =~ "profile-25-1"

      assert Enum.empty?(
               LazyHTML.query(
                 document,
                 "#approval-review-bounded-contact-batch-contact-batch-exact[open]"
               )
             )

      refute Enum.empty?(
               LazyHTML.query(
                 exact_details,
                 "#approval-review-bounded-contact-batch-contact-batch-exact-summary[aria-controls='approval-review-bounded-contact-batch-contact-batch-exact-content']"
               )
             )

      refute Enum.empty?(
               LazyHTML.query(
                 exact_details,
                 "#approval-review-bounded-contact-batch-contact-batch-exact-content[role='region'][aria-labelledby='approval-review-bounded-contact-batch-contact-batch-exact-summary']"
               )
             )

      for canary <- [
            "98000001",
            "98000025",
            "private-exact-uid-canary-1",
            "private-exact-uid-canary-25",
            "private-exact.example.test",
            "private-exact-etag-canary-1",
            "private-exact-etag-canary-25",
            "private-exact-vcard-canary-1",
            "private-exact-vcard-canary-25",
            "private-exact-fingerprint-canary-1",
            "private-exact-fingerprint-canary-25"
          ] do
        refute html =~ canary
      end
    end
  end

  describe "success_message/3" do
    test "returns short action-specific copy without echoing the staged payload" do
      payload = %{
        "job" => %{
          "name" => "morning brief",
          "enabled" => 1,
          "payload" => "private prompt that must not be repeated in a flash"
        }
      }

      message = ApprovalComponents.success_message("cron.schedule_create", payload, %{})

      assert message == ~s(Task "morning brief" created and enabled.)
      refute message =~ payload["job"]["payload"]
    end

    test "summarizes a multi-tool policy grant by count" do
      payload = %{
        "grants" => [
          %{"tool" => "email.send"},
          %{"tool" => "alpaca.place_stock_order"}
        ]
      }

      assert ApprovalComponents.success_message(
               "console.grant_auto_policy",
               payload,
               %{"created" => 2}
             ) == "2 automation policies activated."
    end

    test "uses error severity when a trigger test fire finishes in error" do
      assert ApprovalComponents.success_notice(
               "trigger.fire_now",
               %{"expected" => %{"name" => "failing trigger"}},
               %{"status" => "error"}
             ) ==
               {:error, ~s(Trigger "failing trigger" test fire finished: error.)}
    end

    test "uses concise setting-specific completion copy" do
      payload = %{"label" => "Local timezone"}

      assert ApprovalComponents.success_message("console.set_secret", payload, %{}) ==
               "Local timezone saved and applied."

      assert ApprovalComponents.success_message("console.clear_secret", payload, %{}) ==
               "Local timezone cleared; the reviewed fallback is now active."

      assert ApprovalComponents.success_message("console.reveal_secret", payload, %{}) ==
               "Local timezone copy authorized in the originating Settings tab for 30 seconds."
    end

    test "uses payload-free completion copy for uncertain-send classification" do
      delivered = %{
        "resolution" => "delivered",
        "expected" => %{
          "subject" => "private subject",
          "recipients" => ["person@example.com"]
        }
      }

      not_delivered = put_in(delivered["resolution"], "not_delivered")

      assert ApprovalComponents.success_message(
               "console.reconcile_email_send",
               delivered,
               %{}
             ) == "Email delivery recorded as delivered."

      assert ApprovalComponents.success_message(
               "console.reconcile_email_send",
               not_delivered,
               %{}
             ) == "Email delivery recorded as not delivered."

      refute ApprovalComponents.success_message(
               "console.reconcile_email_send",
               delivered,
               %{}
             ) =~ "private subject"
    end

    test "uses payload-free completion copy for a CardDAV addition" do
      payload = %{
        "contact" => "private contact canary",
        "vcard" => "private vcard canary"
      }

      message =
        ApprovalComponents.success_message(
          "console.add_contact_messaging_endpoint",
          payload,
          %{"updated" => true, "already_present" => false, "addition_count" => 2}
        )

      assert message == "2 CardDAV contact points added."
      refute message =~ "private contact canary"
      refute message =~ "private vcard canary"

      assert ApprovalComponents.success_message(
               "console.add_contact_messaging_endpoint",
               payload,
               %{"updated" => false, "already_present" => true, "addition_count" => 0}
             ) == "That messaging contact point was already present in CardDAV."
    end

    test "summarizes a complete plural CardDAV update by locator-free counts" do
      payload = contact_batch_payload()

      assert ApprovalComponents.success_notice(
               "console.add_contact_messaging_endpoints",
               payload,
               %{
                 "updated_contact_count" => 2,
                 "identity_count" => 4,
                 "addition_count" => 3
               }
             ) ==
               {:info,
                "2 of 3 CardDAV contacts updated; 1 was already present. 3 messaging contact points added from 4 linked identities."}

      message =
        ApprovalComponents.success_message(
          "console.add_contact_messaging_endpoints",
          payload,
          %{
            "updated_contact_count" => 2,
            "identity_count" => 4,
            "addition_count" => 3
          }
        )

      refute message =~ "private-batch-uid"
      refute message =~ "private-batch-href"
      refute message =~ "private-batch-vcard"
    end

    test "never presents partial, uncertain, or malformed plural outcomes as complete" do
      payload = contact_batch_payload()

      assert {:error, partial_message} =
               ApprovalComponents.success_notice(
                 "console.add_contact_messaging_endpoints",
                 payload,
                 :carddav_batch_possibly_partial
               )

      assert partial_message =~ "may be partly applied"
      assert partial_message =~ "Review Contacts before retrying"
      refute partial_message =~ "contacts updated"
      refute partial_message =~ "contact points added"

      assert ApprovalComponents.success_notice(
               "console.add_contact_messaging_endpoints",
               payload,
               :carddav_batch_outcome_uncertain
             ) ==
               {:error,
                "The CardDAV contact update has an uncertain outcome. Review Contacts before retrying."}

      assert {:error, unknown_message} =
               ApprovalComponents.success_notice(
                 "console.add_contact_messaging_endpoints",
                 payload,
                 %{
                   "updated_contact_count" => 1,
                   "identity_count" => 4,
                   "addition_count" => 3
                 }
               )

      assert unknown_message =~ "without a complete confirmed result"
      refute unknown_message =~ "contacts updated"
      refute unknown_message =~ "contact points added"
    end
  end

  defp contact_batch_payload do
    %{
      "identity_count" => 4,
      "contact_count" => 2,
      "addition_count" => 3,
      "identities" => [
        %{
          "identity_id" => 71,
          "contact_uid" => "private-batch-uid-one",
          "network" => "signal"
        },
        %{
          "identity_id" => 72,
          "contact_uid" => "private-batch-uid-one",
          "network" => "whatsapp"
        },
        %{
          "identity_id" => 73,
          "contact_uid" => "private-batch-uid-two",
          "network" => "telegram"
        },
        %{
          "identity_id" => 74,
          "contact_uid" => "private-batch-uid-already-present",
          "network" => "signal"
        }
      ],
      "cards" => [
        %{
          "contact_uid" => "private-batch-uid-one",
          "contact" => "Private name one",
          "identity_ids" => [71, 72],
          "href" => "private-batch-href-one",
          "etag" => "private-batch-etag-one",
          "vcard" => "private-batch-vcard-one",
          "additions" => [
            %{"kind" => "social_profile", "service" => "Signal", "value" => "one"},
            %{"kind" => "social_profile", "service" => "WhatsApp", "value" => "two"}
          ]
        },
        %{
          "contact_uid" => "private-batch-uid-two",
          "contact" => "Private name two",
          "identity_ids" => [73],
          "href" => "private-batch-href-two",
          "etag" => "private-batch-etag-two",
          "vcard" => "private-batch-vcard-two",
          "additions" => [
            %{"kind" => "social_profile", "service" => "Telegram", "value" => "three"}
          ]
        }
      ]
    }
  end
end
