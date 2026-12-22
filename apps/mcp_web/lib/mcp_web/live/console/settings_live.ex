defmodule McpWeb.Console.SettingsLive do
  @moduledoc """
  Settings — encrypted credentials and typed owner configuration. Cataloged
  values are encrypted with AES-256-GCM, applied to the live application config,
  and audited. Secret values remain write-only by default. The stored Beeper
  ingest token is the sole recovery exception: a fresh passkey authorizes one
  short-lived copy to the still-connected originating Settings tab, without
  placing the value in LiveView state or an approval row. Environment sync,
  travel calendars, and local timezone use typed controls; home is resolved and
  stored through the Environment domain instead of treated as a raw string
  override.

  High-impact entries flagged `step_up` (credential destination hosts, global
  timezone, and the global email recipient boundary) are staged through the
  approval gate once a passkey exists. `"import from env"` remains the migration
  path from deployment variables.
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components
  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]

  alias McpWeb.Console.{ApprovalComponents, InlineApproval}

  @inline_approval_tools ~w(console.set_secret console.clear_secret console.reveal_secret)
  @max_calendar_options 100
  @max_calendar_name_bytes 240
  @max_calendar_url_bytes 2_048
  @time_zone_hints ~w(
    Africa/Cairo
    Africa/Johannesburg
    America/Anchorage
    America/Chicago
    America/Denver
    America/Halifax
    America/Los_Angeles
    America/Mexico_City
    America/New_York
    America/Phoenix
    America/Sao_Paulo
    Asia/Dubai
    Asia/Hong_Kong
    Asia/Kolkata
    Asia/Seoul
    Asia/Shanghai
    Asia/Singapore
    Asia/Tokyo
    Australia/Brisbane
    Australia/Melbourne
    Australia/Perth
    Australia/Sydney
    Etc/UTC
    Europe/Amsterdam
    Europe/Berlin
    Europe/Lisbon
    Europe/London
    Europe/Paris
    Europe/Rome
    Europe/Vienna
    Europe/Warsaw
    Pacific/Auckland
    Pacific/Honolulu
  )

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())
    end

    {:ok,
     socket
     |> assign(
       page_title: "Settings",
       owner: Mcp.Auth.Config.owner_username(),
       enabled: Mcp.Secrets.enabled?(),
       home_form: to_form(%{"query" => ""}, as: :home),
       home_candidates: [],
       home_lookup_pending?: false,
       travel_calendar_options: [],
       travel_calendar_selection: effective_travel_calendar_selection(),
       travel_calendars_loaded?: false,
       travel_calendars_loading?: false,
       travel_calendars_feedback: nil,
       todo_calendar_options: [],
       todo_calendars_loaded?: false,
       todo_calendars_loading?: false,
       todo_calendars_feedback: nil,
       settings_approval_queue: [],
       time_zone_hints: @time_zone_hints
     )
     |> InlineApproval.init()
     |> load()}
  end

  defp load(socket) do
    assign(socket,
      groups: Mcp.Secrets.status_groups(),
      environment_home: Mcp.Environment.home_place(),
      passkey_enrolled?: Mcp.Webauthn.enrolled?()
    )
  end

  @impl true
  def handle_info({:inline_approval_ready, id}, socket),
    do: {:noreply, InlineApproval.ready(socket, id)}

  def handle_info({:inline_approval_timeout, id, nonce}, socket),
    do: {:noreply, InlineApproval.timeout(socket, id, nonce, @inline_approval_tools)}

  def handle_info({:resolved, summary}, socket) do
    active_id = socket.assigns.inline_approval && socket.assigns.inline_approval.id
    reveal_delivery = reveal_delivery(summary)
    reveal_for_origin? = is_map(reveal_delivery)

    socket =
      socket
      |> InlineApproval.resolved(summary)
      |> load()
      |> maybe_deliver_reveal(reveal_delivery)

    socket =
      cond do
        reveal_for_origin? ->
          put_flash(
            socket,
            :info,
            "Passkey approved. Copy the token from this Settings tab within 30 seconds."
          )

        active_id && active_id == summary[:id] ->
          socket
          |> put_flash(:info, setting_resolution_message(summary[:status]))
          |> open_next_setting_approval()

        true ->
          socket
      end

    {:noreply, socket}
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, socket}

  @impl true
  def handle_event("reveal_secret", %{"context" => ctx, "key" => key}, socket) do
    socket =
      Mcp.Webauthn.with_enrollment_lock(fn ->
        cond do
          not Mcp.Webauthn.enrolled?() ->
            put_flash(
              socket,
              :error,
              "Enroll a passkey in Security before copying a stored token."
            )

          not is_binary(socket.assigns[:console_session_id]) ->
            put_flash(socket, :error, "Sign in again before copying a stored token.")

          true ->
            stage_secret_reveal(socket, ctx, key)
        end
      end)

    {:noreply, load(socket)}
  end

  def handle_event("reveal_secret", _params, socket) do
    {:noreply, put_flash(socket, :error, "That token cannot be copied.")}
  end

  def handle_event("set_secret", %{"context" => ctx, "key" => key} = params, socket) do
    value =
      params
      |> Map.get("value", [])
      |> normalize_setting_form_value(ctx, key)

    socket =
      case Mcp.Secrets.normalize_value(ctx, key, value) do
        {:ok, normalized} ->
          socket = maybe_assign_travel_calendar_selection(socket, ctx, key, normalized)

          # High-impact settings never rebind inline once a passkey exists.
          # Bootstrap remains possible before the first passkey is enrolled,
          # when there is no authenticator that could approve.
          # The check and effect share the final-enrollment lock so that the first
          # passkey is the exact authority boundary under concurrent requests.
          if Mcp.Secrets.step_up?(ctx, key) do
            Mcp.Webauthn.with_enrollment_lock(fn ->
              if Mcp.Webauthn.enrolled?() do
                stage_secret(socket, ctx, key, normalized)
              else
                apply_secret(socket, ctx, key, normalized)
              end
            end)
          else
            apply_secret(socket, ctx, key, normalized)
          end

        {:error, reason} ->
          put_flash(socket, :error, setting_error(reason))
      end

    {:noreply, load(socket)}
  end

  def handle_event("change_travel_calendars", %{"value" => value}, socket) do
    value = normalize_setting_form_value(value, "environment", "travel_calendars")

    case Mcp.Secrets.normalize_value("environment", "travel_calendars", value) do
      {:ok, selection} ->
        {:noreply, assign(socket, :travel_calendar_selection, selection)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, setting_error(reason))}
    end
  end

  def handle_event("change_travel_calendars", _params, socket), do: {:noreply, socket}

  def handle_event("clear_secret", %{"context" => ctx, "key" => key}, socket) do
    socket =
      if Mcp.Secrets.step_up?(ctx, key) do
        Mcp.Webauthn.with_enrollment_lock(fn ->
          if Mcp.Webauthn.enrolled?() do
            stage_secret_clear(socket, ctx, key)
          else
            apply_secret_clear(socket, ctx, key)
          end
        end)
      else
        apply_secret_clear(socket, ctx, key)
      end

    {:noreply, load(socket)}
  end

  def handle_event("import_env", %{"context" => ctx}, socket) do
    actor = "console:#{socket.assigns.owner}"

    {socket, imported, staged} =
      Mcp.Webauthn.with_enrollment_lock(fn ->
        if Mcp.Webauthn.enrolled?() do
          step_up_imports = Mcp.Secrets.step_up_imports(ctx)
          imported = Mcp.Secrets.import_from_env(ctx, actor)
          {socket, staged} = stage_step_up_imports(socket, step_up_imports, actor)
          {socket, imported, staged}
        else
          {socket, Mcp.Secrets.import_from_env(ctx, actor, include_step_up: true), 0}
        end
      end)

    msg = import_message(ctx, imported, staged)

    {:noreply,
     socket
     |> put_flash(:info, msg)
     |> load()
     |> maybe_refresh_travel_calendar_selection(ctx)}
  end

  def handle_event("close_inline_approval", _params, socket) do
    {:noreply, socket |> InlineApproval.close() |> open_next_setting_approval()}
  end

  def handle_event("discard_inline_approval", %{"id" => id}, socket) do
    case InlineApproval.discard(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, "Setting change discarded.")
         |> open_next_setting_approval()}

      {:error, _reason, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "That setting request is no longer pending.")
         |> open_next_setting_approval()}
    end
  end

  def handle_event("inline_approval_begin", %{"id" => id}, socket) do
    case InlineApproval.begin(socket, id, @inline_approval_tools) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, :review_required, socket} ->
        {:noreply, socket}

      {:error, :expired, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "That setting approval expired. Submit the change again.")
         |> open_next_setting_approval()}

      {:error, reason, socket} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Setting approval could not start — #{InlineApproval.reason_text(reason)}."
         )
         |> open_next_setting_approval()}
    end
  end

  def handle_event("inline_approval_complete", params, socket) do
    case InlineApproval.complete(socket, params, @inline_approval_tools) do
      {:ok, socket, approval, outcome} ->
        {level, message} =
          ApprovalComponents.success_notice(approval.tool, approval.payload, outcome)

        {:noreply,
         socket
         |> load()
         |> put_flash(level, message)
         |> open_next_setting_approval()}

      {:retry, socket} ->
        {:noreply, socket}

      {:resolved_elsewhere, socket, status} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, setting_resolution_message(status))
         |> open_next_setting_approval()}

      {:terminal_error, socket, :setting_changed} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "The setting changed after review. Nothing was applied; submit it again."
         )
         |> open_next_setting_approval()}

      {:terminal_error, socket, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Setting approval failed — #{InlineApproval.reason_text(reason)}. Nothing was applied."
         )
         |> open_next_setting_approval()}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @inline_approval_tools)}
  end

  def handle_event(
        "discover_travel_calendars",
        _params,
        %{assigns: %{travel_calendars_loading?: true}} = socket
      ) do
    {:noreply, socket}
  end

  def handle_event("discover_travel_calendars", _params, socket) do
    loader =
      Application.get_env(:mcp, :settings_calendar_loader, &Mcp.Caldav.list_calendars/0)

    {:noreply,
     socket
     |> assign(
       travel_calendars_loading?: true,
       travel_calendars_feedback:
         calendar_discovery_feedback(:loading, "Loading CalDAV event calendars…")
     )
     |> start_async(:travel_calendars, fn -> loader.() end)}
  end

  def handle_event(
        "discover_todo_calendars",
        _params,
        %{assigns: %{todo_calendars_loading?: true}} = socket
      ) do
    {:noreply, socket}
  end

  def handle_event("discover_todo_calendars", _params, socket) do
    loader =
      Application.get_env(
        :mcp,
        :settings_todo_calendar_loader,
        &Mcp.Caldav.list_todo_calendars/0
      )

    {:noreply,
     socket
     |> assign(
       todo_calendars_loading?: true,
       todo_calendars_feedback:
         calendar_discovery_feedback(:loading, "Loading CalDAV task calendars…")
     )
     |> start_async(:todo_calendars, fn -> loader.() end)}
  end

  def handle_event(
        "preview_environment_home",
        %{"home" => %{"query" => _query}},
        %{assigns: %{home_lookup_pending?: true}} = socket
      ) do
    {:noreply, socket}
  end

  def handle_event("preview_environment_home", %{"home" => %{"query" => query}}, socket)
      when is_binary(query) do
    if byte_size(query) <= 800 and String.valid?(query) do
      preview_environment_home(socket, String.trim(query))
    else
      {:noreply, put_flash(socket, :error, "Enter a valid city or place to resolve.")}
    end
  end

  def handle_event("preview_environment_home", _params, socket) do
    {:noreply, put_flash(socket, :error, "Enter a city or place to resolve.")}
  end

  def handle_event("set_environment_home", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         {:ok, candidate} <- Enum.fetch(socket.assigns.home_candidates, index) do
      setter =
        Application.get_env(
          :mcp,
          :settings_home_setter,
          &Mcp.Environment.Home.set/2
        )

      case setter.(candidate, actor: "console:#{socket.assigns.owner}") do
        {:ok, result} ->
          {flash_level, message} = home_update_flash(result)

          {:noreply,
           socket
           |> assign(
             home_candidates: [],
             home_form: to_form(%{"query" => ""}, as: :home)
           )
           |> put_flash(flash_level, message)
           |> load()}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Could not update home: #{setting_error(reason)}")}

        _invalid_result ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "Home was not updated because the setter response was invalid."
           )}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "That home candidate is no longer available.")}
    end
  end

  def handle_event("set_environment_home", _params, socket) do
    {:noreply, put_flash(socket, :error, "That home candidate is no longer available.")}
  end

  @impl true
  def handle_async(:travel_calendars, {:ok, {:ok, calendars}}, socket)
      when is_list(calendars) do
    names =
      calendars
      |> Enum.take(@max_calendar_options)
      |> Enum.flat_map(fn
        %{"name" => name} -> calendar_name(name)
        %{name: name} -> calendar_name(name)
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.take(@max_calendar_options)

    {:noreply,
     socket
     |> assign(
       travel_calendar_options: names,
       travel_calendars_loaded?: true,
       travel_calendars_loading?: false,
       travel_calendars_feedback:
         loaded_calendar_feedback(
           names,
           loaded_calendar_message(length(names), "event"),
           "CalDAV reported no VEVENT-capable calendars."
         )
     )}
  end

  def handle_async(:travel_calendars, {:ok, {:error, _reason}}, socket) do
    {:noreply,
     socket
     |> assign(
       travel_calendars_loading?: false,
       travel_calendars_feedback:
         calendar_discovery_feedback(
           :error,
           "Could not load CalDAV calendars. Check the CalDAV settings and try again."
         )
     )}
  end

  def handle_async(:travel_calendars, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(
       travel_calendars_loading?: false,
       travel_calendars_feedback:
         calendar_discovery_feedback(:error, "Could not load CalDAV calendars.")
     )}
  end

  def handle_async(:travel_calendars, {:ok, _invalid_result}, socket) do
    {:noreply,
     socket
     |> assign(
       travel_calendars_loading?: false,
       travel_calendars_feedback:
         calendar_discovery_feedback(:error, "CalDAV returned an invalid calendar list.")
     )}
  end

  def handle_async(:todo_calendars, {:ok, {:ok, calendars}}, socket)
      when is_list(calendars) do
    options =
      calendars
      |> Enum.take(@max_calendar_options)
      |> Enum.flat_map(&todo_calendar_option/1)
      |> Enum.uniq_by(& &1.value)
      |> Enum.sort_by(&{String.downcase(&1.label), &1.value})
      |> Enum.take(@max_calendar_options)

    {:noreply,
     socket
     |> assign(
       todo_calendar_options: options,
       todo_calendars_loaded?: true,
       todo_calendars_loading?: false,
       todo_calendars_feedback:
         loaded_calendar_feedback(
           options,
           loaded_calendar_message(length(options), "task"),
           "CalDAV reported no VTODO-capable calendars."
         )
     )}
  end

  def handle_async(:todo_calendars, {:ok, {:error, _reason}}, socket) do
    {:noreply,
     socket
     |> assign(
       todo_calendars_loading?: false,
       todo_calendars_feedback:
         calendar_discovery_feedback(
           :error,
           "Could not load CalDAV task calendars. Check the CalDAV settings and try again."
         )
     )}
  end

  def handle_async(:todo_calendars, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(
       todo_calendars_loading?: false,
       todo_calendars_feedback:
         calendar_discovery_feedback(:error, "Could not load CalDAV task calendars.")
     )}
  end

  def handle_async(:todo_calendars, {:ok, _invalid_result}, socket) do
    {:noreply,
     socket
     |> assign(
       todo_calendars_loading?: false,
       todo_calendars_feedback:
         calendar_discovery_feedback(
           :error,
           "CalDAV returned an invalid task-calendar list."
         )
     )}
  end

  def handle_async(
        :environment_home_preview,
        {:ok, {:ok, %{candidates: candidates}}},
        socket
      )
      when is_list(candidates) and candidates != [] do
    candidates =
      candidates
      |> Enum.take(5)
      |> Enum.filter(&match?(%Mcp.Environment.Home.Candidate{}, &1))

    if candidates == [] do
      invalid_home_preview(socket)
    else
      {:noreply,
       socket
       |> assign(home_lookup_pending?: false, home_candidates: candidates)
       |> put_flash(:info, "Choose the intended canonical home place.")}
    end
  end

  def handle_async(:environment_home_preview, {:ok, {:ok, %{candidates: []}}}, socket) do
    {:noreply,
     socket
     |> assign(home_lookup_pending?: false, home_candidates: [])
     |> put_flash(:error, "No matching home place was found.")}
  end

  def handle_async(:environment_home_preview, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(home_lookup_pending?: false, home_candidates: [])
     |> put_flash(:error, "Could not resolve that home place: #{setting_error(reason)}")}
  end

  def handle_async(:environment_home_preview, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(home_lookup_pending?: false, home_candidates: [])
     |> put_flash(:error, "Could not resolve that home place.")}
  end

  def handle_async(:environment_home_preview, {:ok, _invalid_result}, socket) do
    invalid_home_preview(socket)
  end

  defp invalid_home_preview(socket) do
    {:noreply,
     socket
     |> assign(home_lookup_pending?: false, home_candidates: [])
     |> put_flash(:error, "The home resolver returned an invalid response.")}
  end

  defp preview_environment_home(socket, "") do
    {:noreply, put_flash(socket, :error, "Enter a city or place to resolve.")}
  end

  defp preview_environment_home(socket, query) do
    preview =
      Application.get_env(
        :mcp,
        :settings_home_preview,
        &Mcp.Environment.Home.preview/1
      )

    {:noreply,
     socket
     |> assign(home_lookup_pending?: true, home_candidates: [])
     |> start_async(:environment_home_preview, fn -> preview.(query) end)}
  end

  defp stage_secret(socket, ctx, key, value) do
    socket = assign(socket, :settings_approval_queue, [])
    owner = "console:#{socket.assigns.owner}"
    entry = Enum.find(Mcp.Secrets.catalog(), &(&1.context == ctx and &1.key == key))

    case Mcp.Secrets.mutation_revision(ctx, key) do
      {:ok, expected_revision} ->
        effect = %{
          "context" => ctx,
          "key" => key,
          "value" => value,
          "label" => entry.label,
          "expected_revision" => expected_revision,
          "created_by" => owner
        }

        {:ok, socket, _row, _disposition} =
          InlineApproval.stage(socket, "console.set_secret", effect, @inline_approval_tools,
            open?: ApprovalComponents.inline_approval?("console.set_secret", effect),
            return_focus: "#save-#{ctx}-#{key}",
            fallback_focus: "#save-#{ctx}-#{key}"
          )

        socket

      {:error, reason} ->
        put_flash(socket, :error, "Could not stage #{ctx}.#{key}: #{setting_error(reason)}")
    end
  end

  defp stage_secret_reveal(socket, ctx, key) do
    owner = "console:#{socket.assigns.owner}"

    with {:ok, plan} <- Mcp.Secrets.reveal_plan(ctx, key) do
      effect = %{
        "context" => ctx,
        "key" => key,
        "label" => plan.label,
        "expected_revision" => plan.expected_revision,
        "created_by" => owner
      }

      {:ok, row} =
        Mcp.Approvals.stage("console.reveal_secret", effect,
          connection_id: "console",
          principal: owner,
          ttl: Mcp.Security.SecretRevealGrants.prepared_ttl_seconds()
        )

      case Mcp.Security.SecretRevealGrants.prepare(
             row.id,
             socket.assigns.console_session_id,
             ctx,
             key,
             plan.expected_revision,
             self()
           ) do
        :ok ->
          InlineApproval.open(socket, row, @inline_approval_tools,
            return_focus: "#reveal-#{ctx}-#{key}",
            fallback_focus: "#reveal-#{ctx}-#{key}"
          )

        {:error, reason} ->
          _ = Mcp.Approvals.deny(row.id, principal: owner)
          put_flash(socket, :error, secret_reveal_error(reason))
      end
    else
      {:error, reason} ->
        put_flash(socket, :error, secret_reveal_error(reason))
    end
  end

  defp maybe_deliver_reveal(socket, %{
         request_id: request_id,
         redemption_capability: redemption_capability
       }) do
    push_event(socket, "settings-secret-reveal-authorized", %{
      target_id: "secret-reveal-beeper-ingest_token",
      request_id: request_id,
      redemption_capability: redemption_capability,
      expires_in_ms: Mcp.Security.SecretRevealGrants.authorized_ttl_seconds() * 1_000
    })
  end

  defp maybe_deliver_reveal(socket, nil), do: socket

  defp reveal_delivery(%{
         id: request_id,
         tool: "console.reveal_secret",
         status: "executed",
         execution_ok: true
       }) do
    case Mcp.Security.SecretRevealGrants.claim_delivery(request_id) do
      {:ok, redemption_capability} ->
        %{
          request_id: request_id,
          redemption_capability: redemption_capability
        }

      {:error, _reason} ->
        nil
    end
  end

  defp reveal_delivery(_summary), do: nil

  defp stage_secret_clear(socket, ctx, key) do
    socket = assign(socket, :settings_approval_queue, [])
    owner = "console:#{socket.assigns.owner}"
    entry = Enum.find(Mcp.Secrets.catalog(), &(&1.context == ctx and &1.key == key))

    case Mcp.Secrets.clear_plan(ctx, key) do
      {:ok, plan} ->
        effect = %{
          "context" => ctx,
          "key" => key,
          "label" => entry.label,
          "fallback" => plan.fallback,
          "expected_revision" => plan.expected_revision,
          "created_by" => owner
        }

        {:ok, socket, _row, _disposition} =
          InlineApproval.stage(socket, "console.clear_secret", effect, @inline_approval_tools,
            open?: ApprovalComponents.inline_approval?("console.clear_secret", effect),
            return_focus: "#clear-#{ctx}-#{key}",
            fallback_focus: "#save-#{ctx}-#{key}"
          )

        socket

      {:error, reason} ->
        put_flash(socket, :error, "Could not stage the clear: #{setting_error(reason)}")
    end
  end

  defp apply_secret(socket, ctx, key, value) do
    case Mcp.Secrets.put(ctx, key, value, "console:#{socket.assigns.owner}") do
      :ok -> put_flash(socket, :info, "#{ctx}.#{key} saved (encrypted) and applied.")
      {:error, :empty} -> put_flash(socket, :error, "Enter a value first.")
      {:error, :no_key} -> put_flash(socket, :error, "Secrets store is locked (no master key).")
      {:error, reason} -> put_flash(socket, :error, setting_error(reason))
    end
  end

  defp apply_secret_clear(socket, ctx, key) do
    case Mcp.Secrets.delete(ctx, key, "console:#{socket.assigns.owner}") do
      :ok ->
        socket
        |> maybe_refresh_travel_calendar_selection(ctx, key)
        |> put_flash(:info, "#{ctx}.#{key} cleared — reverted to its env/default value.")

      {:error, reason} ->
        put_flash(socket, :error, "Could not clear #{ctx}.#{key}: #{setting_error(reason)}")
    end
  end

  defp stage_step_up_imports(socket, imports, actor) do
    approvals =
      Enum.map(imports, fn import ->
        effect = %{
          "context" => import.context,
          "key" => import.key,
          "value" => import.value,
          "label" => import.label,
          "expected_revision" => import.expected_revision,
          "created_by" => actor
        }

        {:ok, row, _disposition} =
          Mcp.Approvals.stage_once("console.set_secret", effect,
            connection_id: "console",
            principal: actor
          )

        %{
          id: row.id,
          return_focus: "#import-#{import.context}-env",
          fallback_focus: "#import-#{import.context}-env"
        }
      end)

    socket =
      socket
      |> assign(:settings_approval_queue, approvals)
      |> open_next_setting_approval()

    {socket, length(approvals)}
  end

  defp open_next_setting_approval(%{assigns: %{inline_approval: approval}} = socket)
       when not is_nil(approval),
       do: socket

  defp open_next_setting_approval(socket) do
    case socket.assigns.settings_approval_queue do
      [] ->
        socket

      [%{id: id} = queued | rest] ->
        socket = assign(socket, :settings_approval_queue, rest)

        case Mcp.Approvals.get(id) do
          %{status: "pending", tool: tool, origin_connection_id: "console"} = row
          when tool in @inline_approval_tools ->
            InlineApproval.open(socket, row, @inline_approval_tools,
              return_focus: queued.return_focus,
              fallback_focus: queued.fallback_focus
            )

          _ ->
            open_next_setting_approval(socket)
        end
    end
  end

  defp import_message(ctx, 0, 0) do
    "Nothing to import for #{ctx}/ (already stored, or no env values set)."
  end

  defp import_message(ctx, imported, 0) do
    "Imported #{imported} setting(s) for #{ctx}/ from env. You can now remove them from the environment."
  end

  defp import_message(ctx, imported, staged) do
    "Imported #{imported} setting(s) for #{ctx}/ and staged #{staged} security-sensitive import(s) for passkey approval."
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:settings} path="~/settings" flash={@flash}>
      <.prompt path="~/settings" cmd="secrets ls" />

      <.cmd_note>
        credentials + typed owner configuration, encrypted at rest (AES-256-GCM) · ordinary changes apply
        immediately + are audited · credential destinations and global timezone require a fresh passkey ·
        secrets stay write-only except one fresh-passkey copy of the stored Beeper bridge token · deployment
        environment remains a bootstrap fallback
      </.cmd_note>

      <p :if={!@enabled} class="tc-flash tc-flash-error">
        secrets store is locked — no master key configured (set SECRETS_KEY).
      </p>

      <div class="flex flex-col gap-3">
        <div id="environment-home-setting" class="tc-card">
          <div
            class="flex items-center justify-between flex-wrap gap-2"
            style="padding:12px 20px;background:var(--row);border-bottom:1.5px solid var(--line)"
          >
            <span class="text-[14px] font-extrabold green">environment/home</span>
            <span
              id="environment-home-status"
              class={["tc-pill", if(@environment_home, do: "tc-pill-ok", else: "tc-pill-off")]}
            >
              {if(@environment_home, do: "configured", else: "unset")}
            </span>
          </div>

          <div class="tc-card-pad">
            <div class="mb-3">
              <div class="text-[11px] faint">current canonical home</div>
              <div class="text-[13px] mono" id="environment-home-current">
                {home_label(@environment_home)}
              </div>
            </div>

            <.form
              for={@home_form}
              id="environment-home-preview-form"
              phx-submit="preview_environment_home"
              class="tc-settings-home-form"
            >
              <label class="tc-label-strong tc-settings-home-label" for="environment-home-query">
                Resolve a new city or place
              </label>
              <div class="tc-settings-home-control">
                <div class="tc-settings-home-field">
                  <.input
                    field={@home_form[:query]}
                    id="environment-home-query"
                    type="text"
                    class="tc-input strong tc-setting-value"
                    placeholder="City or place, CC"
                    autocomplete="off"
                    aria-describedby="environment-home-preview-help"
                  />
                </div>
                <button
                  type="submit"
                  id="resolve-environment-home"
                  class="tc-btn tc-btn-primary tc-settings-home-submit"
                  disabled={@home_lookup_pending?}
                >
                  {if @home_lookup_pending?, do: "resolving…", else: "resolve"}
                </button>
              </div>
            </.form>

            <p id="environment-home-preview-help" class="text-[11px] faint mt-2">
              Resolution is preview-only. Choose a canonical match below before the persisted home changes.
            </p>

            <section
              :if={@home_candidates != []}
              id="environment-home-candidate-results"
              class="tc-settings-home-results"
            >
              <div
                id="environment-home-candidates-title"
                class="tc-settings-home-results-title"
                role="status"
                aria-live="polite"
              >
                Choose a canonical match · {length(@home_candidates)} found
              </div>
              <div
                id="environment-home-candidates"
                class="tc-settings-home-candidates"
                role="list"
                aria-labelledby="environment-home-candidates-title"
              >
                <div
                  :for={{candidate, index} <- Enum.with_index(@home_candidates)}
                  id={"environment-home-candidate-#{index}"}
                  class="tc-settings-home-candidate"
                  role="listitem"
                >
                  <div class="tc-settings-home-candidate-copy">
                    <div class="text-[12.5px] font-bold">{candidate_label(candidate)}</div>
                    <div class="text-[10.5px] faint mono">{candidate_detail(candidate)}</div>
                  </div>
                  <button
                    type="button"
                    class="tc-btn tc-btn-sm tc-btn-primary tc-settings-home-candidate-action"
                    phx-click="set_environment_home"
                    phx-value-index={index}
                    aria-label={"Use #{candidate_label(candidate)} as home"}
                    data-confirm={"Use #{candidate_label(candidate)} as the home fallback?"}
                  >
                    use as home
                  </button>
                </div>
              </div>
            </section>
          </div>
        </div>

        <div :for={{ctx, rows} <- @groups} class="tc-card">
          <div
            class="flex items-center justify-between flex-wrap gap-2"
            style="padding:12px 20px;background:var(--row);border-bottom:1.5px solid var(--line)"
          >
            <span class="text-[14px] font-extrabold green">{ctx}/</span>
            <button
              type="button"
              id={"import-#{ctx}-env"}
              phx-click="import_env"
              phx-value-context={ctx}
              class="tc-btn tc-btn-sm"
            >
              import from env
            </button>
          </div>

          <div
            :for={r <- rows}
            class="tc-setting-row tc-rowgrid"
          >
            <div>
              <div class="text-[13px] font-bold break-words">{r.label}</div>
              <div class="text-[10.5px] mono faint break-all">{r.env}</div>
            </div>
            <div>
              <span class={["tc-pill", source_pill(r.source)]}>{r.source}</span>
              <div :if={r.updated_at} class="text-[10.5px] faint mt-1">
                set {rel_time(r.updated_at)}
              </div>
            </div>
            <div class="tc-setting-editor">
              <form
                phx-submit="set_secret"
                phx-change={
                  if(setting_control(r) == :travel_calendars,
                    do: "change_travel_calendars"
                  )
                }
                id={"set-#{ctx}-#{r.key}"}
                class="tc-setting-form"
              >
                <input type="hidden" name="context" value={ctx} />
                <input type="hidden" name="key" value={r.key} />
                <input
                  :if={setting_control(r) == :travel_calendars}
                  type="hidden"
                  name="value[]"
                  value=""
                />
                <div class={[
                  "tc-setting-control-row",
                  setting_control(r) in [:todo_calendar, :travel_calendars] &&
                    "tc-setting-control-row-discovery"
                ]}>
                  <div
                    :if={
                      (setting_type(r) in [:string, :timezone, :date] or
                         setting_control(r) == :comma_list) and
                        setting_control(r) != :todo_calendar
                    }
                    class="tc-field tc-setting-value"
                    style="border-radius:6px"
                  >
                    <span class="sigil">$</span>
                    <input
                      :if={r.secret}
                      id={"value-#{ctx}-#{r.key}"}
                      type="password"
                      name="value"
                      aria-label={"#{ctx}.#{r.key} value"}
                      aria-describedby={setting_help_ref(ctx, r)}
                      autocomplete="new-password"
                      placeholder={if(r.set, do: "rotate — enter new value", else: "enter value")}
                    />
                    <input
                      :if={!r.secret}
                      id={"value-#{ctx}-#{r.key}"}
                      type="text"
                      name="value"
                      aria-label={"#{ctx}.#{r.key} value"}
                      aria-describedby={setting_help_ref(ctx, r)}
                      value={setting_input_value(r)}
                      list={if(setting_type(r) == :timezone, do: "iana-timezone-hints")}
                      autocomplete="off"
                      spellcheck="false"
                      placeholder={r.env}
                    />
                    <datalist :if={setting_type(r) == :timezone} id="iana-timezone-hints">
                      <option :for={time_zone <- @time_zone_hints} value={time_zone} />
                    </datalist>
                  </div>
                  <select
                    :if={setting_control(r) == :todo_calendar}
                    name="value"
                    aria-label={"#{ctx}.#{r.key} value"}
                    aria-describedby={setting_help_ref(ctx, r)}
                    aria-busy={@todo_calendars_loading?}
                    class="tc-select tc-setting-value"
                  >
                    <option
                      value=""
                      selected={r.value in [nil, ""]}
                      disabled
                    >
                      choose a task calendar
                    </option>
                    <option
                      :for={option <- todo_calendar_choices(r.value, @todo_calendar_options)}
                      value={option.value}
                      selected={option.value == r.value}
                    >
                      {option.label}
                    </option>
                  </select>
                  <button
                    :if={setting_control(r) == :todo_calendar}
                    type="button"
                    id="discover-todos-default-calendar"
                    class="tc-btn tc-btn-sm tc-setting-secondary"
                    phx-click="discover_todo_calendars"
                    disabled={@todo_calendars_loading?}
                    aria-busy={@todo_calendars_loading?}
                    aria-label={
                      if(@todo_calendars_loaded?,
                        do: "Refresh task calendars from CalDAV",
                        else: "Load task calendars from CalDAV"
                      )
                    }
                  >
                    {if @todo_calendars_loading?, do: "loading…", else: "load CalDAV"}
                  </button>
                  <select
                    :if={setting_type(r) == :boolean}
                    name="value"
                    aria-label={"#{ctx}.#{r.key} value"}
                    aria-describedby={setting_help_ref(ctx, r)}
                    class="tc-select tc-setting-value"
                  >
                    <option value="false" selected={r.value == false}>disabled</option>
                    <option value="true" selected={r.value == true}>enabled</option>
                  </select>
                  <fieldset
                    :if={setting_control(r) == :travel_calendars}
                    id="environment-travel-calendar-picker"
                    class="tc-setting-calendar-picker tc-setting-value"
                    aria-describedby={setting_help_ref(ctx, r)}
                    aria-busy={@travel_calendars_loading?}
                  >
                    <legend class="sr-only">Travel calendars</legend>
                    <div
                      id="environment-travel-calendar-selection"
                      class="tc-setting-calendar-picker-status"
                      role="status"
                      aria-live="polite"
                    >
                      {travel_calendar_selection_status(@travel_calendar_selection)}
                    </div>
                    <div class="tc-setting-calendar-options">
                      <div
                        :if={
                          travel_calendar_choices(
                            @travel_calendar_selection,
                            r.value,
                            @travel_calendar_options
                          ) == []
                        }
                        id="environment-travel-calendar-empty"
                        class="tc-setting-calendar-empty"
                      >
                        Load CalDAV to choose travel calendars.
                      </div>
                      <label
                        :for={
                          {calendar, index} <-
                            Enum.with_index(
                              travel_calendar_choices(
                                @travel_calendar_selection,
                                r.value,
                                @travel_calendar_options
                              )
                            )
                        }
                        for={"environment-travel-calendar-#{index}"}
                        class="tc-setting-calendar-option"
                      >
                        <input
                          id={"environment-travel-calendar-#{index}"}
                          type="checkbox"
                          name="value[]"
                          value={calendar}
                          checked={calendar in @travel_calendar_selection}
                          class="tc-check"
                        />
                        <span class="tc-setting-calendar-name">{calendar}</span>
                        <span
                          :if={
                            @travel_calendars_loaded? and calendar in List.wrap(r.value) and
                              calendar not in @travel_calendar_options
                          }
                          class="tc-setting-calendar-stale"
                        >
                          saved · not returned
                        </span>
                      </label>
                    </div>
                  </fieldset>
                  <button
                    :if={setting_control(r) == :travel_calendars}
                    type="button"
                    id="discover-environment-travel-calendars"
                    class="tc-btn tc-btn-sm tc-setting-secondary"
                    phx-click="discover_travel_calendars"
                    disabled={@travel_calendars_loading?}
                    aria-busy={@travel_calendars_loading?}
                    aria-label={
                      if(@travel_calendars_loaded?,
                        do: "Refresh travel calendars from CalDAV",
                        else: "Load travel calendars from CalDAV"
                      )
                    }
                  >
                    <%= cond do %>
                      <% @travel_calendars_loading? -> %>
                        loading…
                      <% @travel_calendars_loaded? -> %>
                        refresh
                      <% true -> %>
                        load CalDAV
                    <% end %>
                  </button>
                  <button
                    id={"save-#{ctx}-#{r.key}"}
                    type="submit"
                    class="tc-btn tc-btn-sm tc-btn-primary tc-setting-submit"
                  >
                    {save_label(r)}
                  </button>
                  <p
                    :if={setting_control(r) == :todo_calendar and @todo_calendars_feedback}
                    id="todos-default-calendar-discovery-status"
                    class={[
                      "tc-setting-discovery-feedback",
                      calendar_discovery_feedback_class(@todo_calendars_feedback)
                    ]}
                    role={calendar_discovery_feedback_role(@todo_calendars_feedback)}
                    aria-live={calendar_discovery_feedback_live(@todo_calendars_feedback)}
                    aria-atomic="true"
                  >
                    {@todo_calendars_feedback.message}
                  </p>
                  <p
                    :if={setting_control(r) == :travel_calendars and @travel_calendars_feedback}
                    id="environment-travel-calendar-discovery-status"
                    class={[
                      "tc-setting-discovery-feedback",
                      calendar_discovery_feedback_class(@travel_calendars_feedback)
                    ]}
                    role={calendar_discovery_feedback_role(@travel_calendars_feedback)}
                    aria-live={calendar_discovery_feedback_live(@travel_calendars_feedback)}
                    aria-atomic="true"
                  >
                    {@travel_calendars_feedback.message}
                  </p>
                </div>
                <p
                  :if={r.help}
                  id={setting_help_id(ctx, r)}
                  class="text-[10.5px] faint"
                >
                  {r.help}
                </p>
              </form>
              <div
                :if={r.source == "store" or r.recoverable}
                id={"actions-#{ctx}-#{r.key}"}
                class="tc-setting-actions"
              >
                <div
                  :if={r.recoverable and r.source == "store"}
                  id={"secret-reveal-#{ctx}-#{r.key}"}
                  phx-hook=".SecretCopyDelivery"
                  phx-update="ignore"
                  class="tc-setting-secret-copy"
                >
                  <button
                    type="button"
                    id={"reveal-#{ctx}-#{r.key}"}
                    class="tc-btn-link tc-setting-secret-copy-trigger"
                    phx-click="reveal_secret"
                    phx-value-context={ctx}
                    phx-value-key={r.key}
                    disabled={!@passkey_enrolled? or is_nil(@console_session_id)}
                    aria-describedby={"secret-reveal-#{ctx}-#{r.key}-status"}
                    data-reveal-trigger
                  >
                    copy stored token · passkey
                  </button>
                  <button
                    type="button"
                    id={"copy-now-#{ctx}-#{r.key}"}
                    class="tc-btn tc-btn-sm tc-btn-primary"
                    aria-describedby={"secret-reveal-#{ctx}-#{r.key}-status"}
                    data-copy-now
                    hidden
                  >
                    copy now
                  </button>
                  <button
                    type="button"
                    id={"dismiss-copy-#{ctx}-#{r.key}"}
                    class="tc-btn-link"
                    data-discard-copy
                    hidden
                  >
                    dismiss copy
                  </button>
                  <span
                    id={"secret-reveal-#{ctx}-#{r.key}-status"}
                    class="tc-setting-secret-copy-status"
                    role="status"
                    aria-live="polite"
                    aria-atomic="true"
                    data-copy-status
                  >
                    <%= cond do %>
                      <% !@passkey_enrolled? -> %>
                        enroll a passkey to copy
                      <% is_nil(@console_session_id) -> %>
                        sign in again to copy
                      <% true -> %>
                        fresh passkey · one copy
                    <% end %>
                  </span>
                  <span class="tc-setting-secret-copy-error" role="alert" data-copy-error hidden></span>
                </div>
                <p
                  :if={r.recoverable and r.source == "env"}
                  id={"secret-reveal-#{ctx}-#{r.key}-env-help"}
                  class="tc-setting-copy-note"
                >
                  import {ctx}/ from env first
                </p>
                <p
                  :if={r.recoverable and r.source not in ["store", "env"]}
                  id={"secret-reveal-#{ctx}-#{r.key}-unset-help"}
                  class="tc-setting-copy-note"
                >
                  set or import before copying
                </p>
                <button
                  :if={r.source == "store"}
                  type="button"
                  id={"clear-#{ctx}-#{r.key}"}
                  class="tc-btn-link tc-btn-link-danger tc-setting-clear"
                  phx-click="clear_secret"
                  phx-value-context={ctx}
                  phx-value-key={r.key}
                  data-confirm={"Clear #{ctx}.#{r.key}? It reverts to the deployment environment or safe default."}
                >
                  clear
                </button>
              </div>
            </div>
          </div>
        </div>
      </div>

      <.inline_approval_dialog
        :if={@inline_approval}
        approval={@inline_approval}
        ready?={@inline_approval_ready?}
        busy?={@inline_approval_busy?}
        error={@inline_approval_error}
        return_focus={@inline_approval_return_focus}
        fallback_focus={@inline_approval_fallback_focus}
      />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".SecretCopyDelivery">
        export default {
          mounted() {
            this.bytes = null
            this.expiryTimer = null
            this.abortController = null
            this.deadlineEpochMs = null
            this.deadlineMonotonicMs = null
            this.copying = false
            this.generation = 0
            this.revealButton = this.el.querySelector("[data-reveal-trigger]")
            this.copyButton = this.el.querySelector("[data-copy-now]")
            this.discardButton = this.el.querySelector("[data-discard-copy]")
            this.status = this.el.querySelector("[data-copy-status]")
            this.error = this.el.querySelector("[data-copy-error]")

            this.monotonicNow = () => {
              const value = window.performance?.now?.()
              return Number.isFinite(value) ? value : null
            }

            this.wipe = () => {
              if (this.expiryTimer) window.clearTimeout(this.expiryTimer)
              this.expiryTimer = null
              if (this.bytes) this.bytes.fill(0)
              this.bytes = null
              this.deadlineEpochMs = null
              this.deadlineMonotonicMs = null
              this.copying = false
              this.copyButton.disabled = false
              this.copyButton.removeAttribute("aria-disabled")
              this.discardButton.disabled = false
              this.generation += 1
            }

            this.copyControlFocused = () =>
              document.activeElement === this.copyButton ||
              document.activeElement === this.discardButton

            this.resetControls = (message, restoreFocus = false) => {
              this.copyButton.hidden = true
              this.copyButton.disabled = false
              this.copyButton.removeAttribute("aria-disabled")
              this.discardButton.hidden = true
              this.discardButton.disabled = false
              this.revealButton.hidden = false
              this.status.textContent = message

              if (restoreFocus) {
                window.requestAnimationFrame(() => {
                  if (
                    this.revealButton.isConnected &&
                    !this.revealButton.hidden &&
                    !this.revealButton.disabled
                  ) {
                    this.revealButton.focus()
                  }
                })
              }
            }

            this.clearDelivery = (message, restoreFocus = false) => {
              this.abortController?.abort()
              this.abortController = null
              this.wipe()
              this.resetControls(message, restoreFocus)
              this.error.textContent = ""
              this.error.hidden = true
            }

            this.fail = (message) => {
              const restoreFocus = this.copyControlFocused()
              this.wipe()
              this.resetControls("start a fresh passkey copy", restoreFocus)
              this.error.textContent = message
              this.error.hidden = false
            }

            this.expire = () => {
              const restoreFocus = this.copyControlFocused()
              this.wipe()
              this.resetControls("copy expired · use a fresh passkey", restoreFocus)
              this.error.hidden = true
            }

            this.ensureFresh = () => {
              if (!this.bytes) return false

              const monotonicNow = this.monotonicNow()
              const expired =
                (this.deadlineEpochMs !== null && Date.now() >= this.deadlineEpochMs) ||
                (this.deadlineMonotonicMs !== null &&
                  monotonicNow !== null &&
                  monotonicNow >= this.deadlineMonotonicMs)

              if (expired) {
                this.expire()
                return false
              }

              return true
            }

            this.redeem = async (detail) => {
              this.abortController?.abort()
              this.wipe()
              const generation = this.generation
              this.error.hidden = true
              this.status.textContent = "retrieving one-time copy…"

              const csrf = document.querySelector("meta[name='csrf-token']")?.content
              if (!csrf || typeof detail.redemption_capability !== "string") {
                this.fail("Token copy is unavailable. Reload Settings and try again.")
                return
              }

              const controller = window.AbortController ? new AbortController() : null
              this.abortController = controller
              const body = new URLSearchParams({
                request_id: detail.request_id,
                redemption_capability: detail.redemption_capability,
              })

              try {
                const response = await fetch("/settings/secret-reveal/redeem", {
                  method: "POST",
                  credentials: "same-origin",
                  cache: "no-store",
                  redirect: "error",
                  headers: {
                    "content-type": "application/x-www-form-urlencoded;charset=UTF-8",
                    "x-csrf-token": csrf,
                  },
                  body,
                  signal: controller?.signal,
                })

                if (!response.ok) throw new Error("unavailable")
                const buffer = await response.arrayBuffer()
                if (buffer.byteLength < 32 || buffer.byteLength > 65536) {
                  new Uint8Array(buffer).fill(0)
                  throw new Error("invalid response")
                }
                if (this.generation !== generation) {
                  new Uint8Array(buffer).fill(0)
                  return
                }

                this.bytes = new Uint8Array(buffer)
                this.revealButton.hidden = true
                this.copyButton.hidden = false
                this.discardButton.hidden = false
                this.status.textContent = "approved · copy within 30 seconds"
                this.error.hidden = true
                this.copyButton.focus()

                const requested = Number(detail.expires_in_ms) || 30000
                const ttl = Math.min(Math.max(requested, 1000), 30000)
                const monotonicNow = this.monotonicNow()
                this.deadlineEpochMs = Date.now() + ttl
                this.deadlineMonotonicMs = monotonicNow === null ? null : monotonicNow + ttl
                this.expiryTimer = window.setTimeout(this.expire, ttl)
              } catch (error) {
                if (error?.name !== "AbortError" && this.generation === generation) {
                  this.fail("Token copy is no longer available. Start again.")
                }
              } finally {
                if (this.abortController === controller) this.abortController = null
              }
            }

            this.onCopy = async () => {
              if (!this.ensureFresh() || this.copying) return
              const generation = this.generation
              this.copying = true
              this.copyButton.setAttribute("aria-disabled", "true")
              this.discardButton.disabled = true
              this.discardButton.hidden = true
              this.status.textContent = "copying to clipboard…"
              this.error.hidden = true
              let token = null

              try {
                if (!navigator.clipboard?.writeText) throw new Error("clipboard unavailable")
                token = new TextDecoder("utf-8", {fatal: true}).decode(this.bytes)
                await navigator.clipboard.writeText(token)
                token = null
                if (this.generation !== generation) return
                const restoreFocus = this.copyControlFocused()
                this.wipe()
                this.resetControls(
                  "copied · the clipboard now contains the token",
                  restoreFocus,
                )
              } catch (_error) {
                token = null
                if (this.generation === generation && this.ensureFresh()) {
                  this.status.textContent = "approved · copy within 30 seconds"
                  this.discardButton.disabled = false
                  this.discardButton.hidden = false
                  this.error.textContent = "Clipboard copy failed. Try again before it expires."
                  this.error.hidden = false
                }
              } finally {
                token = null

                if (this.generation === generation) {
                  this.copying = false
                  if (this.bytes) {
                    this.copyButton.disabled = false
                    this.copyButton.removeAttribute("aria-disabled")
                    this.discardButton.disabled = false
                    this.discardButton.hidden = false
                  }
                }
              }
            }

            this.onDiscard = () => {
              if (this.copying) return
              const restoreFocus = this.copyControlFocused()
              this.wipe()
              this.resetControls(
                "copy dismissed · use a fresh passkey to copy again",
                restoreFocus,
              )
              this.error.hidden = true
            }

            this.onPageHide = () => {
              this.clearDelivery("page left · use a fresh passkey")
            }

            this.onResume = () => {
              if (this.bytes) this.ensureFresh()
            }

            this.onVisibilityChange = () => {
              if (document.visibilityState === "visible") this.onResume()
            }

            this.copyButton.addEventListener("click", this.onCopy)
            this.discardButton.addEventListener("click", this.onDiscard)
            window.addEventListener("pagehide", this.onPageHide)
            window.addEventListener("pageshow", this.onResume)
            window.addEventListener("focus", this.onResume)
            document.addEventListener("visibilitychange", this.onVisibilityChange)

            this.handleEvent("settings-secret-reveal-authorized", (detail) => {
              if (
                detail?.target_id === this.el.id &&
                typeof detail.request_id === "string" &&
                typeof detail.redemption_capability === "string"
              ) {
                this.redeem(detail)
              }
            })
          },

          disconnected() {
            const restoreFocus = this.copyControlFocused?.() || false
            this.clearDelivery?.("connection lost · use a fresh passkey", restoreFocus)
          },

          destroyed() {
            this.abortController?.abort()
            this.wipe?.()
            this.copyButton?.removeEventListener("click", this.onCopy)
            this.discardButton?.removeEventListener("click", this.onDiscard)
            window.removeEventListener("pagehide", this.onPageHide)
            window.removeEventListener("pageshow", this.onResume)
            window.removeEventListener("focus", this.onResume)
            document.removeEventListener("visibilitychange", this.onVisibilityChange)
          },
        }
      </script>
    </.console_layout>
    """
  end

  defp source_pill("store"), do: "tc-pill-ok"
  defp source_pill("env"), do: "tc-pill-idle"
  defp source_pill("default"), do: "tc-pill-off"
  defp source_pill(_), do: "tc-pill-off"

  defp setting_type(entry), do: Map.get(entry, :type, :string)
  defp setting_control(entry), do: Map.get(entry, :control, :default)

  defp setting_input_value(%{control: :comma_list, value: value}) when is_list(value),
    do: Enum.join(value, ", ")

  defp setting_input_value(%{value: value}), do: value || ""

  defp setting_help_id(ctx, entry),
    do: entry.help_id || "setting-help-#{ctx}-#{entry.key}"

  defp setting_help_ref(ctx, %{help: help} = entry) when is_binary(help),
    do: setting_help_id(ctx, entry)

  defp setting_help_ref(_ctx, _entry), do: nil

  defp todo_calendar_choices(current, discovered) do
    current_options =
      case calendar_value(current) do
        {:ok, value} -> [%{label: value, value: value}]
        :error -> []
      end

    (current_options ++ discovered)
    |> Enum.uniq_by(& &1.value)
  end

  defp travel_calendar_choices(selection, current, discovered) do
    (List.wrap(selection) ++ List.wrap(current) ++ List.wrap(discovered))
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp travel_calendar_selection_status([]), do: "No calendars selected"
  defp travel_calendar_selection_status([_calendar]), do: "1 calendar selected"

  defp travel_calendar_selection_status(calendars),
    do: "#{length(calendars)} calendars selected"

  defp calendar_discovery_feedback(kind, message), do: %{kind: kind, message: message}

  defp loaded_calendar_feedback([], _loaded_message, empty_message),
    do: calendar_discovery_feedback(:empty, empty_message)

  defp loaded_calendar_feedback(_calendars, loaded_message, _empty_message),
    do: calendar_discovery_feedback(:success, loaded_message)

  defp loaded_calendar_message(1, kind), do: "Loaded 1 CalDAV #{kind} calendar."
  defp loaded_calendar_message(count, kind), do: "Loaded #{count} CalDAV #{kind} calendars."

  defp calendar_discovery_feedback_role(%{kind: :error}), do: "alert"
  defp calendar_discovery_feedback_role(_feedback), do: "status"

  defp calendar_discovery_feedback_live(%{kind: :error}), do: "assertive"
  defp calendar_discovery_feedback_live(_feedback), do: "polite"

  defp calendar_discovery_feedback_class(%{kind: :error}), do: "red"
  defp calendar_discovery_feedback_class(%{kind: :success}), do: "green"
  defp calendar_discovery_feedback_class(_feedback), do: "faint"

  # The hidden empty value keeps an all-unchecked checkbox group present in both
  # change and submit payloads. Remove only that form sentinel before applying
  # the domain's 100-item boundary; non-empty submitted values remain bounded by
  # Mcp.Secrets just like every other mutation path.
  defp normalize_setting_form_value(value, "environment", "travel_calendars")
       when is_list(value),
       do: List.delete(value, "")

  defp normalize_setting_form_value(value, _ctx, _key), do: value

  defp effective_travel_calendar_selection do
    value = Application.get_env(:mcp, :environment_travel_calendars, [])

    case Mcp.Secrets.normalize_value("environment", "travel_calendars", value) do
      {:ok, selection} -> selection
      {:error, _reason} -> []
    end
  end

  defp maybe_assign_travel_calendar_selection(
         socket,
         "environment",
         "travel_calendars",
         selection
       ) do
    assign(socket, :travel_calendar_selection, selection)
  end

  defp maybe_assign_travel_calendar_selection(socket, _ctx, _key, _value), do: socket

  defp maybe_refresh_travel_calendar_selection(socket, "environment"),
    do: assign(socket, :travel_calendar_selection, effective_travel_calendar_selection())

  defp maybe_refresh_travel_calendar_selection(socket, _ctx), do: socket

  defp maybe_refresh_travel_calendar_selection(
         socket,
         "environment",
         "travel_calendars"
       ),
       do: assign(socket, :travel_calendar_selection, effective_travel_calendar_selection())

  defp maybe_refresh_travel_calendar_selection(socket, _ctx, _key), do: socket

  defp calendar_name(name)
       when is_binary(name) and byte_size(name) <= @max_calendar_name_bytes do
    if String.valid?(name) do
      case String.trim(name) do
        "" -> []
        normalized -> [normalized]
      end
    else
      []
    end
  end

  defp calendar_name(_name), do: []

  defp todo_calendar_option(calendar) when is_map(calendar) do
    name = field(calendar, :name)
    url = field(calendar, :url) || field(calendar, :id)

    with {:ok, value} <- calendar_value(url),
         [label] <- calendar_name(name || value) do
      [%{label: label, value: value}]
    else
      _ -> []
    end
  end

  defp todo_calendar_option(_calendar), do: []

  defp calendar_value(value)
       when is_binary(value) and byte_size(value) <= @max_calendar_url_bytes do
    if String.valid?(value) do
      case String.trim(value) do
        "" -> :error
        normalized -> {:ok, normalized}
      end
    else
      :error
    end
  end

  defp calendar_value(_value), do: :error

  defp home_label(nil), do: "not configured"

  defp home_label(home) do
    field(home, :canonical_label) || field(home, :name) || "configured place"
  end

  defp candidate_label(candidate) do
    field(candidate, :canonical_label) || field(candidate, :display_name) ||
      field(candidate, :name) || "unnamed place"
  end

  defp candidate_detail(candidate) do
    [field(candidate, :country_code), field(candidate, :timezone)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join(" · ")
  end

  defp field(value, key) when is_map(value),
    do: Map.get(value, key) || Map.get(value, to_string(key))

  defp field(_value, _key), do: nil

  defp setting_error(reason) when is_binary(reason), do: reason
  defp setting_error({:invalid, reason}) when is_binary(reason), do: reason
  defp setting_error({:invalid_value, reason}) when is_binary(reason), do: reason
  defp setting_error(:empty), do: "Enter a value first."
  defp setting_error(:no_key), do: "Secrets store is locked (no master key)."
  defp setting_error(:unknown_setting), do: "Unknown setting."
  defp setting_error(:invalid_timezone), do: "Enter a valid IANA timezone."
  defp setting_error(:invalid_date), do: "Enter a date as YYYY-MM-DD."
  defp setting_error(:invalid_boolean), do: "Choose enabled or disabled."
  defp setting_error(:invalid_string_list), do: "Enter a valid comma-separated list."
  defp setting_error(:not_found), do: "No matching place was found."
  defp setting_error(:too_long), do: "That value is too long."
  defp setting_error(:setting_changed), do: "The setting changed; review and try again."
  defp setting_error(:not_stored), do: "The stored override no longer exists."
  defp setting_error(_reason), do: "The setting could not be applied."

  defp secret_reveal_error(:not_stored),
    do: "Import or set the Beeper token in encrypted storage before copying it."

  defp secret_reveal_error(:not_recoverable), do: "That credential cannot be copied."

  defp secret_reveal_error(:setting_changed),
    do: "The token changed after review. Start a fresh copy request."

  defp secret_reveal_error(:origin_disconnected),
    do: "The originating Settings tab disconnected. Start a fresh copy request."

  defp secret_reveal_error(_reason),
    do: "The token copy request could not be prepared. Try again."

  defp setting_resolution_message(status) when status in ["denied", "expired"],
    do: "Setting approval closed elsewhere. Nothing changed."

  defp setting_resolution_message("executed"),
    do: "Setting approval completed elsewhere. The effective value was reloaded."

  defp setting_resolution_message(_status),
    do: "Setting approval was resolved elsewhere; the effective value was reloaded."

  defp home_update_flash(%{audit: audit, queue: queue}) when is_map(queue) do
    audit_failed? = match?({:error, _reason}, audit)
    queue_failed? = Enum.any?(Map.values(queue), &match?({:error, _reason}, &1))

    cond do
      audit_failed? and queue_failed? ->
        {:error,
         "Home place was updated, but its audit record failed and one or more refresh jobs were not queued. Review service health immediately."}

      audit_failed? ->
        {:error,
         "Home place was updated, but its audit record failed. Review service health immediately."}

      queue_failed? ->
        {:error,
         "Home place was updated, but one or more refresh jobs were not queued. Scheduled synchronization can retry later."}

      queue == %{location: :queued, weather: :queued} ->
        {:info, "Home place updated; Location and Weather refreshes were queued."}

      queue == %{location: :not_configured, weather: :queued} ->
        {:info,
         "Home place updated; Weather refresh was queued. Location sync is not configured."}

      queue == %{location: :disabled, weather: :disabled} ->
        {:info, "Home place updated. Environment sync remains disabled."}

      true ->
        {:info, "Home place updated."}
    end
  end

  defp home_update_flash(_result) do
    {:error,
     "Home place may have changed, but its completion status was invalid. Reload and verify."}
  end

  defp parse_index(index) when is_binary(index) do
    case Integer.parse(index) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _ -> :error
    end
  end

  defp parse_index(_index), do: :error

  defp save_label(%{secret: false}), do: "save"
  defp save_label(%{set: true}), do: "rotate"
  defp save_label(_), do: "set"
end
