defmodule McpWeb.Console.AutomationLive do
  @moduledoc """
  Delegated auto-execution policies (owner decision 2026-06-23): authorize a
  trusted connection to run a sensitive tool WITHOUT per-action approval, within
  bounds. Granting is itself passkey-gated — this page STAGES a grant and opens
  an in-place review of that same persisted row; Approve later leaves it in the
  Approval Inbox (the standing authority conferred is >= the action it auto-runs).
  Revoking is instant (no passkey).
  """
  use McpWeb, :live_view
  import McpWeb.Console.Components
  import McpWeb.Console.ApprovalComponents, only: [inline_approval_dialog: 1]

  alias McpWeb.Console.{ApprovalComponents, InlineApproval}

  @approval_tools ["console.grant_auto_policy"]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Mcp.PubSub, Mcp.Approvals.inbox_topic())
    end

    # Grantable tools and every applicable constraint dimension are derived from
    # policy/0. Profiles keep tools in the same context together only when their
    # amount/target capabilities and target guidance are identical.
    catalog = grantable_catalog()

    {:ok,
     socket
     |> assign(
       page_title: "Automation",
       grantable_contexts: catalog.contexts,
       grantable_profiles: catalog.profiles,
       max_horizon_days: Mcp.Approvals.Policy.max_horizon_days(),
       owner: Mcp.Auth.Config.owner_username()
     )
     |> InlineApproval.init()
     |> load()}
  end

  defp grantable_catalog do
    contexts =
      Mcp.Registry.auto_grantable_tools()
      |> Enum.group_by(&context_of/1)
      |> Enum.map(fn {ctx, tools} ->
        profiles =
          tools
          |> Enum.group_by(&policy_profile/1)
          |> Enum.map(fn {_signature, profile_tools} -> build_profile(profile_tools) end)
          |> Enum.sort_by(fn profile -> {-length(profile.tools), hd(profile.tools)} end)
          |> Enum.with_index()
          |> Enum.map(fn {profile, index} ->
            Map.put(profile, :id, if(index == 0, do: ctx, else: "#{ctx}-#{index + 1}"))
          end)

        %{ctx: ctx, profiles: profiles}
      end)
      |> Enum.sort_by(& &1.ctx)

    profiles =
      contexts
      |> Enum.flat_map(& &1.profiles)
      |> Map.new(&{&1.id, &1})

    %{contexts: contexts, profiles: profiles}
  end

  defp policy_profile(tool) do
    policy = Mcp.Registry.policy_for(tool)

    {
      is_function(policy.amount_fn, 1),
      is_function(policy.target_fn, 1),
      policy.target_label,
      policy.target_placeholder,
      policy.target_help,
      policy.target_match
    }
  end

  defp build_profile(tools) do
    tools = Enum.sort(tools)
    policy = tools |> hd() |> Mcp.Registry.policy_for()

    %{
      tools: tools,
      has_amount: is_function(policy.amount_fn, 1),
      has_target: is_function(policy.target_fn, 1),
      target_label: policy.target_label,
      target_placeholder: policy.target_placeholder,
      target_help: policy.target_help
    }
  end

  defp load(socket) do
    conns = Mcp.Console.connections()

    # Grantable identities are OAuth connections PLUS named service tokens —
    # the approval gate keys auto-policies by the caller's connection_id, which
    # for a service token is "service:<name>" (Mcp.Auth.AnubisValidator). This
    # is how a non-interactive caller (an agent runtime, an automation, a
    # scheduled prompt run) gets bounded auto-execution of a sensitive tool.
    identities =
      Enum.map(conns, &%{client_id: &1.client_id, client_name: &1.client_name}) ++
        service_identities()

    names = Map.new(identities, &{&1.client_id, &1.client_name})

    policies =
      Enum.map(Mcp.Approvals.Policy.list(), fn p ->
        %{
          id: p.id,
          connection_id: p.connection_id,
          connection_name: Map.get(names, p.connection_id, "(unknown)"),
          tool: p.tool,
          constraints: Mcp.Approvals.Policy.constraints(p),
          expires_at: p.expires_at,
          created_at: p.created_at,
          authorization_status: Mcp.Approvals.Policy.authorization_status(p)
        }
      end)

    grouped =
      policies
      |> Enum.group_by(&context_of(&1.tool))
      |> Enum.sort_by(&elem(&1, 0))

    assign(socket,
      policies: policies,
      grouped_policies: grouped,
      identities: identities,
      owner: Mcp.Auth.Config.owner_username()
    )
  end

  # Active (non-revoked, unexpired) service tokens as grantable identities,
  # one per name — the identity is the NAME, so it survives token rotation.
  defp service_identities do
    now = System.system_time(:second)

    Mcp.Auth.ServiceTokens.list()
    |> Enum.reject(fn t ->
      t.revoked or (is_integer(t.expires_at) and t.expires_at <= now)
    end)
    |> Enum.map(& &1.name)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&%{client_id: "service:" <> &1, client_name: "#{&1} · service token"})
  end

  defp context_of(name), do: name |> String.split(".") |> hd()
  defp tool_short(name), do: name |> String.split(".") |> List.last()
  defp tool_dom_id(name), do: String.replace(name, [".", "_"], "-")

  defp pol_word(1), do: "policy"
  defp pol_word(_), do: "policies"

  @impl true
  def handle_info({:resolved, summary}, socket) do
    active_id = socket.assigns.inline_approval && socket.assigns.inline_approval.id
    socket = socket |> InlineApproval.resolved(summary) |> load()

    socket =
      if active_id && active_id == summary[:id] do
        put_flash(socket, :info, automation_resolution_message(summary[:status]))
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:new_pending, _summary}, socket), do: {:noreply, socket}

  def handle_info({:inline_approval_ready, id}, socket),
    do: {:noreply, InlineApproval.ready(socket, id)}

  def handle_info({:inline_approval_timeout, id, nonce}, socket),
    do: {:noreply, InlineApproval.timeout(socket, id, nonce, @approval_tools)}

  @impl true
  def handle_event("stage_grant", params, socket) do
    conn = params["connection_id"]
    tools_by_profile = params["tools"] || %{}
    caps_by_profile = params["caps"] || %{}

    cond do
      not valid_connection?(conn, socket.assigns.identities) ->
        {:noreply, put_flash(socket, :error, "Pick a connection and at least one tool.")}

      true ->
        case grants_from_params(
               tools_by_profile,
               caps_by_profile,
               socket.assigns.grantable_profiles,
               conn,
               "console:#{socket.assigns.owner}",
               socket.assigns.max_horizon_days
             ) do
          {:ok, []} ->
            {:noreply, put_flash(socket, :error, "Pick a connection and at least one tool.")}

          {:ok, grants} ->
            effect = %{
              "connection_id" => conn,
              "grants" => grants,
              "created_by" => "console:#{socket.assigns.owner}"
            }

            {:ok, socket, _row, _disposition} =
              InlineApproval.stage(socket, "console.grant_auto_policy", effect, @approval_tools,
                open?: true,
                return_focus: "#automation-grant-submit",
                fallback_focus: "#grant-policy"
              )

            {:noreply, socket}

          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}
        end
    end
  end

  def handle_event("close_inline_approval", _params, socket) do
    {:noreply, InlineApproval.close(socket)}
  end

  def handle_event("discard_inline_approval", %{"id" => id}, socket) do
    case InlineApproval.discard(socket, id, @approval_tools) do
      {:ok, socket} ->
        {:noreply, put_flash(socket, :info, "Automation policy grant discarded.")}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "That automation approval is no longer pending.")}
    end
  end

  def handle_event("inline_approval_begin", %{"id" => id}, socket) do
    case InlineApproval.begin(socket, id, @approval_tools) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, :review_required, socket} ->
        {:noreply, socket}

      {:error, :expired, socket} ->
        {:noreply,
         put_flash(socket, :error, "That automation approval expired. Stage the grant again.")}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "That automation approval is no longer available.")}
    end
  end

  def handle_event("inline_approval_complete", params, socket) do
    case InlineApproval.complete(socket, params, @approval_tools) do
      {:ok, socket, approval, outcome} ->
        {level, message} =
          ApprovalComponents.success_notice(approval.tool, approval.payload, outcome)

        {:noreply, socket |> load() |> put_flash(level, message)}

      {:retry, socket} ->
        {:noreply, socket}

      {:resolved_elsewhere, socket, status} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, automation_resolution_message(status))}

      {:terminal_error, socket, reason} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(
           :error,
           "Automation approval failed — #{InlineApproval.reason_text(reason)}. No policy was activated."
         )}

      {:ignored, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("inline_approval_error", params, socket) do
    {:noreply, InlineApproval.browser_error(socket, params, @approval_tools)}
  end

  def handle_event("revoke", %{"id" => id}, socket) do
    Mcp.Approvals.Policy.revoke(id)
    Mcp.Approvals.console_audit(socket.assigns.owner, "auto_policy_revoke", id)
    {:noreply, socket |> put_flash(:info, "Policy revoked.") |> load()}
  end

  defp automation_resolution_message(status) when status in ["denied", "expired"],
    do: "Automation approval closed elsewhere. No policy was activated."

  defp automation_resolution_message(_status),
    do: "Automation approval resolved elsewhere; policies refreshed."

  defp valid_connection?(connection_id, identities) when is_binary(connection_id),
    do: Enum.any?(identities, &(&1.client_id == connection_id))

  defp valid_connection?(_connection_id, _identities), do: false

  defp grants_from_params(
         tools_by_profile,
         caps_by_profile,
         profiles,
         connection_id,
         created_by,
         max_horizon_days
       )
       when is_map(tools_by_profile) and is_map(caps_by_profile) do
    result =
      Enum.reduce_while(tools_by_profile, {:ok, []}, fn {profile_id, selected_tools},
                                                        {:ok, grants} ->
        profile = profiles[profile_id]

        cond do
          is_nil(profile) or not is_list(selected_tools) or
              not Enum.all?(selected_tools, &(&1 in profile.tools)) ->
            {:halt, {:error, "The submitted Automation tool selection is invalid."}}

          true ->
            caps = Map.get(caps_by_profile, profile_id, %{})

            case grants_for_tools(
                   selected_tools,
                   caps,
                   connection_id,
                   created_by,
                   max_horizon_days
                 ) do
              {:ok, profile_grants} -> {:cont, {:ok, grants ++ profile_grants}}
              {:error, _message} = error -> {:halt, error}
            end
        end
      end)

    case result do
      {:ok, grants} ->
        tools = Enum.map(grants, & &1["tool"])

        if length(tools) == length(Enum.uniq(tools)),
          do: {:ok, grants},
          else: {:error, "Each Automation tool may be selected only once."}

      error ->
        error
    end
  end

  defp grants_from_params(
         _tools_by_profile,
         _caps_by_profile,
         _profiles,
         _connection_id,
         _created_by,
         _max_horizon_days
       ),
       do: {:error, "The submitted Automation grant is invalid."}

  defp grants_for_tools(tools, caps, connection_id, created_by, max_horizon_days)
       when is_map(caps) do
    Enum.reduce_while(tools, {:ok, []}, fn tool, {:ok, grants} ->
      policy = Mcp.Registry.policy_for(tool)

      with {:ok, constraints} <- constraints_from(caps, policy, tool),
           {:ok, expires_at} <- expires_from(caps, max_horizon_days),
           grant = %{
             "connection_id" => connection_id,
             "tool" => tool,
             "constraints" => constraints,
             "expires_at" => expires_at,
             "created_by" => created_by
           },
           :ok <- Mcp.Approvals.Policy.validate_grant(grant) do
        staged_grant = Map.take(grant, ["tool", "constraints", "expires_at"])
        {:cont, {:ok, grants ++ [staged_grant]}}
      else
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp grants_for_tools(_tools, _caps, _connection_id, _created_by, _max_horizon_days),
    do: {:error, "The submitted Automation limits are invalid."}

  defp constraints_from(caps, policy, tool) do
    allowed =
      ["daily_count_cap", "expires_in_days"] ++
        if(is_function(policy.amount_fn, 1),
          do: ["per_action_cap", "daily_notional_cap"],
          else: []
        ) ++
        if(is_function(policy.target_fn, 1), do: ["allowlist", "denylist"], else: [])

    unsupported =
      Enum.find(caps, fn {key, value} -> key not in allowed and not blank_value?(value) end)

    if unsupported do
      {key, _value} = unsupported
      {:error, "#{key} does not apply to #{tool}."}
    else
      with {:ok, per_action_cap} <- optional_number(caps["per_action_cap"], "per_action_cap"),
           {:ok, daily_count_cap} <-
             optional_positive_integer(caps["daily_count_cap"], "daily_count_cap"),
           {:ok, daily_notional_cap} <-
             optional_number(caps["daily_notional_cap"], "daily_notional_cap"),
           {:ok, allowlist} <- optional_list(caps["allowlist"], "allow_list"),
           {:ok, denylist} <- optional_list(caps["denylist"], "deny_list") do
        constraints =
          %{}
          |> maybe_put("per_action_cap", per_action_cap)
          |> maybe_put("daily_count_cap", daily_count_cap)
          |> maybe_put("daily_notional_cap", daily_notional_cap)
          |> maybe_put("allowlist", allowlist)
          |> maybe_put("denylist", denylist)

        {:ok, constraints}
      end
    end
  end

  defp expires_from(caps, max_horizon_days) do
    with {:ok, days} <- optional_positive_integer(caps["expires_in_days"], "expires_in_days") do
      cond do
        is_nil(days) -> {:ok, nil}
        days <= max_horizon_days -> {:ok, System.system_time(:second) + days * 86_400}
        true -> {:error, "expires_in_days must be at most #{max_horizon_days}."}
      end
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.console_layout active={:automation} path="~/automation" flash={@flash}>
      <.prompt path="~/automation" cmd="policy ls -a" />

      <.cmd_note>
        a policy lets a connection run one sensitive tool without per-action approval, within your limits ·
        granting requires your passkey · every auto-exec is notified + audited · revoke takes effect next call
      </.cmd_note>

      <.section_title>› grant_policy</.section_title>
      <form id="grant-policy" phx-submit="stage_grant" class="tc-card-strong tc-card-pad text-sm mb-7">
        <label class="tc-label-strong" for="grant-connection">connection:</label>
        <select
          id="grant-connection"
          name="connection_id"
          class="tc-select strong mb-[18px]"
          style="width:300px;max-width:100%"
        >
          <option value="">— pick —</option>
          <option :for={c <- @identities} value={c.client_id}>
            {c.client_name} · {String.slice(c.client_id, 0, 12)}…
          </option>
        </select>

        <p class="muted text-[12px] mb-4">
          # check tools and set only the limits their registered policy supports · one policy is created per checked tool ·
          every limit and expiry is optional — blank means no limit for that dimension ·
          for email.send, allow_list only narrows auto-execution inside the global Settings boundary;
          blank means no additional target restriction
        </p>

        <div
          :for={g <- @grantable_contexts}
          class="mb-3"
          style="border:1px solid var(--line);border-radius:7px;padding:16px 18px;background:var(--surface-2)"
        >
          <div class="text-[13.5px] font-extrabold green mb-[13px]">{g.ctx}/</div>
          <div
            :for={{p, profile_index} <- Enum.with_index(g.profiles)}
            id={"automation-profile-#{p.id}"}
            class={[
              profile_index > 0 && "mt-4 pt-4 border-t border-[var(--line-3)]"
            ]}
          >
            <fieldset>
              <legend class="sr-only">{g.ctx} delegated policy tools and limits</legend>
              <div class="flex flex-wrap gap-x-4 gap-y-3 mb-4">
                <label :for={t <- p.tools} class="tc-checkline">
                  <input
                    id={"automation-tool-#{tool_dom_id(t)}"}
                    type="checkbox"
                    name={"tools[#{p.id}][]"}
                    value={t}
                    class="tc-check"
                  />{tool_short(t)}
                </label>
              </div>
              <div class="grid grid-cols-1 sm:grid-cols-2 gap-[13px]">
                <div :if={p.has_amount}>
                  <label class="tc-label" for={"automation-#{p.id}-per-action-cap"}>
                    per_action_cap ($, optional; blank=no cap)
                  </label>
                  <input
                    id={"automation-#{p.id}-per-action-cap"}
                    type="number"
                    min="0"
                    step="any"
                    name={"caps[#{p.id}][per_action_cap]"}
                    placeholder="e.g. 500"
                    class="tc-input"
                  />
                </div>
                <div :if={p.has_amount}>
                  <label class="tc-label" for={"automation-#{p.id}-daily-notional-cap"}>
                    daily_notional_cap ($, optional; blank=no cap)
                  </label>
                  <input
                    id={"automation-#{p.id}-daily-notional-cap"}
                    type="number"
                    min="0"
                    step="any"
                    name={"caps[#{p.id}][daily_notional_cap]"}
                    class="tc-input"
                  />
                </div>
                <div :if={p.has_target}>
                  <label class="tc-label" for={"automation-#{p.id}-allowlist"}>
                    allow_list ({p.target_label || "target"}, optional; blank=any)
                  </label>
                  <input
                    id={"automation-#{p.id}-allowlist"}
                    type="text"
                    name={"caps[#{p.id}][allowlist]"}
                    aria-describedby={p.target_help && "automation-#{p.id}-target-help"}
                    placeholder={p.target_placeholder}
                    class="tc-input"
                  />
                </div>
                <div :if={p.has_target}>
                  <label class="tc-label" for={"automation-#{p.id}-denylist"}>
                    deny_list ({p.target_label || "target"}, optional; blank=none)
                  </label>
                  <input
                    id={"automation-#{p.id}-denylist"}
                    type="text"
                    name={"caps[#{p.id}][denylist]"}
                    aria-describedby={p.target_help && "automation-#{p.id}-target-help"}
                    placeholder={p.target_placeholder}
                    class="tc-input"
                  />
                </div>
                <p
                  :if={p.has_target && is_binary(p.target_help)}
                  id={"automation-#{p.id}-target-help"}
                  class="sm:col-span-2 muted text-[11px]"
                >
                  # {p.target_help}
                </p>
                <div>
                  <label class="tc-label" for={"automation-#{p.id}-daily-count-cap"}>
                    daily_count_cap (optional; blank=no cap)
                  </label>
                  <input
                    id={"automation-#{p.id}-daily-count-cap"}
                    type="number"
                    min="1"
                    name={"caps[#{p.id}][daily_count_cap]"}
                    class="tc-input"
                  />
                  <p class="muted text-[11px] mt-1"># delegated executions per UTC day</p>
                </div>
                <div>
                  <label class="tc-label" for={"automation-#{p.id}-expires-in-days"}>
                    expires_in_days (optional; blank=never, max {@max_horizon_days})
                  </label>
                  <input
                    id={"automation-#{p.id}-expires-in-days"}
                    type="number"
                    min="1"
                    name={"caps[#{p.id}][expires_in_days]"}
                    max={@max_horizon_days}
                    placeholder="e.g. 30"
                    class="tc-input"
                  />
                </div>
              </div>
            </fieldset>
          </div>
        </div>

        <div class="flex flex-wrap items-center gap-[13px] mt-2">
          <button id="automation-grant-submit" type="submit" class="tc-btn tc-btn-primary">
            › stage grant
          </button>
          <span class="faint text-[12px]">review and approve this exact grant with your passkey</span>
        </div>
      </form>

      <.section_title>
        delegated_policies <span class="dim">// {pol_count_label(@policies)}</span>
      </.section_title>

      <p :if={Enum.any?(@policies, &(&1.authorization_status != :active))} class="tc-note mb-4">
        # expired or incompatible policies do not authorize automatic execution; revoke them and stage a replacement if needed
      </p>

      <p :if={@policies == []} class="tc-empty mb-7">
        ∅ no active policies — anything without one falls back to passkey approval
      </p>

      <div class="flex flex-col gap-3 mb-7">
        <div :for={{ctx, ps} <- @grouped_policies} class="tc-card">
          <div
            class="flex items-center gap-[9px]"
            style="padding:12px 20px;background:var(--row);border-bottom:1.5px solid var(--line)"
          >
            <span class="text-[14px] font-extrabold green">{ctx}/</span>
            <span class="text-[11.5px] faint">{length(ps)} {pol_word(length(ps))}</span>
          </div>
          <div
            :for={p <- ps}
            class="grid items-center tc-rowgrid"
            style="grid-template-columns:2.2fr 1.2fr 1fr 0.8fr 0.6fr;gap:14px;padding:12px 20px;border-top:1px solid var(--line-3)"
          >
            <div>
              <div class="text-[12.5px] font-bold">{p.connection_name}</div>
              <div class="text-[10px] mono" style="color:var(--ink-5)">
                {String.slice(p.connection_id, 0, 18)}
              </div>
            </div>
            <div class="text-[12.5px] mono" style="color:var(--ink-2)">{tool_short(p.tool)}</div>
            <div>
              <div class="text-[12px]" style={"color:#{limit_color(p.constraints)}"}>
                {limits(p.constraints)}
              </div>
              <div
                :if={p.authorization_status != :active}
                class="text-[10px] font-bold"
                style="color:var(--red)"
              >
                {authorization_status_label(p.authorization_status)}
              </div>
            </div>
            <div class="text-[12px] muted">
              {if p.expires_at, do: abs_time(p.expires_at), else: "never expires"}
            </div>
            <div class="text-right">
              <button
                class="tc-btn-link tc-btn-link-danger"
                phx-click="revoke"
                phx-value-id={p.id}
                data-confirm="Revoke this auto-execution policy?"
              >
                revoke
              </button>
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
    </.console_layout>
    """
  end

  defp pol_count_label(policies) do
    active = Enum.count(policies, &(&1.authorization_status == :active))
    inactive = length(policies) - active

    if inactive == 0,
      do: "#{active} active",
      else: "#{active} active · #{inactive} needs attention"
  end

  defp authorization_status_label(:expired), do: "expired — does not authorize"
  defp authorization_status_label(:disabled), do: "disabled — does not authorize"
  defp authorization_status_label(:revoked), do: "revoked — does not authorize"

  defp authorization_status_label({:invalid, :not_auto_eligible}),
    do: "delegation unavailable for this tool"

  defp authorization_status_label({:invalid, _reason}),
    do: "needs replacement — does not authorize"

  defp limit_color(c) when map_size(c) == 0, do: "var(--ink-5)"
  defp limit_color(_c), do: "var(--amber)"

  defp limits(c) when map_size(c) == 0, do: "none"

  defp limits(c) do
    [
      c["per_action_cap"] && "≤$#{c["per_action_cap"]}/action",
      c["daily_count_cap"] && "≤#{c["daily_count_cap"]}/day",
      c["daily_notional_cap"] && "≤$#{c["daily_notional_cap"]}/day",
      (is_list(c["allowlist"]) and c["allowlist"] != []) &&
        "allow[#{Enum.join(c["allowlist"], ",")}]",
      is_list(c["denylist"]) && "deny[#{Enum.join(c["denylist"], ",")}]"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp blank_value?(nil), do: true
  defp blank_value?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_value?(_value), do: false

  defp optional_number(value, _field) when value in [nil, ""], do: {:ok, nil}

  defp optional_number(value, field) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} when number >= 0 -> {:ok, number}
      _ -> {:error, "#{field} must be a non-negative number."}
    end
  end

  defp optional_number(_value, field),
    do: {:error, "#{field} must be a non-negative number."}

  defp optional_positive_integer(value, _field) when value in [nil, ""], do: {:ok, nil}

  defp optional_positive_integer(value, field) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} when number > 0 -> {:ok, number}
      _ -> {:error, "#{field} must be a positive integer."}
    end
  end

  defp optional_positive_integer(_value, field),
    do: {:error, "#{field} must be a positive integer."}

  defp optional_list(value, _field) when value in [nil, ""], do: {:ok, nil}

  defp optional_list(value, _field) when is_binary(value) do
    items =
      value
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if items == [], do: {:ok, nil}, else: {:ok, items}
  end

  defp optional_list(_value, field), do: {:error, "#{field} must be a comma-separated list."}
end
