defmodule Mcp.Email.SendClaim do
  @moduledoc """
  Durable executor-time claim for one staged email send.

  The claim is keyed by the staged `client_request_id`, so the per-connection
  daily-cap slot and SMTP idempotency key are acquired together before any bytes
  reach the transport. A definite SMTP result moves the attempt into
  `sent_messages` and removes this row in one transaction. A surviving row means
  the outcome may be indeterminate and must never be silently retried.
  """

  use Ecto.Schema

  @primary_key {:client_request_id, :string, autogenerate: false}
  schema "email_send_claims" do
    field :state, :string, default: "in_flight"
    field :attempt_owner, :binary
    field :connection_id, :string
    field :from_addr, :string
    field :to_json, :string, default: "[]"
    field :cc_json, :string, default: "[]"
    field :recipients_json, :string, default: "[]"
    field :subject, :string
    field :message_id, :string
    field :claimed_at, :integer
  end

  @doc false
  def from_effect(effect, claimed_at, attempt_owner \\ self())
      when is_map(effect) and is_integer(claimed_at) and is_pid(attempt_owner) do
    %__MODULE__{
      client_request_id: effect["client_request_id"],
      state: "in_flight",
      attempt_owner: :erlang.term_to_binary(attempt_owner),
      connection_id: effect["connection_id"],
      from_addr: effect["from"],
      to_json: Jason.encode!(effect["to"] || []),
      cc_json: Jason.encode!(effect["cc"] || []),
      recipients_json: Jason.encode!(effect["recipients"] || []),
      subject: effect["subject"],
      message_id: effect["message_id"],
      claimed_at: claimed_at
    }
  end
end
