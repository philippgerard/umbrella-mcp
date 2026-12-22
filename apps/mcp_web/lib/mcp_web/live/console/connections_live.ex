defmodule McpWeb.Console.ConnectionsLive do
  @moduledoc """
  Connections & Scopes — ONE list of every client that can call /mcp: OAuth
  clients (interactive pairing, rotating token families) and named service
  tokens (static bearers for non-interactive clients such as agents and cron).
  Both kinds share one card anatomy — identity → scopes → lifecycle actions —
  and the bulk toolbar acts on both (an OAuth removal revokes + must re-pair;
  a service-token removal deletes permanently). Bulk removals (rm selected /
  rm --all) don't execute from the session — they stage a content-bound
  `console.remove_clients` action that the owner approves with a passkey in
  the approvals page; per-row removals stay immediate. Sensitive scope edits
  stage one exact request and open the same row-bound passkey ceremony in place;
  the Approvals page remains the fallback inbox/history. Creating a service
  token lives behind the toolbar's "+ service token" button so the form never
  occupies the page at rest.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components

  @scope_approval_tools ~w(console.set_connection_scopes console.set_service_token_scopes)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())

    {:ok,
     socket
     |> assign(
       page_title: "Connections",
       owner: Mcp.Auth.Config.owner_username(),
       selected: MapSet.new(),
       scopes_supported: Mcp.Auth.Config.scopes_supported(),
       new_token: nil,
       show_token_form: false,
       scope_approvals: %{},
       scope_approval: nil,
       scope_approval_ready?: false,
       scope_approval_busy?: false,
       scope_approval_error: nil,
       scope_approval_ceremony: nil
     )
     |> reload()
     |> load_scope_approvals()}
  end

  # Grant-time sensitivity is owner judgment centralized in Mcp.Auth.Config —
  # the Tools page badge derives from the same function, so display and
  # enforcement can never disagree.
  defp sensitive_scope?(s), do: Mcp.Auth.Config.sensitive_scope?(s)

  defp scopes_of(connections, cid) do
    case Enum.find(connections, &(&1.client_id == cid)) do
      nil -> []
      c -> c.scopes
    end
  end

  defp normalize_scopes(socket, scopes) do
    allowed = MapSet.new(socket.assigns.scopes_supported)

    scopes
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and MapSet.member?(allowed, &1)))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @impl true
  def handle_info({:new_pending, _summary}, socket) do
    {:noreply, load_scope_approvals(socket)}
  end

  def handle_info({:resolved, _summary}, socket) do
    {:noreply, socket |> reload() |> load_scope_approvals()}
  end

  def handle_info({:scope_approval_ready, id}, socket) do
    case socket.assigns.scope_approval do
      %{id: ^id} -> {:noreply, assign(socket, scope_approval_ready?: true)}
      _ -> {:noreply, socket}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> reload() |> load_scope_approvals()}
  end

  # Selection ids are kind-namespaced ("oauth:<client_id>" / "token:<id>") so
  # one MapSet covers the unified list.
  def handle_event("toggle_select", %{"id" => id}, socket) do
    selected = socket.assigns.selected

    selected =
      if MapSet.member?(selected, id),
        do: MapSet.delete(selected, id),
        else: MapSet.put(selected, id)

    {:noreply, assign(socket, selected: selected)}
  end

  def handle_event("select_all", _params, socket) do
    {:noreply, assign(socket, selected: MapSet.new(socket.assigns.clients, & &1.sel_id))}
  end

  def handle_event("clear_selection", _params, socket) do
    {:noreply, assign(socket, selected: MapSet.new())}
  end

  def handle_event("remove", %{"id" => client_id}, socket) do
    counts = Mcp.Console.delete_connection(client_id)
    Mcp.Approvals.console_audit(socket.assigns.owner, "connection_remove", client_id)

    {:noreply,
     socket
     |> assign(selected: MapSet.delete(socket.assigns.selected, "oauth:" <> client_id))
     |> put_flash(:info, "Removed connection (#{counts.tokens} token(s) revoked).")
     |> reload()}
  end

  # Bulk removals are force-multipliers — one click can sever every client —
  # so BOTH bulk paths (rm selected / rm --all) resolve their target lists and
  # STAGE a content-bound console.remove_clients action for a fresh passkey
  # ceremony in the approvals page: possessing a Console session is not
  # authority to execute. Per-row actions (rm --revoke on one connection,
  # revoke / rm --delete on one token) stay immediate — targeted, visible,
  # confirm-gated; only the bulk force-multipliers gain the ceremony.
  def handle_event("remove_selected", _params, socket) do
    ids = MapSet.to_list(socket.assigns.selected)
    oauth_ids = for "oauth:" <> cid <- ids, do: cid
    token_ids = for "token:" <> tid <- ids, do: String.to_integer(tid)

    if ids == [] do
      {:noreply, put_flash(socket, :error, "Nothing selected.")}
    else
      stage_removal(
        socket,
        Enum.filter(socket.assigns.connections, &(&1.client_id in oauth_ids)),
        Enum.filter(socket.assigns.service_tokens, &(&1.id in token_ids))
      )
    end
  end

  def handle_event("apply_scopes", %{"client_id" => cid} = params, socket) do
    requested = normalize_scopes(socket, params["scopes"])
    current = scopes_of(socket.assigns.connections, cid)
    added = requested -- current
    sensitive_added = Enum.filter(added, &sensitive_scope?/1)
    target_key = "oauth:" <> cid

    case Map.get(socket.assigns.scope_approvals, target_key) do
      %{id: id} ->
        {:noreply,
         socket
         |> open_scope_approval(id)
         |> put_flash(
           :info,
           "This connection already has a scope change awaiting approval. Review or discard it before requesting another."
         )}

      nil when sensitive_added != [] ->
        effect = %{
          "connection_id" => cid,
          "scopes" => requested,
          "added" => added,
          "removed" => current -- requested,
          "previous_scopes" => current,
          "created_by" => "console:#{socket.assigns.owner}"
        }

        {:noreply,
         stage_scope_approval(
           socket,
           "console.set_connection_scopes",
           effect,
           sensitive_added
         )}

      nil ->
        case Mcp.Console.set_connection_scopes_if_current(cid, current, requested) do
          {:ok, %{tokens_updated: n}} ->
            Mcp.Approvals.console_audit(socket.assigns.owner, "connection_scopes_set", cid)

            {:noreply,
             socket
             |> put_flash(
               :info,
               "Scopes updated (#{n} token(s)). The connector picks up the new tools on its next list."
             )
             |> reload()}

          {:error, :drift} ->
            {:noreply,
             socket
             |> reload()
             |> put_flash(
               :error,
               "The connection scopes changed in another tab. Review the refreshed scopes and submit again."
             )}

          {:error, :not_found} ->
            {:noreply,
             socket
             |> reload()
             |> put_flash(:error, "That connection no longer exists.")}
        end
    end
  end

  # "Remove all" = everything currently listed, resolved NOW so the staged
  # effect is content-bound (a client added after staging is untouched).
  def handle_event("remove_all", _params, socket) do
    stage_removal(socket, socket.assigns.connections, socket.assigns.service_tokens)
  end

  # ── service tokens ──────────────────────────────────────────────────────────

  def handle_event("new_token_form", _params, socket),
    do: {:noreply, assign(socket, show_token_form: true)}

  def handle_event("cancel_token_form", _params, socket),
    do: {:noreply, assign(socket, show_token_form: false)}

  # Creation is the same gate as a scope EDIT: the token is minted with only
  # the non-sensitive subset, and any requested sensitive scopes are staged as
  # the exact console.set_service_token_scopes action the edit path uses — an
  # initial grant must never be a passkey bypass.
  def handle_event("create_token", %{"name" => name} = params, socket) do
    requested = normalize_scopes(socket, params["scopes"])
    {sensitive, safe} = Enum.split_with(requested, &sensitive_scope?/1)

    if safe == [] and sensitive != [] do
      {:noreply,
       put_flash(
         socket,
         :error,
         "A token needs at least one non-sensitive scope — #{Enum.join(sensitive, ", ")} can only be added afterwards via a passkey approval."
       )}
    else
      case Mcp.Auth.ServiceTokens.create(name, safe) do
        {:ok, %{id: id, token: token, name: n, scope: scope}} ->
          Mcp.Approvals.console_audit(socket.assigns.owner, "service_token_create", n)

          {:noreply,
           socket
           |> assign(new_token: %{name: n, token: token, scope: scope}, show_token_form: false)
           |> stage_sensitive_token_scopes(id, requested, sensitive)
           |> reload()}

        {:error, msg} ->
          {:noreply, put_flash(socket, :error, "Could not create token: #{msg}")}
      end
    end
  end

  def handle_event("dismiss_token", _params, socket),
    do: {:noreply, assign(socket, new_token: nil)}

  def handle_event("revoke_token", %{"id" => id}, socket) do
    Mcp.Auth.ServiceTokens.revoke(String.to_integer(id))
    Mcp.Approvals.console_audit(socket.assigns.owner, "service_token_revoke", id)

    {:noreply, socket |> put_flash(:info, "Token revoked (denied on its next call).") |> reload()}
  end

  def handle_event("delete_token", %{"id" => id}, socket) do
    Mcp.Auth.ServiceTokens.delete(String.to_integer(id))
    Mcp.Approvals.console_audit(socket.assigns.owner, "service_token_delete", id)

    {:noreply,
     socket
     |> assign(selected: MapSet.delete(socket.assigns.selected, "token:" <> id))
     |> put_flash(:info, "Token deleted.")
     |> reload()}
  end

  # Edit a token's granted scopes — same gate as an OAuth connection: adding an
  # owner-classified sensitive scope is staged for passkey approval; ordinary
  # widenings and de-escalations apply immediately.
  def handle_event("set_token_scopes", %{"token_id" => id} = params, socket) do
    requested = normalize_scopes(socket, params["scopes"])
    current = token_scopes_of(socket.assigns.service_tokens, id)
    added = requested -- current
    sensitive_added = Enum.filter(added, &sensitive_scope?/1)
    target_key = "token:" <> to_string(id)

    case Map.get(socket.assigns.scope_approvals, target_key) do
      %{id: approval_id} ->
        {:noreply,
         socket
         |> open_scope_approval(approval_id)
         |> put_flash(
           :info,
           "This token already has a scope change awaiting approval. Review or discard it before requesting another."
         )}

      nil when requested == [] ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A token needs at least one scope — revoke it instead to disable it."
         )}

      nil when sensitive_added != [] ->
        effect = %{
          "token_id" => id,
          "scopes" => requested,
          "added" => added,
          "removed" => current -- requested,
          "previous_scopes" => current,
          "created_by" => "console:#{socket.assigns.owner}"
        }

        {:noreply,
         stage_scope_approval(
           socket,
           "console.set_service_token_scopes",
           effect,
           sensitive_added
         )}

      nil ->
        case Mcp.Auth.ServiceTokens.set_scopes_if_current(
               String.to_integer(id),
               current,
               requested
             ) do
          {:ok, _scope} ->
            Mcp.Approvals.console_audit(socket.assigns.owner, "service_token_scopes_set", id)

            {:noreply,
             socket
             |> put_flash(:info, "Token scopes updated — effective on its next call.")
             |> reload()}

          {:error, :drift} ->
            {:noreply,
             socket
             |> reload()
             |> put_flash(
               :error,
               "The token scopes changed in another tab. Review the refreshed scopes and submit again."
             )}

          {:error, msg} ->
            {:noreply,
             socket
             |> reload()
             |> put_flash(:error, "Could not update scopes: #{msg}")}
        end
    end
  end

  def handle_event("review_scope_approval", %{"id" => id}, socket) do
    {:noreply, open_scope_approval(socket, id)}
  end

  def handle_event("close_scope_approval", _params, socket) do
    if socket.assigns.scope_approval_busy? do
      {:noreply, socket}
    else
      {:noreply,
       assign(socket,
         scope_approval: nil,
         scope_approval_ready?: false,
         scope_approval_error: nil,
         scope_approval_ceremony: nil
       )}
    end
  end

  def handle_event("discard_scope_approval", %{"id" => id}, socket) do
    case scope_approval_by_id(socket, id) do
      nil ->
        {:noreply,
         socket
         |> load_scope_approvals()
         |> put_flash(:error, "That scope request is no longer pending.")}

      _approval ->
        case Mcp.Approvals.deny(id, principal: "console:#{socket.assigns.owner}") do
          {:ok, _row} ->
            {:noreply,
             socket
             |> assign(
               scope_approval: nil,
               scope_approval_ready?: false,
               scope_approval_busy?: false,
               scope_approval_error: nil,
               scope_approval_ceremony: nil
             )
             |> load_scope_approvals()
             |> put_flash(:info, "Scope change discarded. No scopes were changed.")}

          {:error, _reason} ->
            {:noreply,
             socket
             |> load_scope_approvals()
             |> put_flash(:error, "That scope request is no longer pending.")}
        end
    end
  end

  def handle_event("scope_approve_begin", %{"id" => id}, socket) do
    case socket.assigns.scope_approval do
      %{id: ^id} ->
        cond do
          socket.assigns.scope_approval_busy? ->
            {:noreply, socket}

          not socket.assigns.scope_approval_ready? ->
            {:noreply,
             assign(socket,
               scope_approval_error:
                 "Review the exact change for a moment before using your passkey."
             )}

          true ->
            case Mcp.Approvals.get(id) do
              %{status: "pending"} = row ->
                if row.expires_at <= Mcp.Approvals.now() do
                  Mcp.Approvals.sweep_expired()

                  {:noreply,
                   socket
                   |> assign(
                     scope_approval: nil,
                     scope_approval_ready?: false,
                     scope_approval_busy?: false,
                     scope_approval_error: nil,
                     scope_approval_ceremony: nil
                   )
                   |> load_scope_approvals()
                   |> put_flash(
                     :error,
                     "That scope request expired. Review and apply the change again."
                   )}
                else
                  challenge =
                    Mcp.Webauthn.authentication_challenge(Mcp.Approvals.challenge(row))

                  ceremony = new_scope_approval_ceremony(id)

                  opts =
                    challenge
                    |> Mcp.Webauthn.assertion_options()
                    |> Map.put(:request_id, id)
                    |> Map.put(:ceremony_nonce, ceremony.nonce)

                  {:noreply,
                   socket
                   |> assign(
                     scope_approval_busy?: true,
                     scope_approval_error: nil,
                     scope_approval_ceremony: ceremony
                   )
                   |> push_event("scope-webauthn-get", opts)}
                end

              _ ->
                {:noreply,
                 socket
                 |> load_scope_approvals()
                 |> put_flash(:error, "That scope request is no longer pending.")}
            end
        end

      _ ->
        {:noreply, put_flash(socket, :error, "That scope request is not open here.")}
    end
  end

  def handle_event("scope_approve_complete", params, socket) do
    request_id = params["request_id"]
    ceremony_nonce = params["ceremony_nonce"]

    if current_scope_approval_ceremony?(socket, request_id, ceremony_nonce) do
      approval = socket.assigns.scope_approval
      id = approval.id

      assertion = %{
        credential_id: params["credential_id"],
        authenticator_data: params["authenticator_data"],
        signature: params["signature"],
        client_data_json: params["client_data_json"]
      }

      case Mcp.Approvals.confirm_with_assertion(id, assertion) do
        {:ok, _outcome} ->
          target = scope_approval_target_label(approval, socket.assigns.clients)

          {:noreply,
           socket
           |> assign(
             scope_approval: nil,
             scope_approval_ready?: false,
             scope_approval_busy?: false,
             scope_approval_error: nil,
             scope_approval_ceremony: nil
           )
           |> reload()
           |> load_scope_approvals()
           |> put_flash(:info, "Scopes approved and applied to #{target}.")}

        {:error, :too_fast} ->
          {:noreply,
           socket
           |> assign(
             scope_approval_busy?: false,
             scope_approval_error:
               "Review the exact change for a moment, then try the passkey again.",
             scope_approval_ceremony: nil
           )
           |> schedule_scope_approval_ready(approval)}

        {:error, reason} when reason in [:expired, :not_found] ->
          {:noreply,
           socket
           |> assign(
             scope_approval: nil,
             scope_approval_ready?: false,
             scope_approval_busy?: false,
             scope_approval_error: nil,
             scope_approval_ceremony: nil
           )
           |> load_scope_approvals()
           |> put_flash(
             :error,
             "That scope request expired. Review and apply the change again."
           )}

        {:error, {:not_pending, _status}} ->
          {:noreply,
           socket
           |> assign(
             scope_approval: nil,
             scope_approval_ready?: false,
             scope_approval_busy?: false,
             scope_approval_error: nil,
             scope_approval_ceremony: nil
           )
           |> load_scope_approvals()
           |> put_flash(:error, "That scope request was already resolved.")}

        {:error, reason} ->
          {:noreply,
           assign(socket,
             scope_approval_busy?: false,
             scope_approval_error:
               "Approval failed — #{scope_approval_reason(reason)}. Nothing changed.",
             scope_approval_ceremony: nil
           )}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "scope_approve_error",
        %{"request_id" => request_id, "ceremony_nonce" => ceremony_nonce, "message" => message},
        socket
      )
      when is_binary(message) do
    if current_scope_approval_ceremony?(socket, request_id, ceremony_nonce) do
      {:noreply,
       assign(socket,
         scope_approval_busy?: false,
         scope_approval_error: "Passkey ceremony did not complete — #{message}. Nothing changed.",
         scope_approval_ceremony: nil
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("scope_approve_error", _params, socket), do: {:noreply, socket}

  # Resolve-and-stage for the two bulk removal paths: the effect carries the
  # exact id lists (content-bound) plus human-readable names/counts so the
  # approval card reads meaningfully. Executed by the console.remove_clients
  # clause in Mcp.Approvals.Executor after the passkey ceremony.
  # Creation-time sensitive scopes are staged as the exact console.set_service_token_scopes
  # action the scope-EDIT path uses, so an initial grant can never bypass the passkey gate.
  defp stage_sensitive_token_scopes(socket, _id, _requested, []), do: socket

  defp stage_sensitive_token_scopes(socket, id, requested, sensitive) do
    effect = %{
      "token_id" => "#{id}",
      "scopes" => requested,
      "added" => sensitive,
      "removed" => [],
      "previous_scopes" => requested -- sensitive,
      "created_by" => "console:#{socket.assigns.owner}"
    }

    stage_scope_approval(
      socket,
      "console.set_service_token_scopes",
      effect,
      sensitive,
      "Token created with its safe scopes."
    )
  end

  defp stage_scope_approval(socket, tool, effect, sensitive, prefix \\ nil) do
    target_key = scope_approval_key(tool, effect)

    case Map.get(socket.assigns.scope_approvals, target_key) do
      %{id: id} ->
        socket
        |> open_scope_approval(id)
        |> put_flash(
          :info,
          "A scope change for this client is already awaiting approval — reopened it."
        )

      nil ->
        {:ok, row, disposition} =
          Mcp.Approvals.stage_once(tool, effect,
            connection_id: "console",
            principal: "console:#{socket.assigns.owner}",
            dedupe_fields: scope_approval_dedupe_fields(tool)
          )

        action =
          case disposition do
            :staged -> "Passkey approval required"
            :existing -> "A scope change for this client is already awaiting approval"
          end

        reviewed_sensitive =
          row
          |> Mcp.Approvals.resolved_payload()
          |> Map.get("added", sensitive)

        message =
          [
            prefix,
            "#{action} for #{Enum.join(reviewed_sensitive, ", ")} — review the exact change in the dialog."
          ]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" ")

        socket
        |> load_scope_approvals()
        |> open_scope_approval(row.id)
        |> put_flash(:info, message)
    end
  end

  defp stage_removal(socket, [], []),
    do: {:noreply, put_flash(socket, :error, "Nothing to remove.")}

  defp stage_removal(socket, connections, tokens) do
    effect = %{
      "oauth_client_ids" => Enum.map(connections, & &1.client_id),
      "oauth_client_names" => Enum.map(connections, & &1.client_name),
      "oauth_count" => length(connections),
      "service_token_ids" => Enum.map(tokens, & &1.id),
      "service_token_names" => Enum.map(tokens, & &1.name),
      "token_count" => length(tokens),
      "created_by" => "console:#{socket.assigns.owner}"
    }

    {:ok, _row} =
      Mcp.Approvals.stage("console.remove_clients", effect,
        connection_id: "console",
        principal: "console:#{socket.assigns.owner}"
      )

    {:noreply,
     socket
     |> assign(selected: MapSet.new())
     |> put_flash(
       :info,
       "Removal of #{length(connections)} connection(s) and #{length(tokens)} service token(s) staged — approve it in the approvals page with your passkey."
     )}
  end

  defp token_scopes_of(tokens, id) do
    case Enum.find(tokens, &("#{&1.id}" == to_string(id))) do
      nil -> []
      t -> String.split(t.scope, " ", trim: true)
    end
  end

  defp load_scope_approvals(socket) do
    approvals = Mcp.Approvals.list_pending_with_payload(@scope_approval_tools)

    by_target =
      Enum.reduce(approvals, %{}, fn approval, acc ->
        case scope_approval_key(approval.tool, approval.payload) do
          nil -> acc
          key -> Map.put_new(acc, key, approval)
        end
      end)

    active_id = socket.assigns.scope_approval && socket.assigns.scope_approval.id
    active = active_id && Enum.find(approvals, &(&1.id == active_id))

    socket = assign(socket, scope_approvals: by_target, scope_approval: active)

    if active do
      socket
    else
      assign(socket,
        scope_approval_ready?: false,
        scope_approval_busy?: false,
        scope_approval_error: nil,
        scope_approval_ceremony: nil
      )
    end
  end

  defp open_scope_approval(socket, id) do
    case scope_approval_by_id(socket, id) do
      nil ->
        socket
        |> load_scope_approvals()
        |> put_flash(:error, "That scope request is no longer pending.")

      approval ->
        socket
        |> assign(
          scope_approval: approval,
          scope_approval_busy?: false,
          scope_approval_error: nil,
          scope_approval_ceremony: nil
        )
        |> schedule_scope_approval_ready(approval)
    end
  end

  defp schedule_scope_approval_ready(socket, approval) do
    remaining = Mcp.Approvals.human_review_remaining_ms(approval)

    if connected?(socket) and remaining > 0 do
      Process.send_after(self(), {:scope_approval_ready, approval.id}, remaining)
    end

    assign(socket, scope_approval_ready?: remaining == 0)
  end

  defp scope_approval_by_id(socket, id) do
    current = socket.assigns.scope_approval

    cond do
      current && current.id == id -> current
      true -> Enum.find(Map.values(socket.assigns.scope_approvals), &(&1.id == id))
    end
  end

  defp scope_approval_key("console.set_connection_scopes", %{"connection_id" => id}),
    do: "oauth:" <> to_string(id)

  defp scope_approval_key("console.set_service_token_scopes", %{"token_id" => id}),
    do: "token:" <> to_string(id)

  defp scope_approval_key(_tool, _payload), do: nil

  defp scope_approval_dedupe_fields("console.set_connection_scopes"), do: ["connection_id"]
  defp scope_approval_dedupe_fields("console.set_service_token_scopes"), do: ["token_id"]

  defp new_scope_approval_ceremony(request_id) do
    %{
      request_id: request_id,
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    }
  end

  defp current_scope_approval_ceremony?(socket, request_id, nonce)
       when is_binary(request_id) and is_binary(nonce) do
    socket.assigns.scope_approval_busy? and
      match?(%{id: ^request_id}, socket.assigns.scope_approval) and
      match?(
        %{request_id: ^request_id, nonce: ^nonce},
        socket.assigns.scope_approval_ceremony
      )
  end

  defp current_scope_approval_ceremony?(_socket, _request_id, _nonce), do: false

  defp scope_approval_target_label(approval, clients) do
    key = scope_approval_key(approval.tool, approval.payload)

    case Enum.find(clients, &(&1.sel_id == key)) do
      nil -> key || "client"
      client -> "\"#{client.name}\""
    end
  end

  defp scope_approval_reason(reason) when is_atom(reason),
    do: reason |> to_string() |> String.replace("_", " ")

  defp scope_approval_reason({tag, value}),
    do: "#{scope_approval_reason(tag)}: #{scope_approval_reason(value)}"

  defp scope_approval_reason(reason) when is_binary(reason), do: reason
  defp scope_approval_reason(reason), do: inspect(reason)

  defp scope_target_dom_id(key) do
    String.replace(key || "client", ~r/[^a-zA-Z0-9_-]/, "-")
  end

  defp expired_token?(%{expires_at: nil}), do: false
  defp expired_token?(%{expires_at: exp}), do: exp <= System.system_time(:second)

  # One derived list drives the page: every client that can call /mcp,
  # active first, then by name. sel_id namespaces the shared selection.
  defp reload(socket) do
    connections = Mcp.Console.connections()
    service_tokens = Mcp.Auth.ServiceTokens.list()

    clients =
      Enum.map(connections, fn c ->
        %{
          kind: :oauth,
          sel_id: "oauth:" <> c.client_id,
          name: c.client_name,
          active: c.status == :active,
          data: c
        }
      end) ++
        Enum.map(service_tokens, fn t ->
          %{
            kind: :token,
            sel_id: "token:#{t.id}",
            name: t.name,
            active: !t.revoked and not expired_token?(t),
            data: t
          }
        end)

    assign(socket,
      connections: connections,
      service_tokens: service_tokens,
      clients: Enum.sort_by(clients, fn cl -> {!cl.active, String.downcase(cl.name || "")} end)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:connections} path="~/connections" flash={@flash}>
      <.prompt path="~/connections" cmd="clients ls --all" />

      <.cmd_note>
        {length(@clients)} client(s) — {length(@connections)} oauth · {length(@service_tokens)} service tokens. one scope gate for both. removing an oauth
        connection revokes its tokens (agent must re-pair); a service token can be revoked
        (kept for audit) or deleted.
      </.cmd_note>

      <div class="flex flex-wrap items-center gap-x-3 gap-y-2 mb-4 text-xs">
        <%= if @clients != [] do %>
          <button class="tc-btn tc-btn-sm" phx-click="select_all">select all</button>
          <button
            class="tc-btn tc-btn-sm"
            phx-click="clear_selection"
            disabled={MapSet.size(@selected) == 0}
          >
            clear
          </button>
          <span class="faint">{MapSet.size(@selected)} of {length(@clients)} selected</span>
        <% end %>
        <div class="ml-auto flex flex-wrap items-center gap-2">
          <button
            :if={!@show_token_form}
            class="tc-btn tc-btn-sm tc-btn-primary"
            phx-click="new_token_form"
          >
            + service token
          </button>
          <%= if @clients != [] do %>
            <button
              class="tc-btn tc-btn-sm tc-btn-danger"
              phx-click="remove_selected"
              disabled={MapSet.size(@selected) == 0}
              data-confirm={"Stage removal of the #{MapSet.size(@selected)} selected client(s)? Nothing is removed yet — the staged removal must be approved in the approvals page with your passkey. Once approved, oauth connections are revoked (must re-pair) and service tokens are deleted permanently."}
            >
              rm selected ({MapSet.size(@selected)})
            </button>
            <button
              class="tc-btn tc-btn-sm tc-btn-danger"
              phx-click="remove_all"
              data-confirm={"Stage removal of ALL #{length(@clients)} client(s) — #{length(@connections)} oauth connection(s) (must re-pair) and #{length(@service_tokens)} service token(s) (deleted permanently)? Nothing is removed yet — the staged removal must be approved in the approvals page with your passkey."}
            >
              rm --all
            </button>
          <% end %>
        </div>
      </div>

      <div
        :if={@new_token}
        class="tc-card-strong mb-5"
        style="padding:16px 20px;border-color:var(--green)"
      >
        <div class="text-[13px] font-bold mb-2">
          ✓ token "{@new_token.name}" created — copy it now, it is not shown again
        </div>
        <div
          class="mono text-[12px] break-all p-2 mb-3"
          style="background:var(--surface-2);border:1px solid var(--line);border-radius:6px"
        >
          {@new_token.token}
        </div>
        <div class="flex items-center gap-3 flex-wrap">
          <.scope_chips scopes={String.split(@new_token.scope, " ")} />
          <button
            id="copy-token"
            type="button"
            class="tc-btn tc-btn-sm ml-auto"
            phx-hook=".CopyToken"
            data-token={@new_token.token}
          >
            copy
          </button>
          <button class="tc-btn-link" phx-click="dismiss_token">dismiss</button>
        </div>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyToken">
          export default {
            mounted() {
              this.el.addEventListener("click", async () => {
                try {
                  await navigator.clipboard.writeText(this.el.dataset.token)
                  const prev = this.el.textContent
                  this.el.textContent = "copied"
                  setTimeout(() => { this.el.textContent = prev }, 1200)
                } catch (_e) {}
              })
            }
          }
        </script>
      </div>

      <div :if={@show_token_form} class="tc-card tc-card-pad mb-5">
        <div class="flex items-center justify-between flex-wrap gap-2 mb-2">
          <span class="text-[13px] font-extrabold">new service token</span>
          <button type="button" class="tc-btn tc-btn-sm" phx-click="cancel_token_form">
            cancel
          </button>
        </div>
        <p class="tc-note">
          # a named bearer for non-interactive clients (agents, automations, cron): fixed scope set,
          sent as <span class="mono">Authorization: Bearer &lt;token&gt;</span>
          on /mcp. the token is shown ONCE on creation.
        </p>
        <form id="new-service-token" phx-submit="create_token">
          <label class="flex flex-col gap-1 mb-3 max-w-[280px]">
            <span class="faint text-[11px]">name</span>
            <div class="tc-field" style="border-radius:7px">
              <input type="text" name="name" placeholder="assistant" autocomplete="off" required />
            </div>
          </label>
          <div class="tc-row-head" style="background:transparent;border:0;padding:0 0 8px">
            SCOPES
          </div>
          <.scope_picker scopes={@scopes_supported} class="mb-3" />
          <button type="submit" class="tc-btn tc-btn-sm tc-btn-primary">+ create token</button>
        </form>
      </div>

      <p :if={@clients == []} class="tc-empty">
        ∅ no clients yet — pair an oauth connector or create a service token
      </p>

      <div
        :for={cl <- @clients}
        class={[
          "tc-card-strong mb-4",
          MapSet.member?(@selected, cl.sel_id) && "ring-2 ring-[#1f7a3d]"
        ]}
      >
        <div
          class="flex items-center justify-between flex-wrap gap-3"
          style="padding:16px 20px;border-bottom:1.5px solid var(--line-2);background:var(--row)"
        >
          <div class="flex items-center gap-3 min-w-0">
            <input
              type="checkbox"
              class="tc-check"
              phx-click="toggle_select"
              phx-value-id={cl.sel_id}
              checked={MapSet.member?(@selected, cl.sel_id)}
              aria-label={"Select #{cl.name}"}
            />
            <span
              class="flex items-center justify-center font-extrabold"
              style="width:34px;height:34px;border:1.5px solid var(--ink);border-radius:7px;background:#fff;font-size:15px;flex:none"
            >
              {avatar(cl.name)}
            </span>
            <div class="min-w-0">
              <div class="flex items-center gap-[9px]">
                <span class="text-[16px] font-extrabold">{cl.name}</span>
                <span class="mono faint text-[11px]">[{kind_label(cl.kind)}]</span>
                <span :if={cl.kind == :oauth} class={["tc-pill", status_pill(cl.data.status)]}>
                  ● {cl.data.status}
                </span>
                <span :if={cl.kind == :token} class={["tc-pill", token_status_pill(cl.data)]}>
                  ● {token_status(cl.data)}
                </span>
              </div>
              <div :if={cl.kind == :oauth} class="text-[11px] faint mono truncate">
                {cl.data.client_id}
              </div>
              <div :if={cl.kind == :token} class="text-[11px] faint">
                created <span class="muted">{rel_time(DateTime.to_unix(cl.data.inserted_at))}</span>
                · last used
                <span class="muted">
                  {if cl.data.last_used_at, do: rel_time(cl.data.last_used_at), else: "never"}
                </span>
                <span :if={cl.data.expires_at}>
                  · expires <span class="muted">{rel_time(cl.data.expires_at)}</span>
                </span>
              </div>
            </div>
          </div>
          <div class="flex items-center gap-4">
            <div :if={cl.kind == :oauth} class="text-right text-[13px]">
              <span class="green font-bold">{cl.data.active_tokens} active</span>
              <span class="faint">/ {cl.data.total_tokens}</span>
              <div :if={cl.data.revoked_tokens > 0} class="text-[11px] mt-px" style="color:var(--red)">
                {cl.data.revoked_tokens} revoked
              </div>
            </div>
            <button
              :if={cl.kind == :oauth}
              class="tc-btn tc-btn-sm tc-btn-danger"
              phx-click="remove"
              phx-value-id={cl.data.client_id}
              data-confirm={"Remove connection \"#{cl.name}\"? This revokes its access; it must re-pair to reconnect."}
            >
              rm --revoke
            </button>
            <div :if={cl.kind == :token} class="flex items-center gap-2">
              <button
                :if={!cl.data.revoked}
                class="tc-btn tc-btn-sm"
                phx-click="revoke_token"
                phx-value-id={cl.data.id}
                data-confirm={"Revoke token \"#{cl.name}\"? Clients using it lose access on the next call."}
              >
                revoke
              </button>
              <button
                class="tc-btn tc-btn-sm tc-btn-danger"
                phx-click="delete_token"
                phx-value-id={cl.data.id}
                data-confirm={"Delete token \"#{cl.name}\" permanently?"}
              >
                rm --delete
              </button>
            </div>
          </div>
        </div>

        <div style="padding:18px 20px;border-bottom:1px solid var(--line-3)">
          <div class="tc-row-head" style="background:transparent;border:0;padding:0 0 10px">
            SCOPES <span style="color:var(--line)">// {length(client_scopes(cl))}</span>
          </div>
          <div class="mb-[15px]"><.scope_chips scopes={client_scopes(cl)} /></div>
          <div :if={cl.kind == :oauth} class="flex flex-wrap gap-x-5 gap-y-1 text-[11.5px] faint">
            <span>registered <span class="muted">{abs_time(cl.data.issued_at)}</span></span>
            <span>
              next expiry
              <span style="color:var(--amber)">{rel_time(cl.data.next_access_expiry)}</span>
            </span>
            <span>last token <span class="muted">{rel_time(cl.data.last_issued)}</span></span>
          </div>
        </div>

        <div style="padding:16px 20px;border-bottom:1px solid var(--line-3)">
          <details class="tc-acc">
            <summary
              class="flex flex-wrap items-center gap-2 text-[12.5px] font-bold"
              style="color:var(--ink-2)"
            >
              <span class="tc-caret">▸</span>edit_scopes
              <span class="faint font-normal">grant or revoke this {kind_label(cl.kind)}'s scopes</span>
            </summary>
            <form
              :if={cl.kind == :oauth}
              id={"scopes-#{cl.data.client_id}"}
              phx-submit="apply_scopes"
              class="mt-3"
            >
              <fieldset
                disabled={Map.has_key?(@scope_approvals, cl.sel_id)}
                class="tc-scope-fieldset"
              >
                <input type="hidden" name="client_id" value={cl.data.client_id} />
                <.scope_picker scopes={@scopes_supported} checked={cl.data.scopes} class="mb-3" />
                <div class="flex items-center gap-3 flex-wrap">
                  <button
                    id={"scope-apply-#{scope_target_dom_id(cl.sel_id)}"}
                    type="submit"
                    class="tc-btn tc-btn-sm tc-btn-primary"
                    phx-disable-with="staging approval…"
                  >
                    {if Map.has_key?(@scope_approvals, cl.sel_id),
                      do: "approval pending",
                      else: "apply scopes"}
                  </button>
                  <span class="faint text-[11px]">
                    sensitive additions open a passkey review here; the connector lists new tools on its next refresh
                  </span>
                </div>
              </fieldset>
            </form>
            <form
              :if={cl.kind == :token}
              id={"token-scopes-#{cl.data.id}"}
              phx-submit="set_token_scopes"
              class="mt-3"
            >
              <fieldset
                disabled={Map.has_key?(@scope_approvals, cl.sel_id)}
                class="tc-scope-fieldset"
              >
                <input type="hidden" name="token_id" value={cl.data.id} />
                <.scope_picker
                  scopes={@scopes_supported}
                  checked={String.split(cl.data.scope, " ")}
                  class="mb-3"
                />
                <div class="flex items-center gap-3 flex-wrap">
                  <button
                    id={"scope-apply-#{scope_target_dom_id(cl.sel_id)}"}
                    type="submit"
                    class="tc-btn tc-btn-sm tc-btn-primary"
                    phx-disable-with="staging approval…"
                  >
                    {if Map.has_key?(@scope_approvals, cl.sel_id),
                      do: "approval pending",
                      else: "apply scopes"}
                  </button>
                  <span class="faint text-[11px]">
                    sensitive additions open a passkey review here; approved scopes take effect on the token's next call
                  </span>
                </div>
              </fieldset>
            </form>
            <div
              :if={Map.has_key?(@scope_approvals, cl.sel_id)}
              id={"scope-pending-#{scope_target_dom_id(cl.sel_id)}"}
              class="tc-scope-pending mt-3"
              role="status"
            >
              <div>
                <div class="font-bold">passkey approval pending · nothing has changed yet</div>
                <div class="mt-1 text-[11px]">
                  sensitive addition:
                  <.scope_chips scopes={
                    Map.fetch!(@scope_approvals, cl.sel_id).payload["added"] || []
                  } />
                </div>
              </div>
              <div class="flex flex-wrap items-center gap-2">
                <button
                  id={"scope-review-#{scope_target_dom_id(cl.sel_id)}"}
                  type="button"
                  class="tc-btn tc-btn-sm tc-btn-primary"
                  phx-click="review_scope_approval"
                  phx-value-id={Map.fetch!(@scope_approvals, cl.sel_id).id}
                >
                  review · passkey
                </button>
                <button
                  type="button"
                  class="tc-btn tc-btn-sm tc-btn-danger"
                  phx-click="discard_scope_approval"
                  phx-value-id={Map.fetch!(@scope_approvals, cl.sel_id).id}
                  data-confirm="Discard this pending scope change? No scopes have changed yet."
                >
                  discard request
                </button>
                <.link navigate="/approvals" class="tc-btn-link">open inbox</.link>
              </div>
            </div>
          </details>
        </div>

        <div :if={cl.kind == :oauth and cl.data.tokens != []} style="padding:16px 20px 20px">
          <details class="tc-acc">
            <summary
              class="flex flex-wrap items-center gap-2 text-[12.5px] font-bold"
              style="color:var(--ink-2)"
            >
              <span class="tc-caret">▸</span>token_rotation
              <span class="faint font-normal min-w-0 break-words">
                family {token_family(cl.data)} · {length(cl.data.tokens)} tokens
              </span>
            </summary>
            <div class="tc-timeline mt-3">
              <div :for={t <- cl.data.tokens} class="tc-tl-row">
                <span class="line"></span>
                <span class="dot" style={"background:#{token_dot(t)}"}></span>
                <span class="text-[13px] font-bold" style="width:42px">#{t.id}</span>
                <span class={["tc-pill", token_pill(t)]} style="width:62px;text-align:center">{token_label(
                  t
                )}</span>
                <span class="text-[11.5px] faint" style="width:70px">{length(t.scopes)} scopes</span>
                <span class="text-[11.5px] faint flex-1 min-w-0">
                  access
                  <span class="muted">{token_state(t.revoked, t.access_active, t.access_expires_at)}</span>
                  · refresh
                  <span class="muted">{token_state(t.revoked, t.refresh_active, t.refresh_expires_at)}</span>
                </span>
                <span class="text-[11px]" style="color:var(--ink-5);width:62px;text-align:right">{rel_time(
                  t.issued
                )}</span>
              </div>
            </div>
          </details>
        </div>
      </div>

      <div
        :if={@scope_approval}
        id="scope-approval-dialog"
        class="tc-modal-backdrop"
        role="dialog"
        aria-modal="true"
        aria-labelledby="scope-approval-title"
        aria-describedby="scope-approval-description"
        aria-busy={to_string(@scope_approval_busy?)}
        data-busy={to_string(@scope_approval_busy?)}
        data-return-focus={
          "#scope-review-#{scope_target_dom_id(scope_approval_key(@scope_approval.tool, @scope_approval.payload))}"
        }
        data-fallback-focus={
          "#scope-apply-#{scope_target_dom_id(scope_approval_key(@scope_approval.tool, @scope_approval.payload))}"
        }
        phx-hook=".ScopeApprovalDialog"
      >
        <div class="tc-modal" tabindex="-1" data-dialog-panel>
          <div class="tc-modal-head">
            <div>
              <div class="tc-row-head" style="background:transparent;border:0;padding:0 0 5px">
                SENSITIVE SCOPE CHANGE
              </div>
              <h2 id="scope-approval-title" class="text-[16px] font-extrabold">
                passkey approval required
              </h2>
            </div>
            <span class="tc-pill tc-pill-idle">pending</span>
          </div>

          <div class="tc-modal-body">
            <p id="scope-approval-description" class="tc-note mb-4">
              Review the exact authority change for <strong>{scope_approval_target_label(@scope_approval, @clients)}</strong>.
              Nothing has changed yet; the staged bytes apply only after this request's fresh passkey ceremony.
            </p>

            <div class="tc-scope-review-grid">
              <div class="tc-scope-review-label">current</div>
              <div>
                <.scope_chips scopes={@scope_approval.payload["previous_scopes"] || []} />
              </div>
              <div class="tc-scope-review-label">add</div>
              <div><.scope_chips scopes={@scope_approval.payload["added"] || []} /></div>
              <div
                :if={(@scope_approval.payload["removed"] || []) != []}
                class="tc-scope-review-label"
              >
                remove
              </div>
              <div :if={(@scope_approval.payload["removed"] || []) != []}>
                <.scope_chips scopes={@scope_approval.payload["removed"] || []} />
              </div>
              <div class="tc-scope-review-label">final</div>
              <div><.scope_chips scopes={@scope_approval.payload["scopes"] || []} /></div>
            </div>

            <div
              id="scope-approval-status"
              class="tc-scope-review-status"
              role="status"
              aria-live="polite"
            >
              <%= cond do %>
                <% @scope_approval_busy? -> %>
                  waiting for your passkey… keep this dialog open
                <% @scope_approval_ready? -> %>
                  exact change reviewed · passkey ceremony ready
                <% true -> %>
                  review hold · passkey ready in a moment
              <% end %>
            </div>

            <div
              :if={@scope_approval_error}
              id="scope-approval-error"
              class="tc-scope-review-error"
              role="alert"
            >
              {@scope_approval_error}
            </div>
          </div>

          <div class="tc-modal-actions">
            <button
              id="scope-approval-later"
              type="button"
              class="tc-btn tc-btn-sm"
              phx-click="close_scope_approval"
              disabled={@scope_approval_busy?}
            >
              approve later
            </button>
            <.link :if={!@scope_approval_busy?} navigate="/approvals" class="tc-btn tc-btn-sm">
              open approvals inbox
            </.link>
            <button
              id="scope-approval-cancel"
              type="button"
              class="tc-btn tc-btn-sm tc-btn-danger"
              phx-click="discard_scope_approval"
              phx-value-id={@scope_approval.id}
              disabled={@scope_approval_busy?}
              data-confirm="Discard this pending scope change? No scopes have changed yet."
            >
              discard request
            </button>
            <button
              id="scope-approval-confirm"
              type="button"
              class="tc-btn tc-btn-sm tc-btn-primary"
              phx-click="scope_approve_begin"
              phx-value-id={@scope_approval.id}
              phx-disable-with="waiting for passkey…"
              disabled={!@scope_approval_ready? or @scope_approval_busy?}
            >
              approve now · passkey
            </button>
          </div>
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ScopeApprovalDialog">
        export default {
          mounted() {
            this.isDestroyed = false
            this.abortController = null
            this.previousBodyOverflow = document.body.style.overflow
            document.body.style.overflow = "hidden"
            const toBuf = (s) => {
              s = s.replace(/-/g, "+").replace(/_/g, "/")
              const pad = s.length % 4
              if (pad) s += "=".repeat(4 - pad)
              const bin = atob(s)
              const arr = new Uint8Array(bin.length)
              for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i)
              return arr.buffer
            }
            const toB64 = (buf) => {
              const bytes = new Uint8Array(buf)
              let bin = ""
              for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i])
              return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
            }
            const focusables = () => Array.from(this.el.querySelectorAll(
              "a[href], button:not(:disabled), [tabindex]:not([tabindex='-1'])"
            ))

            this.onKeydown = (event) => {
              event.stopPropagation()
              if (event.key === "Escape") {
                event.preventDefault()
                if (this.el.dataset.busy !== "true") this.pushEvent("close_scope_approval", {})
                return
              }
              if (event.key !== "Tab") return
              const items = focusables()
              if (items.length === 0) {
                event.preventDefault()
                return
              }
              const first = items[0], last = items[items.length - 1]
              const activeIndex = items.indexOf(document.activeElement)
              if (event.shiftKey && (document.activeElement === first || activeIndex === -1)) {
                event.preventDefault(); last.focus()
              } else if (!event.shiftKey && (document.activeElement === last || activeIndex === -1)) {
                event.preventDefault(); first.focus()
              }
            }
            this.el.addEventListener("keydown", this.onKeydown)

            requestAnimationFrame(() => {
              const primary = this.el.querySelector("#scope-approval-confirm:not(:disabled)")
              ;(primary || focusables()[0] || this.el.querySelector("[data-dialog-panel]"))?.focus()
            })

            this.handleEvent("scope-webauthn-get", async (opts) => {
              const request = {
                request_id: opts.request_id,
                ceremony_nonce: opts.ceremony_nonce,
              }
              this.abortController?.abort()
              const controller = window.AbortController ? new AbortController() : null
              this.abortController = controller

              try {
                if (!window.PublicKeyCredential) {
                  this.pushEvent("scope_approve_error", {
                    ...request,
                    message: "This browser has no WebAuthn support",
                  })
                  return
                }
                const pk = {
                  challenge: toBuf(opts.challenge),
                  rpId: opts.rpId,
                  userVerification: opts.userVerification,
                  timeout: opts.timeout,
                  allowCredentials: (opts.allowCredentials || []).map((credential) => ({
                    type: "public-key",
                    id: toBuf(credential.id),
                  })),
                }
                const getOptions = {publicKey: pk}
                if (controller) getOptions.signal = controller.signal
                const credential = await navigator.credentials.get(getOptions)
                this.pushEvent("scope_approve_complete", {
                  ...request,
                  credential_id: toB64(credential.rawId),
                  authenticator_data: toB64(credential.response.authenticatorData),
                  signature: toB64(credential.response.signature),
                  client_data_json: toB64(credential.response.clientDataJSON),
                })
              } catch (error) {
                if (this.isDestroyed && error?.name === "AbortError") return
                this.pushEvent("scope_approve_error", {
                  ...request,
                  message: (error && error.message) || String(error),
                })
              } finally {
                if (this.abortController === controller) this.abortController = null
              }
            })
          },
          destroyed() {
            this.isDestroyed = true
            this.abortController?.abort()
            this.el.removeEventListener("keydown", this.onKeydown)
            document.body.style.overflow = this.previousBodyOverflow
            const selector = this.el.dataset.returnFocus
            const fallback = this.el.dataset.fallbackFocus
            requestAnimationFrame(() => {
              const target = selector && document.querySelector(selector)
              const fallbackTarget = fallback && document.querySelector(fallback)
              ;(target || fallbackTarget)?.focus()
            })
          },
        }
      </script>
    </.console_layout>
    """
  end

  defp avatar(name) do
    case String.trim(name || "") do
      "" -> "?"
      s -> s |> String.first() |> String.upcase()
    end
  end

  defp kind_label(:oauth), do: "oauth"
  defp kind_label(:token), do: "token"

  defp client_scopes(%{kind: :oauth, data: c}), do: c.scopes
  defp client_scopes(%{kind: :token, data: t}), do: String.split(t.scope, " ", trim: true)

  defp token_status(%{revoked: true}), do: "revoked"
  defp token_status(t), do: if(expired_token?(t), do: "expired", else: "active")

  defp token_status_pill(%{revoked: true}), do: "tc-pill-off"
  defp token_status_pill(t), do: if(expired_token?(t), do: "tc-pill-idle", else: "tc-pill-ok")

  defp token_family(%{tokens: [t | _]}), do: t.family_id || "—"
  defp token_family(_), do: "—"

  defp token_state(true, _active, _exp), do: "revoked"
  defp token_state(false, true, exp), do: rel_time(exp)
  defp token_state(false, false, _exp), do: "expired"

  defp token_dot(%{access_active: true, revoked: false}), do: "#1f7a3d"
  defp token_dot(_), do: "#c4bfb0"

  defp token_label(%{revoked: true}), do: "revoked"
  defp token_label(%{access_active: true}), do: "active"
  defp token_label(_), do: "expired"

  defp token_pill(%{revoked: true}), do: "tc-pill-off"
  defp token_pill(%{access_active: true}), do: "tc-pill-ok"
  defp token_pill(_), do: "tc-pill-idle"

  defp status_pill(:active), do: "tc-pill-ok"
  defp status_pill(:idle), do: "tc-pill-idle"
  defp status_pill(_), do: "tc-pill-off"
end
