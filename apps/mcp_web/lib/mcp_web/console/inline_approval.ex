defmodule McpWeb.Console.InlineApproval do
  @moduledoc """
  Shared state machine for origin-local approval dialogs.

  The persisted `Mcp.Approvals.PendingAction` remains the sole authority. This
  module only moves the existing fresh-passkey ceremony into the LiveView where
  a Console-originated effect was staged. Callers retain thin wrappers so they
  can reload their own effective state and choose bounded success copy.
  """

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [push_event: 3]

  alias Mcp.Approvals

  @type allowed_tools :: [String.t()]
  @ceremony_timeout_grace_ms 2_000

  def init(socket) do
    assign(socket,
      inline_approval: nil,
      inline_approval_ready?: false,
      inline_approval_busy?: false,
      inline_approval_error: nil,
      inline_approval_ceremony: nil,
      inline_approval_return_focus: nil,
      inline_approval_fallback_focus: nil
    )
  end

  @doc """
  Stage an exact Console effect and optionally open its persisted row.

  Inline effects reuse the same unexpired row on an exact duplicate submission,
  which makes a deferred dialog safely reopenable. Callers may pass
  `:dedupe_fields` to make one logical target reuse its existing row even when a
  competing proposal differs. Inbox-only effects retain ordinary approval
  semantics and always stage a distinct request.
  """
  def stage(socket, tool, effect, allowed_tools, opts \\ [])
      when is_binary(tool) and is_map(effect) and is_list(allowed_tools) do
    if tool not in allowed_tools do
      raise ArgumentError, "inline approval tool is not allowed on this surface: #{tool}"
    end

    stage_opts = [
      connection_id: "console",
      principal: "console:#{socket.assigns.owner}"
    ]

    {row, disposition} =
      if Keyword.get(opts, :open?, false) do
        stage_once_opts =
          case Keyword.fetch(opts, :dedupe_fields) do
            {:ok, fields} -> Keyword.put(stage_opts, :dedupe_fields, fields)
            :error -> stage_opts
          end

        {:ok, row, disposition} = Approvals.stage_once(tool, effect, stage_once_opts)
        {row, disposition}
      else
        {:ok, row} = Approvals.stage(tool, effect, stage_opts)
        {row, :staged}
      end

    socket =
      if Keyword.get(opts, :open?, false) do
        open(socket, row, allowed_tools,
          return_focus: Keyword.get(opts, :return_focus),
          fallback_focus: Keyword.get(opts, :fallback_focus)
        )
      else
        socket
      end

    {:ok, socket, row, disposition}
  end

  def open(socket, row, allowed_tools, opts \\ []) do
    if allowed_row?(row, allowed_tools) and row.status == "pending" do
      approval =
        row
        |> Approvals.summary()
        |> Map.put(:payload, Approvals.resolved_payload(row))
        |> Map.put(:payload_sha256, row.payload_sha256)

      socket
      |> clear_ceremony()
      |> assign(
        inline_approval: approval,
        inline_approval_busy?: false,
        inline_approval_error: nil,
        inline_approval_ceremony: nil,
        inline_approval_return_focus: Keyword.get(opts, :return_focus),
        inline_approval_fallback_focus: Keyword.get(opts, :fallback_focus)
      )
      |> schedule_ready(approval)
    else
      reset(socket)
    end
  end

  def ready(socket, id) do
    case socket.assigns.inline_approval do
      %{id: ^id} -> assign(socket, inline_approval_ready?: true)
      _ -> socket
    end
  end

  def resolved(socket, %{id: id}) do
    case socket.assigns.inline_approval do
      %{id: ^id} -> reset(socket)
      _ -> socket
    end
  end

  def resolved(socket, _summary), do: socket

  def close(socket) do
    if socket.assigns.inline_approval_busy?, do: socket, else: reset(socket)
  end

  def discard(socket, id, allowed_tools) do
    with {:ok, _row} <- active_pending(socket, id, allowed_tools),
         {:ok, _row} <-
           Approvals.deny(id, principal: "console:#{socket.assigns.owner}") do
      {:ok, reset(socket)}
    else
      {:error, reason} -> {:error, reason, reset(socket)}
    end
  end

  def begin(socket, id, allowed_tools) do
    cond do
      socket.assigns.inline_approval_busy? ->
        {:ok, socket}

      not socket.assigns.inline_approval_ready? ->
        {:error, :review_required,
         assign(socket,
           inline_approval_error:
             "Review the exact change for a moment before using your passkey."
         )}

      true ->
        begin_pending(socket, id, allowed_tools)
    end
  end

  defp begin_pending(socket, id, allowed_tools) do
    case active_pending(socket, id, allowed_tools) do
      {:ok, row} ->
        if row.expires_at <= Approvals.now() do
          Approvals.sweep_expired()
          {:error, :expired, reset(socket)}
        else
          challenge = Mcp.Webauthn.authentication_challenge(Approvals.challenge(row))
          ceremony = new_ceremony(id)

          opts =
            challenge
            |> Mcp.Webauthn.assertion_options()
            |> Map.put(:request_id, id)
            |> Map.put(:ceremony_nonce, ceremony.nonce)

          timeout_ms = opts.timeout + @ceremony_timeout_grace_ms

          timer_ref =
            Process.send_after(
              self(),
              {:inline_approval_timeout, id, ceremony.nonce},
              timeout_ms
            )

          ceremony = Map.put(ceremony, :timer_ref, timer_ref)

          {:ok,
           socket
           |> assign(
             inline_approval_busy?: true,
             inline_approval_error: nil,
             inline_approval_ceremony: ceremony
           )
           |> push_event("inline-approval-webauthn-get", opts)}
        end

      {:error, reason} ->
        {:error, reason, reset(socket)}
    end
  end

  def complete(socket, params, allowed_tools) when is_map(params) do
    request_id = params["request_id"]
    ceremony_nonce = params["ceremony_nonce"]

    if current_ceremony?(socket, request_id, ceremony_nonce, allowed_tools) do
      approval = socket.assigns.inline_approval

      assertion = %{
        credential_id: params["credential_id"],
        authenticator_data: params["authenticator_data"],
        signature: params["signature"],
        client_data_json: params["client_data_json"]
      }

      execution_context = %{
        console_session_id: socket.assigns[:console_session_id],
        live_view_pid: self()
      }

      case Approvals.confirm_with_assertion(request_id, assertion, execution_context) do
        {:ok, outcome} ->
          {:ok, reset(socket), approval, outcome}

        {:error, :too_fast} ->
          {:retry,
           socket
           |> clear_ceremony()
           |> assign(
             inline_approval_busy?: false,
             inline_approval_error:
               "Review the exact change for a moment, then try the passkey again."
           )
           |> schedule_ready(approval)}

        {:error, reason} ->
          completion_error(socket, request_id, reason)
      end
    else
      {:ignored, socket}
    end
  end

  def browser_error(
        socket,
        %{
          "request_id" => request_id,
          "ceremony_nonce" => ceremony_nonce,
          "message" => message
        },
        allowed_tools
      )
      when is_binary(message) do
    if current_ceremony?(socket, request_id, ceremony_nonce, allowed_tools) do
      socket
      |> clear_ceremony()
      |> assign(
        inline_approval_busy?: false,
        inline_approval_error:
          "Passkey did not complete — #{bounded_browser_message(message)}. Nothing changed."
      )
    else
      socket
    end
  end

  def browser_error(socket, _params, _allowed_tools), do: socket

  def timeout(socket, request_id, ceremony_nonce, allowed_tools) do
    if current_ceremony?(socket, request_id, ceremony_nonce, allowed_tools) do
      socket
      |> clear_ceremony()
      |> assign(
        inline_approval_busy?: false,
        inline_approval_error: "Passkey timed out. Nothing changed; you can try again."
      )
    else
      socket
    end
  end

  def reason_text(reason) when is_atom(reason),
    do: reason |> to_string() |> String.replace("_", " ")

  def reason_text({tag, value}), do: "#{reason_text(tag)}: #{reason_text(value)}"
  def reason_text(reason) when is_binary(reason), do: reason
  def reason_text(reason), do: inspect(reason)

  defp completion_error(socket, request_id, {:not_pending, _reported_status} = reason) do
    case Approvals.get(request_id) do
      %{status: status} when status != "pending" ->
        {:resolved_elsewhere, reset(socket), status}

      %{status: "pending"} ->
        retry_completion(socket, reason)

      nil ->
        {:terminal_error, reset(socket), :not_found}
    end
  end

  defp completion_error(socket, request_id, reason) do
    case Approvals.get(request_id) do
      %{status: "pending"} ->
        retry_completion(socket, reason)

      _terminal ->
        {:terminal_error, reset(socket), reason}
    end
  end

  defp retry_completion(socket, reason) do
    {:retry,
     socket
     |> clear_ceremony()
     |> assign(
       inline_approval_busy?: false,
       inline_approval_error: "Approval failed — #{reason_text(reason)}. Nothing changed."
     )}
  end

  defp active_pending(socket, id, allowed_tools) when is_binary(id) do
    with %{id: ^id, tool: tool, payload_sha256: payload_sha256} <-
           socket.assigns.inline_approval,
         true <- tool in allowed_tools,
         %{status: "pending"} = row <- Approvals.get(id),
         true <- allowed_row?(row, allowed_tools),
         true <- row.tool == tool and row.payload_sha256 == payload_sha256 do
      {:ok, row}
    else
      _ -> {:error, :not_pending}
    end
  end

  defp active_pending(_socket, _id, _allowed_tools), do: {:error, :not_pending}

  defp allowed_row?(row, allowed_tools) do
    row.tool in allowed_tools and row.origin_connection_id == "console"
  end

  defp schedule_ready(socket, approval) do
    remaining = Approvals.human_review_remaining_ms(approval)

    if Phoenix.LiveView.connected?(socket) and remaining > 0 do
      Process.send_after(self(), {:inline_approval_ready, approval.id}, remaining)
    end

    assign(socket, inline_approval_ready?: remaining == 0)
  end

  defp new_ceremony(request_id) do
    %{
      request_id: request_id,
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    }
  end

  defp current_ceremony?(socket, request_id, nonce, allowed_tools)
       when is_binary(request_id) and is_binary(nonce) do
    approval = socket.assigns.inline_approval

    socket.assigns.inline_approval_busy? and
      match?(%{id: ^request_id}, approval) and approval.tool in allowed_tools and
      match?(
        %{request_id: ^request_id, nonce: ^nonce},
        socket.assigns.inline_approval_ceremony
      )
  end

  defp current_ceremony?(_socket, _request_id, _nonce, _allowed_tools), do: false

  defp reset(socket) do
    socket
    |> clear_ceremony()
    |> assign(
      inline_approval: nil,
      inline_approval_ready?: false,
      inline_approval_busy?: false,
      inline_approval_error: nil,
      inline_approval_ceremony: nil,
      inline_approval_return_focus: nil,
      inline_approval_fallback_focus: nil
    )
  end

  defp clear_ceremony(socket) do
    case socket.assigns.inline_approval_ceremony do
      %{timer_ref: timer_ref} -> Process.cancel_timer(timer_ref)
      _ -> :ok
    end

    assign(socket, inline_approval_ceremony: nil)
  end

  defp bounded_browser_message(message) do
    message
    |> String.replace(~r/[\x00-\x1F\x7F]/u, " ")
    |> String.trim()
    |> String.slice(0, 160)
    |> case do
      "" -> "the browser cancelled the request"
      clean -> clean
    end
  end
end
