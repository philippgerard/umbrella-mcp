defmodule Mcp.DataSources.Events do
  @moduledoc """
  Privacy-safe lifecycle notifications for the Console Data Sources ledger.

  Messages carry only stable operational source identities. Live consumers
  always reload authoritative state instead of trusting event payloads as
  status.
  """

  @topic "data_sources:updates"
  @email_delivery_identity {"email", "delivery"}
  @chat_activity_identity {"crm", "chat-activity"}

  def topic, do: @topic

  @doc "Privacy-safe identity for the Email delivery-exception queue."
  def email_delivery_identity, do: @email_delivery_identity

  @doc "Privacy-safe identity for the CRM chat-activity intake lifecycle."
  def chat_activity_identity, do: @chat_activity_identity

  @doc "Notify Console consumers that the Email delivery-exception queue changed."
  def broadcast_email_delivery do
    {mcp, source_id} = @email_delivery_identity
    broadcast(mcp, source_id)
  end

  @doc "Notify Console consumers that chat intake or writer-lease state changed."
  def broadcast_chat_activity do
    {mcp, source_id} = @chat_activity_identity
    broadcast(mcp, source_id)
  end

  def broadcast(mcp, source_id) when is_binary(mcp) and is_binary(source_id) do
    Phoenix.PubSub.broadcast(
      Mcp.PubSub,
      @topic,
      {:data_source_updated, mcp, source_id}
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
