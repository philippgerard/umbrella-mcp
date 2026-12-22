defmodule Mcp.Approvals.Executor do
  @moduledoc """
  Dispatches an APPROVED, staged action to the context that performs the actual
  side effect (§13.5). Called only from `Mcp.Approvals.confirm_with_assertion/2`
  after a fresh WebAuthn ceremony, with the RESOLVED payload read from the staged
  row. Each executor re-validates drift (e.g. CalDAV If-Match) and returns
  `{:error, :drift}` so the staged bytes are consumed without effect (no silent
  retry; the caller re-stages). The narrow Console secret-recovery path also
  receives trusted server-side execution context; no browser-supplied session
  value is accepted.
  """

  @doc "Pre-consumption checks that may leave a pending row safely retryable."
  def preflight(
        "console.reveal_secret",
        %{
          "context" => context,
          "key" => key,
          "expected_revision" => expected_revision
        },
        %{pending_id: request_id, console_session_id: console_session_id}
      )
      when is_binary(context) and is_binary(key) and is_binary(expected_revision) and
             is_binary(request_id) and is_binary(console_session_id) do
    case Mcp.Security.SecretRevealGrants.preflight(request_id, console_session_id) do
      :ok -> :ok
      _ -> {:error, :reveal_unavailable}
    end
  end

  def preflight("console.reveal_secret", _payload, _context),
    do: {:error, :reveal_unavailable}

  def preflight(_tool, _payload, _context), do: :ok

  @doc "Run an approved effect with trusted Console execution context."
  def run(
        "console.reveal_secret",
        %{
          "context" => context,
          "key" => key,
          "expected_revision" => expected_revision
        },
        %{pending_id: request_id, console_session_id: console_session_id}
      )
      when is_binary(context) and is_binary(key) and is_binary(expected_revision) and
             is_binary(request_id) and is_binary(console_session_id) do
    with {:ok, plan} <- Mcp.Secrets.reveal_plan(context, key),
         true <-
           plan.expected_revision == expected_revision || {:error, :setting_changed},
         {:ok, grant} <-
           Mcp.Security.SecretRevealGrants.authorize(
             request_id,
             console_session_id,
             context,
             key,
             expected_revision
           ) do
      {:ok,
       %{
         "delivery" => "ephemeral",
         "expires_in_seconds" => grant.expires_in_seconds
       }}
    end
  end

  def run("console.reveal_secret", _payload, _context),
    do: {:error, :missing_execution_context}

  def run(tool, payload, _context), do: run(tool, payload)

  @doc "Run the side effect for `tool` with its resolved `payload` map."
  def run("cal.delete_event", %{"href" => href} = payload),
    do: Mcp.Caldav.delete_event(href, payload["etag"])

  def run("cal.update_event", %{"href" => href, "ical" => ical} = payload),
    do: Mcp.Caldav.put_update(href, ical, payload["etag"])

  # Contacts (CardDAV) writes — the href is RE-pinned to the configured base
  # origin inside put_contact/delete_contact BEFORE dialing, and exactly the
  # staged vCard bytes run with the staged If-Match ETag (412 ⇒ {:error, :drift}).
  def run("contacts.update_contact", %{"href" => href, "vcard" => vcard} = payload),
    do: Mcp.Contacts.put_contact(href, payload["etag"], vcard)

  def run("contacts.delete_contact", %{"href" => href} = payload),
    do: Mcp.Contacts.delete_contact(href, payload["etag"])

  # Console-only, nondelegatable CardDAV enrichment after the owner has already
  # confirmed a local CRM identity link. The context revalidates that exact
  # link and its portable identity hints before sending the staged ETag-bound
  # vCard bytes; the returned outcome contains no CardDAV locator or card data.
  def run("console.add_contact_messaging_endpoint", payload) when is_map(payload),
    do: Mcp.Crm.ContactEnrichment.execute(payload)

  def run("console.add_contact_messaging_endpoint", _payload), do: {:error, :missing_precondition}

  def run("console.add_contact_messaging_endpoints", payload) when is_map(payload),
    do: Mcp.Crm.ContactEnrichment.execute_batch(payload)

  def run("console.add_contact_messaging_endpoints", _payload),
    do: {:error, :missing_precondition}

  def run("alpaca.place_stock_order", payload),
    do: Mcp.Alpaca.place_order(payload)

  def run("alpaca.cancel_order", %{"order_id" => id}),
    do: Mcp.Alpaca.cancel_order(id)

  def run("alpaca.close_position", %{"symbol" => symbol} = payload),
    do: Mcp.Alpaca.close_position(symbol, payload)

  # Email send — re-validates the recipient allow-list against the LIVE config and
  # is exactly-once on the client_request_id (§10.3); returns {:error, :drift} if
  # the global boundary narrowed or became malformed since staging so the staged
  # bytes are consumed without a stale send.
  def run("email.send", payload),
    do: Mcp.Email.transmit(payload)

  # Console-only resolution for an SMTP attempt whose transport outcome is
  # indeterminate. The effect contains a complete metadata snapshot and never a
  # message body; execution fails closed on claim drift and never calls SMTP.
  def run(
        "console.reconcile_email_send",
        %{
          "client_request_id" => client_request_id,
          "resolution" => resolution,
          "expected" => expected,
          "created_by" => created_by
        } = payload
      )
      when is_binary(client_request_id) and is_binary(resolution) and is_map(expected) and
             is_binary(created_by),
      do: Mcp.Email.UnknownSendReconciliation.execute_resolution(payload)

  def run("console.reconcile_email_send", _payload), do: {:error, :missing_precondition}

  # Console-only release of the current Beeper writer lease. The staged
  # revision binds the exact lease state the owner reviewed; the CRM context
  # compares it inside the same transaction that releases ownership. The
  # reviewed epoch is a presentation field only and no credential or
  # installation-derived value enters PendingAction.
  def run(
        "console.release_beeper_writer",
        %{
          "expected_revision" => expected_revision,
          "reviewed_writer_epoch" => writer_epoch
        }
      )
      when is_integer(expected_revision) and is_integer(writer_epoch) do
    Mcp.Crm.ChatActivity.expire_writer_lease(expected_revision)
  end

  def run("console.release_beeper_writer", _payload), do: {:error, :missing_precondition}

  # Existing approval receipts retain their original passkey-gated execution.
  def run("todo.sync", payload),
    do: Mcp.Todos.execute_sync_plan(payload)

  # MCP automation writes are bearer-reachable and may ultimately invoke an
  # operator command/webhook/agent. Execute only the exact staged definition;
  # update/delete/fire helpers additionally fail closed on registry drift.
  def run("cron.schedule_create", payload), do: Mcp.Cron.execute_create_effect(payload)
  def run("cron.schedule_update", payload), do: Mcp.Cron.execute_update_effect(payload)
  def run("cron.schedule_delete", payload), do: Mcp.Cron.execute_delete_effect(payload)
  def run("cron.schedule_run_now", payload), do: Mcp.Cron.execute_run_now_effect(payload)

  def run("trigger.create", payload), do: Mcp.Triggers.execute_create_effect(payload)
  def run("trigger.update", payload), do: Mcp.Triggers.execute_update_effect(payload)
  def run("trigger.delete", payload), do: Mcp.Triggers.execute_delete_effect(payload)
  def run("trigger.fire_now", payload), do: Mcp.Triggers.execute_fire_now_effect(payload)

  # Granting a delegated auto-execution policy is itself a passkey-gated action —
  # the standing authority it confers is >= the action it auto-runs (§13.6). One
  # grant may cover several tools across MCPs, each with its OWN constraints +
  # expiry: `grants` is a list of `%{"tool", "constraints", "expires_at"}` sharing
  # the top-level `connection_id`/`created_by`. Each becomes its own
  # per-(connection, tool) policy. A flat `tools` (or single `tool`) with shared
  # top-level constraints is accepted for backward compatibility.
  def run("console.grant_auto_policy", grant) when is_map(grant) do
    base = %{
      "connection_id" => grant["connection_id"],
      "created_by" => grant["created_by"]
    }

    grants =
      cond do
        is_list(grant["grants"]) ->
          grant["grants"]

        is_list(grant["tools"]) ->
          shared = Map.take(grant, ["constraints", "expires_at"])
          Enum.map(grant["tools"], &Map.put(shared, "tool", &1))

        is_binary(grant["tool"]) ->
          [
            grant
            |> Map.take(["tool", "constraints", "expires_at"])
          ]

        true ->
          []
      end

    case grants do
      [] ->
        {:error, :no_tools}

      list ->
        if Enum.all?(list, &is_map/1) do
          # Bounds remain optional, but every supplied dimension must apply to the
          # selected tool. Validate the complete batch before changing any policy,
          # then replace all policies in one repository transaction.
          # The staged top-level identity is authoritative for the whole batch;
          # a nested grant may not redirect standing authority to another client
          # or forge a different creator.
          merged = Enum.map(list, &Map.merge(&1, base))

          case Mcp.Approvals.Policy.create_many(merged) do
            {:ok, policies} ->
              {:ok,
               %{
                 "created" => length(policies),
                 "tools" => Enum.map(merged, & &1["tool"])
               }}

            {:error, _reason} ->
              {:error, :invalid_grant}
          end
        else
          {:error, :invalid_grant}
        end
    end
  end

  def run("console.grant_auto_policy", _grant), do: {:error, :invalid_grant}

  # Widen a connection's granted scopes (Console action, §10.0). Idempotent set;
  # the gate + tools/list derive from the active token scope and refresh carries
  # it forward. Only routed through this passkey gate when the change ADDS a
  # sensitive scope (financial namespaces, diagnostics:read, email:send, mood:*,
  # or a sensitive aggregate) — see ConnectionsLive. Ordinary widenings and
  # de-escalations apply directly without staging, but still compare-and-set.
  def run("console.set_connection_scopes", %{
        "connection_id" => cid,
        "previous_scopes" => previous_scopes,
        "scopes" => scopes
      })
      when is_binary(cid) and is_list(previous_scopes) and is_list(scopes),
      do: Mcp.Console.set_connection_scopes_if_current(cid, previous_scopes, scopes)

  def run("console.set_connection_scopes", _payload), do: {:error, :missing_precondition}

  # Same passkey gate for a SERVICE token whose scope change adds a sensitive
  # scope (financial namespaces, diagnostics:read, email:send, mood:*, or a
  # sensitive aggregate) — see ConnectionsLive. Ordinary widenings and
  # de-escalations apply directly without staging, but still compare-and-set.
  def run("console.set_service_token_scopes", %{
        "token_id" => id,
        "previous_scopes" => previous_scopes,
        "scopes" => scopes
      })
      when is_list(previous_scopes) and is_list(scopes) do
    case Mcp.Auth.ServiceTokens.set_scopes_if_current(to_int(id), previous_scopes, scopes) do
      {:ok, scope} -> {:ok, %{"token_id" => id, "scope" => scope}}
      {:error, msg} -> {:error, msg}
    end
  end

  def run("console.set_service_token_scopes", _payload), do: {:error, :missing_precondition}

  # Bulk client removal (Console action). Destroying access for MANY clients at
  # once is a force-multiplier, so BOTH bulk paths (rm selected / rm --all) stage
  # through this passkey gate — see ConnectionsLive. Per-row removals (one
  # connection, one token) stay immediate there: targeted, visible,
  # confirm-gated. Runs exactly the staged id lists: OAuth clients via
  # `Mcp.Console.delete_connections/1` (revokes their tokens; they must
  # re-pair), service tokens deleted permanently.
  def run("console.remove_clients", payload) when is_map(payload) do
    oauth_ids = List.wrap(payload["oauth_client_ids"])
    token_ids = List.wrap(payload["service_token_ids"])
    actor = payload["created_by"] || "console"

    counts =
      if oauth_ids == [],
        do: %{clients: 0, tokens: 0},
        else: Mcp.Console.delete_connections(oauth_ids)

    Enum.each(token_ids, &Mcp.Auth.ServiceTokens.delete(to_int(&1)))

    if oauth_ids != [] do
      Mcp.Approvals.console_audit(actor, "connection_remove_bulk", "#{counts.clients} clients")
    end

    if token_ids != [] do
      Mcp.Approvals.console_audit(
        actor,
        "service_token_delete_bulk",
        "#{length(token_ids)} tokens"
      )
    end

    {:ok,
     %{
       "clients_removed" => counts.clients,
       "oauth_tokens_revoked" => counts.tokens,
       "service_tokens_deleted" => length(token_ids)
     }}
  end

  # Console Settings step-up: a catalog entry flagged `step_up` either decides
  # WHERE stored credentials are sent (CalDAV/CardDAV server URL, SMTP relay,
  # IMAP host) or changes global semantics (`LOCAL_TZ`, the email recipient
  # boundary). SettingsLive stages the change and exactly the staged JSON value
  # applies here after the passkey ceremony. Mcp.Secrets remains authoritative
  # for catalog membership, type normalization, and revision validation. Only
  # non-secret values route through this gate — passwords never do (their
  # plaintext would sit in the staged row).
  def run(
        "console.set_secret",
        %{
          "context" => ctx,
          "key" => key,
          "value" => value,
          "expected_revision" => expected_revision
        } = payload
      )
      when is_binary(ctx) and is_binary(key) and is_binary(expected_revision) do
    actor = payload["created_by"] || "console"

    case Mcp.Secrets.put_if_revision(ctx, key, value, expected_revision, actor) do
      :ok -> {:ok, %{"saved" => "#{ctx}.#{key}"}}
      {:error, reason} -> {:error, reason}
    end
  end

  def run(
        "console.clear_secret",
        %{
          "context" => ctx,
          "key" => key,
          "fallback" => fallback,
          "expected_revision" => expected_revision
        } = payload
      )
      when is_binary(ctx) and is_binary(key) and is_binary(expected_revision) do
    actor = payload["created_by"] || "console"

    case Mcp.Secrets.delete_if_revision(ctx, key, fallback, expected_revision, actor) do
      :ok -> {:ok, %{"cleared" => "#{ctx}.#{key}"}}
      {:error, reason} -> {:error, reason}
    end
  end

  def run(tool, _payload) when tool in ["console.set_secret", "console.clear_secret"],
    do: {:error, :missing_precondition}

  def run("console.reveal_secret", _payload), do: {:error, :missing_execution_context}

  def run(tool, _payload), do: {:error, {:no_executor, tool}}

  defp to_int(id) when is_integer(id), do: id
  defp to_int(id) when is_binary(id), do: String.to_integer(id)
end
