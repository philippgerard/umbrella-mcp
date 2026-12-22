defmodule Mcp.Tools.Conn do
  @moduledoc "Extract the calling connection's OAuth client_id from the MCP frame."
  def id(frame) do
    case Anubis.Server.Frame.authorization(frame) do
      %{client_id: c} when is_binary(c) -> c
      _ -> nil
    end
  end
end

defmodule Mcp.Tools.ApprovalReply do
  @moduledoc """
  Shapes the MCP response for a sensitive tool that went through
  `Mcp.Approvals.submit/3`: a staged action returns a pending envelope with an
  owner-facing Console deep link, `request_id`, expiry, and polling instructions.
  An auto-executed success returns `status: "executed"`, `auto: true`, and the
  provider outcome without a `request_id`; an auto-execution failure is a tool
  error, also without a `request_id`, and is not retried here.
  """
  alias Anubis.Server.Response

  def reply({:pending, row}, frame, poll_tool) do
    # Call sites pass the canonical (dotted) id; claude.ai can only call the
    # dot-free wire name, so surface that in the message and `poll_with`.
    wire = Mcp.Tool.wire_name(poll_tool)
    approval_url = Mcp.Approvals.approval_url(row)

    receipt = %{
      "status" => "pending_approval",
      "request_id" => row.id,
      "message" =>
        "Staged for owner approval (Console + passkey). Ask the owner to approve at #{approval_url}, then poll #{wire} with this request_id.",
      "approval_url" => approval_url,
      "poll_with" => wire,
      "expires_at" => row.expires_at
    }

    case frame do
      %{
        context: %{
          protocol_version: "2026-07-28",
          client_capabilities: %{"elicitation" => %{"url" => mode}}
        }
      }
      when is_map(mode) ->
        input = %Anubis.Server.InputRequired{
          input_requests: %{
            "approval" => %{
              "method" => "elicitation/create",
              "params" => %{
                "mode" => "url",
                "url" => approval_url,
                "message" => "Review this staged action in the Umbrella Console."
              }
            }
          }
        }

        # The SDK binds this signed receipt to the subject, tool and exact arguments.
        # Bind the OAuth client too: multiple connections may share an owner subject.
        state =
          {:approval_receipt,
           Mcp.Auth.Connection.owner_key(Anubis.Server.Frame.authorization(frame)),
           Map.take(receipt, ["request_id", "poll_with", "expires_at"])}

        {:reply, Anubis.Server.InputRequired.state(input, state), frame}

      _ ->
        {:reply, Response.json(Response.tool(), receipt), frame}
    end
  end

  def reply({:auto_ok, outcome}, frame, _poll_tool) do
    {:reply,
     Response.json(Response.tool(), %{
       "status" => "executed",
       "auto" => true,
       "outcome" => outcome
     }), frame}
  end

  def reply({:auto_error, reason}, frame, _poll_tool) do
    {:reply, Response.error(Response.tool(), "Auto-execution failed: #{inspect(reason)}"), frame}
  end

  @doc false
  def resume({:approval_receipt, client, receipt}, frame) when is_binary(client) do
    if client == Mcp.Auth.Connection.owner_key(Anubis.Server.Frame.authorization(frame)) do
      # accept/decline/cancel describe navigation only. The status tool owns the
      # fresh, scope-checked outcome; never submit or execute again on a retry.
      result =
        Map.put(
          receipt,
          "message",
          "Use poll_with and request_id for the current approval status."
        )

      {:reply, Response.json(Response.tool(), result), frame}
    else
      resume(:invalid, frame)
    end
  end

  def resume(_, frame),
    do:
      {:error,
       Anubis.MCP.Error.protocol(:invalid_params, %{message: "Invalid approval continuation"}),
       frame}
end
